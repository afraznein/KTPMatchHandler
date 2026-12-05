"""Who may ready, rename a team, start an official match, or call a tech pause.

Each guard sits in front of state that is hard to undo once it is written: the
match roster, the team names every consumer reads, an official match start, and a
pause that does not freeze. The password limit runs through _pawn_sim with the
slot search stubbed; the rest are source contracts.
"""
from __future__ import annotations

import re

import pytest

from ._pawn_sim import SYSTIME_BASE, Sim, Source
from .conftest import REPO_ROOT

SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")


def _between(start: str, end: str) -> str:
    start_at = SOURCE.index(start)
    return SOURCE[start_at:SOURCE.index(end, start_at)]


def _code(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


# ----------------------------------------------------------------- .ready

def test_ready_refuses_anyone_not_on_a_match_team_before_any_write() -> None:
    body = _code(_between("public cmd_ready(id) {", "// --- Count readies"))
    refuse = "if (!on_match_team(id)) {"
    assert refuse in body
    assert body.index(refuse) < body.index("g_ready[id] = true;")
    assert body.index(refuse) < body.index("add_to_match_roster(")
    assert body.index(refuse) < body.index("HALF_CAPTAIN_SET")


def test_ready_counts_leave_a_rostered_spectator_off_both_sides() -> None:
    body = _code(_between("stock get_ready_counts(", "// Build the current unready-name lists"))
    guard = "if (rosterTeam > 0 && !on_match_team(id)) {"
    assert guard in body
    assert body.index(guard) < body.index("} else if (rosterTeam == 1) {")
    assert re.search(r"if \(rosterTeam > 0 && !on_match_team\(id\)\) \{\s*tid = 0;", body)


# ----------------------------------------------------------------- renames

def _setteam() -> str:
    return _code(_between("stock cmd_setteam(id, teamId, const teamLabel[], const usage[]) {",
                          "public cmd_teamnames(id)"))


def test_renames_stop_once_sides_no_longer_match_identity() -> None:
    body = _setteam()
    gate = "if (g_secondHalfPending || g_inOvertime) {"
    assert gate in body
    assert body.index(gate) < body.index("set_team_name(teamId, teamname)")


def test_only_that_side_or_an_admin_may_rename_it() -> None:
    body = _setteam()
    gate = "if (get_user_team_id(id) != teamId && !(get_user_flags(id) & ADMIN_RCON)) {"
    assert gate in body
    assert body.index(gate) < body.index("set_team_name(teamId, teamname)")


def _resetnames() -> str:
    return _code(_between("public cmd_resetteamnames(id) {", "// ========== SCORE COMMAND"))


def test_resetnames_stops_once_sides_no_longer_match_identity() -> None:
    body = _resetnames()
    gate = "if (g_secondHalfPending || g_inOvertime) {"
    assert gate in body
    assert body.index(gate) < body.index("reset_team_names();")


def test_only_a_player_on_a_team_or_an_admin_may_reset_the_names() -> None:
    body = _resetnames()
    assert "new team = get_user_team_id(id);" in body
    gate = "if (team != 1 && team != 2 && !(get_user_flags(id) & ADMIN_RCON)) {"
    assert gate in body
    assert body.index(gate) < body.index("reset_team_names();")


# ----------------------------------------------------------------- .setstate

def test_setstate_re_emits_the_side_map_when_the_half_changes() -> None:
    body = _code(_between("stock execute_setstate(", "// =============== Deferred setstate Discord"))
    assert body.index("new oldHalf = g_currentHalf;") < body.index("g_currentHalf = half;")
    assert re.search(r"if \(oldHalf != half\) \{\s*emit_match_side_map\(half\);", body)


# ----------------------------------------------------------------- empty id

def test_a_refused_empty_id_start_resets_before_telling_players_to_retry() -> None:
    body = _code(_between("public task_deferred_discord_fwd() {", "// One-shot guard for this match-start."))
    reset = "execute_force_reset(0,"
    assert reset in body
    assert body.index("reason='empty_match_id'") < body.index(reset)
    retry = body.index("please re-run the start command")
    assert body.index(reset) < retry < body.index("return;", retry)


# ----------------------------------------------------------------- OT restore

def test_a_restored_ot_round_is_clamped_to_the_score_array() -> None:
    body = _code(_between("g_otRound = str_to_num(mode[2]);", "g_inOvertime = true;"))
    assert "if (g_otRound > MAX_OT_ROUNDS) g_otRound = MAX_OT_ROUNDS;" in body
    assert "new g_otScores[MAX_OT_ROUNDS + 1][3];" in SOURCE


# ----------------------------------------------------------------- .tech

def test_tech_refuses_when_rehlds_api_is_unavailable() -> None:
    body = _code(_between("public cmd_tech_pause(id) {", "trigger_pause_countdown("))
    gate = "if (!is_rehlds()) {"
    assert gate in body
    assert "Tech pause unavailable on this server, contact an admin." in body
    assert body.index(gate) < body.index("g_pauseOwnerTeam")


# ----------------------------------------------------------------- password limit

class PasswordSim(Sim):
    def __init__(self, source):
        super().__init__(source)
        slots = self.g["PW_TRACK_SLOTS"]
        self.g.update(g_pwFailCount=[0] * slots, g_pwFailUntil=[0] * slots,
                      g_pwFailLast=[0] * slots, g_pwFailNotified=[False] * slots)
        self.slot_of = {}

    def call(self, name, args):
        if name == "pw_fail_slot":
            sid, create = args
            if sid not in self.slot_of:
                if not create:
                    return -1
                self.slot_of[sid] = len(self.slot_of)
            return self.slot_of[sid]
        return super().call(name, args)


@pytest.fixture(scope="module")
def source():
    return Source()


def test_three_failures_start_a_sixty_second_cooldown(source) -> None:
    sim = PasswordSim(source)
    assert sim.g["PW_FAIL_LIMIT"] == 3 and sim.g["PW_COOLDOWN_SECS"] == 60
    sid = "STEAM_0:1:1"
    assert sim.call("pw_record_failure", [sid]) is False
    assert sim.call("pw_record_failure", [sid]) is False
    assert sim.call("pw_cooldown_left", [sid]) == 0
    assert sim.call("pw_record_failure", [sid]) is True
    assert sim.call("pw_cooldown_left", [sid]) == 60
    sim.now += 59
    assert sim.call("pw_cooldown_left", [sid]) == 1
    sim.now += 1
    assert sim.call("pw_cooldown_left", [sid]) == 0
    # CONTROL: another player is unaffected.
    assert sim.call("pw_cooldown_left", ["STEAM_0:1:2"]) == 0


def test_a_guesser_pacing_past_the_cooldown_still_trips_it(source) -> None:
    sim = PasswordSim(source)
    assert sim.g["PW_DECAY_SECS"] > sim.g["PW_COOLDOWN_SECS"]
    sid = "STEAM_0:1:1"
    sim.call("pw_record_failure", [sid])
    sim.call("pw_record_failure", [sid])
    sim.now += sim.g["PW_COOLDOWN_SECS"] + 1
    assert sim.call("pw_record_failure", [sid]) is True
    assert sim.call("pw_claim_notice", [sid]) is True


def test_failures_spread_past_the_decay_window_do_not_add_up(source) -> None:
    sim = PasswordSim(source)
    sid = "STEAM_0:1:1"
    sim.call("pw_record_failure", [sid])
    sim.call("pw_record_failure", [sid])
    sim.now += sim.g["PW_DECAY_SECS"] + 1
    assert sim.call("pw_record_failure", [sid]) is False
    assert sim.call("pw_cooldown_left", [sid]) == 0
    # CONTROL: the same three inside the window do start one.
    sim.call("pw_record_failure", [sid])
    assert sim.call("pw_record_failure", [sid]) is True


def test_the_admin_notice_is_claimed_once_per_steamid(source) -> None:
    sim = PasswordSim(source)
    sid = "STEAM_0:1:1"
    for _ in range(3):
        sim.call("pw_record_failure", [sid])
    assert sim.call("pw_claim_notice", [sid]) is True
    sim.now += 61
    for _ in range(3):
        sim.call("pw_record_failure", [sid])
    assert sim.call("pw_claim_notice", [sid]) is False


def test_a_correct_password_clears_the_count(source) -> None:
    sim = PasswordSim(source)
    sid = "STEAM_0:1:1"
    sim.call("pw_record_failure", [sid])
    sim.call("pw_record_failure", [sid])
    sim.call("pw_clear_failures", [sid])
    assert sim.call("pw_record_failure", [sid]) is False
    assert sim.g["g_pwFailLast"][0] == SYSTIME_BASE + int(sim.now)


def test_the_cooldown_is_checked_before_the_password_is_compared() -> None:
    body = _code(_between("if (is_official_match_type(g_matchType)) {", "// Reset captains for new match"))
    assert body.index("pw_cooldown_left(pwSid)") < body.index("equali(password, g_ktpMatchPassword)")
    assert body.index("equali(password, g_ktpMatchPassword)") < body.index("pw_record_failure(pwSid)")
    assert body.index("pw_record_failure(pwSid)") < body.index("pw_clear_failures(pwSid);")
    assert "send_discord_admin_embed(" in body and "pw_claim_notice(pwSid)" in body
