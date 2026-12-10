"""A curl request that did not start frees its own handle.

curl_easy_perform returns non-zero when amxxcurl did not start the transfer
(1.3.19-ktp+), and the completion callback, the only place a handle is freed,
then never runs. So every call site keeps the return and hands a non-zero one to
`ktp_curl_not_started()`, which logs it and frees the handle. The AC arm marks its
players as seen only for a request that went out.
"""
from __future__ import annotations

import re

from .conftest import REPO_ROOT

SOURCES = {p.name: p.read_text(encoding="utf-8") for p in
           (REPO_ROOT / "KTPMatchHandler.sma", REPO_ROOT / "ktp_matchhandler_discord.inc",
            REPO_ROOT / "ktp_matchhandler_resv.inc", REPO_ROOT / "ktp_matchhandler_handoff.inc")}

HELPER_RE = re.compile(r"stock\s+ktp_curl_not_started\s*\(\s*CURL\s*:\s*curl\s*,\s*const\s+callback\[\]\s*,\s*rc\s*\)\s*\{(.*?)\n\}", re.S)
SITE_RE = re.compile(
    r'new performRc = curl_easy_perform\(curl, ("\w+")[^;]*\);\n'
    r'\s*if \(performRc != 0\) ktp_curl_not_started\(curl, ("\w+"), performRc\);')


def check_helper(sources: dict) -> None:
    found = [HELPER_RE.search(s) for s in sources.values()]
    found = [m for m in found if m]
    assert len(found) == 1, "ktp_curl_not_started must be defined exactly once"
    body = found[0].group(1)
    assert "curl_easy_cleanup(curl);" in body
    assert "CURL_NOT_STARTED" in body


def check_every_site(sources: dict) -> int:
    sites = 0
    for name, src in sources.items():
        performs = len(re.findall(r"curl_easy_perform\(", src))
        guarded = SITE_RE.findall(src)
        assert len(guarded) == performs, f"{name}: {performs} performs, {len(guarded)} keep and check the return"
        for cb_perform, cb_logged in guarded:
            assert cb_perform == cb_logged, f"{name}: {cb_perform} logged as {cb_logged}"
        sites += performs
    return sites


def check_arm_marks_only_a_sent_request(sources: dict) -> None:
    src = sources["KTPMatchHandler.sma"]
    assert re.search(
        r'if \(performRc != 0\) ktp_curl_not_started\(curl, "ac_arm_callback", performRc\);\n'
        r'\s*else ac_arm_mark_seen\(g_acArmLastSent\);', src)
    assert src.count("ac_arm_mark_seen(g_acArmLastSent)") == 1


def test_helper_frees_the_handle() -> None:
    check_helper(SOURCES)


def test_every_perform_keeps_and_checks_its_return() -> None:
    # A zero here would mean the sources moved, not that every site is guarded.
    assert check_every_site(SOURCES) >= 13


def test_arm_marks_only_a_sent_request() -> None:
    check_arm_marks_only_a_sent_request(SOURCES)


def test_checks_reject_the_unfixed_shapes() -> None:
    sma = SOURCES["KTPMatchHandler.sma"]
    inc = SOURCES["ktp_matchhandler_discord.inc"]
    bare = 'new performRc = curl_easy_perform(curl, "discord_callback");\n        if (performRc != 0) ktp_curl_not_started(curl, "discord_callback", performRc);'
    mutations = [
        (check_helper, {**SOURCES, "KTPMatchHandler.sma": sma.replace(
            "    log_ktp(\"event=CURL_NOT_STARTED callback=%s perform=%d\", callback, rc);\n    curl_easy_cleanup(curl);",
            "    log_ktp(\"event=CURL_NOT_STARTED callback=%s perform=%d\", callback, rc);", 1)}),
        (check_every_site, {**SOURCES, "ktp_matchhandler_discord.inc": inc.replace(
            bare, 'curl_easy_perform(curl, "discord_callback");', 1)}),
        (check_every_site, {**SOURCES, "KTPMatchHandler.sma": sma.replace(
            'ktp_curl_not_started(curl, "ac_callback", performRc)',
            'ktp_curl_not_started(curl, "ac_roster_callback", performRc)', 1)}),
        (check_arm_marks_only_a_sent_request, {**SOURCES, "KTPMatchHandler.sma": sma.replace(
            "    else ac_arm_mark_seen(g_acArmLastSent);", "    ac_arm_mark_seen(g_acArmLastSent);", 1)}),
    ]
    for check, mutated in mutations:
        assert mutated != SOURCES, "mutation did not apply"
        try:
            check(mutated)
        except AssertionError:
            continue
        raise AssertionError(f"{check.__name__} accepted an unfixed shape")
