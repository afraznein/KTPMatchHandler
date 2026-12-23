"""What a timelimit does to a ready-up, and how a regulation half cut off by a map change closes.

The changelevel hook runs through _pawn_sim: a first-half ready-up still cancels
and lets the map rotate, while a 2nd-half or OT ready-up is redirected to the
match map with the match still pending, so the restore brings it back instead of
closing it as abandoned. A continuation nobody is left to play closes there
instead, through the same exits. The abandoned-regulation exit reads localinfo by
reference, which the simulator does not model, so it is held by source contract.
"""
from __future__ import annotations

import re

import pytest

from . import _pawn_sim
from ._pawn_sim import Sim, Source, _strip_comments, pawn_format
from .conftest import REPO_ROOT

SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")


def _between(start: str, end: str) -> str:
    start_at = SOURCE.index(start)
    return SOURCE[start_at:SOURCE.index(end, start_at)]


def _code(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


# Everything the empty close calls out to. Each is covered where it lives; here only
# which ones run, in what order and with what label matters.
CLOSE_STEPS = ("pending_match_has_players", "get_user_team_id", "get_player_roster_team", "handoff_active",
               "ktp_match_teardown_notify", "fire_match_aborted", "send_match_embed_update",
               "finalize_abandoned_match", "clear_competitive_match_flags",
               "h2_pending_state_clear", "clear_discord_match_identity")
PROBES = CLOSE_STEPS[:4]


class HookSim(Sim):
    """The hook's natives: the redirect, chat, and the ready-array clear."""

    def __init__(self):
        super().__init__()
        self.redirect = None
        self.chat = []
        self.disarmed = []
        self.g.update(HC_CONTINUE=0, ATYPE_STRING=2, print_chat=3, sizeof=0)
        self._funcs["disarm_ready_override"] = None
        # slot -> state: "loading", "hltv", or (team, rostered). One rostered player by default.
        self.clients = {1: (1, True)}
        self.moving = False
        self.closed = []
        for name in CLOSE_STEPS:
            self._funcs[name] = None

    def native(self, name, args):
        if name in CLOSE_STEPS and name not in PROBES:
            self.closed.append((name, list(args)))
            return 0
        if name == "pending_match_has_players":
            return int(any(self.call("holds_pending_match", [i]) for i in range(1, 33)))
        if name == "handoff_active":
            return int(self.moving)
        if name in ("is_user_hltv", "is_user_connecting", "is_user_connected"):
            who = self.clients.get(args[0])
            if name == "is_user_connecting":
                return int(who == "loading")
            if name == "is_user_hltv":
                return int(who == "hltv")
            return int(who is not None and who != "loading")
        if name == "get_user_team_id":
            who = self.clients.get(args[0])
            return who[0] if isinstance(who, tuple) else 0
        if name == "get_player_roster_team":
            who = self.clients.get(args[0])
            return int(isinstance(who, tuple) and who[1])
        if name == "SetHookChainArg":
            assert args[0] == 1 and args[1] == self.g["ATYPE_STRING"]
            self.redirect = args[2]
            return 1
        if name == "client_print":
            self.chat.append(args[2])
            return 1
        if name == "arrayset":
            return 1
        if name == "disarm_ready_override":
            self.disarmed.append(args[0])
            return 0
        return super().native(name, args)


    def _eval(self, node, local):
        # formatex writes its first argument, which the simulator passes by value.
        if node[0] == "call" and node[1] == "formatex":
            args = [self._eval(a, local) for a in node[2][2:]]
            self._store(node[2][0][1], pawn_format(args[0], args[1:]), local)
            return 0
        return super()._eval(node, local)


def _pending(phase: str) -> HookSim:
    sim = HookSim()
    sim.g.update(g_matchLive=False, g_matchPending=True, g_preStartPending=False,
                 g_secondHalfPending=False, g_inOvertime=False, g_otRound=0,
                 g_pfnChangeLevelProcessed=False, g_matchMap="dod_anzio", g_currentMap="dod_anzio")
    if phase == "h2":
        sim.g.update(g_secondHalfPending=True, g_currentHalf=1)
    elif phase == "ot":
        sim.g.update(g_secondHalfPending=True, g_inOvertime=True, g_otRound=2, g_currentHalf=0)
    elif phase == "prestart":
        sim.g.update(g_matchPending=False, g_preStartPending=True)
    return sim


@pytest.mark.parametrize("phase", ["h2", "ot"])
def test_a_continuation_ready_up_reloads_its_map_and_stays_pending(phase: str) -> None:
    sim = _pending(phase)
    assert sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""]) == 0
    assert sim.redirect == "dod_anzio"
    assert sim.g["g_matchPending"] and sim.g["g_secondHalfPending"]
    assert sim.g["g_inOvertime"] == (phase == "ot")
    assert sim.ktp("PFN_CHANGELEVEL_RELOAD_PENDING")
    assert not sim.ktp("PFN_CHANGELEVEL_CANCEL_PENDING")
    assert sim.disarmed == []
    assert any("still on" in c for c in sim.chat)


@pytest.mark.parametrize("phase", ["h1", "prestart"])
def test_a_first_half_ready_up_still_cancels_and_lets_the_map_rotate(phase: str) -> None:
    sim = _pending(phase)
    assert sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""]) == 0
    assert sim.redirect is None
    assert not sim.g["g_matchPending"] and not sim.g["g_preStartPending"]
    assert sim.ktp("PFN_CHANGELEVEL_CANCEL_PENDING")
    assert sim.disarmed == ["timelimit_pending_cancel"]


def test_a_continuation_with_no_match_map_falls_back_to_the_cancel() -> None:
    sim = _pending("h2")
    sim.g["g_matchMap"] = ""
    sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""])
    assert sim.redirect is None
    assert sim.ktp("PFN_CHANGELEVEL_CANCEL_PENDING")


def test_the_debounced_repeat_calls_do_nothing() -> None:
    sim = _pending("h2")
    sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""])
    sim.redirect = None
    sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""])
    assert sim.redirect is None
    assert len(sim.ktp("PFN_CHANGELEVEL_RELOAD_PENDING")) == 1


# ------------------------------------------------- a ready-up nobody is left for

@pytest.fixture
def with_curl(monkeypatch):
    monkeypatch.setattr(_pawn_sim, "DEFINED", _pawn_sim.DEFINED | {"HAS_CURL"})


def _empty(phase: str, clients=None) -> HookSim:
    sim = _pending(phase)
    sim.clients = clients or {}
    sim.g.update(g_matchId="1.3-1-TEST", g_firstHalfScore=[0, 415, 49], g_team1Name="Alpha",
                 g_team2Name="Bravo", g_matchScore=[0, 12, 14], g_otScoreBase=[0, 3, 5])
    return sim


def test_an_empty_halftime_closes_as_abandoned_and_lets_the_map_rotate(with_curl) -> None:
    sim = _empty("h2")
    assert sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""]) == 0
    assert sim.redirect is None
    assert not sim.ktp("PFN_CHANGELEVEL_RELOAD_PENDING")
    assert sim.ktp("PFN_CHANGELEVEL_CLOSE_EMPTY")
    assert sim.closed == [
        ("ktp_match_teardown_notify",
         ["1.3-1-TEST", "dod_anzio", "h2_pending_abandoned", "status", "abandoned_pending"]),
        ("fire_match_aborted", ["1.3-1-TEST", "dod_anzio", "abandoned_pending"]),
        ("send_match_embed_update", ["MATCH ABANDONED at halftime - 1st half: Alpha 415 - 49 Bravo"]),
        ("clear_competitive_match_flags", ["empty_pending_close"]),
        ("h2_pending_state_clear", ["empty_pending_close"]),
        ("clear_discord_match_identity", []),
    ]
    # The stuck-intermission watchdog is armed for the map it rotates to.
    assert sim.g["g_generalWatchdogArmed"] and sim.g["g_generalWatchdogMap"] == "dod_next_in_cycle"


def test_an_empty_ot_ready_up_closes_through_the_ot_abandon() -> None:
    sim = _empty("ot")
    sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""])
    assert sim.redirect is None
    assert sim.closed[0] == ("finalize_abandoned_match", ["ot2", "dod_anzio"])
    assert [n for n, _ in sim.closed[1:]] == ["clear_competitive_match_flags", "h2_pending_state_clear",
                                               "clear_discord_match_identity"]
    # The unplayed round reads 0-0, not the round before it.
    assert sim.g["g_otScoreBase"] == [0, 12, 14]


@pytest.mark.parametrize("phase", ["h2", "ot"])
@pytest.mark.parametrize("who", [(1, False), (2, False), (0, True), (3, True), "loading"],
                         ids=["allies", "axis", "rostered-no-team", "rostered-spectating", "loading"])
def test_one_person_who_could_play_keeps_the_match(phase, who) -> None:
    sim = _empty(phase, {1: "hltv", 32: who})
    sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""])
    assert sim.closed == []
    assert sim.redirect == "dod_anzio"


@pytest.mark.parametrize("who", ["hltv", (3, False), (0, False)],
                         ids=["hltv", "outside-spectator", "outside-no-team"])
def test_the_hltv_proxy_and_outsiders_do_not_keep_it(who) -> None:
    sim = _empty("h2", {1: who})
    sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""])
    assert sim.closed and sim.redirect is None


def test_a_half_moving_to_another_server_is_left_to_its_own_deadline() -> None:
    sim = _empty("h2")
    sim.moving = True
    sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""])
    assert sim.closed == []
    assert sim.redirect == "dod_anzio"


@pytest.mark.parametrize("phase", ["h1", "prestart"])
def test_an_empty_first_half_ready_up_has_no_match_to_close(phase) -> None:
    sim = _empty(phase)
    sim.call("OnPfnChangeLevel", ["dod_next_in_cycle", ""])
    assert sim.closed == []
    assert sim.ktp("PFN_CHANGELEVEL_CANCEL_PENDING")


def test_the_presence_check_asks_every_slot() -> None:
    body = _code(_between("stock pending_match_has_players() {", "stock close_empty_pending_match("))
    assert "for (new id = 1; id <= MaxClients; id++) {" in body
    assert "if (holds_pending_match(id)) return 1;" in body


def test_the_empty_close_never_reports_a_finished_match() -> None:
    body = _code(_between("stock close_empty_pending_match(", "stock dispatch_changelevel_match_end("))
    assert "g_fwdMatchEnd" not in body and "end_match_cleanup" not in body


def test_the_embed_shows_a_pending_2nd_half_as_a_finished_1st_half() -> None:
    src = Source()
    inc = (REPO_ROOT / "ktp_matchhandler_discord.inc").read_text(encoding="utf-8")
    src.code += "\n" + _strip_comments(inc)

    def field(**state):
        sim = _empty("h2")
        sim.src = src
        # A list: the simulator only clears a buffer's first cell in an array.
        sim.g.update(EOS=0, g_embedScoresField=[0], **state)
        sim.call("build_scores_field", [])
        return sim.g["g_embedScoresField"]

    assert field() == "**1st Half:** Alpha 415 - 49 Bravo"
    # CONTROL: a live 1st half still reads as in progress.
    assert field(g_secondHalfPending=False, g_matchLive=True) == "**In Progress**\nAlpha 12 - 14 Bravo"


def test_the_restore_reads_a_reloaded_ready_up_as_pending_not_abandoned() -> None:
    # The redirect is only safe because the restore keys on the saved match map:
    # same map, so it falls through to the pending restore for h2 and OT alike.
    body = _code(_between("stock restore_match_context_from_localinfo() {",
                          "stock finalize_abandoned_match("))
    mismatch = "if (!equali(savedMatchMap, g_currentMap)) {"
    assert mismatch in body
    assert body.index(mismatch) < body.index("restore_roster_from_localinfo();")


def test_amx_nextmap_is_gone() -> None:
    assert "amx_nextmap" not in _code(SOURCE)


# ------------------------------------------------- abandoned regulation half

def _regulation_abandon() -> str:
    return _between("    if (isSecondHalf) {\n        // Mode \"h2\" is a live regulation match",
                    "    else if (isOvertime) {")


def test_an_abandoned_regulation_half_closes_as_aborted_not_as_a_result() -> None:
    block = _code(_regulation_abandon())
    teardown = "ktp_match_teardown_notify(g_matchId, savedMap, halfStatus, \"status\", halfStatus);"
    fire = 'fire_match_aborted(g_matchId, savedMap, "abandoned_regulation");'
    assert block.index(teardown) < block.index(fire)
    assert "g_fwdMatchEnd" not in block


def test_the_cut_half_is_the_second_when_h2_scores_exist_or_the_half_was_two() -> None:
    block = _code(_regulation_abandon())
    assert "get_localinfo(LOCALINFO_H2_SCORES, h2Buf, charsmax(h2Buf));" in block
    assert "new cutHalf = (h2Buf[0] != EOS || g_currentHalf == 2) ? 2 : 1;" in block
    assert '"abandoned_%s_half", cutHalf == 2 ? "2nd" : "1st"' in block


def test_the_score_so_far_reads_the_saved_scoreboard_against_its_base() -> None:
    # Same arithmetic as the map-load finalize: _ktp_h2 carries the 1st half only
    # where the restore took, so the raw value is never the running total.
    block = _code(_regulation_abandon())
    assert "new soFar1 = firstHalf1, soFar2 = firstHalf2;" in block
    assert "get_localinfo(LOCALINFO_REG_BASE, baseBuf, charsmax(baseBuf));" in block
    assert "reg_second_half_from_saved(firstHalf1, firstHalf2, h2Allies, h2Axis, baseAllies, baseAxis, second);" in block
    assert re.search(r"soFar1 = firstHalf1 \+ second\[0\];\s*soFar2 = firstHalf2 \+ second\[1\];", block)
    assert "soFar1 = h2Axis" not in block and "soFar2 = h2Allies" not in block


def test_a_missing_base_shows_no_running_score() -> None:
    block = _code(_regulation_abandon())
    missing = block[block.index("if (baseBuf[0] == EOS) {"):block.index("} else {", block.index("if (baseBuf[0] == EOS) {"))]
    assert "soFarKnown = false;" in missing
    assert "soFar1" not in missing and "soFar2" not in missing
    log_unverified = block[block.index("if (soFarKnown) {"):block.index("ktp_match_teardown_notify(")]
    assert "score_so_far=unverified reason=reg_base_missing" in log_unverified
    discord = block[block.index("new abandonedStatus[192];"):block.index("send_match_embed_update(abandonedStatus);")]
    unverified = discord[discord.index("} else {"):]
    assert "score so far not verified (1st half: %s %d - %d %s)" in unverified
    assert "soFar1" not in unverified and "soFar2" not in unverified
    # The close is the same either way.
    assert block.count('fire_match_aborted(g_matchId, savedMap, "abandoned_regulation");') == 1


def test_the_running_score_is_never_computed_before_the_base_is_checked() -> None:
    block = _code(_regulation_abandon())
    assert block.index("if (baseBuf[0] == EOS) {") < block.index("reg_second_half_from_saved(")


def test_the_discord_status_matches_the_ot_wording() -> None:
    block = _regulation_abandon()
    assert '"MATCH ABANDONED in the %s half - Score so far: %s %d - %d %s"' in block
    assert "MATCH ENDED (2nd half)" not in block
    ot = _between("    else if (isOvertime) {", 'reset_match_state_after_finalize("abandoned");')
    assert "Score so far: %s %d - %d %s" in ot


def test_include_documents_the_regulation_abandon_reason() -> None:
    inc = (REPO_ROOT / "ktp_matchhandler.inc").read_text(encoding="utf-8")
    assert '("abandoned_regulation")' in inc
    assert "a 2nd half abandoned while live" not in inc
