"""What a timelimit does to a ready-up, and how a regulation half cut off by a map change closes.

The changelevel hook runs through _pawn_sim: a first-half ready-up still cancels
and lets the map rotate, while a 2nd-half or OT ready-up is redirected to the
match map with the match still pending, so the restore brings it back instead of
closing it as abandoned. The abandoned-regulation exit reads localinfo by
reference, which the simulator does not model, so it is held by source contract.
"""
from __future__ import annotations

import re

import pytest

from ._pawn_sim import Sim
from .conftest import REPO_ROOT

SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")


def _between(start: str, end: str) -> str:
    start_at = SOURCE.index(start)
    return SOURCE[start_at:SOURCE.index(end, start_at)]


def _code(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


class HookSim(Sim):
    """The hook's natives: the redirect, chat, and the ready-array clear."""

    def __init__(self):
        super().__init__()
        self.redirect = None
        self.chat = []
        self.disarmed = []
        self.g.update(HC_CONTINUE=0, ATYPE_STRING=2, print_chat=3, sizeof=0)
        self._funcs["disarm_ready_override"] = None

    def native(self, name, args):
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
