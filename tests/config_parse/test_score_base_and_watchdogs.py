"""The regulation final when the scoreboard restore did not take, and the changelevel watchdogs.

The second-half scoreboard carries the first half only if the delayed restore
landed. The final is first half plus (scoreboard minus base), with the base set
only by a verified restore, so a restore that failed no longer hands the match to
the wrong team. Every changelevel exit the plugin owns arms a watchdog, and the
watchdog stands down if a match has started on the map since. The arithmetic and
the watchdog run through _pawn_sim; where they are wired is held by source contract.
"""
from __future__ import annotations

import re

import pytest

from ._pawn_sim import Sim, Source
from .conftest import REPO_ROOT

SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")


def _between(start: str, end: str) -> str:
    start_at = SOURCE.index(start)
    return SOURCE[start_at:SOURCE.index(end, start_at)]


def _code(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


@pytest.fixture(scope="module")
def source():
    return Source()


# ------------------------------------------------------------- regulation final

def _final(source, h1, scoreboard, base):
    sim = Sim(source)
    sim.g.update(g_firstHalfScore=[0, *h1], g_matchScore=[0, *scoreboard], g_regScoreBase=[0, *base])
    local = {}
    sim._exec(source.fragment("// Teams swapped sides: team 1 is on Axis", "new team2Total = "), local)
    return sim, (local["team1Total"], local["team2Total"])


def test_a_verified_restore_reads_the_scoreboard_as_the_total(source) -> None:
    # Team 1 won the first half 5-1 and is on Axis; the scoreboard carries it.
    sim, totals = _final(source, (5, 1), scoreboard=(1 + 3, 5 + 2), base=(1, 5))
    assert totals == (7, 4)
    assert not sim.ktp("REG_SCORE_BASE_UNSET")


def test_a_failed_restore_adds_the_first_half_back(source) -> None:
    # Scoreboard started the 2nd half at 0-0: team 1 lost it 2-3 but won 7-4 overall.
    sim, totals = _final(source, (5, 1), scoreboard=(3, 2), base=(0, 0))
    assert totals == (7, 4)
    assert sim.ktp("REG_SCORE_BASE_UNSET")


def test_a_scoreless_first_half_does_not_report_an_unset_base(source) -> None:
    sim, totals = _final(source, (0, 0), scoreboard=(3, 2), base=(0, 0))
    assert totals == (2, 3)
    assert not sim.ktp("REG_SCORE_BASE_UNSET")


def test_a_scoreboard_below_the_base_is_logged_not_hidden(source) -> None:
    sim, totals = _final(source, (5, 1), scoreboard=(0, 0), base=(1, 5))
    assert totals == (5, 1)
    assert sim.ktp("REG_SCORE_UNDERFLOW")


def test_the_base_is_set_only_on_a_verified_regulation_restore() -> None:
    body = _code(_between("public task_delayed_score_restore() {", "if (g_inOvertime) {\n        // OT: Chat"))
    assert "if (!g_inOvertime && g_currentHalf == 2) {" in body
    assert "if (afterAllies == g_pendingScoreAllies) g_regScoreBase[1] = g_firstHalfScore[2];" in body
    assert "if (afterAxis == g_pendingScoreAxis) g_regScoreBase[2] = g_firstHalfScore[1];" in body
    assert body.index('if (!dodx_has_gamerules()) {') < body.index("g_regScoreBase[1] =")
    setter = _code(_between("stock set_reg_score_base() {", "stock clear_reg_score_base() {"))
    assert "g_regScoreBase[1] = g_firstHalfScore[2];" in setter
    assert "g_regScoreBase[2] = g_firstHalfScore[1];" in setter


def test_the_base_is_cleared_wherever_the_scoreboard_restarts() -> None:
    golive = _code(_between('copy(halfText, charsmax(halfText), "2nd half");', "SCOREBOARD_RESTORE_SKIPPED"))
    assert "clear_reg_score_base();" in golive
    assert golive.index("clear_reg_score_base();") < golive.index("g_scoreRestoreAfterConfig = true;")
    restart = _code(_between("// Reset scoreboard to 1st half scores only", "RESTARTHALF_SCORES_RESET"))
    assert "clear_reg_score_base();" in restart
    assert "clear_reg_score_base();" in _code(_between("stock clear_competitive_match_flags(", "\n}\n"))


def test_setstate_sets_the_base_for_a_direct_second_half_write() -> None:
    body = _code(_between("stock execute_setstate(", "SETSTATE_SCORE_DEFERRED"))
    assert re.search(r"dodx_set_team_score\(2, axis\);\s*remove_task\(g_taskScoreRestoreId\);\s*"
                     r"if \(half == 2\) set_reg_score_base\(\);\s*else clear_reg_score_base\(\);", body)
    assert re.search(r"\} else \{\s*clear_reg_score_base\(\);\s*g_pendingScoreAllies = allies;", body)


# ------------------------------------------------------------- watchdogs

class WatchdogSim(Sim):
    def __init__(self, source):
        super().__init__(source)
        self.g.update(HC_CONTINUE=0, ATYPE_STRING=2, print_chat=3, sizeof=0)
        self.redirect = None
        self._funcs["disarm_ready_override"] = None
        self._funcs["process_second_half_end_changelevel"] = None
        self._funcs["process_ot_round_end_changelevel"] = None
        self._funcs["handle_first_half_end"] = None
        self._funcs["pending_match_has_players"] = None
        self.stay_tied = False

    def native(self, name, args):
        if name == "SetHookChainArg":
            self.redirect = args[2]
            return 1
        if name in ("client_print", "arrayset", "disarm_ready_override", "handle_first_half_end"):
            return 0
        if name == "process_second_half_end_changelevel":
            self.g["g_matchLive"] = False
            return 0
        if name in ("handoff_active", "pending_match_has_players"):
            return int(name == "pending_match_has_players")   # someone is there, so it reloads
        if name == "process_ot_round_end_changelevel":
            if not self.stay_tied:
                self.g["g_matchLive"] = False
            return int(self.stay_tied)
        return super().native(name, args)

    def watchdog_armed(self):
        return [t for t in self.tasks if t[3] == "task_general_changelevel_watchdog"]

    def fire_watchdog(self):
        self.call("task_general_changelevel_watchdog", [])


def _sim(source, **state):
    sim = WatchdogSim(source)
    sim.g.update(g_matchLive=False, g_matchPending=False, g_preStartPending=False,
                 g_secondHalfPending=False, g_inOvertime=False, g_otRound=0, g_currentHalf=1,
                 g_pfnChangeLevelProcessed=False, g_changeLevelHandled=False,
                 g_generalWatchdogArmed=False, g_matchMap="dod_anzio", g_currentMap="dod_anzio")
    sim.g.update(state)
    return sim


@pytest.mark.parametrize("state,target", [
    (dict(g_matchPending=True), "dod_next"),                                   # 1st-half ready-up cancel
    (dict(g_matchPending=True, g_secondHalfPending=True), "dod_anzio"),        # 2nd-half ready-up reload
    (dict(g_matchLive=True, g_currentHalf=2), "dod_next"),                     # regulation match end
    (dict(g_matchLive=True, g_inOvertime=True, g_otRound=1), "dod_next"),      # OT match end
])
def test_every_changelevel_exit_arms_a_watchdog(source, state, target) -> None:
    sim = _sim(source, **state)
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    assert len(sim.watchdog_armed()) == 1
    assert sim.g["g_generalWatchdogMap"] == target


def test_a_tied_ot_round_arms_one_for_the_match_map(source) -> None:
    sim = _sim(source, g_matchLive=True, g_inOvertime=True, g_otRound=1)
    sim.stay_tied = True
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    assert sim.redirect == "dod_anzio"
    assert sim.g["g_generalWatchdogMap"] == "dod_anzio"
    # Still live, as when it was armed: a stalled load is reloaded.
    sim.fire_watchdog()
    assert sim.called("server_cmd") and not sim.ktp("GENERAL_WATCHDOG_SKIPPED")


def test_the_first_half_end_keeps_its_own_watchdog_only(source) -> None:
    sim = _sim(source, g_matchLive=True, g_currentHalf=1)
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    assert sim.watchdog_armed() == []


def test_a_stalled_cycle_with_no_match_is_reloaded(source) -> None:
    sim = _sim(source)
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    sim.fire_watchdog()
    assert sim.called("server_cmd") and sim.ktp("GENERAL_WATCHDOG_FIRED")


def test_a_match_live_since_the_arm_stands_the_watchdog_down(source) -> None:
    sim = _sim(source)
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    sim.g["g_matchLive"] = True
    sim.fire_watchdog()
    assert not sim.called("server_cmd")
    assert sim.ktp("GENERAL_WATCHDOG_SKIPPED")
    # The latch is released, so the next changelevel exit can arm one.
    assert not sim.g["g_generalWatchdogArmed"]


def test_a_ready_up_typed_during_a_stuck_intermission_does_not_stand_it_down(source) -> None:
    sim = _sim(source)
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    sim.g["g_preStartPending"] = True
    sim.fire_watchdog()
    assert sim.called("server_cmd") and not sim.ktp("GENERAL_WATCHDOG_SKIPPED")


def test_a_reloading_ready_up_that_stays_pending_is_still_reloaded(source) -> None:
    sim = _sim(source, g_matchPending=True, g_secondHalfPending=True)
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    sim.fire_watchdog()
    assert sim.called("server_cmd") and not sim.ktp("GENERAL_WATCHDOG_SKIPPED")


def test_the_debounced_repeats_do_not_rearm(source) -> None:
    sim = _sim(source, g_matchPending=True)
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    sim.call("OnPfnChangeLevel", ["dod_next", ""])
    assert len(sim.watchdog_armed()) == 1


# ------------------------------------------------------------- hostname

def test_the_hostname_is_a_cvar_write_with_no_buffer_flush() -> None:
    body = _code(_between("stock update_server_hostname() {", "\n}\n"))
    assert 'set_cvar_string("hostname", hostname);' in body
    assert "server_exec" not in body and "server_cmd" not in body


# ------------------------------------------------------------- map-load finalize

def _saved_final(source, h1, h2, base):
    sim = Sim(source)
    out = [0, 0]
    sim.call("reg_second_half_from_saved", [*h1, *h2, *base, out])
    return sim, (h1[0] + out[0], h1[1] + out[1])


def test_a_saved_verified_base_reads_the_saved_scoreboard_as_the_total(source) -> None:
    sim, totals = _saved_final(source, (5, 1), h2=(1 + 3, 5 + 2), base=(1, 5))
    assert totals == (7, 4)
    assert not sim.ktp("REG_SCORE_BASE_UNSET") and not sim.ktp("REG_SCORE_UNDERFLOW")


def test_a_saved_zero_base_adds_the_first_half_back(source) -> None:
    # The restore never took: _ktp_h2 holds the 2nd half alone, which team 1 lost 2-3.
    sim, totals = _saved_final(source, (5, 1), h2=(3, 2), base=(0, 0))
    assert totals == (7, 4)
    assert sim.ktp("REG_SCORE_BASE_UNSET")


def test_one_side_restored_is_counted_per_side(source) -> None:
    # Allies' write took (base 1), Axis' did not (base 0).
    sim, totals = _saved_final(source, (5, 1), h2=(1 + 3, 2), base=(1, 0))
    assert totals == (7, 4)
    assert not sim.ktp("REG_SCORE_BASE_UNSET")


def test_a_saved_scoreboard_below_its_base_is_logged(source) -> None:
    sim, totals = _saved_final(source, (5, 1), h2=(0, 0), base=(1, 5))
    assert totals == (5, 1)
    assert sim.ktp("REG_SCORE_UNDERFLOW")


def _finalize() -> str:
    return _code(_between("stock finalize_completed_second_half() {", "stock clear_localinfo_match_context() {"))


def test_finalize_takes_the_second_half_from_the_saved_base_not_the_first_half() -> None:
    body = _finalize()
    assert "get_localinfo(LOCALINFO_REG_BASE, baseBuf, charsmax(baseBuf));" in body
    assert "reg_second_half_from_saved(firstHalf1, firstHalf2, h2Allies, h2Axis, baseAllies, baseAxis, second);" in body
    assert "h2Axis - firstHalf1" not in body and "h2Allies - firstHalf2" not in body


def test_finalize_refuses_a_result_when_the_base_is_missing() -> None:
    body = _finalize()
    refuse = body[body.index("if (baseBuf[0] == EOS) {"):body.index("parse_scores(baseBuf, baseAllies, baseAxis);")]
    order = ["SECOND_HALF_FINALIZE_REFUSED", 'ktp_match_teardown_notify(g_matchId, g_currentMap, "finalize_2nd_half"',
             'fire_match_aborted(g_matchId, g_currentMap, "score_unverified");',
             'reset_match_state_after_finalize("second_half_unverified");', "return;"]
    assert [refuse.index(x) for x in order] == sorted(refuse.index(x) for x in order)
    assert "g_fwdMatchEnd" not in refuse and "event=MATCH_END" not in refuse
    # The refusal is decided before any total is computed or announced.
    assert body.index("if (baseBuf[0] == EOS) {") < body.index("reg_second_half_from_saved(")
    assert body.index("if (baseBuf[0] == EOS) {") < body.index("ExecuteForward(g_fwdMatchEnd")


def test_the_base_is_persisted_wherever_a_live_second_half_sets_it() -> None:
    golive = _code(_between('copy(halfText, charsmax(halfText), "2nd half");', "SCOREBOARD_RESTORE_SKIPPED"))
    assert re.search(r"clear_reg_score_base\(\);\s*persist_reg_score_base\(\);", golive)
    restore = _code(_between("public task_delayed_score_restore() {", "if (g_inOvertime) {\n        // OT: Chat"))
    regulation = restore[restore.index("if (!g_inOvertime && g_currentHalf == 2) {"):]
    assert regulation.index("g_regScoreBase[2] = g_firstHalfScore[1];") < regulation.index("persist_reg_score_base();")
    restart = _code(_between("// Reset scoreboard to 1st half scores only", "RESTARTHALF_SCORES_RESET"))
    assert re.search(r"clear_reg_score_base\(\);\s*persist_h2_and_reg_base\(0, 0, 0, 0\);", restart)
    setstate = _code(_between("stock execute_setstate(", "SETSTATE_CONTEXT_SAVED"))
    assert re.search(r"if \(half == 2\) \{\s*persist_h2_and_reg_base\(allies, axis, h1t2, h1t1\);", setstate)
    assert re.search(r'set_localinfo\(LOCALINFO_H2_SCORES, ""\);\s*set_localinfo\(LOCALINFO_REG_BASE, ""\);', setstate)


def test_the_saved_base_is_never_written_from_a_map_load_clear() -> None:
    # plugin_init and the teardown clear the in-memory base; writing it there would
    # erase the copy the map-load finalize reads.
    assert "persist_reg_score_base" not in _code(_between("public plugin_init()", "\n}\n"))
    assert "persist_reg_score_base" not in _code(_between("stock clear_competitive_match_flags(", "\n}\n"))
    assert "LOCALINFO_REG_BASE" not in _code(_between("stock clear_reg_score_base() {", "\n}\n"))


def test_the_saved_base_is_cleared_with_the_match_context() -> None:
    clear = _code(_between("stock clear_localinfo_match_context() {", "\n}\n"))
    assert 'set_localinfo(LOCALINFO_REG_BASE, "");' in clear
    stale = _code(_between("// The dead match's SCORE keys outlive it", 'set_localinfo(LOCALINFO_OT_STATE, "");'))
    assert 'set_localinfo(LOCALINFO_REG_BASE, "");' in stale
    assert 'new const LOCALINFO_REG_BASE[]     = "_ktp_h2b";' in SOURCE


# ------------------------------------------------------------- _ktp_h2 and _ktp_h2b in step

def test_the_pair_writer_writes_both_keys() -> None:
    body = _code(_between("stock persist_h2_and_reg_base(", "\n}\n"))
    order = ["format_scores(buf, charsmax(buf), h2Allies, h2Axis);", "set_localinfo(LOCALINFO_H2_SCORES, buf);",
             "format_scores(buf, charsmax(buf), baseAllies, baseAxis);", "set_localinfo(LOCALINFO_REG_BASE, buf);"]
    assert [body.index(x) for x in order] == sorted(body.index(x) for x in order)


def _restart_then_changelevel(source):
    """A live 2nd half at 5-4 (1st half 3-1), .restarthalf, then a map change before the restore."""
    sim = Sim(source)
    sim.g.update(g_matchLive=True, g_currentHalf=2, g_roundLive=True,
                 g_firstHalfScore=[0, 3, 1], g_matchScore=[0, 5, 4], g_regScoreBase=[0, 1, 3])
    saved = {"h2": (5, 4), "base": (1, 3)}
    sim.call("execute_restart_half", [1, "admin", "STEAM_0:0:1", "127.0.0.1"])
    for _, name, args, _ in sim.calls:
        if name == "persist_h2_and_reg_base":
            saved["h2"], saved["base"] = tuple(args[:2]), tuple(args[2:])
        elif name == "persist_reg_score_base":
            saved["base"] = tuple(sim.g["g_regScoreBase"][1:])
    sim.tasks = []  # the changelevel clears the delayed restore
    return sim, saved


def test_a_map_change_before_the_restarthalf_restore_does_not_count_the_first_half_twice(source) -> None:
    _, saved = _restart_then_changelevel(source)
    assert saved == {"h2": (0, 0), "base": (0, 0)}
    _, totals = _saved_final(source, (3, 1), h2=saved["h2"], base=saved["base"])
    assert totals == (3, 1)
    # A same-map reload reads 0,0 as a 2nd half still to be played, not as a result.
    assert 'if (h2ScoresBuf[0] == EOS || equal(h2ScoresBuf, "0,0")) {' in SOURCE


def test_the_old_restarthalf_pair_double_counts(source) -> None:
    # Control: the pre-restart total against a 0 base, as 0.10.202 left it.
    _, totals = _saved_final(source, (3, 1), h2=(5, 4), base=(0, 0))
    assert totals == (3 + 4, 1 + 5)


def test_a_restore_that_lands_before_the_next_save_is_clamped_not_doubled(source) -> None:
    # The restore saves base = 1st half while _ktp_h2 can still read 0,0.
    sim, totals = _saved_final(source, (3, 1), h2=(0, 0), base=(1, 3))
    assert totals == (3, 1)
    assert sim.ktp("REG_SCORE_UNDERFLOW")


def _setstate_saved_pair(**env):
    body = _code(_between("stock execute_setstate(", "SETSTATE_CONTEXT_SAVED"))
    call = re.search(r"if \(half == 2\) \{\s*persist_h2_and_reg_base\(([^)]*)\);", body)
    values = [env[a.strip()] for a in call.group(1).split(",")]
    return tuple(values[:2]), tuple(values[2:])


def test_a_setstate_second_half_finalizes_once_with_or_without_the_restore(source) -> None:
    # Allies 5 - 4 Axis over a 3-1 1st half: team 1 (Axis) scored 1 in the 2nd half, team 2 scored 4.
    h2, base = _setstate_saved_pair(allies=5, axis=4, h1t1=3, h1t2=1)
    assert h2 == (5, 4) and base == (1, 3)
    _, totals = _saved_final(source, (3, 1), h2=h2, base=base)
    assert totals == (4, 5)
    # The direct-write branch sets the same base in memory, so both branches save one pair.
    sim = Sim(source)
    sim.g.update(g_firstHalfScore=[0, 3, 1], g_regScoreBase=[0, 0, 0])
    sim.call("set_reg_score_base", [])
    assert tuple(sim.g["g_regScoreBase"][1:]) == base
    # Control: the 0.10.202 deferred pair (full totals, base 0) counts the 1st half twice.
    _, old = _saved_final(source, (3, 1), h2=(5, 4), base=(0, 0))
    assert old == (3 + 4, 1 + 5)


def test_the_saved_pair_is_written_outside_the_gamerules_branch() -> None:
    body = _code(_between("stock execute_setstate(", "SETSTATE_CONTEXT_SAVED"))
    assert body.index("SETSTATE_SCORE_DEFERRED") < body.index("#endif") < body.index("persist_h2_and_reg_base(")
    # The in-memory base still starts at 0 there; the restore's per-side verify sets it.
    assert re.search(r"\} else \{\s*clear_reg_score_base\(\);\s*g_pendingScoreAllies = allies;", body)
