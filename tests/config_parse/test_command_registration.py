"""Admin command handlers check access themselves.

Admin commands check the caller's access themselves, as their first statement. The server
console and rcon arrive as id 0, which holds every flag, so both accepted forms let them
through.
"""
from __future__ import annotations

import re

import pytest

from ._commands import REGISTRATIONS, handler_body

OPEN_ACCESS = {"", "-1", "0", "ADMIN_ALL"}


def _admin(registrations) -> dict[str, str]:
    return {r.handler: r.access for r in registrations if r.access not in OPEN_ACCESS}


def _checks_first(body: str, access: str) -> bool:
    return re.match(
        r"\s*if\s*\(\s*(?:id\s*(?:>|!=)\s*0\s*&&\s*)?"
        rf"!\(get_user_flags\(id\) & {access}\)\s*\)\s*"
        r"(?:return PLUGIN_HANDLED;|\{[^{}]*\breturn PLUGIN_HANDLED;\s*\})",
        body) is not None


ADMIN = _admin(REGISTRATIONS)


def test_the_parser_found_the_admin_commands() -> None:
    assert ADMIN, "no admin command parsed: the access test below would check nothing"
    assert {"cmd_forcereset", "cmd_restarthalf", "cmd_resv_override"} <= set(ADMIN)


def test_every_admin_command_checks_the_callers_access_first() -> None:
    missing = sorted(h for h, access in ADMIN.items() if not _checks_first(handler_body(h), access))
    assert not missing, f"these handlers must start with an access check: {missing}"


@pytest.mark.parametrize("body, ok", [
    ("\n    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;\n", True),
    ("\n    if (id > 0 && !(get_user_flags(id) & ADMIN_RCON)) {\n        x(id);\n        return PLUGIN_HANDLED;\n    }\n", True),
    ("\n    act(id);\n    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;\n", False),
    ("\n    if (!(get_user_flags(id) & ADMIN_KICK)) return PLUGIN_HANDLED;\n", False),
    ("\n    if (!(get_user_flags(id) & ADMIN_RCON)) {\n        x(id);\n    }\n", False),
    ("\n    if (get_user_flags(id) & ADMIN_RCON) return PLUGIN_HANDLED;\n", False),
])
def test_the_access_matcher_tells_a_check_from_a_near_miss(body: str, ok: bool) -> None:
    assert _checks_first(body, "ADMIN_RCON") is ok
