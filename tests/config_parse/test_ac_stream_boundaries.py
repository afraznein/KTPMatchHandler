"""Where the AC streams are drained, and how the match-end close survives a map load.

Each batch sender reads the DODX match id and throws its buffer away when the id
is empty, so every exit that clears the match context has to drain all three first.
The end POST goes out one frame before a blocking map load and gets one retry on
the next map, keyed by the match id it carries. Source contracts, plus the retry
task run through _pawn_sim.
"""
from __future__ import annotations

import re

from ._pawn_sim import Sim
from .conftest import REPO_ROOT

SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")


def _between(start: str, end: str) -> str:
    start_at = SOURCE.index(start)
    return SOURCE[start_at:SOURCE.index(end, start_at)]


def _code(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


CLEAR = 'ktp_set_match_context("");'


# ------------------------------------------------------------- the drain

def test_the_shared_drain_sends_all_three_streams() -> None:
    body = _code(_between("stock send_ac_batches() {", "\n}\n"))
    order = [body.index(s) for s in ("send_ac_weapon_timeline_batch();",
                                     "send_ac_aim_geometry_batch();",
                                     "send_ac_weapon_fire_batch();")]
    assert order == sorted(order)


def test_the_periodic_flush_uses_the_shared_drain() -> None:
    body = _code(_between("public task_flush_weapon_timeline() {", "stock send_ac_batches() {"))
    assert "send_ac_batches();" in body


def test_the_match_end_drains_the_aim_windows_too() -> None:
    body = _code(_between("stock send_ac_match_end(const matchId[]) {", "stock ac_end_post() {"))
    assert "send_ac_batches();" in body
    assert body.index("send_ac_batches();") < body.index("ac_end_post();")


def test_the_teardown_still_closes_before_it_clears() -> None:
    body = _code(_between("stock ktp_match_teardown_notify(", "stock fire_match_aborted("))
    assert body.index("send_ac_match_end(matchId);") < body.index(CLEAR)


# ------------------------------------------------------------- half ends

def test_the_first_half_end_drains_before_it_clears_the_context() -> None:
    body = _code(_between("stock handle_first_half_end() {", "public task_halftime_watchdog() {"))
    assert "send_ac_batches();" in body
    assert body.index("send_ac_batches();") < body.index(CLEAR)


def _still_tied() -> str:
    return _code(_between("// STILL TIED - Another OT round needed", "return true;  // Still tied"))


def test_a_tied_ot_round_closes_like_a_first_half_end() -> None:
    body = _still_tied()
    tied_exit = body.index("g_otRound++;")
    steps = ["send_ac_batches();", "dodx_flush_all_stats();", "ktp_reset_all_wstats();", CLEAR,
             'log_message("KTP_HALF_END (matchid ^"%s^") (map ^"%s^") (half ^"OT%d^")']
    at = [body.index(s) for s in steps]
    assert at == sorted(at)
    assert at[-1] < tied_exit
    # The round being closed is the one that just ended, not the next.
    assert re.search(r'\(half \^"OT%d\^"\)[^;]*g_matchId, g_matchMap, g_otRound, get_systime\(\)', body)


def test_the_round_limit_exit_still_goes_through_the_teardown() -> None:
    body = _still_tied()
    limit = body.index("if (g_otRound >= MAX_OT_ROUNDS) {")
    assert body.index('ktp_match_teardown_notify(g_matchId, g_matchMap, "ot_round_limit");') > limit
    assert body.index("return false;", limit) < body.index("send_ac_batches();")


# ------------------------------------------------------------- end retry

def test_the_end_post_names_its_match_in_the_callback() -> None:
    body = _code(_between("stock ac_end_post() {", "public ac_end_callback("))
    assert 'curl_easy_perform(curl, "ac_end_callback", g_acEndMatchId, sizeof(g_acEndMatchId));' in body
    assert '"ac_callback"' not in body


def test_only_a_reply_for_the_pending_match_clears_it() -> None:
    body = _code(_between("public ac_end_callback(", "public task_ac_end_retry() {"))
    assert "match_id=%s" in body and "AC_MATCH_END_FAILED" in body
    assert re.search(r"if \(httpCode >= 200 && httpCode < 500 && equal\(matchId, g_acEndMatchId\)\) \{\s*"
                     r"g_acEndMatchId\[0\] = EOS;", body)


def test_plugin_cfg_arms_the_retry_only_while_an_end_is_pending() -> None:
    body = _code(_between("public plugin_cfg() {", "// KTP: Runtime check for DODX HLStatsX natives"))
    assert re.search(r"if \(g_acEndMatchId\[0\]\) \{\s*remove_task\(g_taskAcEndRetryId\);\s*"
                     r'set_task\(AC_END_RETRY_DELAY, "task_ac_end_retry", g_taskAcEndRetryId\);', body)


class RetrySim(Sim):
    def __init__(self, pending: str, attempts: int):
        super().__init__()
        self.posts = 0
        self._funcs["ac_end_post"] = None
        # A cell array, so the give-up can clear it in place.
        self.g.update(EOS=0, g_acEndMatchId=list(pending) + [0], g_acEndAttempts=attempts, g_acApiBaseUrl="http://ac",
                      g_acServerSecret="s", g_acServerEndpoint="1.2.3.4:27015")

    def native(self, name, args):
        if name == "ac_end_post":
            self.posts += 1
            return 0
        return super().native(name, args)


def test_an_unconfirmed_end_is_sent_once_more() -> None:
    sim = RetrySim("KTP-1", 1)
    sim.call("task_ac_end_retry", [])
    assert sim.posts == 1
    assert sim.ktp("AC_MATCH_END_RETRY")


def test_a_second_failure_gives_up_instead_of_retrying_forever() -> None:
    sim = RetrySim("KTP-1", 2)
    sim.call("task_ac_end_retry", [])
    assert sim.posts == 0
    assert sim.ktp("AC_MATCH_END_GIVEUP")
    assert sim.g["g_acEndMatchId"][0] == 0


def test_a_confirmed_end_is_left_alone() -> None:
    sim = RetrySim("", 1)
    sim.call("task_ac_end_retry", [])
    assert sim.posts == 0 and not sim.ktp("AC_MATCH_END_RETRY")
