"""Command registration: one handler per command, and admin handlers check access themselves.

Admin commands check the caller's access themselves, as their first statement. The server
console and rcon arrive as id 0, which holds every flag, so both accepted forms let them
through.
"""
from __future__ import annotations

import re

import pytest

from ._commands import CODE, REGISTRATIONS, SOURCE, handler_body, parse
from ._pawn_sim import Sim, Source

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


# ------------------------------------------------------- one handler per command

def _double_bound(registrations) -> dict[str, set[str]]:
    handlers: dict[str, set[str]] = {}
    for r in registrations:
        # KTPAMXX compares the whole command line without case.
        handlers.setdefault(r.command.lower(), set()).add(r.handler)
    return {c: h for c, h in handlers.items() if len(h) > 1}


def test_no_command_is_bound_to_two_handlers() -> None:
    commands = {r.command for r in REGISTRATIONS}
    # CONTROL: commands from the .sma and from each include were read.
    assert {"say", "say .ready", "say .reserved", "amx_ktp_test_handoff_offer"} <= commands
    assert _double_bound(REGISTRATIONS) == {}


def test_a_second_handler_for_a_command_is_caught() -> None:
    extra = parse(CODE + '\nregister_clcmd("SAY .Ready", "cmd_other");\n')
    assert _double_bound(extra) == {"say .ready": {"cmd_ready", "cmd_other"}}


# ------------------------------------------------------- .resume

NONE, OFFERED, LOADING, INBOUND = 0, 2, 11, 12


class _ResumeSim(Sim):
    def native(self, name, args):
        if name in ("cmd_chat_toggle", "cmd_handoff_resume"):
            return name
        if name == "resv_mode":
            return self.mode
        return super().native(name, args)


@pytest.fixture(scope="module")
def merged(tmp_path_factory):
    path = tmp_path_factory.mktemp("src") / "merged.sma"
    path.write_text(SOURCE, encoding="utf-8")
    return Source(path)


def _resume(merged, state=NONE, mode=2, **flags) -> str:
    sim = _ResumeSim(merged)
    sim.mode = mode
    sim._funcs.update(cmd_chat_toggle=None, cmd_handoff_resume=None, resv_mode=None)
    sim.g.update(g_isPaused=False, g_countdownActive=False, g_prePauseCountdown=False,
                 g_matchLive=False, g_matchPending=False, g_preStartPending=False,
                 g_secondHalfPending=False, g_hoState=state)
    sim.g.update(flags)
    return sim.call("cmd_chat_resume", [1])


def test_the_state_numbers_match_the_include(merged) -> None:
    d = merged.defines
    assert (d["HO_NONE"], d["HO_A_OFFERED"], d["HO_B_LOADING"], d["HO_B_INBOUND"]) == (
        NONE, OFFERED, LOADING, INBOUND)


def test_dot_and_slash_resume_reach_the_shared_handler() -> None:
    bound = {r.command: r.handler for r in REGISTRATIONS}
    for say in ("say", "say_team"):
        assert bound[f"{say} .resume"] == bound[f"{say} /resume"] == "cmd_chat_resume"
        # The bare word is ordinary conversation on an idle server; it must not claim a match.
        assert bound[f"{say} resume"] == "cmd_chat_toggle"


def test_resume_on_a_free_server_claims_the_moved_half(merged) -> None:
    assert _resume(merged) == "cmd_handoff_resume"


@pytest.mark.parametrize("mode", [0, 1])
def test_resume_on_a_free_server_says_nothing_of_moves_until_they_are_enforced(merged, mode) -> None:
    assert _resume(merged, mode=mode) == "cmd_chat_toggle"
    assert "is not switched on yet" not in SOURCE


def test_resume_after_the_half_arrived_gets_the_handoff_answer(merged) -> None:
    assert _resume(merged, INBOUND, g_secondHalfPending=True, g_matchPending=True) == "cmd_handoff_resume"


@pytest.mark.parametrize("flags", [
    {"g_isPaused": True},
    {"g_countdownActive": True},
    {"g_prePauseCountdown": True},
    {"g_matchLive": True},
    {"g_matchPending": True},
    {"g_preStartPending": True},
    {"g_secondHalfPending": True},
    {"g_secondHalfPending": True, "state": OFFERED},
    {"g_isPaused": True, "g_secondHalfPending": True, "state": INBOUND},
    {"g_matchLive": True, "state": INBOUND},
])
def test_resume_still_unpauses_whenever_there_is_a_match_or_a_pause(merged, flags) -> None:
    assert _resume(merged, **flags) == "cmd_chat_toggle"


# ------------------------------------------------------- claim rate

class _ClaimSim(Sim):
    """handoff_try_claim up to the request: an accepted claim moves its timestamp."""

    ANSWERS = {"handoff_enabled": 1, "resv_mode": 2, "handoff_server_busy": 0,
               "handoff_blocked_here": 0, "get_user_authid": 0, "resv_sid_tail": 1,
               "resv_id_shape_ok": 1}

    def __init__(self, source):
        super().__init__(source)
        self.told = []
        self._funcs.update(dict.fromkeys([*self.ANSWERS, "handoff_tell"]))
        self.g.update(g_hoClaimInFlightAt=0, g_hoState=NONE)

    def native(self, name, args):
        if name == "handoff_tell":
            self.told.append(args[1])
            return 0
        if name in self.ANSWERS:
            return self.ANSWERS[name]
        return super().native(name, args)

    def claim(self, at, player=1, auto=False) -> bool:
        self.now = at
        key = "g_hoLastAutoAt" if auto else "g_hoLastManualAt"
        before = self.g[key]
        self.call("handoff_try_claim", [player, auto])
        return self.g[key] != before


def test_typed_claims_are_spaced_out_per_server(merged) -> None:
    sim = _ClaimSim(merged)
    gap = merged.defines["HO_MANUAL_CLAIM_GAP"]
    assert 0 < gap <= merged.defines["HO_AUTO_CLAIM_GAP"]
    assert sim.claim(100)
    assert not sim.told
    assert not sim.claim(100 + gap - 1)
    assert not sim.claim(100 + gap - 1, player=2)   # per server, not per player
    assert len(sim.told) == 2                       # and the player hears why
    assert sim.claim(100 + gap)


def test_an_automatic_claim_does_not_hold_back_a_typed_one(merged) -> None:
    sim = _ClaimSim(merged)
    assert sim.claim(100, auto=True)
    assert sim.claim(101)
