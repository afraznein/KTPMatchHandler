"""A batch body that was cut on its way out is reported by the plugin that built it.

amxxcurl can hand libcurl a shortened body and return success, so each batch passes
its built length to `ac_callback`, which compares it with the bytes that were sent.
"""
from __future__ import annotations

import re

from .conftest import REPO_ROOT

SMA = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8").replace("\r\n", "\n")

SENDERS = {
    "send_ac_weapon_timeline_batch": ("AC_BATCH_TIMELINE", "weapon-timeline-batch"),
    "send_ac_aim_geometry_batch": ("AC_BATCH_AIM", "aim-geometry-batch"),
    "send_ac_weapon_fire_batch": ("AC_BATCH_FIRE", "weapon-fire-batch"),
}


def body_of(src: str, signature: str) -> str:
    start = src.index(signature)
    return src[start:src.index("\n}", start)]


def check_senders(src: str) -> None:
    assert src.count('curl_easy_perform(curl, "ac_callback"') == len(SENDERS)
    kinds = re.search(r"enum \{ (AC_BATCH_\w+(?:, AC_BATCH_\w+)*) \};", src).group(1).split(", ")
    names = re.findall(r'"([^"]+)"', re.search(r"AC_BATCH_ENDPOINTS\[\]\[\] = \{([^}]*)\};", src).group(1))
    for stock, (kind, endpoint) in SENDERS.items():
        body = body_of(src, f"stock {stock}()")
        assert f"/api/match/{endpoint}" in body
        assert names[kinds.index(kind)] == endpoint, f"{kind} is logged as another endpoint"
        tail = (f"    request[AC_BATCH_KIND] = {kind};\n"
                "    request[AC_BATCH_BYTES] = pos;\n"
                '    new performRc = curl_easy_perform(curl, "ac_callback", request, sizeof(request));')
        assert tail in body, f"{stock} does not pass its kind and built length"
        built = body.index("CURLOPT_COPYPOSTFIELDS")
        assert not re.search(r"\bpos\s*\+?=", body[built:]), f"{stock} changes pos after the body is set"


def check_callback(src: str) -> None:
    body = body_of(src, "public ac_callback(CURL:curl, CURLcode:code, const request[])")
    assert "new Float:sent;\n        curl_easy_getinfo(curl, CURLINFO_SIZE_UPLOAD, sent);" in body
    condition = "if (floatround(sent) < request[AC_BATCH_BYTES]) {"
    assert condition in body
    guard = body.index(condition)
    assert guard < body.index("reason='body_cut'") < body.index("AC_HTTP_OK")
    assert body.index("curl_easy_strerror") < guard, (
        "a transfer that failed has its own error line and may have sent part of the body")
    assert guard < body.rindex("curl_easy_cleanup(curl);")


def test_every_batch_passes_its_built_length() -> None:
    check_senders(SMA)


def test_callback_reports_a_cut_body() -> None:
    check_callback(SMA)


def test_checks_reject_the_unfixed_shapes() -> None:
    mutations = [
        (check_senders, 'curl_easy_perform(curl, "ac_callback", request, sizeof(request))', 'curl_easy_perform(curl, "ac_callback")'),
        (check_senders, "request[AC_BATCH_KIND] = AC_BATCH_FIRE;", "request[AC_BATCH_KIND] = AC_BATCH_AIM;"),
        (check_senders, "request[AC_BATCH_BYTES] = pos;", "request[AC_BATCH_BYTES] = buflen;"),
        (check_senders, '"aim-geometry-batch", "weapon-fire-batch" }', '"weapon-fire-batch", "aim-geometry-batch" }'),
        (check_callback, "floatround(sent) < request[AC_BATCH_BYTES]", "floatround(sent) > request[AC_BATCH_BYTES]"),
        (check_callback, "new Float:sent;", "new sent;"),
        (check_callback, "CURLINFO_SIZE_UPLOAD", "CURLINFO_REQUEST_SIZE"),
    ]
    for check, old, new in mutations:
        mutated = SMA.replace(old, new, 1)
        assert mutated != SMA, f"mutation did not apply: {old}"
        try:
            check(mutated)
        except AssertionError:
            continue
        raise AssertionError(f"{check.__name__} accepted: {new}")
