"""Match server reservations: who may start a pickup inside a booked match's block.

The decision core (mode, type, freshness, block window, override, warning stage) is
loop-free and runs through _pawn_sim, so the rules are executed, not grepped. The
parser, the fetch callback and the call sites are source contracts: the simulator
does not model loops or string buffers, and what matters there is ordering (gate
before g_matchType is written, live list replaced only by a whole body).
"""
from __future__ import annotations

import re

import pytest

from ._pawn_sim import Sim, Source
from .conftest import REPO_ROOT

INC_PATH = REPO_ROOT / "ktp_matchhandler_resv.inc"
INC = INC_PATH.read_text(encoding="utf-8")
SMA = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")

SCRIM, TWELVE, DRAFT, COMP, KTP_OT, DRAFT_OT = 1, 2, 3, 0, 4, 5
ALLOW, ALLOW_BOOKED, WOULD_REFUSE, REFUSE = 0, 1, 2, 3


def _code(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


def _body(src: str, signature_prefix: str) -> str:
    start = src.index(signature_prefix)
    return _code(src[start:src.index("\n}", start)])


@pytest.fixture(scope="module")
def sim() -> Sim:
    s = Sim(Source(INC_PATH))
    s.g.update(MATCH_TYPE_COMPETITIVE=COMP, MATCH_TYPE_SCRIM=SCRIM, MATCH_TYPE_12MAN=TWELVE,
               MATCH_TYPE_DRAFT=DRAFT, MATCH_TYPE_KTP_OT=KTP_OT, MATCH_TYPE_DRAFT_OT=DRAFT_OT)
    return s


def decide(sim, type_, mode, trusted=True, in_block=True, overridden=False, booked=False):
    return sim.call("resv_decide", [type_, mode, trusted, in_block, overridden, booked])


# ------------------------------------------------------------- the decision

def test_12man_is_refused_inside_a_block_when_enforcing(sim) -> None:
    assert decide(sim, TWELVE, 2) == REFUSE


def test_audit_mode_refuses_nothing_and_reports_would_refuse(sim) -> None:
    assert decide(sim, TWELVE, 1) == WOULD_REFUSE
    assert decide(sim, SCRIM, 1) == WOULD_REFUSE


def test_mode_off_allows_everything(sim) -> None:
    for t in (SCRIM, TWELVE, DRAFT, COMP):
        assert decide(sim, t, 0) == ALLOW


def test_draft_and_official_types_are_never_gated(sim) -> None:
    # .draft is allowed inside a block by operator ruling; the official types are what the block protects.
    for t in (DRAFT, COMP, KTP_OT, DRAFT_OT):
        assert decide(sim, t, 2) == ALLOW


def test_scrim_needs_a_booked_player(sim) -> None:
    assert decide(sim, SCRIM, 2, booked=False) == REFUSE
    assert decide(sim, SCRIM, 2, booked=True) == ALLOW_BOOKED


def test_a_booked_player_does_not_open_a_12man(sim) -> None:
    assert decide(sim, TWELVE, 2, booked=True) == REFUSE


def test_outside_a_block_stale_data_or_override_allows(sim) -> None:
    assert decide(sim, TWELVE, 2, in_block=False) == ALLOW
    assert decide(sim, TWELVE, 2, trusted=False) == ALLOW
    assert decide(sim, TWELVE, 2, overridden=True) == ALLOW


# ------------------------------------------------------------- time windows

def test_block_window_is_half_open(sim) -> None:
    start, end = 1_000_000, 1_007_200
    covers = lambda now: sim.call("resv_block_covers", [start, end, now])
    assert not covers(start - 1)
    assert covers(start)
    assert covers(end - 1)
    assert not covers(end)


def test_cache_is_trusted_for_max_age_then_fails_open(sim) -> None:
    gen, max_age = 1_000_000, 43200
    trusted = lambda now: sim.call("resv_age_trusted", [gen, now, max_age])
    assert trusted(gen)
    assert trusted(gen + max_age)
    assert not trusted(gen + max_age + 1)
    assert not trusted(gen + 13 * 3600)


def test_the_cache_file_is_refreshed_hourly_even_when_the_blocks_do_not_change(sim) -> None:
    gen = 1_000_000
    due = lambda new_gen, sig=7, known=True: sim.call(
        "resv_cache_write_due", [known, sig, 7, new_gen, gen])
    assert due(gen, known=False)        # nothing written by this process yet
    assert due(gen + 180, sig=8)        # the blocks changed
    assert not due(gen + 180)           # an ordinary poll writes nothing
    assert not due(gen + 3599)
    assert due(gen + 3600)
    assert due(gen - 3600)              # the site clock was put back


def test_the_cache_write_uses_that_decision_and_records_what_it_wrote() -> None:
    body = _body(INC, "stock resv_write_cache(")
    gate = ("if (!resv_cache_write_due(g_resvCacheSigSet, sig, g_resvCacheSig, "
            "g_resvGenerated, g_resvCacheGenerated)) return;")
    assert body.count("return;") == 2   # this gate and the failed open
    assert body.index(gate) < body.index("fopen(")
    assert body.index("fputs(fp, body);") < body.index("g_resvCacheGenerated = g_resvGenerated;")


def test_resvoverride_takes_its_argument_in_chat() -> None:
    hook = _body(SMA, "stock handle_say_command(")
    m = re.search(
        r'if \(equali\(args, "/resvoverride", (\d+)\) \|\| equali\(args, "\.resvoverride", (\d+)\)\) \{\s*'
        r"if \(strlen\(args\) == (\d+) \|\| args\[(\d+)\] == ' '\) \{\s*return cmd_resv_override\(id\);",
        hook)
    assert m, "the say hook must route .resvoverride, with or without an argument"
    assert {int(n) for n in m.groups()} == {len(".resvoverride")}
    # An exact-text registration never sees the argument, so it must not own the command.
    assert not re.search(r'register_clcmd\("say(?:_team)? [./]resvoverride"', INC + SMA)


def test_no_data_is_never_trusted(sim) -> None:
    assert not sim.call("resv_age_trusted", [0, 1_000_000, 43200])


def test_a_site_clock_far_ahead_does_not_keep_a_cache_alive(sim) -> None:
    gen = 2_000_000
    assert sim.call("resv_age_trusted", [gen, gen - 60, 43200])
    assert not sim.call("resv_age_trusted", [gen, gen - 43201, 43200])


def test_override_ends_at_its_until(sim) -> None:
    until = 1_007_200
    assert sim.call("resv_override_active", [until, until - 1])
    assert not sim.call("resv_override_active", [until, until])
    assert not sim.call("resv_override_active", [0, 5])


def test_overrun_warning_stages(sim) -> None:
    start, kick = 1_000_000, 1_003_600
    stage = lambda now: sim.call("resv_overrun_stage", [start, kick, now])
    assert stage(start - 1) == -1
    assert stage(start) == 0
    assert stage(kick - 1800) == 1
    assert stage(kick - 900) == 2
    assert stage(kick - 300) == 3
    assert stage(kick) == 4


# ------------------------------------------------------------- the call sites

START_HANDLERS = [
    ("public cmd_start_scrim(id) {", "MATCH_TYPE_SCRIM", '"command"'),
    ("public menu_scrim_duration_handler(id, menu, item) {", "MATCH_TYPE_SCRIM", '"menu"'),
    ("public cmd_start_12man(id) {", "MATCH_TYPE_12MAN", '"command"'),
    ("public menu_12man_type_handler(id, menu, item) {", "MATCH_TYPE_12MAN", '"menu"'),
    ("public menu_12man_duration_handler(id, menu, item) {", "MATCH_TYPE_12MAN", '"menu"'),
]


@pytest.mark.parametrize("sig,type_,phase", START_HANDLERS)
def test_every_pickup_start_handler_gates_before_writing_the_match_type(sig, type_, phase) -> None:
    body = _body(SMA, sig)
    gate = f"resv_gate(id, {type_}, {phase})"
    assert gate in body
    if "g_matchType = " in body:
        assert body.index(gate) < body.index("g_matchType = ")
    if "show_12man_duration_menu" in body:
        assert body.index(gate) < body.index("show_12man_duration_menu")


def test_draft_is_not_gated() -> None:
    assert "resv_gate" not in _body(SMA, "public cmd_start_draft(id) {")


def test_go_live_gate_runs_before_the_live_flip_and_skips_continuations() -> None:
    ready = _body(SMA, "public cmd_ready(id) {")
    gate = "if (willStart && resv_golive_refused()) return PLUGIN_HANDLED;"
    assert gate in ready
    assert ready.index(gate) < ready.index("g_matchLive       = true;")
    assert ready.index("GOLIVE_HELD_CVAR_BLOCKED") < ready.index(gate)
    refused = _body(INC, "stock resv_golive_refused() {")
    assert "if (g_secondHalfPending) return 0;" in refused
    assert "if (g_inOvertime) return 0;" in refused
    assert refused.index("return 0;") < refused.index('resv_gate(0, g_matchType, "golive")')
    assert 'pending_setup_teardown("resv_golive_refused");' in refused


def test_cancel_and_go_live_refusal_share_one_pending_teardown() -> None:
    assert 'pending_setup_teardown("pending_cancel");' in _body(SMA, "public cmd_cancel(id) {")
    teardown = _body(SMA, "stock pending_setup_teardown(const reason[]) {")
    for step in ("g_matchPending = false;", "arrayset(g_ready, 0, sizeof g_ready);", "clear_match_id();",
                 "clear_pause_session_state();", "update_server_hostname();",
                 'set_task(IDLE_HINT_INTERVAL, "task_idle_hint"'):
        assert step in teardown, step


def test_the_gate_is_the_only_decision_and_refusals_are_logged() -> None:
    gate = _body(INC, "stock resv_gate(id, MatchType:type, const phase[]) {")
    assert "resv_decide(" in gate
    for event in ("RESV_REFUSED", "RESV_WOULD_REFUSE", "RESV_SCRIM_ALLOWED", "RESV_OVERRIDE_ALLOWED"):
        assert f"event={event} " in gate, event
    # Audit mode must never refuse.
    would = gate[gate.index("if (decision == RESV_WOULD_REFUSE) {"):]
    assert would[:would.index("}")].rstrip().endswith("return 1;")


def test_stale_data_fails_open_with_one_alert() -> None:
    gate = _body(INC, "stock resv_gate(id, MatchType:type, const phase[]) {")
    assert re.search(r"if \(!trusted\) \{\s*resv_check_stale\(now\);\s*return 1;", gate)
    stale = _body(INC, "stock resv_check_stale(now) {")
    assert "if (g_resvStaleAlerted) return;" in stale
    assert stale.index("g_resvStaleAlerted = true;") < stale.index("resv_post_admin(")
    assert "event=RESV_STALE_FAIL_OPEN " in stale


# ------------------------------------------------------------- the feed

def test_live_list_is_replaced_only_by_a_whole_body() -> None:
    accept = _body(INC, "stock resv_accept_body(const body[], const source[]) {")
    assert accept.index("if (!resv_parse(body, reason, charsmax(reason))) {") < accept.index("resv_commit_stage(source);")
    # Nothing else writes the live list.
    assert INC.count("resv_commit_stage(") == 2  # definition + the one call
    assert len(re.findall(r"\bg_resvNum = ", _code(INC))) == 1


def test_parser_requires_header_end_and_generated() -> None:
    parse = _body(INC, "stock resv_parse(const body[], reason[], reasonLen) {")
    assert 'if (!equal(line, "KTPBLOCKS 1")) {' in parse
    for reason in ("bad_header", "no_end", "no_generated", "line_too_long", "empty"):
        assert f'"{reason}"' in parse, reason


def test_parser_rejects_malformed_blocks_and_skips_unknown_lines() -> None:
    line = _body(INC, "stock resv_parse_line(const line[], reason[], reasonLen) {")
    for reason in ("bad_block", "bad_block_order", "duplicate_block", "bad_generated"):
        assert f'"{reason}"' in line, reason
    assert line.rstrip().endswith("return 0;"), "an unknown keyword is skipped, not a rejection"


def test_label_fields_are_start_kickoff_end_title() -> None:
    line = _body(INC, "stock resv_parse_line(const line[], reason[], reasonLen) {")
    order = [line.index(f"resv_clean_text({f}, g_resvStage{dst}") for f, dst in
             (("f1", "StartText"), ("f2", "KickText"), ("f3", "EndText"), ("f4", "Title"))]
    assert order == sorted(order)


def test_sid_tail_ignores_the_universe_digit() -> None:
    tail = _body(INC, "stock resv_sid_tail(const sid[], out[], len) {")
    assert 'contain(sid, ":")' in tail and "sid[c + 1]" in tail
    shape = _body(INC, "stock bool:resv_id_shape_ok(const s[]) {")
    assert "s[1] != ':'" in shape


def test_failed_fetches_keep_the_list_and_only_a_site_answer_is_cached() -> None:
    cb = _body(INC, "public resv_fetch_callback(CURL:curl, CURLcode:code) {")
    assert "resv_commit_stage" not in cb
    assert cb.count("resv_write_cache(") == 1
    assert cb.index('if (resv_accept_body(g_resvBody, "site")) {') < cb.index("resv_write_cache(")
    assert "if (bytes >= RESV_BODY_SIZE - 1) {" in cb


def test_the_cache_hash_ignores_the_generated_line() -> None:
    sig = _body(INC, "stock resv_body_sig(const body[]) {")
    assert '"generated "' in sig


def test_poll_sends_the_secret_header_with_verified_tls() -> None:
    poll = _body(INC, "public task_resv_poll() {")
    assert "ktp_curl_tls(curl);" in poll
    assert "CURLOPT_HTTPHEADER, g_resvCurlHeaders" in poll
    assert '"%s?server=%s", g_resvFeedUrl, g_acServerEndpoint' in poll
    cfg = _body(INC, "stock resv_load_config() {")
    assert '"x-internal-server-blocks: %s"' in cfg
    assert 'containi(g_resvFeedSecret, "PLACEHOLDER")' in cfg


def _test_mode_lines() -> set[int]:
    """Line numbers inside an #if defined KTP_TEST_MODE block (nesting followed)."""
    inside, stack = set(), []
    for n, line in enumerate(INC.splitlines()):
        s = line.strip()
        if s.startswith("#if"):
            stack.append(s == "#if defined KTP_TEST_MODE")
        elif s == "#else" and stack:
            stack[-1] = False if stack[-1] else stack[-1]
        elif s == "#endif" and stack:
            stack.pop()
        elif any(stack):
            inside.add(n)
    return inside


def test_test_mode_hooks_stay_out_of_production() -> None:
    inside = _test_mode_lines()
    lines = INC.splitlines()
    for name in ("cmd_test_resv_load", "cmd_test_resv_now", "cmd_test_resv_gate",
                 "g_resvTestNow", "g_resvTestLoaded",
                 "amx_ktp_test_resv_load", "amx_ktp_test_resv_now", "amx_ktp_test_resv_gate"):
        hits = [n for n, l in enumerate(lines) if re.search(rf"\b{name}\b", l)]
        assert hits, name
        assert all(n in inside for n in hits), name


def test_the_example_ini_carries_no_secret() -> None:
    text = (REPO_ROOT / "documents" / "reservations.ini.example").read_text(encoding="utf-8")
    keys = dict(l.split("=", 1) for l in text.splitlines() if l and not l.startswith(";"))
    assert set(keys) == {"feed_url", "feed_secret", "handoff_url", "handoff_secret"}
    assert keys["feed_secret"] == "__PLACEHOLDER__"
    assert keys["feed_url"].startswith("https://")


def test_the_gate_test_hook_calls_the_production_gate() -> None:
    body = _body(INC, "public cmd_test_resv_gate(id) {")
    assert "resv_gate(0, type, phase)" in body
    # The hook must not decide anything itself, or a pass would prove the hook, not the gate.
    assert "resv_decide" not in body and "RESV_REFUSE" not in body
    assert "golive" not in body
