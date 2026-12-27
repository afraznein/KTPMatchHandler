"""Every command the plugin registers, read from the .sma and all its includes.

KTPAMXX keeps the first handler for a command string and ignores a second one from
the same plugin, so a check that reads one file can pass on a binding that never happens.
"""
from __future__ import annotations

import re
from typing import NamedTuple

from ._pawn_sim import _strip_comments
from .conftest import REPO_ROOT

PATHS = [REPO_ROOT / "KTPMatchHandler.sma", *sorted(REPO_ROOT.glob("ktp_matchhandler*.inc"))]
SOURCE = "\n".join(p.read_text(encoding="utf-8") for p in PATHS)
CODE = _strip_comments(SOURCE)

_CALL = re.compile(
    r'\bregister_(concmd|clcmd|srvcmd)\s*\(\s*"([^"]*)"\s*,\s*"(\w+)"\s*(?:,\s*([^,()]+?)\s*)?(?=[,)])')


class Registration(NamedTuple):
    kind: str
    command: str
    handler: str
    access: str     # "" when the call passes none


def parse(code: str) -> list[Registration]:
    found = [Registration(k, c, h, a or "") for k, c, h, a in _CALL.findall(code)]
    calls = len(re.findall(r"\bregister_(?:concmd|clcmd|srvcmd)\b", code))
    assert len(found) == calls, "a registration is written in a form this parser does not read"
    return found


REGISTRATIONS = parse(CODE)


def handler_body(handler: str, code: str = CODE) -> str:
    m = re.search(rf"^public {handler}\(id\b[^)]*\)\s*\{{(.*?)^\}}", code, re.S | re.M)
    assert m, f"no public {handler}(id) found"
    return m.group(1)
