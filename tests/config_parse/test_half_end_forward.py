"""Where ktp_half_end fires: every period that ends without ending the match.

That is the first half and each OT round that ends still tied. Consumers close
the period on it (a final net slice, a boundary snapshot, the capture context),
so a tied OT round that skipped it left its last seconds to be filed under the
next round's pre-live slice. A period that ends the match closes through
ktp_match_end instead, and must not fire both. The still-tied branch runs
through _pawn_sim; the other sites are held by source contract.
"""
from __future__ import annotations

import re

import pytest

from ._pawn_sim import Sim, Source, _Return
from .conftest import REPO_ROOT

SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")
INCLUDE = (REPO_ROOT / "ktp_matchhandler.inc").read_text(encoding="utf-8")
HALF_END, MATCH_END = 7, 8


def _between(start: str, end: str) -> str:
    start_at = SOURCE.index(start)
    return SOURCE[start_at:SOURCE.index(end, start_at)]


def _code(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


@pytest.fixture(scope="module")
def source():
    return Source()


class TiedRoundSim(Sim):
    def __init__(self, source):
        super().__init__(source)
        self.forwards = []
        self.g.update(g_fwdHalfEnd=HALF_END, g_fwdMatchEnd=MATCH_END)
        for stub in ("ktp_reset_all_wstats", "save_ot_state_to_localinfo",
                     "end_match_cleanup", "ktp_match_teardown_notify", "ktp_set_match_context"):
            self._funcs[stub] = None

    def native(self, name, args):
        if name == "ExecuteForward":
            self.forwards.append((args[0], list(args[2:])))
            self.order.append(f"forward:{args[0]}")
            return 1
        if name == "ktp_set_match_context":
            self.order.append(f"context:{args[0]}")
            return 1
        if name in ("set_hudmessage", "show_hudmessage", "ktp_reset_all_wstats",
                    "save_ot_state_to_localinfo", "end_match_cleanup",
                    "ktp_match_teardown_notify"):
            return 0
        return super().native(name, args)


def _still_tied(source, round_no, round_score=(2, 2), starts_as=1):
    sim = TiedRoundSim(source)
    sim.g.update(g_matchId="KTP-OT-1", g_matchMap="dod_anzio", g_matchType=4,
                 g_inOvertime=True, g_otRound=round_no, g_currentHalf=100 + round_no,
                 g_otTeam1StartsAs=starts_as)
    local = dict(team1Total=9, team2Total=9,
                 team1RoundScore=round_score[0], team2RoundScore=round_score[1])
    body = source.fragment("// STILL TIED - Another OT round needed", "return true;  // Still tied")
    try:
        sim._exec(body, local)
    except _Return:
        pass
    return sim


def test_a_tied_ot_round_fires_half_end_with_its_own_half_and_score(source) -> None:
    sim = _still_tied(source, round_no=1, round_score=(3, 1))
    assert sim.forwards == [(HALF_END, ["KTP-OT-1", "dod_anzio", 4, 101, 3, 1])]
    assert sim.g["g_otRound"] == 2


def test_a_later_round_reports_its_own_half_number(source) -> None:
    sim = _still_tied(source, round_no=3, round_score=(0, 0), starts_as=2)
    assert [f[1][3] for f in sim.forwards] == [103]
    assert sim.g["g_otRound"] == 4


def test_it_fires_after_the_round_is_flushed_and_logged(source) -> None:
    sim = _still_tied(source, round_no=1)
    order = sim.order
    fired = order.index(f"forward:{HALF_END}")
    assert order.index("dodx_flush_all_stats") < fired
    assert order.index("context:") < fired
    assert next(i for i, o in enumerate(order) if o.startswith("KTP_HALF_END")) < fired


def test_the_round_limit_ends_the_match_without_a_half_end(source) -> None:
    sim = _still_tied(source, round_no=source.defines["MAX_OT_ROUNDS"])
    assert [f[0] for f in sim.forwards] == [MATCH_END]


def test_the_period_ends_that_end_the_match_fire_no_half_end() -> None:
    decisive = _code(_between("// WINNER DETERMINED!", "// STILL TIED - Another OT round needed"))
    assert "ExecuteForward(g_fwdMatchEnd" in decisive
    assert "g_fwdHalfEnd" not in decisive
    # A tied regulation is a finished match: OT is a fresh .ktpOT, not a continuation.
    regulation = _code(_between("stock bool:process_second_half_end_changelevel() {",
                                "stock bool:process_ot_round_end_changelevel() {"))
    assert "ExecuteForward(g_fwdMatchEnd" in regulation
    assert "g_fwdHalfEnd" not in regulation


def test_the_first_half_still_fires_with_half_one() -> None:
    body = _code(_between("stock handle_first_half_end() {", "public task_halftime_watchdog() {"))
    assert re.search(r"ExecuteForward\(g_fwdHalfEnd, ret, g_matchId, g_matchMap, g_matchType, 1, "
                     r"g_firstHalfScore\[1\], g_firstHalfScore\[2\]\);", body)


def test_only_the_two_period_ends_fire_it() -> None:
    assert _code(SOURCE).count("ExecuteForward(g_fwdHalfEnd") == 2


def test_the_signature_is_unchanged() -> None:
    assert ("forward ktp_half_end(const matchId[], const map[], MatchType:matchType, half, "
            "team1Score, team2Score);") in INCLUDE
    assert re.search(r'g_fwdHalfEnd = CreateMultiForward\("ktp_half_end", ET_IGNORE, FP_STRING, '
                     r"FP_STRING, FP_CELL, FP_CELL, FP_CELL, FP_CELL\);", SOURCE)
