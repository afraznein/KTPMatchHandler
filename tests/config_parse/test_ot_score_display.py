"""`.score` and the Discord embed during OT round 2 and later.

Go-live writes the grand total (regulation plus earlier OT rounds) to the
scoreboard, so the live round is the scoreboard minus that base, mapped from side
to team. Both displays used to read the raw scoreboard as the round score, which
is right only in round 1, where the base is zero.

cmd_score and build_scores_field run through _pawn_sim; the one looping helper,
the sum of the completed rounds, is stubbed.
"""
from __future__ import annotations

import pytest

from ._pawn_sim import Sim, Source, _strip_comments, pawn_format
from .conftest import REPO_ROOT


class ScoreSim(Sim):
    def __init__(self, source):
        super().__init__(source)
        self.fields = []
        self.g.update(EOS=0, g_embedScoresField=[0] * 256)

    def call(self, name, args):
        if name == "ot_prior_rounds_score":
            team = args[0]
            return sum(self.g["g_otScores"][r][team] for r in range(1, self.g["g_otRound"]))
        return super().call(name, args)

    def native(self, name, args):
        if name == "formatex":
            self.fields.append(pawn_format(args[2], args[3:]))
            return 0
        return super().native(name, args)

    def announced(self):
        return [pawn_format(a[0], a[1:]) for _, _, a, _ in self.called("announce_all")]


@pytest.fixture(scope="module")
def source():
    src = Source()
    inc = (REPO_ROOT / "ktp_matchhandler_discord.inc").read_text(encoding="utf-8")
    src.code += "\n" + _strip_comments(inc)
    return src


def _ot_round_two(source, scoreboard, base):
    """Regulation 10-10, OT round 1 tied 2-2, round 2 live with team 1 on Axis."""
    sim = ScoreSim(source)
    otScores = [[0, 0, 0] for _ in range(32)]
    otScores[1] = [0, 2, 2]
    sim.g.update(
        g_matchLive=True, g_inOvertime=True, g_otRound=2, g_otTeam1StartsAs=2,
        g_currentHalf=102, g_regulationScore=[0, 10, 10], g_otScores=otScores,
        g_matchScore=[0] + list(scoreboard), g_otScoreBase=[0] + list(base),
        g_team1Name="Alpha", g_team2Name="Bravo",
    )
    return sim


def test_score_in_ot_round_two_shows_the_round_and_the_grand_total(source) -> None:
    # Restore landed: Allies (team 2) 12, Axis (team 1) 12, then team 1 scores once.
    sim = _ot_round_two(source, scoreboard=(12, 13), base=(12, 12))
    sim.call("cmd_score", [1])
    assert sim.announced() == ["Match Score: Alpha 13 - 12 Bravo (Reg: 10-10 | OT Rd 2: 1-0)"]


def test_score_when_the_restore_did_not_run(source) -> None:
    # No gamerules at go-live: base stays 0 and the scoreboard holds only this round.
    sim = _ot_round_two(source, scoreboard=(0, 1), base=(0, 0))
    sim.call("cmd_score", [1])
    assert sim.announced() == ["Match Score: Alpha 13 - 12 Bravo (Reg: 10-10 | OT Rd 2: 1-0)"]


def test_embed_scores_field_shows_the_round_in_team_order(source) -> None:
    sim = _ot_round_two(source, scoreboard=(12, 13), base=(12, 12))
    sim.call("build_scores_field", [])
    assert sim.fields == ["**Regulation:** Alpha 10 - 10 Bravo\n**OT Round 2:** 1 - 0"]


def test_round_one_is_unchanged(source) -> None:
    # CONTROL: with a zero base and team 1 on Allies, round and scoreboard agree.
    sim = ScoreSim(source)
    sim.g.update(
        g_matchLive=True, g_inOvertime=True, g_otRound=1, g_otTeam1StartsAs=1,
        g_regulationScore=[0, 0, 0], g_otScores=[[0, 0, 0] for _ in range(32)],
        g_matchScore=[0, 3, 1], g_otScoreBase=[0, 0, 0],
        g_team1Name="Alpha", g_team2Name="Bravo",
    )
    sim.call("cmd_score", [1])
    sim.call("build_scores_field", [])
    assert sim.announced() == ["Match Score: Alpha 3 - 1 Bravo (Reg: 0-0 | OT Rd 1: 3-1)"]
    assert sim.fields == ["**Regulation:** Alpha 0 - 0 Bravo\n**OT Round 1:** 3 - 1"]


def test_a_score_below_the_base_reads_as_zero(source) -> None:
    # Between go-live and the deferred restore the scoreboard can sit below the base.
    sim = _ot_round_two(source, scoreboard=(0, 0), base=(12, 12))
    sim.call("build_scores_field", [])
    assert sim.fields == ["**Regulation:** Alpha 10 - 10 Bravo\n**OT Round 2:** 0 - 0"]
