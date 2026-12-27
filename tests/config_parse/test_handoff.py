"""Pickup 2nd-half relocation: a pickup's 2nd half never starts on a reserved server.

The decisions (what a pending 2nd half does, how long A waits, the roster minimum) are
loop-free and run through _pawn_sim. The network side, the teardown coverage and the
localinfo injection are source contracts: what matters there is that every exit reaches
the reset, that the gates sit before the live flip, and that the claim writes exactly the
keys a same-server halftime writes. Each contract is also run against a mutated source
and must fail there, so a test cannot pass by matching too little.
"""
from __future__ import annotations

import re

import pytest

from ._pawn_sim import Sim, Source
from .conftest import REPO_ROOT

INC_PATH = REPO_ROOT / "ktp_matchhandler_handoff.inc"
RESV_PATH = REPO_ROOT / "ktp_matchhandler_resv.inc"
INC = INC_PATH.read_text(encoding="utf-8")
RESV = RESV_PATH.read_text(encoding="utf-8")
SMA = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")

SCRIM, TWELVE, DRAFT, COMP, KTP_OT, DRAFT_OT = 1, 2, 3, 0, 4, 5
KEEP, WOULD, MOVE, END = 0, 1, 2, 3


def _code(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


def _body(src: str, signature_prefix: str) -> str:
    start = src.index(signature_prefix)
    return _code(src[start:src.index("\n}", start)])


@pytest.fixture(scope="module")
def sim() -> Sim:
    s = Sim(Source(INC_PATH))
    resv = Source(RESV_PATH)
    s.g.update(resv.defines)
    s.g.update(MATCH_TYPE_COMPETITIVE=COMP, MATCH_TYPE_SCRIM=SCRIM, MATCH_TYPE_12MAN=TWELVE,
               MATCH_TYPE_DRAFT=DRAFT, MATCH_TYPE_KTP_OT=KTP_OT, MATCH_TYPE_DRAFT_OT=DRAFT_OT)
    s._resv = Sim(resv)
    s._resv.g.update(s.g)
    return s


def h2(sim, decision, pending=True, in_ot=False, live=False, moved_in=False):
    return sim.call("handoff_h2_decide", [pending, in_ot, live, moved_in, decision])


def chain(sim, type_, mode, in_block=True, overridden=False, booked=False, **kw):
    decision = sim._resv.call("resv_decide", [type_, mode, True, in_block, overridden, booked])
    return h2(sim, decision, **kw)


# ------------------------------------------------------------- the decision

def test_a_12man_2nd_half_in_a_block_moves_when_enforcing(sim) -> None:
    assert chain(sim, TWELVE, 2) == MOVE


def test_audit_mode_moves_nothing(sim) -> None:
    assert chain(sim, TWELVE, 1) == WOULD
    assert chain(sim, SCRIM, 1) == WOULD


def test_a_scrim_moves_unless_it_is_the_booked_teams_own(sim) -> None:
    assert chain(sim, SCRIM, 2) == MOVE
    assert chain(sim, SCRIM, 2, booked=True) == KEEP


def test_draft_and_official_types_are_never_moved(sim) -> None:
    for t in (DRAFT, COMP, KTP_OT, DRAFT_OT):
        assert chain(sim, t, 2) == KEEP, t


def test_outside_a_block_or_overridden_the_2nd_half_stays(sim) -> None:
    assert chain(sim, TWELVE, 2, in_block=False) == KEEP
    assert chain(sim, TWELVE, 2, overridden=True) == KEEP
    assert chain(sim, TWELVE, 0) == KEEP


def test_a_2nd_half_already_live_or_an_ot_is_never_touched(sim) -> None:
    assert chain(sim, TWELVE, 2, live=True) == KEEP
    assert chain(sim, TWELVE, 2, in_ot=True) == KEEP
    assert chain(sim, TWELVE, 2, pending=False) == KEEP


def test_a_half_moved_in_once_ends_instead_of_moving_again(sim) -> None:
    assert chain(sim, TWELVE, 2, moved_in=True) == END
    assert chain(sim, TWELVE, 1, moved_in=True) == WOULD


def test_deadline(sim) -> None:
    t = 1_000_000
    dl = lambda expires, now=t: sim.call("handoff_deadline", [t, expires, now])
    assert dl(0) == t + 600                     # no offer yet: the fixed window
    assert dl(t + 900) == t + 900               # the site's expiry
    assert dl(t + 5000) == t + 1200             # capped
    assert dl(t - 10, now=t + 30) == t + 90     # an expiry already past still gets a final check


def test_roster_minimum(sim) -> None:
    need = lambda m, c: sim.call("handoff_roster_need", [m, c])
    ok = lambda a, na, b, nb: sim.call("handoff_roster_ok", [a, na, b, nb])
    assert need(3, 6) == 3
    assert need(3, 2) == 2          # a team with two first-half players needs both
    assert need(0, 6) == 1
    assert not ok(2, 3, 3, 3)
    assert not ok(3, 3, 2, 3)
    assert ok(3, 3, 3, 3)


# ------------------------------------------------------------- contracts, each with a mutation

def check_golive_gates(sma: str) -> None:
    ready = _body(sma, "public cmd_ready(id) {")
    resv = "if (willStart && resv_golive_refused()) return PLUGIN_HANDLED;"
    gate = "if (willStart && handoff_h2_refused()) return PLUGIN_HANDLED;"
    roster = "if (willStart && handoff_roster_short()) return PLUGIN_HANDLED;"
    live = ready.index("g_matchLive       = true;")
    assert ready.index(resv) < ready.index(gate) < ready.index(roster) < live


def check_gate_latches(inc: str) -> None:
    check = _body(inc, "stock handoff_check(const phase[]) {")
    first = check[check.index("{") + 1:].strip().split("\n")[0].strip()
    assert first == "if (handoff_a_active()) return HO_MOVE;"
    refused = _body(inc, "stock handoff_h2_refused() {")
    marker = "if (d != HO_MOVE) return 0;"
    after = refused[refused.index(marker) + len(marker):]
    assert "return 0" not in after, "a moving 2nd half must never be allowed to start"
    assert "if (d == HO_END) return 1;" in refused


def check_audit_moves_nothing(inc: str) -> None:
    audit = _body(inc, "stock handoff_audit(b, const phase[]) {")
    for forbidden in ("handoff_close(", "handoff_fail(", "ktp_match_teardown_notify(", "handoff_begin("):
        assert forbidden not in audit, forbidden
    assert "handoff_post(true);" in audit
    reply = _body(inc, "stock handoff_on_post_reply(http, bool:dry) {")
    dry = reply[reply.index("if (dry) {"):reply.index("return;", reply.index("if (dry) {"))]
    assert "handoff_close" not in dry and "handoff_fail" not in dry and "g_hoState" not in dry


def check_teardown_coverage(sma: str, inc: str) -> None:
    clear = _body(sma, "stock clear_localinfo_match_context() {")
    for step in ("set_localinfo(LOCALINFO_HANDOFF_IN, \"\");", "set_localinfo(LOCALINFO_HALF_MINUTES, \"\");",
                 "handoff_reset();"):
        assert step in clear, step
    assert "handoff_reset();" in _body(sma, "stock reset_match_state_after_finalize(const reason[]) {")
    assert "clear_localinfo_match_context();" in _body(sma, "stock end_match_cleanup() {")
    assert "clear_localinfo_match_context();" in _body(sma, "stock h2_pending_state_clear(const reason[]) {")
    reset = _body(inc, "stock handoff_reset() {")
    for step in ("handoff_send_delete(g_hoId, false);", "handoff_send_delete(g_hoId, true);",
                 "g_hoState = HO_NONE;", "g_hoSeq++;", "remove_task(HO_TASK_LOAD);",
                 "remove_task(HO_TASK_INBOUND_MSG);", "set_localinfo(LOCALINFO_HANDOFF_IN, \"\");",
                 "set_localinfo(LOCALINFO_HALF_MINUTES, \"\");"):
        assert step in reset, step


def check_relocated_teardown(inc: str) -> None:
    close = _body(inc, "stock handoff_close(const reason[], const statusValue[]) {")
    order = [close.index(s) for s in ("ktp_match_teardown_notify(", "fire_match_aborted(",
                                      "h2_pending_state_clear(", "clear_discord_match_identity();")]
    assert order == sorted(order)
    rel = _body(inc, "stock handoff_relocated() {")
    assert 'handoff_close("relocated", "relocated");' in rel
    assert rel.index("g_hoState = HO_NONE;") < rel.index("handoff_close(")
    fail = _body(inc, "stock handoff_fail(const why[]) {")
    assert 'handoff_close("relocation_failed", "ended_after_h1");' in fail
    assert fail.index("handoff_send_delete(g_hoId, false);") < fail.index("handoff_close(")


def check_load_writes_the_halftime_keys(sma: str, inc: str) -> None:
    half = _body(sma, "stock handle_first_half_end() {")
    halftime = set(re.findall(r"set_localinfo\((LOCALINFO_\w+)", half))
    assert "save_roster_to_localinfo();" in half
    load = _body(inc, "stock handoff_inject() {")
    assert "set_localinfo" not in _body(inc, "stock handoff_load(who, const authid[], bool:auto) {")
    written = set(re.findall(r"set_localinfo\((LOCALINFO_\w+)", load))
    assert halftime <= written, halftime - written
    assert {"LOCALINFO_CAPTAINS", "LOCALINFO_HANDOFF_IN", "LOCALINFO_HALF_MINUTES"} <= written
    for prefix in ("LOCALINFO_ROSTER1", "LOCALINFO_ROSTER2"):
        assert prefix in load
    assert "save_roster_entry_verified(" in load
    assert 'set_localinfo(LOCALINFO_MODE, "h2");' in load
    assert 'set_localinfo(LOCALINFO_LIVE, "");' in load


def check_load_changes_level_with_watchdog(inc: str) -> None:
    task = _body(inc, "public task_handoff_load() {")
    busy = task.index("if (g_matchLive || g_matchPending || g_preStartPending || g_secondHalfPending")
    inject = task.index("if (!handoff_inject()) {")
    change = task.index('server_cmd("changelevel %s", g_hpMap);')
    assert busy < inject < change < task.index("arm_changelevel_watchdog(g_hpMap);")
    # A busy server keeps its own keys: release only.
    assert "handoff_reset();" in task[busy:inject] and "clear_localinfo" not in task[busy:inject]


def check_claim_identity(inc: str) -> None:
    send = _body(inc, "stock handoff_try_claim(id, bool:auto) {")
    assert "copy(data[3], sizeof(data) - 4, sid);" in send
    assert "&sid=%s%s" in send and 'auto ? "&auto=1" : ""' in send
    cb = _body(inc, "public handoff_claim_callback(CURL:curl, CURLcode:code, const data[]) {")
    assert "handoff_on_claim_reply(http, data[1], data[2] != 0, data[3], data[0] == g_hoSeq);" in cb
    reply = _body(inc, "stock handoff_on_claim_reply(http, slot, bool:auto, const authid[], bool:fresh) {")
    assert "if (equal(cur, authid)) who = slot;" in reply
    assert "client_print(slot" not in reply and "handoff_tell(slot" not in reply
    stale = reply[reply.index("if (!fresh || handoff_server_busy() || g_hoState != HO_NONE) {"):]
    assert stale.index("handoff_send_delete(g_hpId, true);") < stale.index("return;")


def check_roster_counts_first_half_only(inc: str) -> None:
    short = _body(inc, "stock handoff_roster_short() {")
    assert "handoff_h1_roster_team(players[i])" in short and "get_player_roster_team" not in short
    assert "handoff_roster_need(minRoster, g_hoH1Count1)" in short
    assert "handoff_roster_need(minRoster, g_hoH1Count2)" in short
    team = _body(inc, "stock handoff_h1_roster_team(id) {")
    assert "i < g_hoH1Count1 && i < g_matchRosterTeam1Count" in team
    assert "i < g_hoH1Count2 && i < g_matchRosterTeam2Count" in team
    inject = _body(inc, "stock handoff_inject() {")
    assert '"%s|%d|%d|%d|%s", g_hoId, g_hoClaimedAt, g_hpR1Num, g_hpR2Num, g_hoFrom' in inject
    cfg = _body(inc, "stock handoff_plugin_cfg() {")
    assert "g_hoH1Count1 = (count >= 4) ? str_to_num(parts[2])" in cfg


def check_callbacks_drop_stale_replies(inc: str) -> None:
    for sig in ("public handoff_post_callback(CURL:curl, CURLcode:code, const data[]) {",
                "public handoff_status_callback(CURL:curl, CURLcode:code, const data[]) {"):
        cb = _body(inc, sig)
        assert cb.index("if (data[0] != g_hoSeq) {") < cb.index("handoff_on_")
    post = _body(inc, "public handoff_post_callback(CURL:curl, CURLcode:code, const data[]) {")
    stale = post[post.index("if (data[0] != g_hoSeq) {"):post.index("handoff_on_")]
    assert "handoff_send_delete(g_hpId, false);" in stale and "g_hoState != HO_B_LOADING" in stale
    tick = _body(inc, "public task_handoff_tick() {")
    posting = tick[tick.index("case HO_A_POSTING: {"):tick.index("case HO_A_OFFERED: {")]
    assert posting.index("g_hoInFlightAt && now - g_hoInFlightAt") < posting.index("handoff_fail(")
    for sig in ("stock handoff_on_post_reply(http, bool:dry) {", "stock handoff_on_status_reply(http, bool:final) {"):
        assert "!equal(g_hoMatchId, g_matchId)" in _body(inc, sig)


CONTRACTS = {
    "golive": (check_golive_gates, "sma"),
    "latch": (check_gate_latches, "inc"),
    "audit": (check_audit_moves_nothing, "inc"),
    "teardown": (check_teardown_coverage, "both"),
    "relocated": (check_relocated_teardown, "inc"),
    "load_keys": (check_load_writes_the_halftime_keys, "both"),
    "load_watchdog": (check_load_changes_level_with_watchdog, "inc"),
    "claim_identity": (check_claim_identity, "inc"),
    "stale": (check_callbacks_drop_stale_replies, "inc"),
    "roster_h1": (check_roster_counts_first_half_only, "inc"),
}


def _run(name: str, sma: str = SMA, inc: str = INC) -> None:
    fn, which = CONTRACTS[name]
    if which == "sma":
        fn(sma)
    elif which == "inc":
        fn(inc)
    else:
        fn(sma, inc)


@pytest.mark.parametrize("name", sorted(CONTRACTS))
def test_contract(name) -> None:
    _run(name)


MUTATIONS = [
    ("golive", "sma", "    if (willStart && handoff_h2_refused()) return PLUGIN_HANDLED;\n", ""),
    ("golive", "sma", "    if (willStart && handoff_roster_short()) return PLUGIN_HANDLED;\n", ""),
    ("latch", "inc", "    if (handoff_a_active()) return HO_MOVE;     // latched: once moving, never played here\n", ""),
    ("latch", "inc", "    if (!handoff_a_active()) return 1;     // already ended", "    if (!handoff_a_active()) return 0;"),
    ("audit", "inc", "    if (handoff_enabled()) {\n        handoff_post(true);",
     "    if (handoff_enabled()) {\n        handoff_begin(b, phase);\n        handoff_post(true);"),
    ("teardown", "sma", "    disarm_ready_override(reason);\n    handoff_reset();\n}", "    disarm_ready_override(reason);\n}"),
    ("teardown", "inc", "    remove_task(HO_TASK_LOAD);\n    remove_task(HO_TASK_INBOUND_MSG);\n", "    remove_task(HO_TASK_INBOUND_MSG);\n"),
    ("relocated", "inc", '    handoff_close("relocated", "relocated");', '    h2_pending_state_clear("relocated");'),
    ("load_keys", "inc", "    set_localinfo(LOCALINFO_STATE, g_hpState);\n", ""),
    ("load_watchdog", "inc", "    arm_changelevel_watchdog(g_hpMap);\n}", "}"),
    ("roster_h1", "inc", "        new t = handoff_h1_roster_team(players[i]);", "        new t = get_player_roster_team(players[i]);"),
    ("roster_h1", "inc", "    new need1 = handoff_roster_need(minRoster, g_hoH1Count1);",
     "    new need1 = handoff_roster_need(minRoster, g_matchRosterTeam1Count);"),
    ("stale", "inc", "                handoff_send_delete(g_hpId, false);\n", ""),
    ("claim_identity", "inc", "        if (equal(cur, authid)) who = slot;", "        who = slot;"),
    ("stale", "inc", "    if (data[0] != g_hoSeq) {\n        log_ktp(\"event=HANDOFF_REPLY_STALE what=post",
     "    if (false) {\n        log_ktp(\"event=HANDOFF_REPLY_STALE what=post"),
]


@pytest.mark.parametrize("name,where,old,new", MUTATIONS)
def test_contract_fails_on_the_mutated_source(name, where, old, new) -> None:
    src = SMA if where == "sma" else INC
    norm = src.replace("\r\n", "\n")
    assert norm.count(old) == 1, f"mutation anchor moved: {old!r}"
    mutated = norm.replace(old, new)
    kwargs = {"sma": mutated} if where == "sma" else {"inc": mutated}
    with pytest.raises((AssertionError, ValueError)):
        _run(name, **kwargs)


def test_the_decision_fails_on_a_mutated_source(tmp_path) -> None:
    norm = INC.replace("\r\n", "\n")
    old = "        if (relocatedIn) return HO_END;\n        return HO_MOVE;"
    assert norm.count(old) == 1
    path = tmp_path / "mutated.inc"
    path.write_text(norm.replace(old, "        return HO_WOULD;"), encoding="utf-8")
    s = Sim(Source(path))
    s.g.update(Source(RESV_PATH).defines)
    assert s.call("handoff_h2_decide", [True, False, False, False, s.g["RESV_REFUSE"]]) != MOVE


# ------------------------------------------------------------- the cancel extraction

def test_cancel_after_h1_uses_the_shared_state_clear() -> None:
    cancel = _body(SMA, "public cmd_cancel(id) {")
    assert 'h2_pending_state_clear("secondhalf_cancel");' in cancel
    branch = cancel[cancel.index("if (g_secondHalfPending) {"):cancel.index('h2_pending_state_clear("secondhalf_cancel");')]
    assert branch.index("ktp_match_teardown_notify(") < branch.index("fire_match_aborted(")
    clear = _body(SMA, "stock h2_pending_state_clear(const reason[]) {")
    for step in ("g_secondHalfPending = false;", "g_matchPending = false;", "clear_match_id();",
                 "clear_match_roster();", "remove_task(g_taskScoreSaveId);", "clear_localinfo_match_context();",
                 "g_matchType = MATCH_TYPE_COMPETITIVE;", "clear_pause_session_state();",
                 "disarm_ready_override(reason);", "ktp_unpause_now(reason);", "update_server_hostname();",
                 'set_task(IDLE_HINT_INTERVAL, "task_idle_hint"'):
        assert step in clear, step


# ------------------------------------------------------------- wiring

def test_relocation_exits_fire_match_aborted_only_through_the_close() -> None:
    calls = re.findall(r"fire_match_aborted\([^;]*\);", _code(INC))
    assert calls == ["fire_match_aborted(savedId, savedMap, reason);"]
    reasons = set(re.findall(r'handoff_(?:close|end_here)\("(\w+)"', _code(INC)))
    assert reasons == {"relocated", "relocation_failed", "relocation_blocked", "relocation_abandoned"}


def test_hooks_are_wired() -> None:
    cfg = _body(SMA, "public plugin_cfg() {")
    assert cfg.index("restore_match_context_from_localinfo();") < cfg.index("handoff_plugin_cfg();")
    assert "handoff_register();" in _body(SMA, "public plugin_init() {")
    assert "handoff_on_putinserver(id);" in _body(SMA, "public client_putinserver(id) {")
    assert "handoff_on_client_left(id);" in SMA
    assert "if (handoff_loading()) return 1;" in _body(SMA, "public _native_is_match_active(plugin, params) {")
    assert SMA.rstrip().endswith('#include "ktp_matchhandler_handoff"')


def test_reservation_warnings_defer_to_the_handoff() -> None:
    tick = _body(RESV, "public task_resv_tick() {")
    assert "if (!g_matchLive && handoff_active()) continue;" in tick
    assert "resv_warn_overrun(b, now, handoff_warn_first_half(b));" in tick
    warn = _body(RESV, "stock resv_warn_overrun(b, now, firstHalf) {")
    assert "your 2nd half will be moved to a free server with the score kept" in warn


def test_tick_rearms_every_map_and_b_reads_the_half_length_back() -> None:
    cfg = _body(INC, "stock handoff_plugin_cfg() {")
    assert 'set_task(HO_TICK, "task_handoff_tick", HO_TASK_TICK, _, _, "b");' in cfg
    assert "get_localinfo(LOCALINFO_HALF_MINUTES" in cfg
    assert "g_hoState = HO_B_INBOUND;" in cfg


def test_b_never_claims_outside_enforce_or_while_busy() -> None:
    send = _body(INC, "stock handoff_try_claim(id, bool:auto) {")
    order = [send.index(s) for s in ("if (resv_mode() != RESV_MODE_ENFORCE) return;",
                                     "if (handoff_server_busy() || g_hoState != HO_NONE) {",
                                     "if (handoff_blocked_here()) {", "curl_easy_perform(")]
    assert order == sorted(order)
    assert "if (g_hoLastAutoAt && now - g_hoLastAutoAt < HO_AUTO_CLAIM_GAP) return;" in send


# ------------------------------------------------------------- the parser

def test_one_parser_owns_the_format() -> None:
    parse = _body(INC, "stock handoff_parse(const body[], reason[], reasonLen) {")
    assert 'equal(line, "KTPHANDOFF 1")' in parse
    assert 'if (equal(line, "error ", 6)) resv_clean_text(line, reason, reasonLen);' in parse
    for reason in ("bad_header", "no_end", "empty", "line_too_long", "data_after_end"):
        assert f'"{reason}"' in parse, reason
    line = _body(INC, "stock handoff_parse_line(const line[], reason[], reasonLen) {")
    for kw in ("id", "status", "expires", "occupancy", "offer", "none", "from", "claimed", "match",
               "type", "map", "minutes", "h1", "state", "t1n", "caps", "embed", "r1"):
        assert f'"{kw}"' in line, kw
    code = _code(INC)
    # No other function reads a reply keyword.
    assert len(re.findall(r'equal\(kw, "offer"\)', code)) == 1
    assert code.count('"KTPHANDOFF 1"') == 2  # the parser and the POST builder


def test_claim_reply_must_be_complete() -> None:
    complete = _body(INC, "stock bool:handoff_claim_complete(missing[], len) {")
    for field in ("id", "status", "match", "type", "map", "minutes", "h1", "state", "team_names", "roster"):
        assert f'"{field}"' in complete, field
    assert '!equal(g_hpStatus, "claimed")' in complete


def test_secret_header_and_tls() -> None:
    cfg = _body(INC, "stock handoff_load_config() {")
    assert '"x-internal-server-handoff: %s"' in cfg
    assert 'containi(g_hoSecret, "PLACEHOLDER")' in cfg
    assert "ktp_curl_tls(curl);" in _body(INC, "stock CURL:handoff_curl(const url[]) {")


def _test_mode_lines() -> set[int]:
    inside, stack = set(), []
    for n, line in enumerate(INC.splitlines()):
        s = line.strip()
        if s.startswith("#if"):
            stack.append(s == "#if defined KTP_TEST_MODE")
        elif s == "#endif" and stack:
            stack.pop()
        elif any(stack):
            inside.add(n)
    return inside


def test_test_mode_hooks_stay_out_of_production() -> None:
    inside = _test_mode_lines()
    lines = INC.splitlines()
    for name in ("cmd_test_handoff_offer", "cmd_test_handoff_status", "cmd_test_handoff_load",
                 "amx_ktp_test_handoff_offer", "amx_ktp_test_handoff_status", "amx_ktp_test_handoff_load",
                 "g_hoTestNoNet", "handoff_test_read"):
        hits = [n for n, l in enumerate(lines) if re.search(rf"\b{name}\b", l)]
        assert hits, name
        assert all(n in inside for n in hits), name


def test_the_example_ini_carries_the_handoff_keys_without_a_secret() -> None:
    text = (REPO_ROOT / "documents" / "reservations.ini.example").read_text(encoding="utf-8")
    keys = dict(l.split("=", 1) for l in text.splitlines() if l and not l.startswith(";"))
    assert keys["handoff_secret"] == "__PLACEHOLDER__"
    assert keys["handoff_url"] == "https://ktpleague.gg/api/internal/servers/handoff"
