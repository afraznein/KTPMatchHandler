"""Every outbound curl call verifies the server certificate, through one helper.

Each handle carries a secret (X-Server-Secret to the AC API, X-Relay-Auth to the
Discord relay), so a handle that skips verification hands that secret to anyone
who can sit on the path. The TLS options live in `ktp_curl_tls()` and nowhere
else, so a new call site that copies an old `VERIFYPEER 0` line fails here.
"""
from __future__ import annotations

import re

import pytest

from .conftest import REPO_ROOT

SOURCES = [REPO_ROOT / "KTPMatchHandler.sma", REPO_ROOT / "ktp_matchhandler_discord.inc"]

HELPER_RE = re.compile(r"stock\s+ktp_curl_tls\s*\(\s*CURL\s*:\s*(\w+)\s*\)\s*\{(.*?)\n\}", re.S)
TLS_OPT_RE = re.compile(r"CURLOPT_SSL_VERIFY(PEER|HOST)|CURLOPT_CAINFO|CURLOPT_CAPATH")
INIT_RE = re.compile(r"new\s+CURL\s*:\s*(\w+)\s*=\s*curl_easy_init\s*\(\s*\)")


def _strip_comments(src: str) -> str:
    """Blank // and /* */ comments, leaving strings and line numbers intact."""
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if c == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == "^" else 1
            out.append(src[i : j + 1])
            i = j + 1
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j == -1 else j
            out.append(" " * (j - i))
            i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j == -1 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


@pytest.fixture(scope="module")
def code() -> dict[str, str]:
    return {p.name: _strip_comments(p.read_text(encoding="utf-8")) for p in SOURCES}


def _line(text: str, pos: int) -> int:
    return text.count("\n", 0, pos) + 1


def test_helper_sets_verify_on(code):
    hits = [(name, m) for name, text in code.items() for m in HELPER_RE.finditer(text)]
    assert len(hits) == 1, f"expected exactly one ktp_curl_tls definition, found {len(hits)}"
    _, m = hits[0]
    var, body = m.group(1), m.group(2)
    assert re.search(rf"curl_easy_setopt\(\s*{var}\s*,\s*CURLOPT_SSL_VERIFYPEER\s*,\s*1\s*\)", body), body
    assert re.search(rf"curl_easy_setopt\(\s*{var}\s*,\s*CURLOPT_SSL_VERIFYHOST\s*,\s*2\s*\)", body), body
    # The curl module supplies the system bundle; a plugin CAINFO would override it.
    assert "CURLOPT_CAINFO" not in body and "CURLOPT_CAPATH" not in body


def test_no_tls_option_outside_helper(code):
    stray = []
    for name, text in code.items():
        helper = HELPER_RE.search(text)
        span = helper.span() if helper else (0, 0)
        for m in TLS_OPT_RE.finditer(text):
            if not (span[0] <= m.start() < span[1]):
                stray.append(f"{name}:{_line(text, m.start())}: {m.group(0)}")
    assert not stray, "TLS options set outside ktp_curl_tls():\n" + "\n".join(stray)


def test_every_handle_goes_through_helper(code):
    sites, missing = 0, []
    for name, text in code.items():
        for m in INIT_RE.finditer(text):
            sites += 1
            var = m.group(1)
            perform = re.compile(rf"curl_easy_perform\(\s*{var}\b").search(text, m.end())
            assert perform, f"{name}:{_line(text, m.start())}: handle never performed"
            span = text[m.end() : perform.start()]
            if not re.search(rf"ktp_curl_tls\(\s*{var}\s*\)", span):
                missing.append(f"{name}:{_line(text, m.start())}")
    # A zero here would mean the regex matched nothing, not that every site is covered.
    assert sites > 0, "no curl_easy_init() handles found"
    assert not missing, "handles performed without ktp_curl_tls():\n" + "\n".join(missing)


def test_init_and_perform_counts_agree(code):
    inits = sum(len(INIT_RE.findall(t)) for t in code.values())
    performs = sum(len(re.findall(r"curl_easy_perform\(", t)) for t in code.values())
    assert inits == performs, f"{inits} curl_easy_init handles vs {performs} curl_easy_perform calls"
