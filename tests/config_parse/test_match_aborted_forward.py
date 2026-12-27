"""Source-contract tests for the ktp_match_aborted forward.

The forward exists so the HLTV recorder can close a demo window on the two
match closes that fire no ktp_match_end. Firing ktp_match_end there instead
would make stats consumers record a cancelled match as finished, so these
tests pin both where it fires and where it must not.
"""
from __future__ import annotations

import re

from .conftest import REPO_ROOT


SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")
COMPACT = re.sub(r"\s+", " ", SOURCE)
INCLUDE = (REPO_ROOT / "ktp_matchhandler.inc").read_text(encoding="utf-8")


def _between(start: str, end: str) -> str:
    start_at = SOURCE.index(start)
    end_at = SOURCE.index(end, start_at)
    return SOURCE[start_at:end_at]


def test_forward_is_registered_once_with_four_argument_contract() -> None:
    expected = (
        'g_fwdMatchAborted = CreateMultiForward("ktp_match_aborted", ET_IGNORE, '
        "FP_STRING, FP_STRING, FP_CELL, FP_STRING);"
    )
    assert expected in COMPACT
    assert SOURCE.count('CreateMultiForward("ktp_match_aborted"') == 1


def test_forward_executes_only_from_the_helper_and_skips_an_empty_id() -> None:
    assert SOURCE.count("ExecuteForward(g_fwdMatchAborted") == 1
    helper = _between("stock fire_match_aborted(", "stock bool: ac_timeline_should_record()")
    assert "ExecuteForward(g_fwdMatchAborted" in helper
    assert helper.index("if (!matchId[0]) return;") < helper.index("ExecuteForward")


def test_fired_from_exactly_the_ruled_exits() -> None:
    calls = re.findall(r'fire_match_aborted\([^;]*\);', SOURCE)
    calls = [c for c in calls if "const matchId[]" not in c]
    assert calls == [
        'fire_match_aborted(g_matchId, g_matchMap, "abandoned_pending");',
        'fire_match_aborted(g_matchId, savedMatchMap, "abandoned_pending");',
        'fire_match_aborted(g_matchId, savedMap, "abandoned_regulation");',
        'fire_match_aborted(g_matchId, savedMap, "abandoned_ot");',
        'fire_match_aborted(g_matchId, g_currentMap, "score_unverified");',
        'fire_match_aborted(savedMatchId, g_currentMap, "secondhalf_cancel");',
        'fire_match_aborted(g_matchId, g_currentMap, "forcereset");',
        'fire_match_aborted(g_matchId, g_matchMap, "abandoned", abandonedType[0] ? str_to_num(abandonedType) : -1);',
    ]


def test_helper_defaults_to_the_current_type_and_only_the_map_change_abandon_overrides_it() -> None:
    helper = _between("stock fire_match_aborted(", "stock bool: ac_timeline_should_record()")
    assert "const reason[], matchType = -1)" in helper
    assert "if (matchType < 0) matchType = _:g_matchType;" in helper
    assert "ExecuteForward(g_fwdMatchAborted, ret, matchId, map, matchType, reason);" in helper
    calls = re.findall(r'fire_match_aborted\(([^;]*)\);', SOURCE)
    overridden = [c for c in calls if "const matchId[]" not in c and c.count(",") > 2]
    assert len(overridden) == 1 and '"abandoned"' in overridden[0]


def _assert_after_teardown_before_clear(block: str, teardown: str, fire: str) -> None:
    assert block.index(teardown) < block.index(fire) < block.index("clear_match_id();")
    # The match type rides in the payload, so it must still be the match's own.
    reset = "g_matchType = MATCH_TYPE_COMPETITIVE;"
    if reset in block:
        assert block.index(fire) < block.index(reset)


def test_secondhalf_cancel_fires_after_close_and_before_identity_clear() -> None:
    block = _between("// Handle second half pending - this is cancelling the entire match after first half", 'h2_pending_state_clear("secondhalf_cancel");')
    # The identity clear lives in the shared stock the branch calls last.
    block += _between("stock h2_pending_state_clear(const reason[]) {", "reset_match_scores();")
    _assert_after_teardown_before_clear(
        block,
        'ktp_match_teardown_notify(savedMatchId, g_currentMap, "secondhalf_cancel"',
        'fire_match_aborted(savedMatchId, g_currentMap, "secondhalf_cancel");',
    )


def test_forcereset_fires_after_close_and_before_identity_clear() -> None:
    block = _between(
        'ktp_match_teardown_notify(g_matchId, g_currentMap, "forcereset"',
        'clear_competitive_match_flags("forcereset");',
    )
    _assert_after_teardown_before_clear(
        block,
        'ktp_match_teardown_notify(g_matchId, g_currentMap, "forcereset"',
        'fire_match_aborted(g_matchId, g_currentMap, "forcereset");',
    )


def test_aborted_exits_do_not_fire_match_end() -> None:
    cancel = _between("// Handle second half pending - this is cancelling the entire match after first half", "reset_match_scores();")
    reset = _between(
        'ktp_match_teardown_notify(g_matchId, g_currentMap, "forcereset"',
        'clear_competitive_match_flags("forcereset");',
    )
    for block in (cancel, reset):
        assert "g_fwdMatchEnd" not in block


_FP = {"string": "FP_STRING", "cell": "FP_CELL"}


def _include_signature(name: str) -> list[str]:
    m = re.search(r"forward\s+" + name + r"\s*\(([^)]*)\)\s*;", INCLUDE)
    assert m, f"{name} missing from ktp_matchhandler.inc"
    kinds = []
    for param in m.group(1).split(","):
        kinds.append(_FP["string"] if param.strip().endswith("[]") else _FP["cell"])
    return kinds


def _registered_signature(name: str) -> list[str]:
    m = re.search(r'CreateMultiForward\("' + name + r'",\s*ET_IGNORE,\s*([^)]*)\)', SOURCE)
    assert m, f"{name} not registered"
    return [p.strip() for p in m.group(1).split(",")]


def test_public_include_matches_every_registered_forward() -> None:
    registered = re.findall(r'CreateMultiForward\("(ktp_[a-z_]+)"', SOURCE)
    assert "ktp_match_aborted" in registered
    for name in registered:
        assert _include_signature(name) == _registered_signature(name), name


def test_public_include_has_a_guard() -> None:
    assert "#if defined _ktp_matchhandler_included" in INCLUDE
    assert "#define _ktp_matchhandler_included" in INCLUDE


def _restore_not_live_block() -> str:
    return _between(
        'ktp_match_teardown_notify(g_matchId, savedMatchMap, "h2_pending_abandoned"',
        'reset_match_state_after_finalize("h2_pending_abandoned");',
    )


def _map_change_abandon_block() -> str:
    return _between(
        "if (g_secondHalfPending && g_matchId[0]) {",
        "generate_match_id();",
    )


def test_restore_not_live_abandon_fires_after_close_and_before_identity_clear() -> None:
    block = _restore_not_live_block()
    fire = 'fire_match_aborted(g_matchId, savedMatchMap, "abandoned_pending");'
    assert block.index(fire) < block.index("g_matchId[0] = EOS;")
    assert "g_fwdMatchEnd" not in block


def test_map_change_abandon_fires_after_close_and_before_map_and_id_overwrite() -> None:
    block = _map_change_abandon_block()
    teardown = 'ktp_match_teardown_notify(g_matchId, g_matchMap, "match_abandoned"'
    fire = 'fire_match_aborted(g_matchId, g_matchMap, "abandoned", abandonedType[0] ? str_to_num(abandonedType) : -1);'
    overwrite = "copy(g_matchMap, charsmax(g_matchMap), g_currentMap);"
    assert block.index(teardown) < block.index(fire) < block.index(overwrite)
    assert "g_fwdMatchEnd" not in block


def test_map_change_abandon_reports_the_abandoned_matchs_type() -> None:
    # The start command has already set g_matchType to the new match, so the type
    # must come from _ktp_mtyp, which the new match does not write until its
    # proactive save later in the same go-live.
    block = _map_change_abandon_block()
    read = "get_localinfo(LOCALINFO_MATCH_TYPE, abandonedType, charsmax(abandonedType));"
    fire = 'fire_match_aborted(g_matchId, g_matchMap, "abandoned", abandonedType[0] ? str_to_num(abandonedType) : -1);'
    assert block.index(read) < block.index(fire)
    golive = _between(block[:60], "public cmd_status(id)")
    assert golive.index(fire) < golive.index("save_match_context_for_second_half();")
    assert golive.index(fire) < golive.index("save_ot_state_to_localinfo();")


def _ot_abandon_block() -> str:
    return _between("// OT was abandoned - restore regulation scores",
                    'reset_match_state_after_finalize("abandoned");')


def test_an_abandoned_ot_closes_as_aborted_not_as_a_result() -> None:
    block = _ot_abandon_block()
    teardown = 'ktp_match_teardown_notify(g_matchId, savedMap, "abandoned_ot"'
    fire = 'fire_match_aborted(g_matchId, savedMap, "abandoned_ot");'
    assert block.index(teardown) < block.index(fire)
    assert "g_fwdMatchEnd" not in block
    # CONTROL: a completed second half found on the next map load still reports a result.
    completed = _between("stock finalize_completed_second_half() {", "stock clear_localinfo_match_context() {")
    assert "ExecuteForward(g_fwdMatchEnd" in completed


def test_an_abandoned_ot_reports_regulation_plus_completed_rounds() -> None:
    block = _ot_abandon_block()
    assert "get_localinfo(LOCALINFO_OT_SCORES, otBuf, charsmax(otBuf));" in block
    assert "parse_ot_scores(otBuf, otScores, MAX_OT_ROUNDS)" in block
    assert "soFar1 += otScores[r][1];" in block and "soFar2 += otScores[r][2];" in block
    assert "Score so far: %s %d - %d %s" in block
    assert "otRound, team1Name, soFar1, soFar2, team2Name" in block


def test_include_documents_every_abort_reason() -> None:
    handoff = (REPO_ROOT / "ktp_matchhandler_handoff.inc").read_text(encoding="utf-8")
    reasons = set(re.findall(r'fire_match_aborted\([^;"]*"(\w+)"', SOURCE))
    relocation = set(re.findall(r'handoff_(?:close|end_here)\("(\w+)"', handoff))
    # CONTROL: both files yielded their reasons.
    assert {"forcereset", "abandoned_ot"} <= reasons
    assert {"relocated", "relocation_failed"} <= relocation
    missing = {r for r in reasons | relocation if f'"{r}"' not in INCLUDE}
    assert not missing, f"document these in ktp_matchhandler.inc: {sorted(missing)}"
