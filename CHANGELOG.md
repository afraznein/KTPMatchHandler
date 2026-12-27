# KTP Match Handler - Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

---

## [Unreleased]

### Fixed

- **`.resume` on a free server claims a moved 2nd half.** The relocation messages and the
  README say to type it, but the pause handler had already taken the command, so the player
  was told tactical pauses are disabled. With `ktp_resv_mode 2`, `.resume` and `/resume` now
  go to the claim when nothing is paused, no pause countdown is running and no match is live
  or pending here. With a match or a pause, or in a lower mode, they do what they did before,
  and so does the bare word `resume` everywhere. Typed claims are limited to one per 10
  seconds per server.
- **`reserved` and `resvoverride` are refused as a 1.3 Queue ID**, like every other command
  word.
- **A match everyone left at halftime closes at the next map timelimit instead of staying
  pending until the nightly restart.** When the timelimit runs out on a 2nd-half or OT
  ready-up, the map still reloads with the match pending if anyone is there to play it: a
  client on Allies or Axis, a rostered player in any state, or anyone still loading in. The
  HLTV proxy and unrostered spectators do not count. With none of those, the match closes as
  abandoned and the map rotates. A half being moved to another server is left to its own
  deadline.
  - It closes with no result: `KTP_MATCH_END` with status `abandoned_pending` (or
    `abandoned_ot<N>`), the AC API match end, then `ktp_match_aborted` reason
    `abandoned_pending` (or `abandoned_ot`). `ktp_match_end` does not fire. The 1st half's
    stats were flushed at halftime and are kept, and all `_ktp_*` localinfo is cleared.
  - The Discord embed reads "MATCH ABANDONED at halftime" with the 1st-half score. Its
    Scores field shows the 1st half instead of "In Progress", as do the embeds sent while a
    2nd half moves to another server. The one posted as the 1st half ends is unchanged.
  - Logged as `event=PFN_CHANGELEVEL_CLOSE_EMPTY`.
- **The reservation cache stays usable when the blocks have not changed for hours.** The file
  was rewritten only when the blocks changed, so after 12 hours without a change a restart
  during a site outage judged it stale and allowed pickups inside a block. It is now also
  rewritten once the feed's `generated` has moved an hour past the one on disk.
- **`.resvoverride off` works in chat.** Only the bare `.resvoverride` matched, so `off` could
  only be given through `ktp_resv_override off`.

### Changed

- `ktp_matchhandler.inc` documents the four relocation abort reasons (`relocated`,
  `relocation_failed`, `relocation_blocked`, `relocation_abandoned`). Comment only.
- README: the bare word `cancel` is not an alias; it needs the `.` or `/`.
- Removed a match-start task chain that nothing scheduled, and its task ids.

### Added

- **Admins see who has a live AC session whose game has not been seen yet.** The go-live
  check reads the live-sessions reply's optional `gameSeen` field. When it is `false` for a
  player with a live session, each connected `ADMIN_RCON` holder gets
  `AC live, game not seen yet (admins only):` with the names, after the existing admin list.
  It is information only; nothing acts on it, and public chat is unchanged. `null` and a
  missing field mean unknown and show nothing, as does `true`, so an API that does not send
  the field yet changes nothing in chat.
- **`AC_ROSTER_PLAYER` ends with `game_seen=yes|no|unknown`.** It is the last field, so the
  existing ones keep their names and order. `null` and a missing field log as `unknown`.
- **The live-sessions reply buffer allows for the new field on every row**, at 7,521 cells
  for a full 32-player server (was 6,977). The new admin list wraps its names two
  characters earlier so its longer label fits one DoD chat line; every other list wraps as
  before.
- **A batch request that went out shorter than it was built is logged as an error.**
  amxxcurl through 1.4.1 cuts a request body at 16,383 bytes without an error, and the only
  sign was a later `AC_HTTP_ERROR http=400` that named neither the endpoint nor the size.
  `ac_callback` now compares the bytes sent with the bytes built and logs
  `event=AC_ERROR reason='body_cut' endpoint=... built=... sent=... http=...`. This reports
  the cut; the fix is in KTPAMXXCurl.
- **Test-mode only: `amx_ktp_test_resv_gate <12man|scrim> [command|menu]`.** Calls the
  reservation pickup gate (`resv_gate`) for that type and prints whether the start is
  allowed, so Tier 2 can prove a block refuses a pickup, an expired block allows it, and
  audit mode logs `RESV_WOULD_REFUSE` but allows. Compiled only with `KTP_TEST_MODE`; the
  production build is unchanged. Ships in the first release after 0.10.203.

---

## [0.10.204] - 2026-12-27 (release branch)

Cut from the 0.10.203 build commit on `release/0.10.204`, so it holds this entry only and
nothing from `[Unreleased]`. The next version released from `main` is 0.10.205 or later.

### Fixed

- **Admin commands check the caller's access themselves.** Server console and rcon use is
  unchanged.

---

## [0.10.203] - 2026-12-11

### Fixed

- **`.restarthalf` followed by a map change no longer counts the 1st half twice.**
  The restart saved the regulation base (`_ktp_h2b`) as 0,0 but left `_ktp_h2` holding the
  pre-restart scoreboard, which includes the 1st half. A map change before the delayed
  restore (the clan countdown plus about 2 s) then finalized as 2x the 1st half plus the
  discarded points: on a same-map reload that went out through `ktp_match_end` as the final
  result. The restart now writes `_ktp_h2` as 0,0 together with the base, so the pair says
  "2nd half restarted, nothing scored". A same-map reload reads that as a 2nd half still to
  be played, and a different-map abandon reports the 1st half as the score so far.
- **`.setstate` half 2 with no gamerules (the changelevel window) saves a base that matches
  the totals it saves.** It wrote the admin's full totals to `_ktp_h2` but a base of 0,0,
  because the base was left to the deferred restore, and a map change wipes that task. The
  saved base is now the 1st half, as the direct-write branch already had it. The in-memory
  base still starts at 0, so the restore's per-side verify is unchanged.
- Both writes go through one stock, `persist_h2_and_reg_base`, which writes `_ktp_h2` and
  `_ktp_h2b` together. The normal go-live, the delayed restore and the periodic save are
  unchanged.

## [0.10.202] - 2026-12-10

### Fixed

- **The "score so far" for an abandoned regulation half no longer reads `_ktp_h2` raw.**
  When a live 2nd half is cut off by a map change, `finalize_abandoned_match` reported
  `_ktp_h2` (the saved scoreboard) as the running total, the same blind spot 0.10.201
  closed for the completed-half finalize: it is right only if the 1st-half restore took.
  The total is now 1st half plus (saved scoreboard minus `_ktp_h2b`), per side, through the
  same `reg_second_half_from_saved` helper, so `REG_SCORE_BASE_UNSET source=saved` and
  `REG_SCORE_UNDERFLOW source=saved` are logged here too.
- **If `_ktp_h2b` is missing, no running score is shown.** `MATCH_ABANDONED_DETECTED` logs
  `score_so_far=unverified reason=reg_base_missing` with the raw saved scores, and the
  Discord embed reads "score so far not verified" with the 1st-half score only. The close
  itself is unchanged (`ktp_match_aborted` reason `abandoned_regulation`).

## [0.10.201] - 2026-12-10

### Fixed

- **A 2nd half finalized after a map change no longer assumes the scoreboard restore
  took.** When the match-end changelevel is missed and the next map load finds a finished
  2nd half, `finalize_completed_second_half` read `_ktp_h2` (the saved scoreboard) as the
  grand total. That is right only if the 1st-half restore landed; if it was skipped or
  failed, the 1st half was dropped and the wrong team could be reported as the winner.
  The regulation score base (`g_regScoreBase`, 0.10.195) is now saved in its own localinfo
  key, `_ktp_h2b` ("allies,axis"), and the finalize computes each total as 1st half plus
  (saved scoreboard minus base), per side, logging `REG_SCORE_BASE_UNSET source=saved` or
  `REG_SCORE_UNDERFLOW source=saved` like the changelevel path. `SECOND_HALF_FINALIZE`
  now logs the base.
- **If `_ktp_h2b` is missing, no result is reported.** The finalize logs
  `SECOND_HALF_FINALIZE_REFUSED reason=reg_base_missing` with the saved scores, closes
  the match for HLStatsX and the AC API (`KTP_MATCH_END ... (status "score_unverified")`),
  says on the HUD and the Discord embed that the score could not be verified, and fires
  `ktp_match_aborted` with reason `score_unverified` instead of `ktp_match_end`.
- `_ktp_h2b` is written at the 2nd-half go-live, after a verified restore, by
  `.restarthalf` and by `.setstate` (cleared for a half-1 `.setstate`), and cleared with
  the rest of the match context.

## [0.10.200] - 2026-12-09

### Added

- **A pickup's 2nd half never starts on a reserved server; it moves to a free one.**
  A `.12man`, or a `.scrim` whose first-half roster holds no player from the active
  block's allowed list, whose 2nd half is pending while this server's reservation block
  is active may not play that half here. The check runs every 5 s while the half is
  pending and again at the 2nd-half go-live, and once it fires it is latched for the
  match. `.draft` and the official types are not moved. A pickup already live in its 2nd
  half when the block starts finishes, with the 0.10.199 warnings.
- Server A posts its halftime state to the site (`POST <handoff_url>?server=<ip:port>`,
  header `x-internal-server-handoff`, body `KTPHANDOFF 1` ... `end`), prints the offered
  servers every 30 s in chat and as copyable `connect ip:port` console lines, edits the
  match's Discord embed, and polls the handoff's status every 20 s. When another server
  claims it, A closes its side with a new teardown: `KTP_MATCH_END ... (status
  "relocated")`, AC match end, and `ktp_match_aborted` reason `relocated`. With no free
  server, the site unreachable, the feature not configured, or no claim before the
  deadline (the site's `expires`, at most 20 minutes; 10 minutes when nothing was ever
  offered), the pickup ends after its 1st half: status `ended_after_h1`, reason
  `relocation_failed`, and the open handoff is cancelled on the site.
- Server B claims a moved half when a player joins one of the offered servers (`auto=1`,
  at most one request per 15 s) or types `.resume` on any free server. The request
  carries the player's SteamID tail; the reply's state is written into the same
  `_ktp_*` keys halftime writes, and the server changes to the match map, so the
  existing 2nd-half restore runs: same match id, sides swapped, 1st-half score,
  budgets, roster, captains and Discord embed. B refuses to claim while it has any
  match state, with its own block active or starting within 40 minutes, outside
  enforce mode, or without the map, and releases the claim (`DELETE ... &release=1`)
  when it cannot load it.
- On B the 2nd half goes live only with at least `ktp_handoff_min_roster` (default 3)
  first-half players per team on Allies or Axis, or the whole first-half roster of a
  team that had fewer. Only players the claim brought on the roster count; a substitute
  who readies on B joins the roster but not the count. `.override_ready_limits` does not bypass it. A moved half not
  live 15 minutes after the claim ends (`relocation_abandoned`); one that finds a block
  active on B ends rather than moving again (`relocation_blocked`).
- Audit mode (`ktp_resv_mode 1`, the default) moves and ends nothing: it logs
  `RESV_H2_WOULD_RELOCATE`, sends a `dry=1` POST to learn what the site would have
  offered, and posts the outcome to the admin channel.
- `reservations.ini` keys `handoff_url` and `handoff_secret` (the site's
  `INTERNAL_SERVER_HANDOFF_SECRET`, a different secret from the block feed). Cvar
  `ktp_handoff_min_roster`. Commands `.resume` and rcon `ktp_handoff_status`.
- localinfo keys `_ktp_hin` (moved-in marker: handoff id, claim time, the first-half
  roster count per team, source label) and
  `_ktp_hmin` (half length, which is otherwise a global that does not reach another
  server). Both are cleared on every exit.
- Log events: `RESV_H2_RELOCATE`, `RESV_H2_WOULD_RELOCATE`, `RESV_H2_AUDIT_RESULT`,
  `RESV_H2_REFUSED`, `RESV_H2_RELOCATED`, `RESV_H2_ENDED_AFTER_H1`,
  `RESV_H2_MOVED_IN_BLOCKED`, `HANDOFF_POST`, `HANDOFF_POST_FAILED`,
  `HANDOFF_NO_FREE_SERVER`, `HANDOFF_OFFERED`, `HANDOFF_STATUS`, `HANDOFF_FINAL_CHECK`,
  `HANDOFF_CLAIM_SENT`, `HANDOFF_CLAIM_FAILED`, `HANDOFF_CLAIMED`,
  `HANDOFF_CLAIM_RELEASED`, `HANDOFF_LOAD`, `HANDOFF_LOAD_STUCK`,
  `HANDOFF_STALE_ROW_CANCELLED`, `HANDOFF_INBOUND_RESTORED`,
  `HANDOFF_ROSTER_SHORT`, `HANDOFF_ARRIVAL_TIMEOUT`, `HANDOFF_TEARDOWN`,
  `HANDOFF_RESET`, `HANDOFF_CANCELLED_BY_EXIT`.
- Test mode: `amx_ktp_test_handoff_offer`, `amx_ktp_test_handoff_status` and
  `amx_ktp_test_handoff_load` (each `<file in datadir>`) drive the relocation without
  the network.

### Changed

- Reservation warnings: a pickup's first half that is live at block start is told its
  2nd half will move (not "finish before kickoff"); the `.12man`/`.scrim` heads-up says
  the same. A pending 2nd half being moved gets the relocation lines instead of the
  overrun warnings.
- The state clear of `.cancel` after the first half is now the stock
  `h2_pending_state_clear()`, shared with the relocation exits. Same steps, same order.
- No forward was added or renamed. `ktp_match_aborted` carries four new reason strings
  (`relocated`, `relocation_failed`, `relocation_blocked`, `relocation_abandoned`);
  KTPHLTVRecorder and KTPCvarChecker read the reason as free text and need no rebuild.

### Tests

- `tests/config_parse/test_handoff.py`: the 2nd-half decision (chained through
  `resv_decide`), the deadline and the roster minimum run through `_pawn_sim`; the
  go-live gates, the latch, audit, teardown coverage, the relocated teardown order,
  the claim's localinfo keys, the watchdog, claim identity and stale-reply handling are
  source contracts, each also run against a mutated source that must fail it.

---

## [0.10.199] - 2026-12-09

### Added

- **Match server reservations.** A league match booked on the site reserves its server
  from one hour before the booked hold to the hold's end, and pickups are gated inside
  that block: `.12man` is refused, and `.scrim` starts only if a player on Allies or
  Axis is on one of the active blocks' allowed SteamID lists (rosters plus approved
  ringers, as the site sends them). `.draft` is allowed by operator ruling, and the
  password-gated types are untouched. The check runs at the command, at menu
  selection and again at first-half go-live; a refusal at go-live backs the pending
  phase out through the same teardown `.cancel` uses. A continuation half is never
  gated, so a pickup that went live before the block finishes; it gets chat warnings
  at block start and 30/15/5 minutes before kickoff, and one Discord admin post if it
  is still running at kickoff. Nothing ends a live match.
- The feed: `GET <feed_url>?server=<ip:port>` every 3 minutes (random first offset)
  with header `x-internal-server-blocks`, configured by the optional
  `configs/reservations.ini` (`feed_url`, `feed_secret`; absent = off). A body is
  accepted only whole (`KTPBLOCKS 1` header, `generated`, `end`) and replaces the
  list; anything else keeps the previous list. The last good answer is cached in
  `<datadir>/ktp_resv_cache.txt` and reloaded after a restart. With the site
  unreachable the list is enforced for `ktp_resv_cache_max_age` (43200 s), then
  pickups are allowed and one admin alert is posted per outage.
- `ktp_resv_mode`: 0 off, 1 audit (default: log `RESV_WOULD_REFUSE` and post it to
  the admin channel, refuse nothing, no player-facing change), 2 enforce.
- Admin override: `ktp_resv_override [off]` (rcon/console) and `.resvoverride [off]`
  (ADMIN_RCON) lift the block on this server until the active block ends; logged as
  `RESV_OVERRIDE` and posted to Discord. `.reserved` prints the current or next
  block; rcon `ktp_resv_status` prints the full state.
- Log events: `RESV_FETCH_OK`, `RESV_FETCH_FAILED`, `RESV_BODY_REJECTED`,
  `RESV_REFUSED`, `RESV_WOULD_REFUSE`, `RESV_SCRIM_ALLOWED`, `RESV_GOLIVE_CANCELLED`,
  `RESV_OVERRIDE`, `RESV_OVERRIDE_ALLOWED`, `RESV_OVERRUN_WARN`,
  `RESV_OVERRUN_AT_KICKOFF`, `RESV_LEAD_NOTICE`, `RESV_STALE_FAIL_OPEN`.
- Test mode: `amx_ktp_test_resv_load <file in datadir>` and
  `amx_ktp_test_resv_now <epoch|0>` for a Tier-2 scenario.
- `documents/reservations.ini.example`.

### Changed

- The pending-phase branch of `.cancel` now tears down through
  `pending_setup_teardown()`, shared with the reservation go-live refusal. Same
  steps; the `PENDING_CANCEL` log line and announce now come before the reset.
- No forward was added or renamed; KTPHLTVRecorder needs no rebuild.

### Tests

- `tests/config_parse/test_reservations.py`: the decision core, block window, cache
  age, override expiry and warning stages run through `_pawn_sim`; call-site order,
  go-live scoping, the shared teardown and the parser/callback rules as source
  contracts. `test_curl_perform_not_started.py` now also covers the new include.

---

## [0.10.198] - 2026-12-05

### Fixed

- **An OT round that ends still tied fires `ktp_half_end`.** It was the only period
  that ended without ending the match and fired no forward, so consumers never closed
  it at its end. KTPCvarChecker's last partial net slice was printed by the next
  round's `prelive` flush, after the map load and the whole ready-up, and the round
  got no `half_end` snapshot; `stats_logging` closed the round's capture context only
  at the next round's `ktp_match_start`. `half` is the round's own (`101+`, the value its
  `ktp_match_start` sent) and the scores are that round's, in team order. It fires
  after the round's flush and `KTP_HALF_END` line, as the first half does. A tied
  regulation is unchanged: it is a finished match and closes through `ktp_match_end`,
  and `.ktpOT` starts the OT as a fresh match. The signature is unchanged.

### Changed

- `ktp_matchhandler.inc`: the `ktp_half_end` comment says when it fires. Consumer
  repos that vendor the include need their copy refreshed (KTPCvarChecker's
  `compile.sh` refuses a mismatch).

### Tests

- `tests/config_parse/test_half_end_forward.py`: the still-tied branch run through
  `_pawn_sim` (half number, round score, order after the flush, none at the round
  limit), and source contracts that the match-ending exits fire no `ktp_half_end`.
  `_pawn_sim` now parses a postfix `++`/`--` statement.

---

## [0.10.197] - 2026-12-05

### Fixed

- **A curl request that did not start leaked its handle.** Since amxxcurl 1.3.19-ktp
  `curl_easy_perform` returns non-zero when the transfer did not start, and the
  completion callback, the only place each handle is freed, then never runs. None
  of the 13 call sites (eight AC, five Discord) read the return. Each now keeps it
  and hands a non-zero one to `ktp_curl_not_started()`, which logs
  `event=CURL_NOT_STARTED callback=<name> perform=<code>` and frees the handle.
  The AC arm marks its players as armed only for a request that went out, so a
  refused arm cannot later get them nudged as if the API had been told about them. On amxxcurl before 1.3.19
  `curl_easy_perform` always returns 0, so nothing changes there.

### Tests

- `tests/config_parse/test_curl_perform_not_started.py`: the helper frees the
  handle, every `curl_easy_perform` keeps and checks its return with the matching
  callback name, the arm marks seen only on a sent request, and four mutations of
  those shapes are rejected.

---

## [0.10.196] - 2026-12-05

### Fixed

- **`.resetnames` has the same gates as `.setallies`/`.setaxis`.** It is refused
  after halftime and in OT, and needs the caller on a team or `ADMIN_RCON`. It used
  to check only that no half was live, so anyone, spectators included, could set
  both names back to "Allies"/"Axis" during a second-half ready-up, after which the
  final, the `MATCH_END` line, Discord and `ktp_match_end` named the wrong side and
  the names could not be put back.
- **A paced password guesser trips the cooldown.** Failed `.ktp`/`.ktpOT` passwords
  now decay after 10 minutes (`PW_DECAY_SECS`) instead of after the 60 s cooldown,
  so two wrong guesses every 61 s add up to the limit, start the cooldown and send
  the admin notice. The limit (3) and the cooldown (60 s) are unchanged.

### Changed

- Comments that described removed behaviour: the periodic score save (an abandoned OT
  closes as aborted), `g_inIntermission` (set by the changelevel hook, not at
  timelimit), and the regulation end in the changelevel dispatch (OT is never
  automatic).

### Tests

- `tests/config_parse/test_match_command_guards.py`: both `.resetnames` gates, and
  the password limit run through `_pawn_sim` for a guesser pacing past the cooldown
  and for failures spread past the decay window.

## [0.10.195] - 2026-12-05

### Fixed

- **The regulation final no longer trusts a scoreboard restore that failed.** Each
  team's total is now its first-half score plus (scoreboard minus a per-side base),
  and each side's base is set only when the delayed restore read back the value it
  wrote for that side (or `.setstate` wrote 2nd-half totals directly, which also
  cancels a restore still queued from go-live or `.restarthalf`). A restore that was skipped
  (`SCOREBOARD_RESTORE_SKIPPED`) or did not take leaves the base at 0, so the first
  half is added back instead of being lost; the final used to be the raw scoreboard,
  which then named the wrong winner. Logs `REG_SCORE_BASE_UNSET` at the second-half
  end when the first half scored and the base was never set, and
  `REG_SCORE_UNDERFLOW` instead of clamping a negative half silently. Unchanged when
  the restore worked. The `.restarthalf` round restart clears the base until its own
  restore verifies. The localinfo finalize path (`finalize_completed_second_half`,
  the map-cycled-back case) still reads `_ktp_h2` as restored totals.
- **Every changelevel exit arms a watchdog.** The OT still-tied redirect, the
  second-half and OT match end, the first-half ready-up cancel and the 2nd-half/OT
  ready-up reload now arm the 15 s changelevel watchdog that the no-match path
  already had (the first-half end keeps its own 10 s one). All of them set
  `g_pfnChangeLevelProcessed`, so no later call could arm it, and a stalled load left
  the server in intermission until an admin `map` or the nightly restart. The
  watchdog now stands down (`GENERAL_WATCHDOG_SKIPPED`, releasing the arm latch) only
  if a match went live after it was armed; a ready-up typed during a stuck
  intermission does not stop the reload. `plugin_end` removes it.

### Changed

- `update_server_hostname` sets the `hostname` cvar instead of `server_cmd` plus
  `server_exec()`. It runs inside the changelevel hooks, where `server_exec()` also
  ran anything else queued that frame.

### Tests

- `tests/config_parse/test_score_base_and_watchdogs.py`: the regulation final run
  through `_pawn_sim` with a verified, failed and underflowing restore; every
  changelevel exit run through the hook in `_pawn_sim`, and the watchdog's stand-down.
  `_pawn_sim` now evaluates `|`, `&` and `~`.

## [0.10.194] - 2026-12-05

### Fixed

- **The last seconds of every first half reach the AC API.** The first-half end
  cleared the match context without sending the AC batches, so the weapon timeline,
  aim windows and shot ring buffered since the last 30 s flush were discarded by the
  next flush on the new map. It now drains all three before the clear, as the match
  teardown does. The match-end close also drains the aim windows now; it drained the
  other two but not that one.
- **A tied OT round closes like a first-half end.** The still-tied exit now flushes
  and resets the DODX stats, drains the AC batches, clears the match context and logs
  `KTP_HALF_END` with `(half "OTn")` for the round that just ended. It used to leave
  the match context set through the next round's ready-up, so warmup kills were
  flushed to HLStatsX under the match id and warmup weapon events went to the AC API
  every 30 s. HLStatsX already parses `OTn` (half 2+n).
- **The match-end AC close names its match and retries once.** It has its own
  callback logging `AC_MATCH_END_OK`, `AC_MATCH_END_REFUSED` (4xx, not retried) or
  `AC_MATCH_END_FAILED` with the match id and endpoint, instead of the shared
  anonymous `AC_CURL_ERROR`. An end that was not confirmed is re-sent once, 10 s
  after `plugin_cfg` on the next map (`AC_MATCH_END_RETRY`, then
  `AC_MATCH_END_GIVEUP`). The end is sent one frame before a blocking map load, and a
  timeout there left the AC row's `ended_at` NULL. `AC_MATCH_END_SEND` gains
  `attempt=`. The API dedups ends, so a retry after a late success is harmless.

### Tests

- `tests/config_parse/test_ac_stream_boundaries.py`: the drain order at the first-half
  end, the tied OT round and the match end; the end callback and the retry task, the
  retry run through `_pawn_sim`. `test_match_boundary_epoch.py` and
  `test_ac_announce_retry.py` updated for the second `KTP_HALF_END` emitter and the
  shared drain.

## [0.10.193] - 2026-12-03

Carries the 0.10.192 TLS change, so it needs the same curl module (1.4.0-ktp).

### Fixed

- **A 2nd-half or OT ready-up that outlasts `mp_timelimit` keeps the match.** The
  changelevel hook now redirects the map change to the match map and leaves the match
  pending, as the live first-half exit already does; the restore brings the ready-up
  back with a fresh clock and the first-half (or regulation and OT) scores intact.
  Players have to `.ready` again. It used to cancel the ready-up and let the map rotate,
  and the next map load closed the match as `abandoned_pending` (or `abandoned_ot`),
  losing the halves already played. Logs `PFN_CHANGELEVEL_RELOAD_PENDING`. A
  first-half ready-up still cancels as before.
- **A regulation half cut off by a map change closes as aborted.** It fires
  `ktp_match_aborted` with reason `abandoned_regulation` instead of `ktp_match_end`
  with the first-half score, the same rule as an abandoned OT. The Discord status
  reads "MATCH ABANDONED in the 1st half" or "2nd half" with the score so far (the
  2nd-half running totals from `_ktp_h2` when they exist), and the HLStatsX status is
  `abandoned_1st_half` or `abandoned_2nd_half`. An abandoned first half was
  mislabelled "MATCH ENDED (2nd half)".

### Removed

- The two `amx_nextmap` calls (at halftime and at second-half go-live) and the
  `server_exec()` after the first. `amx_nextmap` is a cvar of `nextmap.amxx`, which
  the fleet does not load, so they only printed an unknown-command line.

### Tests

- `tests/config_parse/test_pending_timelimit_reload.py`: the changelevel hook run
  through `_pawn_sim` for a first-half, second-half and OT ready-up, plus the abandoned
  regulation exit in both halves.

---

## [0.10.192] - 2026-12-02

⚠️ **Needs KTPAmxxCurl 1.3.18-ktp or later on every instance it runs on** (1.4.0-ktp is
the build that carries it). Older modules point libcurl at a CA path Ubuntu does not
have, so with verification on every HTTPS call fails with curl code 77: the Discord
relay at once, and the AC API as soon as `ac.ini` moves to `https://`.

### Security

- **Outbound HTTPS now verifies the server certificate.** Every curl handle the plugin
  opens carries a secret (`X-Server-Secret` to the AC API, `X-Relay-Auth` to the
  Discord relay), and every one of them set `CURLOPT_SSL_VERIFYPEER 0`, so anyone on
  the path could present any certificate and read the secret. All of them now go
  through one helper, `ktp_curl_tls()`, which sets `VERIFYPEER 1` and `VERIFYHOST 2`.
  The CA bundle comes from the curl module's own default, so the plugin sets no
  `CAINFO`. Covers the eight AC calls (announce, roster report, arm, nudge read,
  match end, weapon timeline, aim geometry, weapon fire) and the five Discord calls
  (message, simple embed, raw embed, match embed create and update).
- A plain `http://` URL is unaffected: verification only applies to TLS. The AC base
  URL is still whatever each instance's `ac.ini` says.

### Tests

- `tests/config_parse/test_curl_tls.py`: every `curl_easy_init()` handle goes through
  `ktp_curl_tls()` before its perform, no source file sets `VERIFYPEER` or
  `VERIFYHOST` anywhere else, and the helper sets 1 and 2.

---

## [0.10.191] - 2026-12-02

### Fixed

- **A spectator can no longer `.ready`.** `.ready` now requires Allies or Axis (or a
  rostered player still loading after the map change). In a 2nd-half or OT ready-up a
  spectator's `.ready` used to join the match roster and count toward a side, so a half
  could go live a player short. The roster-based ready count also leaves a rostered
  player who has moved to spectator off both sides.
- **`.score` in OT round 2 and later.** The round score is now the scoreboard minus the
  grand total go-live restored, mapped to team identity, and the grand total is no
  longer double-counted. The Discord embed's OT round line uses the same helper, so it
  shows the round score in team order instead of the grand totals in side order.
- **An OT abandoned by a map change closes as aborted.** It fires `ktp_match_aborted`
  with reason `abandoned_ot` instead of `ktp_match_end` 0-0, and the Discord status
  reads "MATCH ABANDONED in OT round N" with the score so far (regulation plus the
  completed OT rounds).
- **`.setallies` / `.setaxis` are refused after halftime and in OT**, where they renamed
  the team now on the other side. Only a player on that side, or an RCON admin, may
  rename a team.
- **`.setstate` re-sends `ktp_match_side_map`** when it changes the half, so score
  observers stop crediting each side's points to the other team.
- **A start refused for an empty match id now resets the server** (the `.forcereset`
  path) before telling players to re-run the start command. It used to stay flagged
  live, refusing every start until an admin reset it.
- A hand-set `_ktp_mode` past the last OT round is clamped to the OT score array.

### Added

- **Wrong `.ktp` / `.ktpOT` passwords are rate limited:** three failures, each within 60 seconds of
  the last, put that SteamID on a 60-second cooldown (the correct password is refused during it too), and the
  first cooldown per SteamID posts one notice to the admin Discord channel.
- **`.tech` answers "Tech pause unavailable on this server, contact an admin"** when
  ReAPI reports no ReHLDS API (`is_rehlds()` false after a failed handshake), instead
  of counting down to a pause that does not freeze the server.

### Changed

- `compile.sh` builds in a per-run `mktemp -d` directory, removed on exit, instead of a
  `/tmp/ktpbuild` shared with the other plugin repos.
- `config-tests` also runs when only `ktp_matchhandler*.inc` changes, and the `log_ktp`
  buffer test now renders the Discord include's calls too.

---

## [0.10.190] - 2026-11-29

### Fixed

- **The map-change abandon's `ktp_match_aborted` now carries the abandoned match's
  type.** On the `MATCH_ABANDONED` path in `cmd_ready` the start command has already
  set `g_matchType` to the new match, so 0.10.189 sent the new match's type and
  KTPHLTVRecorder's `MATCH_WINDOW_CLOSE` line for the abandoned match read the wrong
  `match_type=`. The type now comes from `_ktp_mtyp`, which holds the pending match's
  type: it is written at that match's half end and go-live save, every clear of it
  also clears the pending flag, and the new match does not write it until its own
  proactive save later in the same go-live. If the key is empty the old behaviour
  applies.
- `fire_match_aborted()` takes an optional match type; the other three call sites
  are unchanged. The forward's signature is unchanged, so KTPHLTVRecorder needs no
  rebuild.

---

## [0.10.189] - 2026-11-28

### Fixed

- **`ktp_match_aborted` now also fires when a pending second half is abandoned by a
  map change.** Both such exits closed the match for HLStatsX and the AC API but fired
  no forward, so KTPHLTVRecorder never wrote `MATCH_WINDOW_CLOSE` and the demo window
  stayed open until the renamer's next-match-on-port bound or its 4 h abandon:
  - the `MATCH_ABANDONED` path in `cmd_ready` (a new match goes live on another map
    while the second half is pending), `reason` `abandoned`;
  - the not-live branch of `restore_match_context_from_localinfo` (the map loads as
    something other than the match map while `h2` is pending), `reason`
    `abandoned_pending`.
  Each fires right after `ktp_match_teardown_notify()` and before the match id and
  map are cleared or overwritten. Neither path fires `ktp_match_end`, so there is no
  double close. On the `cmd_ready` path `matchType` is already the new match's type,
  because the start command set it; the renamer closes on match id and port only.
- `ktp_matchhandler.inc` doc comments list the new reasons. Text only; no signature
  changed.

---

## [0.10.188] - 2026-11-25

### Added

- **`ktp_match_aborted(matchId[], map[], matchType, reason[])` forward.** Fires on
  the two match closes that fired no forward at all: a second-half `.cancel`
  (`reason` `secondhalf_cancel`) and `.forcereset` (`forcereset`). It runs right
  after `ktp_match_teardown_notify()` closes the match for HLStatsX and the AC API,
  and before the match id, map and type are cleared. It does not fire when there is
  no match id (a `.forcereset` from pre-start), and the pre-start `.cancel` branch
  still fires nothing, because no match window was ever opened there.
  Its consumer is KTPHLTVRecorder, which closes the demo window on it. Before this,
  both exits left the window open until the renamer's orphan bound or 4 h abandon.
  **Deliberately not `ktp_match_end`:** KTPAMXX `stats_logging` runs
  `ksc_on_match_end` on that forward and KTPCvarChecker listens to it too, so firing
  it here would record a cancelled match as finished. Abandon still fires
  `ktp_match_end`, unchanged.
  `matchType` is in the payload because the recorder's `MATCH_WINDOW_CLOSE` line
  carries `match_type=`, which downstream parsers require; `reason` lets a consumer
  tell the two closes apart without a second forward.
- **`ktp_matchhandler.inc`**, a public include declaring every forward this plugin
  registers (`ktp_match_start`, `ktp_match_side_map`, `ktp_half_end`,
  `ktp_match_end`, `ktp_match_aborted`). A consumer that includes it gets a compile
  error if its public handler's signature drifts. `MatchType` is the consumer's own
  tag. `tests/config_parse/test_match_aborted_forward.py` checks each declaration
  against its `CreateMultiForward` call, and pins where the new forward fires.

---

## [0.10.187] - 2026-11-21

### Added

- **AC auto-start arm for `.ktp` and `.ktpOT`.** `POST /api/ac/arm` tells the
  anti-cheat API which players are on teams for an official match about to go live,
  so a signed-in AC client can start its own session first. Body:
  `{"serverEndpoint","matchType","phase","nonce","steamIds":[...]}`, with at most 32
  ids, sent with the same `X-Server-Secret` headers as `/api/match/announce`.
  It is sent at the password accept (pre-start), on entry to every pending phase,
  every 30 s through pre-start and pending (riding the existing once-a-second HUD
  ticks), on a roster change (no sooner than 5 s after the last send), and once at
  go-live. Go-live is instant on the last `.ready`, which is why the arm starts at the
  password and not there. `phase` is `prestart`, `pending` or `live`.
  The nonce names one episode to the client. The pre-start a `.ktp` opens and the
  1st-half pending it leads into share one, so a manual stop in pre-start holds
  through ready-up; every 2nd-half and OT pending gets a fresh one.
  **Report-only:** no path touches match state or waits on the reply. A failure logs
  `AC_ARM_FAILED` (or `AC_ARM_REFUSED` for a 4xx) and the next beat tries again.
  `.scrim`, `.12man`, `.draft` and `.draftOT` never arm: they take no password, so
  anyone could arm a whole server with them. A `.testmatch` suppresses the send, like
  every other AC call.
- **Private ready-up nudge.** In an official pending phase, each on-team player the
  `/api/ac/live-sessions` read says has no AC session gets one chat line, to him
  alone: `Start your KTP AC client - this official match is about to go live.` Once
  per player per pending phase, keyed on authid. It asks only about players armed at
  least 30 s earlier in the episode (time for an auto-starting client to see the arm,
  start and report), and only on pending entry and the 30 s beat, never on a
  roster-change send, so a joiner is not read as absent before his client could
  answer, and a reconnect wave does not spend the API's per-host request budget.
  The reply carries the read's sequence number, so a reply to an older read is
  discarded. The read reuses the go-live roster
  route and its contract gate (one row per id asked, each echoing the bytes sent,
  liveness readable on every row); a reply that fails the gate nudges nobody, and a
  reply that lands after the phase moved is discarded. Each slot's authid is re-read
  before anyone is told. Nothing reaches public chat and nobody is named to anyone
  else (operator ruling 2026-11-21, which widens the 0.10.186 admin-only rule to this
  one private line).
- Log events: `AC_ARM_SEND`, `AC_ARM_OK`, `AC_ARM_REFUSED`, `AC_ARM_FAILED`,
  `AC_ARM_SKIP` (no one on teams yet, as on a 2nd-half restore before anyone has
  reconnected), `AC_NUDGE_SEND`, `AC_NUDGE_PLAYER`, `AC_NUDGE_DONE`,
  `AC_NUDGE_DISCARDED`, `AC_NUDGE_UNREADABLE`, `AC_NUDGE_FAILED`. Like `AC_ROSTER_*`,
  they land in `addons/ktpamx/logs` only.

### Deploy order

The API's `/api/ac/arm` (with its kill switch) ships first. Until it does, every send
logs `AC_ARM_REFUSED` with the API's 4xx and changes nothing. With the API's switch off the posts
are equally harmless.

### Added (test-mode build only)

- **`amx_ktp_test_13_queue_id_input <1|2> <input>`** puts the 1.3 Queue ID prompt in
  the given input state and calls `handle_13_queue_id_input()`, then prints
  `KTP_TEST_13_QUEUE_ID: ok input_state=<n> first=<s> queue_id=<s>`. The prompt is
  otherwise reachable only through a menu pick and the captain's chat, which the Tier 2
  harness has no client for, so the command-word refusal could only be asserted from
  the source. State 2 starts with an empty first entry, so the confirm branch (which
  opens a menu for the caller) is unreachable from it. `amx_ktp_test_reset` now also
  closes an open prompt and its timeout task.

  Compiled only with `KTP_TEST_MODE=1`; the release build does not contain it. It
  merged after 0.10.186 and is listed here because 0.10.187 is the first release cut
  from a tree that carries it.

---

## [0.10.186] - 2026-11-20

### Added

- **Admins now see who has no live AC session at go-live.** After the public roster
  output, each connected `ADMIN_RCON` holder gets a private chat list headed
  `No live AC session (admins only):` naming the on-team players whose row came back
  not live. It goes out per admin with `client_print(id, ...)`, through the same
  wrapping and `AC_ROSTER_MAX_LINES` cap as the public lists, so an admin receives at
  most one more capped list. With no admin connected nothing is sent. A not-live
  player is named only if his slot still holds the same authid, the same check the
  live lists already make. The public lines are unchanged, byte for byte.
- **One `AC_ROSTER_PLAYER` log line per on-team player** on every reading that passes
  the echo and currency gates:
  `event=AC_ROSTER_PLAYER match_id=<id> steamid=<id as sent> state=live|capture_blind|no_session slot=present|left|changed`.
  `state` is the API's answer for that id. `slot` says whether the player was still in
  his slot with the same authid when the reply landed, which is why a `live` player can
  be missing from the chat list. A reply that fails either gate logs no per-player line.

  Nothing downstream parses `AC_ROSTER_*`. `log_ktp` writes through `log_amx`, and the
  fleet runs `amxx_logging 1`, so these lines land in `addons/ktpamx/logs` only;
  HLStatsX never sees them. No Discord notice was added: the only admin-flavoured Discord path
  posts to the ops channel and falls back to the competitive match channel when that
  is unset, so it cannot promise an admin-only audience.

---

## [0.10.185] - 2026-11-11

### Changed

- **`KTP_MATCH_START` and `KTP_HALF_END` now carry `(event_epoch "%d")`.** HLStatsX
  stamped a half's start with its own `NOW()` when it got round to reading the line,
  while every capture stream carries the producer's `get_systime()`. Any ingest backlog
  of a second or more therefore put the go-live snapshot before the half's start, and
  the daemon rejected those rows with *found 0 event-time match intervals*. The two
  lines now carry the same clock the capture streams use, so a daemon that reads it
  can write the boundary when it happened. The go-live epoch is read before the stats
  activation, so the half's start can never fall a second after its own first events.

  The property is appended last and nothing else on either line changed, so the
  current daemon parses both exactly as before and ignores the new field. Deploy order
  does not matter: this plugin and the daemon change that reads the field are
  independent. `cmd_test_fire_match_start_log` and its `log_amx` mirror carry it too,
  so Tier 2 sees the production line.

---

## [0.10.184] - 2026-11-10

### Fixed

- **A bare command word no longer becomes a 1.3 Queue ID.** The 0.10.180 guard refused
  input only when it started with `.` or `/`, so a captain typing `confirm` without the
  dot still produced a match id like `1.3-confirm-ATL1`. That id had been used before,
  so the half was attached to an old match's interval and the stats daemon rejected
  every capture line in it. The prompt now refuses, case-insensitively, every chat
  command this plugin registers plus `yes`, `no`, `unready` and `abort`, at both the
  first entry and the confirmation. A test derives the registered commands from the
  source and fails if the refused list misses one. The confirmation prompt no longer
  contains the word "confirm".

- **`AC_ROSTER_PARSE` lost its tail on every go-live.** `log_ktp` formatted into a
  256-cell buffer and that line needed more, so `slots_authid_changed` and
  `unsendable_ids` were cut off. The slot counters now go out on their own
  `AC_ROSTER_SLOTS` line, and `log_ktp`'s buffer is 512 cells and static, so it costs
  no stack. A new test renders every `log_ktp` call at its worst case (each `%d` at
  int32 width, each `%s` at the size of the buffer passed to it, resolved through
  callers for unsized parameters) and fails if any exceeds the buffer. At 256 it
  failed on several lines besides this one.

---

## [0.10.183] - 2026-11-09

Review follow-up to 0.10.182. The first item is the one that mattered: 0.10.182 left a
false zero reachable, which is the class of wrong answer the move off the endpoint was
made to remove.

### Fixed

- **A RENAMED `active` key announced "0 of N" with no control firing.** The liveness
  counter only incremented when the key was *present* and its value unreadable, so a key
  renamed out from under us left it at zero while every row read not-live — the row count
  and the echo still agreed, the gate passed, and chat announced that nobody on teams was
  running the client. `active_missing` now has **no tag-presence precondition** and is
  **part of the echo gate** rather than only a log line, so a reply already judged
  unreadable cannot print a count. The blind flag keeps its precondition deliberately:
  that direction is benign, since a lost blind flag reads as live-not-blind rather than
  absent. The asymmetry is pinned in both directions.

- **Currency is checked BEFORE the echo gate.** The teardown reset zeroes the submitted-id
  list, so a reply in flight across a cancel failed the gate and logged a contract break
  against the API — with an empty `match_id` — on an ordinary end of match. The
  measurement line is still emitted first, so a discarded reply is not an unmeasured one.

- **The reply budget was short of its own stated worst case by the separator between
  rows.** `AC_ROSTER_ROW_LITERAL_BYTES` measures one row's own braces and keys; a reply of
  them needs a comma each, and a hand count missed every one of them. Measured: a full
  roster at the stated field widths rendered past `charsmax(g_acRosterBody)`, which the
  echo gate would have turned into no reading at all on a full server. The separator is
  now a named term, and **both** budgets are pinned by a test that RENDERS the worst case
  and compares — the request side had that evaluated test, the reply side only checked
  which symbols appeared in the define, and that is exactly where the defect was.

### Changed

- **Every array in this path is sized from the id cap rather than `MAX_PLAYERS`**, so
  raising the cap cannot overflow one with the `#assert` still passing.

- **A player who left is told apart from a different person in the same slot**
  (`slots_not_connected` / `slots_authid_changed`). Both take a live player out of the
  numerator while the denominator keeps him, so a captain reads a low count either way;
  the log now says which happened.

- **The `AC_ROSTER_REFUSED` comment no longer claims a cause it cannot establish.** An
  expired server secret, a build without the route and a rate limit all land on that
  branch; `http=` is the only thing that distinguishes them. What the compile-time bounds
  do rule out is an over-long or empty list of ids.

- **The API-cap test's docstring says it is a reminder, not a tripwire.** This suite cannot
  reach the other repo, so it asserts this plugin's own copy of the cap and cannot notice
  the API lowering its own. What makes the drift survivable is that the consequence is a
  400, reported as `AC_ROSTER_REFUSED`, rather than a wrong reading — and the source now
  says it is a copy, so the next reader does not take it for a tie.

### Known, not fixed here

- **`clientVersion` is unbounded server-side**, so the per-row budget is an assumption
  rather than a bound: one authenticated client reporting a multi-kilobyte version string
  fills the reply buffer, drops rows, and denies the reading to everyone through the echo
  gate. Detectable — `truncated=yes` sits on the mismatch line. **This plugin never parses
  `clientVersion` at all**, so clamping or omitting it on the route removes the hazard and
  a large part of the per-row budget at once. That is an API-side change.

---

## [0.10.182] - 2026-11-09

### Changed

- **The go-live anti-cheat reading now asks by PLAYER ID, not by server endpoint.** It
  moves from `GET /api/ac/server-roster?server_endpoint=…` to
  `POST /api/ac/live-sessions` with the ids of the players it is about to report on
  (route and contract in `KTPAntiCheat.Api/Endpoints/AcEndpoints.cs`), and **no part of this path reads, sends or compares an endpoint any
  more.**

  **Why the route swap is the smaller half.** The old question was *"which clients claim
  to be on endpoint X"*, answered off a field the client asserts and nothing verifies — a
  client that could not tell which server it was on adopted the newest open match
  fleet-wide and reported that endpoint as its own. One competitive go-live was told that
  nobody on a full server was running the anti-cheat while every player on it was live.
  An id-scoped question cannot be wrong about an endpoint it never consults, so the
  endpoint had to leave this side too: keeping a client-side comparison would have left
  the same defect sitting behind a correct API.

- **Rows are matched back on the exact bytes that were sent**, which is what the route's
  echo is for. Nothing here derives a canonical spelling of an account: the API folds the
  universe digit for every reader, and a second fold on this side is a second identity
  path that can disagree with it. The only plugin-side test on an id is whether it can be
  sent at all — a bot and a pending id carry no account part — and that count is reported
  as `unsendable_ids` rather than dropped silently.

- **The non-vacuity control is now the row echo rather than the endpoint echo.** The
  reading is believed only behind a usable `ttlSeconds`, a `sessions` array, **and** one
  row per submitted id with every row echoing an id that was sent. That gate is bound to
  the request that asked, where the endpoint echo was a client-asserted field reflected
  back; a reply that breaks it takes the fail-open path and logs
  `event=AC_ROSTER_ECHO_MISMATCH` instead of printing a count. A truncated reply loses
  rows, so it lands on the same gate — the short-list caveat is no longer the whole remedy
  for one.

- **`event=AC_ROSTER_NONE_MATCHED` is gone, and its removal is the point rather than
  tidying.** Under endpoint scoping, sessions present with nobody matched was the
  universe-digit identity failure returning. Under id scoping every submitted id answers,
  so a zero behind the echo gate **is** the reading — nobody on teams is running the
  client — and a fault line there would make a correct answer look like a broken call.

- **Liveness is a field now, not presence in the array**, because every submitted id comes
  back whether live or not. `"active"` is parsed with the same treatment the blind flag
  already had: both literals are matched, and a key that matches neither is counted as
  `active_unparsed`. That one fails reassuringly — a moved spelling would read as nobody
  live, which is a plausible answer rather than an obvious fault — so `event=AC_ROSTER_ACTIVE_UNPARSED`
  exists to make its zero a measurement.

- **`captureBlind: null` is a third legitimate spelling, not a moved key.** The field is
  nullable on this route and is null for every submitted id with no session — which this
  route makes the *ordinary* case — so carrying the old blind-flag control across
  unchanged would have fired `event=AC_ROSTER_BLIND_UNPARSED` on any reading where
  somebody was not running the client, reporting a wire change that did not happen.
  Liveness deliberately has no null branch: `active` is not nullable there, so a null
  would **be** the contract change its control exists to catch.

- **A 4xx is logged as a definite refusal, not as an unreachable API.** Both still fail
  open to the same chat line, so the log is the only place they can be told apart:
  `event=AC_ROSTER_REFUSED` carries the code, the roster size and the body budget. After
  the two bounds below a 4xx can only mean the route's contract moved, which is worth
  seeing rather than passing off as a dropped packet.

- **Both ways the new route can answer 400 are closed at the source, not swallowed.** An
  empty roster is decided before a request is built — `event=AC_ROSTER_NO_ROSTER`, and the
  notice is still said out loud — and the id count is bounded under the API's cap by
  `#assert` rather than clamped at run time, because a clamp would drop a player from the
  reading and then report the remainder as the whole team.

- **The request body cannot truncate at a full roster.** `g_acLiveBody` is sized from
  `AC_LIVE_BODY_MAX`, derived from the id capacity and the id cap, so the worst case fits
  by construction; the per-row headroom check stays anyway, so a size changed later fails
  loudly instead of quietly asking about fewer players than the reading claims to cover.
  `AC_ROSTER_SEND` logs `body_bytes` against `body_max`, which is the live check on that
  arithmetic.

- **The reply buffer is sized the same way.** This route answers about every id submitted
  rather than only the live ones, so a full server is the ordinary case — the size the
  endpoint-scoped read needed would now push every full-server reading onto the echo gate.

- **A slot is revalidated before anybody is named.** The ids and the slots that owned them
  are captured when the request is built, and the callback re-reads each authid and
  compares it before naming that player; slots recycle across an async boundary, and
  `is_user_connected` only proves the slot is occupied. Mismatches are reported as
  `slots_recycled`. The captured list is cleared with match identity, so a reply that
  outlives its match cannot be matched against the previous roster's players.

- **A server that cannot resolve its own address is now asked about rather than skipped.**
  The old guard refused to read the roster without an endpoint; the id-scoped question
  does not need one, so that condition is gone and coverage widens.

### Notes

- **Unchanged on purpose:** the reading is still a REPORT — nothing in this path can refuse
  a `.ready` or a go-live — the request budget and timeout are the same, it still prints
  who IS live and never who is not, and the fail-open behaviour and the roster-cache shape
  are untouched.
- **A known gap is inherited rather than worked around.** The API folds `STEAM_1:` while
  accepting the wider accepted range, so an id outside the folded range keys on itself; it
  is pinned by a test on the API side. Compensating for it here would be a third identity
  path, so this plugin does not.
- The go-live tripwire suite moves with the route: it now asserts the **absence** of any
  endpoint comparison in this path, the request bound, the echo gate, the slot
  revalidation, and that a zero reading is not flagged as a fault.

---

## [0.10.181] - 2026-11-04

### Added

- **Who has a live anti-cheat session is announced when a match goes live.** The deferred
  match-start phase now reads `GET /api/ac/server-roster` for this server's endpoint and
  prints the result to everyone: a count, the players with a live AC session, and the
  players whose session is live but capture blind. `captureBlind` is a third state, so it
  gets its own line rather than being folded into the first.

  **It prints who IS live and never who is not.** Naming a player who is not running the
  client in open chat is accusation-adjacent; the live list gives captains the same
  information and labels nobody. Absence is also not proof — the heartbeat is a 30s beat
  behind a 90s TTL, so a client started in the last minute reads as absent, and the last
  chat line says so.

  **Report only, on every path.** It cannot refuse, delay or alter a `.ready` or a go-live:
  a missing `ac.ini`, a failed `curl_easy_init`, a curl failure, a non-2xx, an unparseable
  body, a body that does not echo this endpoint, and a match that ended inside the request
  window each return after logging. A curl failure, a non-2xx and an unparseable or
  misrouted body also say so once in chat, so silence is never read as "nobody is live";
  the other three are deliberately silent in chat — an unconfigured server should not
  narrate, and the discard has nobody left to tell. No cvar, no new config key and no new
  secret — it reuses the `ac.ini` `api_base_url` / `server_secret` transport and the
  persistent `X-Server-Secret` slist.

  **The chat lists are capped.** `client_print(0, ...)` is not a broadcast — it is one
  reliable per-client usermsg per line — and a reliable overflow drops the player with
  "Reliable channel overflowed". A report that kicked somebody at go-live would be worse
  than any failure this feature is allowed to have, so each list spends at most two lines
  and counts the remainder as `(+N more)`. Two lines carry a full team; only a
  24-plus-player scrim ever sees the suffix.

  **Non-vacuity control.** An empty roster and a broken call look identical from the session
  count alone, so the reading is only believed when the body echoes the endpoint this
  server sent AND carries a usable `ttlSeconds` AND carries a `sessions` array. Those are
  three checks on one fact — that this route produced this body — not three independent
  facts, and what they rule out is a failed or misrouted call. `event=AC_ROSTER_PARSE`
  records them beside the counts, so a genuine zero (`endpoint_echo=match`, `ttl=90`,
  `objects=0`, `sessions=0`) is distinguishable from a call that never landed; sessions
  present with none resolving to a player on a team gets its own
  `event=AC_ROSTER_NONE_MATCHED` line, because that is the universe-digit identity failure
  returning rather than a compliance reading.

  Each count in that chain carries its own control, because each one has a different way of
  reading zero when it should not. `objects` is the entries walked in the array and
  `sessions` is the ids actually read, so a respelled id key on the wire leaves
  `objects=12 sessions=0` and `event=AC_ROSTER_NO_IDS` rather than a zero with every marker
  green — and `blind_unparsed` does not catch that case, since the flag parses fine in an
  object whose id does not.

  The `captureBlind` flag gets the same discipline, because it is the one marker that fails
  *reassuringly*: if the wire spelling ever moves, every player reads as not blind and the
  chat output is a clean-looking all-clear. Both literals are tested, and a session whose
  key is present while neither matches increments `blind_unparsed` on that same line plus
  an `event=AC_ROSTER_BLIND_UNPARSED`. So `blind=0` means nobody is blind only while
  `blind_unparsed=0` as well.

  **Attribution is bound to the session object, not to field order.** Each entry is parsed
  between its own braces, with a string-aware and depth-aware scan, so `captureBlind` is
  read from the object it belongs to wherever the API chooses to emit it — and neither a
  brace or an escaped quote inside the client-supplied `clientVersion` nor a nested object
  can end the window early. An earlier
  revision anchored the window on the *next* `steamId`, which would have named one player
  capture blind because his neighbour was, silently, the moment that field moved.

  Matching folds the universe digit on both sides. GoldSrc always renders `STEAM_0` while
  the client can report `STEAM_1` for the same account, which is how a heartbeating player
  was once read as not running the AC at all. An id with no account part never matches.

---

## [0.10.180] - 2026-10-24

### Fixed

- **A chat command can no longer become a 1.3 Community Queue ID.** While the 12man captain
  is entering the Queue ID, every chat line from them is captured, and the sanitizer strips
  the leading `.`. On 2026-10-24 on ATL1 the captain typed `.confirm` twice (the confirm
  prompt read "Type it again to confirm"), the Queue ID became `confirm`, and the match ran
  as `1.3-confirm-NY1`. No fixture carries that id, so the stats daemon opened no match
  interval and refused every capture line of the match: 9,187 position samples, 4,730 shots,
  1,183 life boundaries and every other stream, logged as "found 0 event-time match
  intervals". Input starting with `.` or `/` is now refused with a message and the flow keeps
  waiting (`event=13COMMUNITY_QUEUE_ID_REJECTED_COMMAND`); `.cancel`/`cancel` still cancel.
  The confirm prompt now reads "Type the same Queue ID again to confirm (not .confirm)".

---

## [0.10.179] - 2026-10-16

### Changed

- **The pre-match HUDs are no longer recorded into HLTV demos.** The pre-start, ready-up
  and 2nd-half/OT pending HUDs now go to connected humans only. `ShowSyncHudMsg(0, ...)`
  sends to every client and the HLTV proxy is a client, so the proxy recorded the lobby
  text into every demo it took — the plugin cannot detect a recording, because recording
  happens proxy-side.

  All three repeating sites are covered, not just the pre-start one. Over 585 completed
  pre-starts the pre-start phase is the short one and ready-up is several times longer,
  so a change scoped to `prestart_hud_tick` alone would have left most of the baked-in
  text in place.

  Recipients come from `get_players(..., "ch")`, which is the filter already used
  elsewhere in this plugin for "connected humans": it drops HLTV proxies and bots.
  Human spectators still receive these HUDs, and clearing at go-live still goes to
  every client, so a proxy holding a leftover pause-path HUD is still cleared.

- **The pause-path pending HUD deliberately still broadcasts.** `show_pending_hud_during_pause`,
  and the continuation HUD reached from it, keep going to the proxy. The caster's OBS feed
  (`/api/hq`) exposes `timerFrozen` and carries no pause countdown and no
  TECHNICAL/TACTICAL label, so suppressing this one would take information off the
  broadcast that nothing else supplies. `show_continuation_pending_hud_internal` is shared
  by the task tick and the pause hook, so the choice is now an explicit argument rather
  than something inferred from the hold time.

  No rate limiter was needed for it: `OnPausedHUDUpdate` already throttles its whole body
  to one update per second, so the proxy was never receiving this per server frame. The
  comment on `show_pending_hud_during_pause` claiming it "runs every frame" predated that
  throttle and has been corrected to the fact that still holds — it is driven by the pause
  hook and real time because AMXX tasks do not run during a pause.

- Not changed: the HLTV proxies' own 60-second delay (an anti-ghosting requirement, and
  proxy-side buffering that no usermsg recipient change can affect), the live-match
  TACTICAL/TECHNICAL pause HUD in `show_pause_hud_message` (same caster-feed reasoning as
  the pause path above), and the 12man Queue-ID prompt. That prompt is a `show_hudmessage`
  on a different HUD channel, and its input capture is the generic `say` hook
  (`handle_say_command` → `handle_13_queue_id_input`), which touches none of these sites.

  README was also brought back to the current version: all four of its version sites were
  still on 0.10.177, having been missed by the 0.10.178 bump.

---

## [0.10.178] - 2026-10-16

### Changed

- **The bare word `cancel` is no longer a match command.** `.cancel` and `/cancel` are
  unchanged; `say cancel` and `say_team cancel` are no longer registered.

  A player typing `cancel` in chat cancelled a live 12man. The twelve players restarted on
  the same map as `.ktp`, so the match was recorded as a league fixture, and putting it right
  meant reclassifying eight rows across four tables — `ktp_ac_match_index` stores the type as
  a string while `ktp_matches` and the team-score tables store the plugin's numeric code, so
  a partial fix would have left four tables still asserting a league fixture. The repair also
  left no record in the database that a reclassification had happened at all, which is its own
  open question.

  Nothing advertised the bare form: every match-cancel string in the plugin and the console
  help already name `.cancel`. Bare aliases remain for read-only commands such as `status`,
  where a stray chat message costs nothing.

  The 12man Queue-ID prompt still aborts on the bare word. It never went through this
  registration — the generic `say` hook captures chat while the prompt is open and
  `handle_13_queue_id_input` matches `cancel`, `abort` or `.cancel` itself. Removing the
  registration also ends a double dispatch there: with the prompt open, the word previously
  reached both the prompt's abort and `cmd_cancel`.

---

## [0.10.177] - 2026-09-29

### Fixed

- **Kills in the `.restarthalf` countdown no longer count for the match.** The restart
  reset the scoreboard and the stats, then left stats collecting through the whole
  `mp_clan_timer` countdown with the match id still set, so every kill in it landed in the
  restarted half's stats. HLStatsX's match context stayed open too, so it tagged the same
  kills with the match id. This is the countdown bug 0.10.175/0.10.176 fixed for the half
  and OT starts, on the one path they did not cover.
  - `.restarthalf` now goes live the same way a half start does, through one shared stock
    (`ktp_await_initial_roundlive`): stats pause at the trigger, go-live is the clan
    restart's `RoundState=1` (or the fallback timer if it never comes), and only then do
    stats resume and the match context and death baseline get set.
  - Right after the abandoned segment's stats are flushed (0.1s after the trigger) it also
    logs `KTP_ROUND_FREEZE`, so HLStatsX stops tagging kills. Logging it any earlier would
    leave that flush's weaponstats untagged. At
    go-live the half's `KTP_MATCH_START` is logged again with the same match id and half;
    the daemon treats a repeat as a no-op apart from reopening tagging, and `ktp_matches`
    keeps the half's original `start_time`.
  - Also fixed on the way: a restart during a round freeze no longer leaves the freeze
    watchdog armed, and the restarted half now re-baselines player deaths at go-live
    like every other half start (before this, deaths from the abandoned half skewed the
    score-save check).
  - Not changed: the `ktp_match_start` forward (HLTV keeps recording the same demo), the
    AC announce and the score restore timing. Stats from the abandoned part of the half
    are still flushed under the match id, as they were before.

---

## [0.10.176] - 2026-09-29

### Fixed

- **The `RoundState` handler never ran, so go-live waited on a fallback timer and
  freeze time was never excluded from stats.** It was hooked with `register_message`,
  which KTPAMXX does not dispatch in extension mode: the hook registered and logged
  `ROUNDSTATE_MSG_REGISTERED` on every map, and `event=ROUND_LIVE` / `event=ROUND_FREEZE`
  were never logged on any instance. It is now `register_event("RoundState", ..., "a")`,
  which runs through the same message hook dodx uses, and reads the state with
  `read_data(1)`.
  - **Behaviour change: go-live now happens on the real `RoundState=1`.** Measured on the
    local bot stack at `mp_clan_timer 10`: the clan restart sends `RoundState=0` exactly
    10.0s after the wait is armed, and the round goes live with `RoundState=1` 5.0s after
    that, so go-live moves about 4s later than 0.10.175's timer put it. A `RoundState=1`
    that arrives before the reset belongs to the warmup round and is ignored
    (`event=ROUND_LIVE_IGNORED`); on the stack one arrived 2-4s into every countdown and,
    ungated, took the match live 13s early.
  - The fallback timer stays for a signal that never comes: `mp_clan_timer + 3s` (it must
    outlast the reset), then 15s from the reset once that is seen
    (`event=ROUNDLIVE_RESET_SEEN`).
  - The fallback is re-armed from the config task (`event=ROUNDLIVE_FALLBACK_REARMED`).
    AMXX checks tasks every 0.1s and runs the due ones in slot order, so the 0.1s Phase 1
    task can run before the 0.05s config task and read the pre-config `mp_clan_timer`
    (20 on the local stack, which made the 0.10.175 fallback fire at 21s).
  - Only a `RoundState=0` that arrives no more than 1s short of `mp_clan_timer` after the
    wait is armed counts as the clan restart's reset. Warmup rounds keep winning (3/4/5) and
    resetting (0) through the countdown, and 0.10.176 as first cut took the first of those
    as the reset, so a warmup round's `RoundState=1` could still take the match live ~4s
    before the clan restart. Rejected ones log `event=ROUNDLIVE_RESET_IGNORED`. With a
    timer under a second the reset can land before the wait is armed; go-live is then left
    to the fallback, which fires inside the first round's freeze.
  - **Behaviour change: the freeze-time stats pause is active for the first time.**
    Between a round win and the next round start, DODX stats are paused and
    `KTP_ROUND_FREEZE` / `KTP_ROUND_LIVE` reach HLStatsX. Neither has ever happened in
    production before, and the current daemon does more with them than stop tagging
    freeze-time events with the match id: it **drops** `ktp_flag_state_events` rows that
    arrive during a freeze (`Flag state ignored outside live match context`), including the
    round reset's, and tags damage buffered before the freeze with no match id when it is
    flushed inside one.
  - **Deploy precondition: the KTPHLStatsX change on `ne/round-freeze-producer-context`,
    which fixes both, must be live on the daemon BEFORE this plugin reaches the fleet.**
    This plugin without it loses flag-state history and damage attribution every round.
  - A freeze pause always has a way out: `RoundState=1`, a 30s watchdog
    (`event=ROUND_FREEZE_WATCHDOG`) if that never comes, and every match teardown,
    because `ktp_match_teardown_notify` now clears it. Half 1 end, `.forcereset` and every
    map load already unpaused. The watchdog also writes `KTP_ROUND_LIVE`: HLStatsX saw the
    freeze, and once the watchdog has set the round live the late `RoundState=1` changes
    nothing, so without it the daemon stayed at `round_live=0` for the rest of the round
    (the rest of the half, on its last round). Teardown does not need one, because
    `KTP_MATCH_END` / `KTP_HALF_END` drop the daemon's match context.
  - Every `RoundState` is logged as `event=ROUNDSTATE state= ... since_arm=`, so the
    values the DLL sends, and how long after the restart the round goes live, can be read
    off a live server.

### Removed

- **`msg_TeamScore` and its `register_message`.** Dead for the same reason
  (`TEAMSCORE_H2_OBSERVE` never logged), and wrong if it had ever run: it added the
  1st-half score to game-sent 2nd-half scores, but gamerules already holds the h1 score
  from the 2nd-half restore, so the scoreboard would have shown h1 twice. Scores come
  from gamerules (`update_match_scores_from_dodx`) and the periodic save writes
  `_ktp_h1`. `g_skipTeamScoreAdjust`, which only existed for it, is gone too.

## [0.10.175] - 2026-09-29

### Fixed

- **Kills and deaths from the last seconds of the warmup countdown were counted as match
  stats.** After `mp_clan_restartround 1` the plugin pauses stats and waits for
  `RoundState=1` to mark the round live, with a fallback timer in case that signal never
  comes. The fallback was a fixed 5s, but the DoD clan restart runs `mp_clan_timer`
  seconds and every match config sets 10. So the fallback always won: `KTP_MATCH_START`, the
  stats unpause, the match context and the death baseline all landed about 5s before the
  round went live, and anything that happened in the rest of the countdown was recorded
  under the match id. On 2026-09-20 (`1789953039-NY2`) that was four warmup deaths,
  including one from teamkill damage.
  - Measured across all 24 instances: `event=ROUND_LIVE` and `event=ROUND_FREEZE` have
    never been logged, while `ROUNDLIVE_TIMEOUT` fires on nearly every match start. The
    `RoundState` hook registers but its handler does not run, so the fallback is the only
    path that activates a half.
  - The fallback now waits `mp_clan_timer` plus 1s, read from the live cvar when it is
    armed. The countdown is clamped to 0-255 (the countdown HUD message carries it in one
    byte) and the wait never drops below 2s. The margin is kept short because, with no
    round-live signal, the end of the countdown is go-live and the margin is live play
    with stats still paused.
  - `STATS_PAUSED_AWAITING_ROUNDLIVE` now logs the chosen `timeout=`.
  - The delayed score restore uses the same derivation with a 2s margin, so it stays in
    step with the cvar. At `mp_clan_timer 10` it is still 12s; `SCORE_RESTORE_SCHEDULED`
    logs the value instead of a hardcoded `12s`. For the 2nd half and OT it is now armed
    from the deferred config task after the map config runs, so it reads the
    `mp_clan_timer` that config sets rather than the one in effect when `.ready` landed.
  - The per-half `RoundState=1 timeout` warning in the AMXX log is now an ordinary line:
    it is the normal go-live path. The `event=ROUNDLIVE_TIMEOUT` plugin-log line is
    unchanged.
  - **Visible effect:** the recorded match start moves about 6s later, to the real round
    start, and nothing from the countdown counts toward match stats.
  - `tests/config_parse/test_roundlive_fallback_timing.py` pins both delays to the cvar
    and fails on the previous code.

## [0.10.174] - 2026-09-24

### Fixed

- **A lost match announce was permanent and left nothing in the log to name it.**
  `send_ac_match_announce` was one `curl_easy_perform` per half at a 3s timeout with no
  retry and no latch, and it reported through `ac_callback`, shared with every other AC
  POST. That callback logs `AC_CURL_ERROR` / `AC_HTTP_ERROR` with neither the endpoint nor
  the match id, so a dropped announce produced no `ktp_ac_match_index` row *and* no line
  anyone could correlate against it. Sessions then linked to a neighbouring match or to
  nothing, and the only evidence was months of already-corrupted linkage.
  - **Diagnostics first.** The announce now reports through its own
    `ac_announce_callback`. Every outcome — curl error, non-2xx, and success — logs
    `AC_ANNOUNCE_FAILED` / `AC_ANNOUNCE_OK` carrying `match_id=`, `endpoint=` and
    `attempt=`. The `curl_easy_init` failure path, which never reaches a callback, names
    them too.
  - **Re-announce rides the existing 30s weapon-timeline flush**, not a private backoff.
    An unconfirmed announce is re-sent on each flush until a 2xx latches it, the match id
    changes, or `AC_ANNOUNCE_MAX_ATTEMPTS` (40, ~20 minutes) is spent — which logs
    `AC_ANNOUNCE_GIVEUP`. `/api/match/announce` is an idempotent upsert
    (`ON DUPLICATE KEY UPDATE`), so a duplicate costs one row update.
  - Chosen over a short exponential backoff because the measured loss is not per-packet.
    Re-derived 2026-09-24: of 28 sessions with a server endpoint and no overlapping index
    row, 9 fall on 2026-09-14 and 7 on 2026-09-21 — 16 of 28 on two evenings. A
    three-attempt backoff expires inside an outage of that shape; a 30s carrier that runs
    for the life of the match does not.
  - The announce budget is dropped in `clear_match_id`, the funnel every teardown exit
    already routes through, so a pending id can never be re-POSTed against a later match.
    A contained `.testmatch` never arms it: the suppression return precedes every write.
  - `tests/config_parse/test_ac_announce_retry.py` pins the diagnostics and the retry
    contract from source; six mutations of the fix each fail exactly one of its tests.

### Known issue (not fixed here — needs an API-side change)

- `ended_at` is NULL on 43 of 1365 `ktp_ac_match_index` rows (re-derived 2026-09-24).
  `plugin_end` does not send the match-end, so any restart mid-match leaks one
  permanently. The plugin cannot close a row it is being unloaded out of; the fix belongs
  in the AC API (age out an unclosed row, or close it on the next announce for that
  endpoint). Unrelated to the announce loss above.

## [0.10.173] - 2026-09-13

### Fixed

- **The AC weapon-fire flush sent some players' shots twice and never sent others.** The
  flush walks the player slots from a rotating start cursor, but derived each step's slot
  from the cursor while also advancing that cursor after every emitted player. The walk
  therefore jumped: a slot could be visited twice or three times, sending that player's
  whole shot list again, and other slots were never visited. Those shots were not counted
  as truncated or dropped, so the payload's loss counters read clean.
  - Measured: `AC_WEAPON_FIRE_SEND` lines across the fleet's September logs report about
    54% of buffered shots emitted, with zero truncation, and the stored rows carry
    whole-list repeats. The shot table is a denominator, so both halves of the defect
    corrupt accuracy, and the loss half inflates it.
  - The walk now reads a start slot taken once before the loop. The cursor still ends one
    past the last emitted player, so truncation fairness is unchanged.
  - The aim-geometry flush had the same arithmetic. There it only deferred a skipped
    player's windows to a later flush (the module keeps them until read), so nothing was
    lost, but it is fixed the same way.
  - New tripwire: `AC_WEAPON_FIRE_ACCOUNTING_MISMATCH` is logged when emitted plus
    truncated shots do not equal the buffered count.
  - `tests/config_parse/test_flush_rotation.py` reads both loops out of the source and runs
    their cursor arithmetic for every start slot; it fails on the previous code.
  - Pairs with the API change that drops repeated player entries on ingest
    (`KTPAntiCheat`, `ac/weapon-fire-duplicate-players`). Either can ship alone; only this
    one recovers the lost shots.

## [0.10.172] - 2026-09-13

### Added

- **A client blocking cvar corrections cannot ready for a match** (operator ruling 2026-09-13).
  When KTPCvarChecker reports a player on a team as blocked (typically `cl_filterstuffcmd 1`:
  corrections are not taking), `.ready` is refused with a chat line naming the cvar and the fix
  (`cl_filterstuffcmd 0; <cvar> <value>`). The player is not kicked. Logged as
  `READY_REFUSED_CVAR_BLOCKED`. A hand fix clears on the checker's next query of that cvar (up to
  ~4 s priority tier, ~19 s standard), so the message says to wait a few seconds.
- **Go-live is held while a blocked player is on a team.** It is checked at the moment the last
  `.ready` would take the match live. A player who became blocked after readying is un-readied, and
  a blocked player who never readied also holds it: once enough others are ready, a player sitting
  unready on a team still plays. During a 2nd-half/OT pending phase a rostered player still on
  team 0 after the map change counts too. Every blocked player is named in chat. Logged as
  `GOLIVE_HELD_CVAR_BLOCKED` plus one `GOLIVE_BLOCKED_PLAYER` per player. Nothing happens once a
  match is live.
- **A held match can always be retried.** While held, an already-ready player's `.ready` re-checks
  go-live instead of answering "already READY", so the match starts on any ready player's next
  `.ready` once the blocked player fixes it, moves to spectator or leaves. The refusal and the hold
  share one "on a match team" test (teams 1/2, or team 0 for a rostered player in a 2nd-half/OT
  pending phase), so a spectator always releases the hold. The latch is cleared when a pending
  phase starts and on plugin load.
- **`ktp_blocked_cvar_match_types`** (default `61`): a bitmask of `1 << MatchType` choosing which
  match types refuse. The default is every type except scrim (`.ktp`, `.ktpOT`, `.draft`,
  `.draftOT`, `.12man`). That is broader than `ktp_match_competitive` (`.ktp`/`.ktpOT` only). `0`
  turns the feature off. Pubs never reach `.ready`.
- `CVAR_BLOCK_BRIDGE available=<0|1> types=<mask>` is logged once per map from `plugin_cfg`, so a
  server where the refusal is inert says so.

### Known gaps (operator decisions, not bugs)

- **Joining a team after go-live is not checked.** The ruling forbids participation; this release
  only gates readiness and go-live, because acting on a player once live was ruled out. A blocked
  player who picks a team after LIVE plays. Closing it means refusing the team pick while blocked.
- **`hud_takesshots` counts only when it is enforced.** KTPCvarChecker enforces it only while
  `ktp_match_competitive` is 1, which is set at go-live and survives the halftime map change. So a
  player blocking only `hud_takesshots` can ready for a `.ktp` first half and is refused for the
  second.
- **A fresh reconnect resets the block.** A real disconnect clears it (by contract), and the player
  is re-flagged after three wrong answers: roughly 10-18 s for a priority-tier cvar, up to ~50 s
  for a standard-tier one. A crash that gets its old slot back through the engine's slot replay
  keeps it, which errs toward blocking.
- **Spectator is assumed to be team 3.** A rostered player on team 0 during a 2nd-half/OT pending
  phase counts as on a team; if a DoD spectator ever reported 0, spectating would not release a
  hold there (fixing the cvar or leaving still would).

### Load safety

- KTPCvarChecker is optional. `ktp_cvar_get_blocked` is covered by a native filter set in
  `plugin_natives`. Without one, AMXX fails the whole plugin load when a native is unbound (checker
  absent, or older than 7.41). The filter answers only for that native, so any other missing native
  still fails the load as before.
- Before every call, the handler checks that the checker's library exists and that the plugin
  titled "KTP Cvar Checker" is running. AMXX pauses the *calling* plugin when a native's owner is
  paused or failed to load, and a checker that fails after `plugin_natives` keeps its native bound.
  With no running checker, `.ready` behaves exactly as in 0.10.170.
- `tests/config_parse/test_cvar_block_bridge.py` pins that shape: the filter, no `reqlib`, one
  guarded call site, refusal before `g_ready[id] = true`, hold before the live transition, the
  default mask derived from the enum. `config-tests` now also runs when `KTPMatchHandler.sma` changes,
  so these and the existing source-contract tests actually run on source-only PRs.

---

## [0.10.171] - 2026-09-12

### Added - shot-registration diagnostics gated by match type

`ktp_shot_detail_types`, a bitmask of `(1 << MatchType)`, default **4** =
12-mans only. Other types opt in by adding a bit rather than by editing code.

The stats plugin owns `ktp_stats_shot_detail` and defaults it to 0, but it
cannot decide when to raise it: DODX exposes `dodx_set_match_id` /
`dodx_get_match_id` and no match TYPE at all, so the policy has to live with the
plugin that knows the type.

Match-scoped state, so it follows the teardown-exit invariant rather than being
sprinkled per exit: raised in `ktp_activate_initial_roundlive_stats()`, forced
to 0 inside `ktp_match_teardown_notify()` which every teardown exit already
routes through, and forced to 0 again in `plugin_init` since extension-mode
globals live for the whole server process. Failing closed matters because a
12-man and a scrim can share a server.

Resolved via `get_cvar_pointer` rather than `server_cmd`, so a server without
the stats plugin loaded stays silent instead of spraying unknown-command noise
into every match console.

⚠️ The first implementation hooked `task_delayed_set_match_id`, which **never
executes** -- it is defined and its task id is removed in three places, but
nothing schedules it. It reads exactly like a live path. The exclusion test
passed anyway, because zero diagnostics on a competitive match is precisely what
a working 12-mans-only gate produces; only the positive case exposed it.

---

## [0.10.170] - 2026-08-30

### Fixed

- The anti-cheat match announce now sends `matchType`, so
  `ktp_ac_match_index.match_type` stops being written NULL. The API has accepted
  the field since the column was added and stores it under `COALESCE`, but no
  release ever emitted it — every row this plugin has produced was untyped, and
  the values present in the column came from a one-off log backfill rather than
  from the plugin. Re-announcing a second half cannot erase an established type.
- The match-end body carries the same field for symmetry and forward
  compatibility. It is inert today: `MatchEndRequest` has no `matchType` and
  `/api/match/end` only writes `ended_at`. The announce path is what establishes
  the type.

### Changed

- The wire vocabulary is `ktp`, `scrim`, `12man`, `draft`, `ktpot`, `draftot`,
  with `match` as the fallback — matching what the column already holds and what
  demo filenames use, so the two join. This is deliberately a second helper
  rather than a reuse of `get_match_type_key`, whose different spelling
  (`competitive`, `ktpOT`) is the `ktp_match_side_map` forward's ABI and must not
  change.
- Both anti-cheat bodies now have an explicit worst-case byte budget asserted at
  compile time. `formatex` truncates silently, so the widened format string is
  held to the buffer by `#assert` rather than by inspection.

## [0.10.169] - 2026-08-28

### Fixed

- Accepted `.testmatch` starts now silently discard all connected-player DODX
  weapon and aim state at entry and again at the final pre-live boundary. The
  test-only deferred path resets instead of emitting a warmup StatsMe flush, so
  a grenade trace that completes after the preceding match's teardown cannot be
  replayed through the producer's closed match context. Production warmup
  flushing is unchanged. Both the initial round-live signal and its safety
  timeout share one final activation boundary that silently resets test state,
  installs the new match context, then resumes DODX. Ordinary later round
  resumes bypass that reset, and the replacement match collects normally.

## [0.10.168] - 2026-08-28

### Fixed

- Test-mode match teardown now pauses DODX immediately after its final
  in-context StatsMe flush and all-bot accumulator reset. It emits
  `KTP_MATCH_END`, drains the anti-cheat tail while the native match context is
  still available, and only then clears that context. Bots that keep fighting
  between consecutive Lane B matches can no longer accumulate rows that the
  next warmup flush would emit outside the closed daemon context. Production
  teardown is unchanged. Deferred round-live/context callbacks are cancelled
  at test teardown, and the next full `.testmatch` resumes stats at its normal
  round-live boundary (or its newly scheduled safety timeout).
- The same contained teardown now clears all suppressed anti-cheat state without
  making a network request: timeline ring heads/counts/loss counters, the full
  weapon-fire batch/roster/cache, per-player aim windows, fairness cursors,
  baseline identity, and payload scratch state. Consecutive bot matches cannot
  inherit AC samples or loss metadata from the match that just ended; production
  AC tail sends and their report-before-reset semantics are unchanged.

## [0.10.167] - 2026-08-26

### Fixed

- Test-mode match teardown now resets weapon-stat accumulators for Lane B's bot
  roster immediately after flushing. Production teardown continues to reset
  connected human players only. This prevents a completed all-bot `.testmatch`
  from replaying its StatsMe rows when the next test match starts.
## [0.10.168] - 2026-08-27

### Changed

#### A kick or a ban no longer arms the auto tech-pause

0.10.167 added the disconnect classifier and deliberately left it log-only, with
the open question stated in its own changelog entry: *"Which kinds should be
exempt is a ruleset question, not a code one, and this log is the evidence for
answering it."* The ruling came back **kicked and banned, and nothing else**.
This is that answer.

Both kinds mean the server removed the player. The team that lost them did not
abandon anything, so arming a 30-second countdown and then charging their tech
budget for the pause was penalising them for an admin action. `unknown`, `quit`,
`timeout` and `dropped` are unchanged and still arm — an ordinary rage-quit is
exactly what the auto tech-pause exists to cover, and widening the exemption past
these two would start forgiving real abandons.

**This can change a match outcome, in one direction only: it can leave a team
with tech budget it would previously have spent.** Budget is finite per match
(default 300s per team, carried across halftime), so a kick that previously cost
a team a pause no longer does. It cannot cause a pause that would not have
happened before, and it cannot deduct budget that would not have been deducted.

The skip is logged rather than silent, as `AUTO_TECH_PAUSE_SKIPPED` carrying the
same `player`/`steamid`/`team`/`kind`/`reason` fields as `DISCONNECT_DETECTED` —
an exemption nobody can see is indistinguishable from the auto-pause being broken.
It is also **announced in game**, because the server log is not visible to the team
that just went a man down: they are live, no countdown is coming, and silence reads
to them as the auto-pause having failed. The announcement names the player and the
kind and points at `.tech` for a sub. This replaces the `ADDITIONAL_DISCONNECT`
announcement in the one case where a kick lands during another player's countdown —
deliberately, since "additional disconnect, countdown already active" describes a
pause that is not going to be armed for this player.

⚠️ **The skip log inherits the surrounding budget gate**, so a kick for a team whose
tech budget is already exhausted logs nothing at all. Behaviour is right (nothing
would have armed either way), but do not read a missing `AUTO_TECH_PAUSE_SKIPPED`
as the exemption having failed to fire.

Scope notes for whoever reads this next:
- The exemption sits inside the existing auto-DC gate, so the modes that already
  never auto-DC (scrim, 12-man) are unaffected.
- The classifier tests ban before kick, so *"Kicked and banned"* reports `banned`;
  both are exempt, so the ordering does not matter here.
- `reason[]` is still only read behind `dropped` — every `drop=false` call site
  passes an unterminated zero-length array.
- No forward signature changed, so **KTPHLTVRecorder needs no rebuild**.

### Fixed

#### A second disconnector during an active countdown lost their rejoin snapshot

`on_client_left()`'s countdown-already-active branch (a player leaves while the
auto tech-pause countdown is already running for someone else) returned early
after logging and announcing. `save_player_score(id)` sits at the very end of
the function, so that `return` skipped it — no rejoin snapshot, only for
whichever teammate disconnected second.

The branch now falls through instead of returning. `save_player_score(id)` is
already called unconditionally on every other path out of `on_client_left` —
including the kicked/banned exemption arm directly above, which never
returned in the first place — so falling through here reaches no state that
wasn't already reachable; it just gives this arm the same treatment as every
other disconnect.

No change to when the countdown arms, what it logs, or the auto tech-pause
itself — only to whether the second disconnector's frags, deaths and score are
captured for their own eventual rejoin.

**Match outcomes**: no effect. Team score comes from the game DLL via DODX, not
from this snapshot; this only restores a disconnecting player's own per-player
stats on reconnect.

## [0.10.167] - 2026-08-18

Removes the overtime break subsystem, which never had a start path, and gives the
auto-disconnect log the engine's own reason for the disconnect.

### Removed

#### The overtime break subsystem

`g_otBreakActive` was assigned `false` at three sites and `true` at none;
`g_taskOtBreakVoteId` was passed to `task_exists()` and `remove_task()` but never
to `set_task()`. The entry functions that would have armed it (`trigger_overtime`,
`task_check_ot_break_votes`, `start_ot_break`, `task_ot_break_tick`) were deleted
in 0.10.90 once OT became changelevel-based, and nothing replaced them. 0.10.143
then made `.otbreak` answer honestly, but left the scaffolding standing.

Everything downstream of that flag was therefore unreachable: `end_ot_break()`,
`start_overtime_round()`, `save_ot_context()` (a full parallel localinfo writer
that would have competed with `save_ot_state_to_localinfo()` had it ever run),
`cmd_ot_extend()`, the break branches of `cmd_ot_skip()`, the OT branch of
`cmd_extend_pause()`, the four break globals, and the two task ids. All removed.

`.otbreak` and `.skip` stay registered and now share one handler that says breaks
are not supported. Unregistering them would send the text to public chat as a
say, which is worse than an honest refusal. The `.ext` command keeps its normal
pause-extension behaviour; it no longer has a dead OT branch in front of it.

Deleting `save_ot_context()` orphaned two serialization helpers.
`generate_ot_scores_string()` is gone: it wrote `_ktp_ots` with no cap at all,
while the surviving writer in `save_ot_state_to_localinfo()` cuts at the last
complete round boundary and warns, because the engine rejects a localinfo value
at or past `MAX_KV_LEN` outright and a rejected write silently keeps the old
value. `append_ot_score()` went with it. `format_ot_state()` was kept and the
inline `formatex` in `save_ot_state_to_localinfo()` now routes through it, so the
`_ktp_otst` format cannot drift from `parse_ot_state()`.

### Changed

#### Auto-DC now records why the player left

`client_disconnected` was declared as `(id)`, discarding the `drop` and `message`
arguments the forward supplies. `message` is the reason string from the engine's
own `SV_DropClient` call site, which is the only thing that distinguishes a
deliberate leave (`Client sent 'drop'`) from a lost connection (`Timed out`,
`Reliable channel overflowed`, the Steam cases) from an admin action (`Kicked`,
`Kicked and banned`, `Added to banned list`). `drop` is false when the client
left without going through `SV_DropClient`, which is not evidence either way.

`DISCONNECT_DETECTED` and `ADDITIONAL_DISCONNECT` now carry `kind=` (one of
`kicked`, `banned`, `quit`, `timeout`, `dropped`, `unknown`) and the flattened
reason string. Steam's reasons are multi-line and `log_ktp` writes one line per
event, so the raw text is stripped of newlines, tabs and single quotes first.
Classification runs on the raw reason, before that stripping, because
`Client sent 'drop'` is matched on its quotes. Ban is tested ahead of kick so the
`banid`-with-kick reason reports the stronger fact, and both ban anchors are the
full phrases rather than the substring `ban`, which a filename in a `Bad file`
reason could otherwise trip. `reason=` is last in both lines: `log_ktp` truncates
at its buffer, and a lost tail must cost the reason rather than a fixed marker.

The reason is only read when `drop` is true. Every other forward site hands the
plugin a zero-length array with **no terminator**, so scanning it would read
uninitialized AMX heap and log it — on exactly the crash-reconnect path this
feature exists to catch.

**Behaviour is unchanged**: auto-DC still fires for every kind, including an admin
kick pausing the kicked player's own team. Which kinds should be exempt is a
ruleset question, not a code one, and this log is the evidence for answering it.

---

## [0.10.166] - 2026-08-17

Overtime attribution and overtime Discord output. The two headline bugs surface
only in OT, which is why they survived this long — but two of the items below
reach regulation play, the common trigger being `.forcereset` followed by a new
`.ktp`.

### Fixed

#### The Phase-2 roster snapshot filed players by a hardcoded 2nd-half swap

`capture_roster_snapshot()` derived team identity from `g_currentHalf == 2`. In
overtime `g_currentHalf` is `OT_HALF_BASE + round` (101, 102, …), so that test is
never true and the snapshot fell through to `teamId = side` — the unswapped
mapping. Odd OT rounds were right by coincidence, because team 1 starts as
Allies; even rounds were inverted.

The blast radius was narrow but real. Anyone who typed `.ready` was already in
the roster via the correctly-keyed write in `cmd_ready`, and
`add_to_match_roster` refuses a SteamID already present in either roster, so
returning players were a no-op. What was left was a player **new** to the roster
on an even OT round — a substitute, or someone who connected after round 1's
snapshot. They were filed on the wrong team, and that propagated to the Discord
rosters and to anti-cheat attribution.

The snapshot now takes the side from `team1_current_side()`, the same helper the
ready counts, half-captain tracking and `cmd_ready` roster write already use.
It is passed in as a parameter because this include is pulled in before the
helper is defined.

The side filter moved with it, and that part is not cosmetic:
`get_players(…, "ch")` includes spectators, whose side is 0 or 3. The guard now
tests `side` directly, because a bare `(side == team1Side) ? 1 : 2` would file
every spectator on team 2.

That filter also fixes a regulation-play bug the old code had. In 1st half and OT
the old `teamId = side` left spectators as 0 or 3 and the guard rejected them —
but in 2nd half the swap `(side == 1) ? 2 : 1` mapped **both** side 0 and side 3
to **1**, so every spectator and unassigned player present at 2nd-half go-live
was silently added to the roster as team 1.

#### A fresh `.ktpOT` produced no Discord output at all

The go-live dispatch tested `g_inOvertime` first and only reached
`send_match_embed_create()` through `g_currentHalf == 1`. A match started
directly with `.ktpOT` or `.draftOT` is in overtime from its first go-live, so it
only ever called `send_match_embed_update()` — which returns immediately on an
empty `g_discordMatchMsgId`, logging `DISCORD_EDIT_SKIP reason=no_msg_id`. No
embed was ever created, so every later update for that match hit the same guard:
the match reported nothing, start to finish. `save_first_half_roster()` never ran
either, since the create path is its only caller.

The dispatch now keys on whether an embed exists rather than on the period, and
`send_match_embed_create()` takes the status string so OT round 1 does not
announce itself as "1st Half".

It also takes the side team 1 currently occupies. Create used to run only at 1st
half, where team 1 is Allies, so it could build its two roster fields from sides
1 and 2 and label them with the team names. Now that it can run at a 2nd half or
an even OT round — whenever an earlier create failed to capture a message id —
that assumption would print each team's players under the other team's name.

#### A fresh match could edit the previous match's embed

Keying on the message id exposes an existing hole. `g_discordMatchMsgId` is
cleared in `end_match_cleanup()`, so a match abandoned without it leaves
`LOCALINFO_DISCORD_MSG` populated, and `restore_match_context_from_localinfo()`
repopulates the global on the next map load. Under the old period-keyed dispatch
that was harmless at 1st-half go-live, which always created; under an id-keyed
one it would edit the dead match's embed instead.

Both fresh-match entry points now clear the embed identity, alongside the roster
and score resets they already did for the same reason: the 1st-half seed block
and the explicit-OT init block. The clear lives in one stock,
`clear_discord_match_identity()`, which `end_match_cleanup()` also calls in place
of the two hand-rolled global assignments it used to carry.

#### The embed-create callback could stamp a message id onto a different match

`discord_embed_callback` wrote `g_discordMatchMsgId` and its localinfo key with
no check that the match it was created for is still the current one. A create
issued at go-live whose response landed after a `.cancel`, `.forcereset` or
abandoned half would stamp the dead match's id onto whatever came next, and
`end_match_cleanup`'s clear cannot help because it already ran. The request now
stamps the match id and the callback drops the write on a mismatch, logging
`DISCORD_MSG_ID_DISCARDED reason=match_changed`. Pre-existing, but the fresh-OT
path above adds a second way to reach it.

---

## [0.10.165] - 2026-08-15

P3 cleanup cut. No new behaviour; every item removes a way the plugin could act
on state that no longer describes the server it is running on.

### Fixed

#### Admin confirm latches could execute on the next map without a confirmation

`.forcereset` and `.restarthalf` both take a second command inside a 10-second
window. The window was `(now - armedAt) < 10.0` with no lower bound, and neither
latch was cleared in `plugin_init()`. Gametime restarts at ~1.0 on every map
(`SV_SpawnServer` sets `g_psv.time = 1.0`), so a latch armed late on map A left
`now - armedAt` deeply negative on map B — which passes `< 10.0`. One `.forcereset`
typed after the map change would then wipe match state with the confirmation step
skipped entirely. Both latches now carry `now >= armedAt` and are cleared in
`plugin_init()`, matching the guards `.setstate` already had.

#### `.tech` could freeze the server inside the changelevel window

A `.tech` typed a few seconds before timelimit expiry ran its pre-pause countdown
straight into the map change and called `execute_pause()` there. `execute_pause()`
now refuses during intermission, and the pre-pause countdown aborts with a chat
line instead of pausing. The refusal lives in `execute_pause()` because the auto-DC
countdown reaches it by the same route.

`g_isPaused` is also cleared in `plugin_init()` now. The engine unpauses on every
map load (`SV_SpawnServer`), but the Pawn flag is a plugin global and outlived the
map change, so it could latch `true` into the next map and make `.tech` refuse
"already paused" on a server that was not. The per-pause session fields
`cmd_tech_pause` arms *before* its countdown — `g_isTechPause`, `g_pauseOwnerTeam`,
`g_pauseStartTime`, `g_techPauseStartTime`, `g_techPauseFrozenTime` — are cleared
with it, since an aborted countdown leaves them set with no pause behind them.
`g_techBudget` is deliberately not in that list: it is match state, restored from
localinfo on the continuation path.

The auto-DC countdown had to be taught the same thing rather than left to discover
it at `execute_pause()`. Its grace window is 30 seconds long and timelimit can
expire inside it, so the arming site's intermission check is not enough: on expiry
the tick logged `AUTO_TECH_PAUSE`, armed the tech-pause fields and posted the
Discord embed, then called an `execute_pause()` that now refuses — a live
man-advantage window carrying a paused record, with the disconnect state left armed
and no retry. Both countdowns now abort during intermission through `clear_pause_session_state()`
rather than dropping their own few fields — `cmd_tech_pause` arms the tech-pause
flags and the budget clock *before* its pre-pause countdown, so an inline abort
would leave a tech pause armed with nothing behind it. That stock deliberately does
not touch `g_techBudget` or `g_pauseCountTeam`, so nothing is charged or refunded.

#### The owner-timeout auto-unpause request is removed

`setup_auto_unpause_request()` armed `set_task` for 300s at the start of every tech
pause — and tasks do not run while the server is paused, so it never fired once.
Its HUD ticker decremented a counter no HUD read. The behaviour it advertised has
always come from budget expiry instead. Removed rather than ported into
`OnPausedHUDUpdate`: reviving it would auto-request an unpause after 5 minutes in
LAN mode, where expiry is deliberately disabled. `ktp_unpause_autorequest_secs` is
gone with it.

#### Match-context teardown owns the roster and captain keys

`clear_localinfo_match_context()` left `_ktp_caps` and the chunked
`_ktp_r1_N`/`_ktp_r2_N` roster keys behind; only `.cancel` and `.forcereset` cleared
them, each with its own two-line copy. Folded into the one stock, so the map-load
teardown exits clear them too. Inert today — every halftime save rewrites the whole
roster key range including the empty slots — but a partial save would have left a
dead match's players readable.

#### `clear_pause_session_state()` owns `g_pauseStartTime`

It was zeroed at one call site only. Nothing misbehaved — the readers are reached
only while the engine is genuinely paused, most via a `g_isPaused` test and
`show_pending_hud_during_pause()` by being callable only from the
`OnPausedHUDUpdate` ReAPI hook — but there is now one owner instead of two.

#### The map-load restore's empty and unknown-mode exits reset in-memory state

Both returned without touching the Pawn globals, so a match that lost its localinfo
context left `g_matchLive` / `g_secondHalfPending` / `g_matchMap` / the half scores
set for the next go-live to read. Same defect class as the `h2_pending_abandoned`
exit fixed in 0.10.162, reached through a different door; both exits now route
through `reset_match_state_after_finalize()`.

#### `.restarthalf`'s overtime refusal is reachable again

Since OT rounds carry `g_currentHalf = OT_HALF_BASE + round`, the generic
"2nd half only" check answered first and the OT-specific message never showed. The
OT check now runs first.

### Verified, not changed

**MH-03 (weapon-timeline flush task duplicates on every map change) does not
reproduce.** In extension mode `KTPAMX_ReloadPlugins()` calls `g_tasksMngr.clear()`
before it fires `FF_PluginInit` (`KTPAMXX/amxmodx/meta_api.cpp`, clear then the
forward), so no task survives a map change and the re-arm in `plugin_init()` is what
keeps the flush alive rather than what duplicates it. The finding assumed
Metamod-mode semantics. The idle-hint task in `plugin_init()` is unpaired for the
same reason and is equally correct.

---

## [0.10.164] - 2026-08-15

### Fixed

#### An OT round is no longer a first half

`g_currentHalf` carried three meanings in two values: `1` meant "regulation
first half" *and* "any OT round". Every site that needed to tell them apart had
to remember `g_inOvertime` as well, and the ones that forgot wrote
regulation-shaped state while an OT round was live. The remaining sites share
one cause, so they are fixed by removing the overload rather than by adding a
guard to each — grep `g_currentHalf ==` to see that no bare `== 1` can now mean
an OT round.

**OT round N is now `OT_HALF_BASE + N`** — the encoding `ktp_match_start`
already publishes to KTPHLTVRecorder and the tier-2 witness contract already
documents. Both writers move:

- the OT continuation branch, which set `1` "for OT round detection in
  `handle_map_change`" — a function deleted two cuts ago;
- the fresh-match branch, which a `.ktpOT` / `.draftOT` reaches with
  `g_inOvertime` already set (EXPLICIT_OT_INIT clears `g_secondHalfPending`
  first), and which labelled OT round 1 "1st half".

What that fixes at the reader sites:

| site | was | now |
|---|---|---|
| `msg_TeamScore` | every OT flag cap overwrote `_ktp_h1` with the OT scoreboard | regulation halves only |
| periodic score save | same, every 120s | same |
| proactive context save | ran the 2nd-half save during OT | runs the OT save |

`_ktp_h1` is the regulation half-1 record: `finalize_abandoned_match` reports it
in the "MATCH ENDED (2nd half)" embed and the 2nd-half restore seeds the
scoreboard from it. Nothing read it for OT — an abandoned OT reports `_ktp_reg`
— so OT deliberately persists no running score of its own.

The map-config tech-budget reseed *depended* on the overload to reach OT round
1, so it now branches on `g_inOvertime` explicitly. Behaviour unchanged: fresh
budgets reseed, restored ones never refill.

#### An OT round abandoned mid-round restored as a 2nd half

At every OT go-live the proactive save ran
`save_match_context_for_second_half()`, stamping `_ktp_mode = "h2"` over the
round's own `"otN"`. The next map load then read "h2": wrong finalize branch,
"MATCH ENDED (2nd half)" instead of "MATCH ENDED (OTn)", and regulation totals
reported as half-1 scores. A fresh `.ktpOT` had no OT context persisted at all
until its first round ended — so an abandoned round 1 was unrecoverable as OT.

OT go-live now writes the OT shape. `save_ot_state_for_next_round()` is
`save_ot_state_to_localinfo()`, called from go-live as well as the round
handover; both persist the context for the round *about to be played*, so the
content is the same either way.

### Changed

- `save_ot_localinfo_shared()` folded into `save_ot_state_to_localinfo()`. With
  one caller the split can only reintroduce the half-updated OT save that lost
  the Discord message/channel IDs on every round past the first in 0.10.143.
- `save_ot_state_for_first_round()` **deleted** (dead since it was written). It
  hardcoded `"ot1"` and wrote regulation half-1 scores; the tied-regulation-to-OT
  path it was built for was replaced by explicit `.ktpOT` / `.draftOT`, which a
  tie now points at rather than triggering.
- `ktp_match_start`'s `half` argument reads `g_currentHalf` directly instead of
  re-deriving `100 + g_otRound`. Same values on the wire.
- `.forcereset` reports the period through one OT-aware formatter, so an OT
  round shows as `ot2` rather than the raw code. The log token keeps its
  `live_` prefix and stays greppable.
- **A tech pause spent in OT now survives a crash.** `save_state_to_localinfo()`
  wrote `_ktp_state`, but the OT restore takes its budgets from `_ktp_otst` and
  ignores `_ktp_state` entirely — so an OT deduction was persisted to a key
  nothing read, and a crash handed the team back time it had already spent. The
  comment at the deduct site had claimed this was covered since 0.10.118. Both
  deduct paths call the one function, so the branch lives there rather than at
  each call site; it is cheap only because this cut created a single OT save.
- `end_match_cleanup()` now clears the in-memory Discord message/channel IDs
  alongside their localinfo keys. They are Pawn globals, so they outlived the
  map change: a later match edited the finished match's embed, and the OT save
  would have persisted that dead id under the new match's context.

### Known limitations

Found while fixing the above, left deliberately — none is a regression, and each
wants its own verification:

- A fresh `.ktpOT` / `.draftOT` never runs `send_match_embed_create()`, so
  round 1 has no embed to edit. The abandoned-OT teardown, forward and log line
  now all fire correctly for it; only the Discord embed cannot.
- `capture_roster_snapshot()` keys on `g_currentHalf == 2` rather than
  `team1_current_side()`, so it inverts team identity on OT rounds where team 1
  starts as Axis. Same defect class, a `== 2` site rather than a `== 1` one.
- `.restarthalf`'s OT-specific refusal is unreachable — the `!= 2` half check
  short-circuits first, so a live OT round gets the generic "2nd half only"
  message. Cosmetic; the command is refused either way.

---

## [0.10.163] - 2026-08-14

### Fixed

#### The weapon-switch ring was sized from an estimate, not from the traffic

The 64-entry switch ring came from a sizing comment that guessed switches ran
"30-60 in 30s". Fleet telemetry from the plugin's own `AC_WEAPON_TIMELINE_SEND`
counters does not agree with that guess: the ring had been running at its cap
rather than absorbing the interval, so arriving switches were discarded. Sizes
below are taken from the measured distribution instead.

This is not uniform thinning. A weapon switch is a *state transition*, so the
consumer resolves the equipped weapon to the most recent switch it can see; every
lost switch leaves that answer stale until the next retained one. The loss
corrupts weapon **attribution**, not accuracy — no accuracy figure is computed
from this stream.

**Sizes, from the measured distribution rather than from an estimate:**

| ring | was | now | basis |
|---|---|---|---|
| switches | 64 | **512** | comfortably above the measured worst case |
| hits | 128 | **48** | well above the measured peak — and that peak is a *true* max, since the hit ring never dropped |
| fires | 384 | 384 | unchanged — the fire ring never dropped either |

Hits are the donor for the switch growth, and could only become the donor after
the decoupling below. Data segment 790,764 → 1,027,004 bytes.

#### `FIRE_BUFFER_SIZE` no longer derives from the hit buffer

It was `WEAPON_HIT_BUFFER_SIZE * 3`, which made the **shot denominator** a side
effect of hit-buffer tuning: harvesting memory from the over-provisioned hit
buffer would have silently rescaled the fire ring and `FIRE_JSON_BUF_SIZE` with
it, inflating accuracy on the consumer side with nothing in the diff to show for
it. Now an independent constant at the same value, so the change is
behaviour-neutral and exists only to make the resize above safe.

#### Overflow now discards the oldest switch, not the newest

The ring kept the oldest 64 and threw away each arriving event — the worst
available policy for attribution, because the resulting gap propagates *forward*:
the consumer stays on a stale weapon for the rest of the interval and into the
next one. Dropping the oldest instead confines the loss to events already behind
the gap and preserves the most recent transitions, which are the ones that decide
what is equipped now.

Implemented as a true ring (head index + count), so the overflow path stays O(1)
inside a per-event game forward. All three buffer-reset sites now route through
one `timeline_buffers_drain()` stock; resetting the count without the head would
have read the next interval from a stale offset.

#### Switch loss is now visible outside the game-server log

`dropped_sw` existed only in the `AC_WEAPON_TIMELINE_SEND` line, so a stored
interval that lost switches to overflow was indistinguishable downstream from one
where nobody switched. The batch now carries `droppedSwitches`,
`truncatedSwitches`, `droppedHits` and `truncatedHits`, matching what the
weapon-fire batch already reports. Unknown members are ignored by the ingest, so
this ships safely ahead of the column that stores it.

### Changed

#### The timeline payload buffer is derived, not a literal

Ring size and payload size are one decision — a ring the JSON cannot carry merely
converts `dropped_*` into `trunc_*`. `TL_JSON_BUF_SIZE` and the headroom reserve
are now computed from the ring sizes and per-row widths (`TL_*` constants),
replacing a 14336 literal and a hand-picked 256-byte reserve. Row widths use the
storage bounds the code enforces rather than values seen in practice, and were
checked against the emitted format strings.

The reserve mattered more than it looks: the guard tests `pos < headroom` *before*
writing a row, so the buffer must absorb a whole row after that test **and** still
close the JSON. Widening the tail against an unchanged reserve would have cut the
closing brace mid-token — which the ingest rejects for every player in the batch,
while the log still reports nothing shed. Same trap already documented for
`AIM_ROW_MAX` and `FIRE_TAIL_BYTES`.

A worst-case batch is a full ring of each stream, which stays inside the API's
5000-entry cap with room to spare.

---

## [0.10.162] - 2026-08-14

### Fixed

#### The map-load restore exits now share one post-finalize reset

`finalize_abandoned_match`, `finalize_completed_second_half` and the
`h2_pending_abandoned` branch each close a match **without** running
`end_match_cleanup`, and each carried its own partial reset. They now route through
one stock, `reset_match_state_after_finalize()`.

Two leaks came out of that:

- `ktp_match_competitive` is an **engine** cvar, so it survives a changelevel.
  `finalize_completed_second_half` was the exit that did not clear the in-memory
  state to go with it, so a completed match could leave the plugin holding half
  state that the next go-live on the next map reads as a continuation.
- The `h2_pending_abandoned` reset cleared `g_firstHalfScore[0]` and `[1]`. The
  array is indexed **[1] = team 1, [2] = team 2** — index 0 is unused — so team 2's
  first-half score survived a reset that was meant to clear it. Latent rather than
  field-visible: every reader of `g_firstHalfScore[2]` is preceded by a write (the
  h2 restore re-parses it from localinfo, and every fresh go-live passes through
  `reset_match_scores()`). Fixed because the next reader added need not be.

#### A continuation half with no match id is refused instead of played

`abandoned_pending` clears `g_matchId` but the half state is plugin-global, and
extension mode never reloads plugins across a changelevel. Returning to the match
map re-entered the 2nd-half go-live with an empty id, and every log line for that
half carried `match_id=` empty. `hlstats.pl`'s `getProperties` reads straight past an
empty quoted field into the next one, so the phantom id `") (map "dod_harrington`
spread across 13 tables / 721 rows from a single Philly LAN half.

The shared reset above closes the state half. The go-live now also refuses the
continuation outright when `g_matchId` is empty (`CONTINUATION_REFUSED`), announces
it, clears the dead match's localinfo score keys, and starts a fresh match — the half
still gets played, under an id that exists. The score keys matter because the
deferred Phase-2 save rewrites match *identity* but not scores, so without the clear
an abandon of the fresh match would report the dead one's half-1 score under the new
id.

#### Discord embed descriptions rendered a literal `\n`

Pawn's control character is `^`, so the four multi-line admin embed descriptions
carried a backslash and an `n`, which the JSON escaper then escaped as `\\n` and
Discord rendered verbatim. They are the only `\n` sequences in the plugin; every
other multi-line string already used `^n`.

#### `.forcereset` and the cancellation notices go to the ops Discord channel

`execute_force_reset` sets `g_matchType = MATCH_TYPE_COMPETITIVE` while clearing
state and only *then* sends its embed, so channel routing by match type put every
force reset in the `.ktp` match channel. Moving the send earlier is not the fix — it
would route a 12man or draft force reset into *that* match's channel.

New `send_discord_admin_embed()` forces `discord_channel_id_default`, which the
config loader already parses and which falls back to the competitive channel when
unset. Applied to **Server Force Reset**, **Match Cancelled**, **Match Setup
Cancelled** and **2nd Half Restarted**. `Match State Set` still routes by match type
— `.setstate` happens inside a live match.

Operators who want these separated must set `discord_channel_id_default` in each
server's `discord.ini`; without it the behaviour is unchanged.

#### Dead `<:ktp:…>` emoji replaced

Four admin embeds carried an emoji ID that no longer resolves. All four now use
`<:KTP:1002382703020212245>`.

### Changed

#### `save_ot_state_for_first_round` / `_for_next_round` share their common half

The two saves were ~80% identical, and the copy that drifted is what lost the Discord
message and channel IDs on every OT round past the first (0.10.143) — the embed could
not be edited for the rest of the OT. Every key both saves have in common now lives
in `save_ot_localinfo_shared()`, so a key added there reaches every OT round; each
caller keeps only its own specifics (round mode, the OT-scores string vs. the
1st-half scores). `MATCH_TYPE` was missing from the first-round save — the restore
reads it — and is now covered by the shared stock.

#### `say` and `say_team` share one handler

`cmd_say_team_hook` was a ~73-line verbatim copy of `cmd_say_hook` differing only in
the pause-relay `teamOnly` flag. That copy is what dropped lowercase `.ktpot` on CHI2
(2026-04-26): the prefix check was added to one hook and not the other, so the
`TIE_DETECTED` recovery path was unreachable from team chat. Both publics now call
`handle_say_command(id, bool:teamOnly)`.

---

## [0.10.161] - 2026-08-13

### Changed

#### Overtime half length is now `ktp_ot_timelimit`, default 10 minutes (was a hardcoded 5)

Ruleset §1.10 moves OT halves from 5 to 10 minutes (S10 ballot item 3). The old value
appeared eight times — three executable, five in comments — and the non-clock copies
are the ones that would have rotted silently:

| Site | Was | Now |
|---|---|---|
| `mp_timelimit` in `task_apply_match_config_and_start` | `5` | `ktp_ot_timelimit_mins()` |
| `log_ktp("event=OT_TIMELIMIT duration=…")` | hardcoded `5` | the value actually applied |
| `announce_all("5-minute overtime round …")` | hardcoded `5` | the value actually applied |
| 5 comments reading "5-min rounds" | `5` | named the cvar, per half |

Had only the `mp_timelimit` literal been changed, the log would have reported
`duration=5` for every OT half while the clock ran 10, and the announce would have told
both teams "5-minute" mid-match, on screen, while the server ran 10. The five comments
are the copies a grep for the *new* symbol never finds.

**Why a cvar and not a new literal.** Changing OT length is otherwise a version bump,
a review, a 24-instance wave and a nightly restart to activate. As a cvar it is a
`dodserver.cfg` line, which matters here because the balloted value was ambiguous
enough to need operator disambiguation — the next such change should not cost a wave.

**Why it is not cached in `ktp_sync_config_from_cvars()`.** `ktp_tech_budget_seconds`
needs its re-seed guard because it seeds `g_techBudget[]`, a consumable copy made
*before* the map config runs — so a map config changing the cvar leaves the seed stale,
and refilling it mid-match is itself a bug. OT length has neither property: it is read
and consumed straight into `mp_timelimit` at the point of use, holds no derived state,
and is not consumable. Caching it would manufacture exactly the hazard the guard exists
to undo. Bounds are `1..60`; out-of-range logs `OT_TIMELIMIT_INVALID` and falls back to
10, because `mp_timelimit 0` means *no limit* — an OT half that never ends.

**Set it at server-config level only.** The go-live announce reads the cvar ~0.05s
before `exec_map_config()` and the clock reads it after, so a *map* config setting
`ktp_ot_timelimit` would make the chat line and the real clock disagree. §1.10 is one
league-wide value, so per-map OT length is a misconfiguration rather than a feature;
resolving it once pre-config was rejected because that reintroduces the read-before-
map-config shape the tech-budget re-seed guard exists to repair.

Terminology tightened while here: one `g_otRound` is one OT **half**, not a two-half
overtime. §1.10 is "two additional halves of N minutes each", so this clock is per half
and OT total is 2 × `ktp_ot_timelimit`. The announce does not fire on an explicit
`.ktpOT`/`.draftOT` round 1 (pre-existing: that path falls through to the first-half
branch), so it covers OT rounds 2+ and the tie-continuation path, not every OT half.

Tech-pause budget deliberately unchanged — one variable per ruleset change.

---

## [0.10.160] - 2026-08-11

### Added

#### Shot geometry attached to the weapon-fire batch (tier 2.3 consumer)

Joins the DODX `dodx_get_shot_geom` sensor to the 2.2 shot transport added in
0.10.159 directly below — both cuts ship together, neither pre-dates the other.
Inside `dod_client_weapon_fire`, for hitscan firearm ids only, the handler reads
the shot's captured geometry and — when the read returns 1 — widens that shot's row
from 3 ints to 9: `[weaponId, tsMs, firedAtUtc, err_udeg, range_units,
tgt_angvel_mdps, sight_gap_ms, hitgroup, trace_start_units]`. The API accepts
exactly the two widths and asserts the order on ingest.

Correctness properties, in priority order:

- **A 0-return is NULL forever.** The per-shot `hasGeom` flag starts false, is
  set only by this dispatch's own read, and is written into the ring
  unconditionally — a recycled ring slot cannot leak a previous interval's
  sample. Grenade/rocket/melee/custom ids are never queried at all.
- **A sample violating its own contract is demoted, not repaired**: `[2]`/`[3]`
  must be -1 together, the four magnitudes non-negative. Violations count in
  `geom_rejected` (a module-bug tripwire), and the shot ships 3-wide.
- **The read precedes the capacity checks** — it is destructive and belongs to
  this dispatch; consuming it for a shot that is then dropped loses data
  (counted) rather than leaving a stash a later dispatch could mispair with.
- **Byte budget re-derived, not hand-counted**: per-field digit widths are named
  constants (`FIRE_D_*`), summed into `FIRE_GEOM_EXTRA_BYTES`; the buffer sizes
  on the all-9-wide worst case and the per-row headroom guard uses the same
  constants plus the per-roster-entry geometry count, so guard and buffer cannot
  drift apart.

---

## [0.10.159] - 2026-08-11

### Added

#### Weapon-fire batch — the miss denominator (tier 2.2 transport)

Buffers every `dod_client_weapon_fire` dispatch and POSTs it to
`/api/match/weapon-fire-batch` on the weapon-timeline cadence. This is the
denominator the hits stream never had: `client_damage` only ever sees shots that
connected, so accuracy was not computable from it alone. Every actuation the
forward reports is shipped, grenades and rockets included; the consumer filters
by weapon id.

**Transport only.** Same rule as the aim-geometry batch — this repo is public, so
what the counts mean is decided in the private consumer. No threshold, no ratio.

Correctness properties:

- **Rows carry a roster index, never a slot.** A slot is not an identity, so the
  authid is captured at fire time into a per-batch roster and the slot is never
  read again. A mid-interval substitute gets a fresh roster entry and the previous
  occupant's shots keep their own name. The cache is re-verified against the
  authid on every shot rather than trusted, and is invalidated in
  `client_putinserver` (before the bot/HLTV skip — the invalidation is about the
  slot, not the player), in `on_client_left`, and at `plugin_init`.
- **`plugin_init` unmaps the slot cache but deliberately does NOT reset the ring.**
  Extension-mode globals persist across a map change, so a compile-time zero would
  alias every slot to roster entry 0 — but shots buffered before a halftime
  changelevel keep their captured identity and still owe the next flush.
- **The loss counters ride IN the payload**, unlike the siblings' log-only
  counters. An undercounted denominator against a fully-recorded hit stream
  inflates accuracy — the accusing direction — so the API must be able to see that
  an interval was lossy without reading game-server logs.
- **No synthetic-id fallback.** A shot outside a match must not borrow or invent a
  match id: a wrong denominator deflates that match's accuracy for real players.
  Discard, and clear the counters.
- **Truncation is fair and counted.** A rotating start cursor means a full payload
  sheds a different player each interval rather than always the same one, and the
  shed path counts what it dropped instead of breaking silently.
- The ring is drained at match end before the id is cleared, so the tail of the
  deciding round is not lost.

**No module drain on this path.** Unlike the aim-geometry batch — which calls
`dodx_reset_aim_stats` while building its payload, before the POST is issued — the
shot ring lives entirely in the plugin. `fire_batch_reset()` runs after
`curl_easy_perform`, and `CURLOPT_COPYPOSTFIELDS` copies the buffer immediately,
so reusing it on the next flush cannot race an in-flight request. A failed or
timed-out POST therefore loses exactly that one interval and cannot corrupt the
next.

## [Unreleased — partially shipped, see note]

Repo hygiene only — no plugin code change, so this carried no version bump of its
own. It is filed below released sections because it is not wholly unreleased: the
build-script commits are ancestors of the 0.10.159/0.10.160 cut and therefore shipped
inside it, while the `compile.bat` removal and its doc line live only on `main` and
have never been in a fleet build. Reconcile when `main` and the shipped line merge.

### Added

#### 0.10.161 - match-type lifecycle metadata

- Add the numeric KTPMatchHandler match type to every production and test-mode
  `KTP_MATCH_START` marker. HLStatsX persists this fail-closed classification
  so scheduled retention can expire scrim/12man analytics without selecting
  official, KTP OT, draft, or draft OT matches.

#### 0.10.160 - direct 6v6 `.testmatch` production-path driving

- Drive the production `.ktp`, `.confirm`, and `.ready` handlers directly for
  fake clients.  Lane B's ReHLDS topology does not route fake-client
  `engclient_cmd("say")` calls through the registered chat handlers.
- Fix the contained test shape at 6v6; `.testmatch` now creates exactly 12 bots.

#### 0.10.159 - bot-backed `.testmatch` for Lane B

- A `KTP_TEST_MODE`-only `.testmatch` / `amx_ktp_testmatch` entry point fills a
  disposable LAN server with bots, then makes those bots issue the real `.ktp`,
  `.confirm`, and `.ready` chat commands. It therefore shares the production
  match state machine instead of maintaining a second copy that can drift.
- The command is fail-closed: it additionally requires
  `ktp_testmatch_enabled 1`, `sv_lan 1`, an idle server, and no human clients.
  Match IDs end in `-TEST`; Discord and anti-cheat HTTP sinks are suppressed in
  code for the complete test-match lifetime.

### Removed

#### Six ad-hoc ops scripts that hardcoded fleet SSH credentials

`check_atl27019_players.py`, `deploy_atl5_baseline.py`, `deploy_spike_atl27019.py`,
`restart_atl5_for_baseline.py`, `rollback_spike_atl27019.py` and
`tail_atl5_baseline.py` each embedded a `dodserver` username, a real fleet IP and a
plaintext password, passed straight to `ssh.connect()` — in a public repo. The
password was the pre-2026-05-31 value; it no longer authenticates on the host the
scripts targeted, so this is cleanup rather than an active exposure, but the commits
remain public and the username/IP pairing is still reconnaissance. The scripts were
one-off May 2026 spike-investigation tooling and that work has since shipped.

#### Requirements section contradicted itself on ReAPI

ReAPI was listed under **Required**, annotated *"optional but recommended"*, and
listed again under **Optional** as "plugin works without it" — three claims about
one dependency in seven lines. It is hard-required: `rh_set_server_pause()` is
called unguarded at two sites with zero `_reapi_included` fallbacks, so the
plugin will not compile without ReAPI and a binary built with it will not load if
the module is absent.

Also corrected in the same block: the platform line said "AMX Mod X 1.9+ / KTP
AMX 2.0+", but `ktp_discord` and `ktp_version_reporter` are unconditional
includes and stock AMXX has neither — KTPAMXX only. KTPAmxxCurl added as required
(`ktp_discord.inc:110` includes `<curl>` unconditionally); what's actually
optional is Discord *configuration*, not the module.

Install step 2 offered `addons/amxmodx/plugins/` as an alternative tree. Removed
for the same reason.

#### Undocumented admin commands added to the command reference

A full diff of `register_clcmd` registrations against the README found three
commands with no entry:

- `.restarthalf` / `.h2restart` (+ `ktp_restarthalf`) — restarts the 2nd half to
  0-0. Destructive, ADMIN_RCON, confirm-twice-in-10s.
- `.forcereset` (+ `ktp_forcereset`) — clears all match state. Same gating. It
  existed in the README only as a historical changelog bullet, so an admin
  scanning the command reference for a recovery tool found nothing.
- `.override_ready_limits` — toggles the ready-count go-live requirement. Gated
  by a **SteamID allowlist** (`OVERRIDE_ADMIN_SIDS`), not an admin flag, which is
  worth stating explicitly: an ADMIN_RCON admin who isn't listed cannot use it.

Permission enforcement was verified correct in all three; these were purely
documentation gaps.

#### Stale tracked plugin binary

`KTPMatchHandler.amxx` sat in the repo root at **0.9.2**, last touched 2025-12-21,
while source is 0.10.147 — seven months and dozens of versions behind. Build output
belongs in the gitignored `compiled/` dir; this was a leftover from before that
convention. Removed, with a `/*.amxx` rule so it cannot come back.

#### Discord per-match-type channels were undocumented — and the fallback is not what it looks like

`discord.ini` is parsed for four channel keys the config reference never
mentioned: `discord_channel_id_default`, `_12man`, `_scrim`, `_draft`. Both the
README and `documents/discord.ini.example` listed only the three original keys.

The routing is asymmetric and that asymmetry is the operator-relevant part.
`discord_channel_id` is the *competitive* channel — `.ktp`/`.ktpOT` post there.
12man, scrim and draft have **no fallback**: leave one unset and that match type
posts nowhere, silently, with no error. Only `discord_channel_id_default`
(non-match context — `.forcereset`, cancellations) falls back to
`discord_channel_id`. Documented in both places.

#### `ktp_pause` documented as "same as `.pause`" while `.pause` is disabled

The equivalence was true until v0.10.35 disabled tactical pauses, then silently
inverted. `.pause`/`.tac` route through `handle_pause_request`, which hard-denies
and logs `TACTICAL_PAUSE_DENIED`; `ktp_pause` routes to `cmd_rcon_pause`, which
calls `trigger_pause_countdown()` directly and never sees that gate. So
`ktp_pause` is not the console equivalent of a dead command — it is the only
working tactical pause on the server, and the README said the opposite.

Related, in the Pause Flow diagram: the flow opened with "Player types .pause",
naming the disabled command as the entry point. Now `.tech`.

#### Commands and cvars missing from the reference sections

- `.ktpOT` / `.draftOT` were absent from Match Control and from the Quick
  Reference Card despite being first-class match types. Added to both, with a
  note that the lowercase `.ktpot`/`.draftot` forms are registered on purpose
  (a 2026-04-26 CHI2 incident had the lowercase form silently dropped).
- `.otbreak`, `.skip` (new Overtime block) and `.whoneedsready` existed only in
  historical changelog prose.
- `ktp_match_competitive` (default 0) and `ktp_ac_baseline_mode` (default 0)
  were missing from a section titled "All CVARs". The first is a cross-plugin
  contract KTPCvarChecker reads to pick its enforcement tier, not an operator
  knob — worth saying so. `ktp_test_skip_ready_count` stays out: it is inside
  `#if defined KTP_TEST_MODE` and does not exist in production builds.
- Every cvar the README already listed was verified against its
  `register_cvar` default. No documented-but-nonexistent cvar, and no wrong
  default.

#### Smaller corrections

- Three README version sites (Current Version, Quick Reference banner, footer)
  still read 0.10.145 while the header, source and CHANGELOG agreed on 0.10.147
  — the 0.10.146 and 0.10.147 bumps each touched only the header. All four now
  agree, and the repo `CLAUDE.md` checklist now names all four so the next bump
  doesn't repeat it.
- Install step 1 was a bare `amxxpc` invocation; `compile.sh` is the supported
  path and the one that generates the build-info include `amx_ktp_versions`
  reports from.
- `.ext` was stated flatly as a feature 200 lines before the README disclosed
  that `ktp_pause_max_extensions` defaults to 0 and hides it. The default is now
  noted at the feature.
- `## [0.10.133]` was dated 2026-05-23, out of order between two 05-22 entries.
  Git dates the release 2026-05-22; corrected.

### Added

- `.gitignore` rule for `scripts/*.py`. Ad-hoc paramiko tooling has reached this repo
  with live credentials twice; ignoring the whole class is the control that catches it
  by default. `tests/` is unaffected, and a vetted script can still be added with
  `git add -f`.

---

## [0.10.158] - 2026-08-10

### Fixed
- **The game server was emitting every `weaponstats` line twice, putting ~21% duplicate rows into
  `hlstats_Events_Statsme` — the table the PUBLIC stats site reads — and inflating kills by 35%.**

  `dodx_flush_all_stats()` does not reset. It only fires the `dod_stats_flush` forward, and the
  emitter reads through `get_user_wstats`, which is read-only (`reset_user_wstats` is a separate
  native). So a second emission with no reset between re-logs byte-identical lines: same shots, hits,
  damage, same second. Measured: 66,804 duplicated groups of 254,539, and in a single game log 58 of
  145 `weaponstats` lines were exact duplicates.

  **Two emitters make this reachable more often than the flush sites suggest.** `stats_logging.sma`
  logs from the `dod_stats_flush` forward *and* from `client_disconnected`, so a match-end flush
  followed by players leaving at map change re-emits everything a second time.

  Two of the five flush sites already paired flush with a reset (`task_restarthalf_stats`,
  `task_deferred_stats`); `handle_first_half_end` and `ktp_match_teardown_notify` did not. This
  completes that convention rather than inventing one — which is also why the duplicate was
  intermittent instead of universal.

  ⚠️ **Uses `reset_user_wstats` per player, deliberately NOT `dodx_reset_all_stats()`.** Both clear
  `weapons[]` identically, but the all-players native *also* zeroes `g_observedDeaths` for every slot —
  and the score-persistence SAVE gate compares `dodx_get_observed_deaths` against pdata
  `dodx_get_user_deaths` and refuses any **negative** drift. Zeroing only the observed side leaves
  pdata holding real deaths, so every `on_client_left` between halftime and the next go-live
  re-baseline would have its score refused and its slot cleared — breaking the mid-match-rejoin
  feature that gate exists to protect, as a side effect of fixing an unrelated bug. Verified against
  the gate at `save_player_score` before choosing the granularity.

  **Warmup separation is unaffected and slightly improved.** Match start already ran flush → reset →
  set-match-id, which is the boundary that keeps warmup out of `.ktp` match stats. After this change
  the halftime and post-match emissions correctly carry only *new* activity, untagged, instead of
  re-reporting the previous half's totals under a different tag.

  📌 Historical rows are untouched. Anything reading that table still needs
  `match_id IS NOT NULL` + `MIN(id)` per `(eventTime, serverId, playerId, weapon)` — validated against
  `hlstats_Events_Frags` at ratio 0.9947 — until a cleanup runs.

  📌 The trap remains armed for a future sixth caller: `flush` still sounds like drain-and-clear. A
  `bool:reset` parameter on the native would encode the pairing in the API, but that costs a DODX
  module wave — worth riding on one that is shipping anyway.

---

## [0.10.157] - 2026-08-10

### Fixed
- **`abandoned_pending` left in-memory half state behind, so a half could run with an empty match id.**
  The localinfo side was already symmetric — `clear_localinfo_match_context()` drops
  `LOCALINFO_H1_SCORES` with the rest — but `g_secondHalfPending`, `g_firstHalfScore[]` and
  `g_matchMap` were not reset on that exit while `g_matchId` was. Extension mode never reloads plugins
  across a changelevel, so returning to the match map re-entered the second-half go-live branch with
  an id that had just been cleared.

  **Confirmed production damage, not a hypothetical.** Philly 2026-08-02, match
  `1785715972-KTP1`: abandoned while pending between halves at 20:53:19, half 2 started anyway at
  21:01:33, and every line carried `match_id=` empty. It was provably the same match — `half1=138-22`
  plus `half2=48-204` sums exactly to the reported `186-226`. Downstream, `hlstats.pl`'s
  `getProperties` parses `(matchid "")` by slurping past the *empty* quote pair to the next one,
  producing the literal id `") (map "dod_harrington`, which spread across 13 tables / 721 rows and
  presented as a 101st match.

  Two halves to the fix, because either alone leaves the hole open:
  - Reset the in-memory second-half state on that exit, mirroring `finalize_abandoned_match`.
  - **Refuse to announce a half with no match id** rather than logging an empty one. An empty id does
    not read as absent to the parser — it reads as a *different, valid-looking* id, which is why a
    half running unattributed is worse than one that refuses to start.

  The refusal is applied at **both** production emitters of `KTP_MATCH_START` —
  `task_roundlive_match_context` and `task_delayed_match_start_log`. Guarding only one would leave the
  hole open on whichever path happened to run; the timeout fallback delegates to the first, so it
  inherits it. The third emitter is `cmd_test_fire_match_start_log`, which exists to exercise the emit
  and is deliberately left unguarded.

### Notes
- **The companion finding — abandoned matches leaving `ktp_match_competitive` set — was already
  fixed.** Re-verified at source before writing anything: `clear_competitive_match_flags()` exists as
  the shared stock the backlog asks for, and all six exits call it (`end_match_cleanup`,
  `finalize_abandoned_match`, `finalize_completed_second_half`, `h2_pending_abandoned`,
  `cancel_after_h1`, `forcereset`). No change needed; the backlog entry was stale.

---

### Review fixes (`ktp-code-review`, 2026-08-10 — these cuts were NOT-APPROVED on first pass)
- **The payload buffer truncated at 11-12 players, silently, always dropping the same one.** 4 KB was
  sized from an arithmetic error: a full 6v6 costs ~3.8 KB against a 3.3 KB break threshold, so the
  highest-indexed player was shed every interval for the whole match while DODX's retained set
  churned underneath him — one player per 6v6 permanently unmeasured. Buffer sized against the real
  per-player cost at the loop's own `MAX_PLAYERS` bound, **the scan start now rotates** so a full
  payload sheds a different player each time, and the shed count is logged
  (`AC_AIM_GEOMETRY_TRUNCATED`) instead of `break`ing in silence.
- **The empty-match-id refusal now covers the path that actually leaks.** 0.10.157 guarded the two
  `KTP_MATCH_START` log emitters — but `task_deferred_discord_fwd` runs at **T+0.2 s, before both of
  them**, and fires the `ktp_match_start` forward (KTPHLTVRecorder's demo-glob contract), the Discord
  embed, and the half-1 context save that writes the id back to localinfo. Guarding only the log
  sites left every one of those running with an empty id, which is how the phantom id reached 13
  tables. **The refusal is also announced in chat now**: a silent abort repeats the exact failure
  mode — a half nobody noticed was unattributed.

### Second review pass (`ktp-code-review`, 2026-08-10)
- **Payload buffer re-derived for `KEEP_WINDOWS` 8 → 16** (16384 → 24576). The cost is a ~131-byte
  per-player header plus `KEEP_WINDOWS × ~34` bytes at `MAX_PLAYERS`, so raising the module's
  retention raises this linearly — re-derive it there, never guess from a roster size. The comment now
  carries the arithmetic so the next change to `KEEP_WINDOWS` cannot silently reintroduce truncation.
- **The rotation's load-bearing invariant is now named in the code.** The cursor is only correct
  because truncation is *monotone* — once the headroom test trips it cannot untrip, since the shed
  path does not advance `pos` — which is what makes "one past the last emitted" the same slot as "the
  first one shed". Anything that gives a shed player bytes (a stub row, say) silently breaks the
  fairness rotation without breaking anything visible.

### Third review pass (`ktp-code-review`, 2026-08-10)
- **The headroom guard is derived from `KEEP_WINDOWS` instead of being a bare literal.** The buffer
  was re-derived when retention went 8→16; the `768` guard beside it was not, leaving **67 bytes** of
  margin against a practical-worst row. Its failure mode is worse than the truncation it prevents: a
  row cut mid-token is **malformed JSON**, so the API rejects the payload for *every* player, silently,
  while the log still reports `truncated=0` because nothing was shed. `AIM_ROW_MAX` now follows
  `AIM_KEEP_WINDOWS` automatically.

### Fourth review pass (`ktp-code-review`, 2026-08-10)
- **Module/plugin retention mismatch is now an observable event.** `AIM_KEEP_WINDOWS` must match
  DODX's `KTPAim::KEEP_WINDOWS`, and nothing enforced that across two repositories. If the module ever
  retained more than the plugin budgeted, the row would exceed `AIM_ROW_MAX` and the payload would
  malform **silently, with `truncated=0`**. The loop now bounds on the plugin's own budget and logs
  `AC_AIM_KEEP_MISMATCH` once per boot, using data it already had.

## [0.10.156] - 2026-08-10

### Added
- **Aim-geometry batch upload (`POST /api/match/aim-geometry-batch`).** Drains the per-usercmd aim and
  ground-contact sampling that DODX 2.7.27 accumulates, on the existing weapon-timeline flush cadence.

  **Requires DODX 2.7.27 or later** — it calls `dodx_get_aim_stats`, `dodx_get_aim_window` and
  `dodx_reset_aim_stats`, which do not exist before it. Deploy the module first, or this plugin loads
  without its natives.

  **Shape only, no judgement**, here or in DODX. Both layers are public repositories, so a threshold
  in either is a published threshold and a reader can sit just outside it. What the numbers mean is
  decided server-side, where the reasoning is not readable.

  Details worth keeping:
  - **Fires from the existing flush task, not a new timer.** A second timer would drift against the
    first and make two payloads describing the same interval disagree about its bounds.
  - **No synthetic-match-id fallback**, unlike the weapon timeline. Baseline mode exists to capture
    spray patterns on demand; aim geometry outside a match is warmup noise that would dilute the
    distribution this feeds. Outside a match the accumulators are drained and discarded.
  - **Counters reset regardless of HTTP outcome**, matching the sibling batch. DODX's storage is
    fixed-size and evicts by smallest residual, so a retry recovers nothing and *would* re-send
    windows the API already stored.
  - **Integers end to end** — durations in ms, slopes in milli-deg/s, residuals in micro-deg. A float
    round-trip through Pawn and then JSON is where a comparison silently shifts; micro-degrees because
    the interesting range is fractions of a degree.
  - Players with nothing observed are skipped rather than emitted empty; on a quiet server empty rows
    would be most of the payload.

---

## [0.10.155] - 2026-08-09

### Fixed
- `finalize_completed_second_half` no longer guards its competitive-flag clear on
  `!g_inOvertime`. The guard's stated reason — that this function can trigger
  overtime — is false: `g_inOvertime` is set only at the localinfo restore and in
  `EXPLICIT_OT_INIT`, neither reachable from here, and the sole caller sits inside
  the `isSecondHalf` branch. So the guard could only ever fire on a **stale** flag,
  suppressing exactly the cvar-leak clear it was added to perform.
- `g_inOvertime` and `g_otRound` are now reset in `plugin_init()` alongside
  `g_otScoreBase`. Plugin globals live for the whole server process, not per map,
  and 0.10.154 promoted `g_otRound` to a correctness discriminator for the
  map-config budget reseed — a stale value silently disables it. No live path
  reaches either stale today (every exit that clears `_ktp_mode` clears
  `g_inOvertime`, and restore re-derives both), so this is the latch rule applied
  before it costs something, not a bug fix.

### Changed
- The budget-mirror comment cited `save_ot_context()`, which is **dead code** —
  reachable only through the OT-break subsystem, whose `g_otBreakActive` is never
  set true and whose vote task is never scheduled. The live persister of
  `g_otTechBudget[]` is `save_ot_state_for_next_round()`, and it is also what
  writes the `"0,0,<side>"` record the seed guard must not refill. The mirror is
  still required; the comment now names the function that actually runs.
- Restored `finalize_abandoned_match`'s doc comment, orphaned above
  `clear_competitive_match_flags` when the stock was introduced.
- Removed the same falsehood at the three remaining sites in this call graph: a
  dead `if (g_inOvertime) { ... return; }` branch in the restore path, the
  "Can trigger overtime if scores are tied" function header, and an "(unless OT
  triggered)" note. All three are unreachable by the same argument that justified
  removing the guard, and the stale header sat three lines above the corrected
  comment — leaving it is what would regenerate the guard on the next pass.

## [0.10.154] - 2026-08-09

### Fixed
- The map-config tech-budget reseed still excluded explicit-OT round 1. 0.10.153
  compensated the Phase-0 seed block for that case but left the identical
  `!g_inOvertime` gate at `task_apply_match_config_and_start` uncompensated — the
  same defect class, at the sibling site. Round 1's budget is genuinely fresh
  (`EXPLICIT_OT_INIT` seeds it from the same pre-config cache this block exists to
  correct), so the gate is now `!g_inOvertime || g_otRound <= 1`, and the reseed
  mirrors into `g_otTechBudget[]` — `save_ot_context()` persists that array, not
  `g_techBudget[]`, so round 2 would otherwise inherit the pre-config value.
  Latent: no map config on the fleet sets `ktp_tech_budget_seconds`.
- The OT budget guard could refill a legitimately exhausted budget. 0.10.153
  replaced an emptiness test with `g_otTechBudget[1] <= 0 && [2] <= 0`, but
  `"0,0,<side>"` is exactly what `save_ot_context()` writes when both teams have
  spent everything — so the next OT round silently refilled both to full,
  violating the invariant stated three lines away. `parse_ot_state()` now returns
  its field count and the guard fires on `< 3`, which still catches `""` and a
  corrupt `"abc"` without touching a real `0,0`.

### Changed
- `end_match_cleanup`, `.cancel`-after-H1 and `.forcereset` now route through
  `clear_competitive_match_flags()` instead of clearing the engine cvar inline.
  All six teardown exits go through one function, so `g_otScoreBase` is cleared on
  every one of them — previously three exits cleared the cvar and not the base,
  while a comment claimed the stock ran "wherever a match closes".

## [0.10.153] - 2026-08-09

### Fixed

#### Review fixes on the 0.10.151 OT cluster — including a regression 0.10.151 introduced

`ktp-code-review` returned **NOT-APPROVED** on 0.10.151. It was right.

**The `!g_inOvertime` gate was over-broad and silently dropped two things from explicit-OT
round 1.** `EXPLICIT_OT_INIT` sets `g_inOvertime` in the *same frame*, ~250 lines before the
1st-half seed block, so that block's new gate skipped round 1 as well. 0.10.151 compensated for
one of the block's three effects (the budget seed) and dropped the other two: a stale roster
pins players to the previous match's team identity — `add_to_match_roster` refuses a SteamID
already in either roster and the Phase-2 snapshot cannot repair it — and stale scores survive,
because `update_match_scores_from_dodx` keeps its cached value when gamerules is unavailable.
Both calls now run in `EXPLICIT_OT_INIT`.

**The round-underflow clamp was silent.** It guards a mid-round score reset, but it can also
hide a failed restore: the base is what go-live *intended*, while the write happens 12s later in
`task_delayed_score_restore`, which can abort. A swallowed round leaves the totals tied, so OT
simply runs another round — up to `MAX_OT_ROUNDS`. It now logs `OT_ROUND_SCORE_UNDERFLOW`.

**The OT-budget guard tested the wrong thing, on a false premise.** 0.10.151 claimed the seed
covered "OT reached from a tied regulation match" — **there is no such path**: a tie logs
`TIE_DETECTED triggering_ot=false` and requires an explicit `.ktpOT`/`.draftOT`.
`save_ot_state_for_first_round()` has no callers because that design was *replaced*, not because
a writer was forgotten. The guard is kept as defence-in-depth but now tests the **parsed**
budget rather than an empty buffer — a corrupt `"abc"` is non-empty and would have passed the
old emptiness check while still parsing to zero.

`g_otScoreBase[]` now clears in `clear_competitive_match_flags()`, which the match-close exits
funnel through, rather than relying on the producer re-initialising it.

README version bumped at all four sites — the repo's own `CLAUDE.md` names this as the recurring
miss on 0.10.146 and 0.10.147.

## [0.10.152] - 2026-08-09

### Fixed

#### Abandoned matches left `ktp_match_competitive` set

`ktp_match_competitive` is an **engine cvar**, so it survives a changelevel. Three restore-path
exits reset the match state flags but not the cvar — `finalize_abandoned_match`,
`finalize_completed_second_half`, and the `h2_pending_abandoned` branch — while
`end_match_cleanup`, `.cancel` and `.forcereset` all did. After an abandoned official match,
KTPCvarChecker therefore kept enforcing competitive rules on pub play until the next go-live or a
manual `.forcereset`.

All three now route through one `clear_competitive_match_flags()` stock rather than three copies,
the same reasoning as the teardown stock — three hand-rolled copies is how the exits diverged in
the first place. It logs `COMPETITIVE_FLAG_CLEARED` only when the flag was actually set.

⚠️ The `finalize_completed_second_half` call is guarded on `!g_inOvertime`: that function can
**trigger** overtime, and an OT round is still the same competitive match — clearing there would
drop enforcement mid-match.

`g_matchType` is deliberately not reset: the enum has no NONE sentinel (it starts at
COMPETITIVE = 0) and the next match start sets it. The engine cvar is the part that outlives the
match.

## [0.10.151] - 2026-08-09

### Fixed

#### The OT correctness cluster — three coupled bugs, one fix

Reachable in **every multi-round overtime**. They had to be fixed together: fixing the first
alone makes the second strictly worse.

**1. OT go-live re-ran the 1st-half seed block.** An OT round sets `g_currentHalf = 1` so
`handle_map_change` can detect it, which also satisfied the new-match gate. Every OT round
therefore refilled the tech budget it had just restored, called `reset_match_scores()` — which
re-derives team1/team2 names from *current sides*, so **round 3+ announced the wrong team as
winner** — and wiped the roster, which Phase 2 then re-captured inverted on Axis-start rounds.
Numeric attribution keys on `g_otTeam1StartsAs` and stayed correct throughout; every
human-facing label did not. Both the Phase-0 seed block and the map-config budget reseed are
now gated on `!g_inOvertime`.

**2. The OT tech budget was never seeded — masked by bug 1.** With bug 1 fixed, an OT round
would have opened at **zero budget**, denying `.tech` in the pending window, which is exactly
when someone who dropped on the map change needs it. Two entry points needed seeding, not one:
`EXPLICIT_OT_INIT` for `.ktpOT`/`.draftOT`, and the localinfo restore path for OT reached from
a tied regulation match — the latter had **no seed at all**, because
`save_ot_state_for_first_round()` has zero callers and never wrote the state key. A missing
`_ktp_otst` now seeds a fresh budget and logs `OT_BUDGET_SEED`.

**3. OT round scores double-counted from round 2.** Round end read the scoreboard as *this
round's* score, but go-live deliberately restores it to grand totals, so `g_otScores[]`
compounded. Every announcement, embed, `.score`, `MATCH_END_OT` and `_ktp_ots` value was
inflated. **The winner was provably unaffected** — diffs telescope and rounds only continue at
diff 0 — which is why it survived: tied rounds are usually 0-0, so the first 1-1 round is what
exposes it. Go-live now records the per-side base it restored (`g_otScoreBase[]`) and round end
subtracts it, clamped at 0 so a mid-round score reset cannot go negative.

`g_otScoreBase[]` is cleared in `plugin_init()` alongside the other latches — extension-mode
globals live for the whole process, so a stale base would under-report the next match's first
OT round.

## [0.10.150] - 2026-08-04

Makes `.setstate` reachable from the Tier-2 integration harness. `.setstate`
shipped in 0.10.148 and has never been executed by an automated test: it is
chat-only, and the harness has no connected-client capability (DoD ships no bot
AI, so `addbot` yields a slot with nobody in it). It was the sole unexecuted
path in the 0.10.149 build.

### Added

#### `amx_ktp_test_setstate` — test-mode RCON driver for `.setstate`

`<half> <allies> <axis> <h1team1> <h1team2>`, `ADMIN_RCON`, compiled out of the
production binary by `#if defined KTP_TEST_MODE` like every other
`amx_ktp_test_*` command.

It skips two things: splitting a chat string into tokens, and the
retype-within-10s confirmation window. Everything else runs the production
path, including `execute_setstate()` and its deferred Discord embed.

**What that leaves uncovered, stated plainly:** the confirmation window is not
only an interactive affordance. It also carries the slot-recycle identity guard
that re-checks the requesting admin's authid before executing — the
async-boundary rule that exists because a slot index is not an identity. That
guard, the re-arm-on-changed-values branch, and the negative-gametime-delta
check remain unexercised by any test. "`.setstate` is now covered" is true of
its state machine and its arithmetic, and not true of its confirmation
security.

Reject reasons are emitted as names (`gate=overtime`, `scores=negative_h2`)
rather than enum ordinals, reusing the vocabulary already present in the
`SETSTATE_REJECTED` log lines, so tests assert on meaning and an enum that grows
later does not silently re-point an assertion.

### Changed

#### `.setstate` preconditions extracted into three shared stocks

`setstate_parse_token()` (digits only, 0..999 — the input domain),
`setstate_gate_reason()` (live / not-OT / not-intermission) and
`setstate_validate_scores()` (half validity, the H1-vs-total consistency rule,
and the 2nd-half derivation with its side swap) now hold the rules once.
`cmd_setstate` and the new test RCON both route through them.

The token rule is shared for the same reason as the other two, and review
caught it being skipped: the first cut of the test command used a bare
`str_to_num`, which would have accepted `-5` and driven a negative score
through `dodx_set_team_score()` — a state no production input can produce. The
arithmetic was shared; the domain the arithmetic operates on was not.

The alternative — letting the test command re-implement the checks, as
`amx_ktp_test_restarthalf` does — would have produced a test that can pass while
the production command rejects, or vice versa. Duplicated validation drifting
apart is the defect class behind two prior incidents in this plugin, and it is
worth avoiding in the one command whose entire purpose is repairing a match
whose state is already wrong.

User-facing behavior is unchanged: the same chat messages, the same
`SETSTATE_REJECTED` log lines with the same `reason=` values, and the same order
of evaluation (state gates before argument parsing, score arithmetic after).

---

## [0.10.149] - 2026-08-03

Follow-up to 0.10.148, which was reviewed and built but never shipped. Closes
the one review finding left as a documentation item, now that fixing it no
longer means shipping unreviewed code on top of an approval.

### Fixed

- **A spectating RCON admin could not `.resume` a non-live pause.** The
  "you must be on a team" gate ran ahead of the admin term, so the escape
  never evaluated. LAN admins commonly sit in spec, and during a LAN-mode
  pause (expiry off) that left no way out short of `.forcereset`. The escape
  is scoped to the **non-live** branch only: the live path assigns
  `g_pauseOwnerTeam = teamId` and then indexes `g_techBudget[]` by it, so a
  spectator's `0` would record a bogus owner and deduct against slot 0.

### Documentation

- README now records the **`ktp_lan_mode 0` unstick**: if the pause-owning
  team leaves during a LAN-mode pause and no admin can end it, flipping the
  cvar off over rcon re-arms expiry. It is not instant — the pause still runs
  to its duration (the team's remaining tech budget, 5:00 by default), with
  the usual 30s/10s warnings. Said plainly because an admin who expects an
  instant unpause will conclude it failed and reach for `.forcereset`, which
  at halftime costs the match. Also notes the one case the cvar can't fix: a
  budget frozen by an earlier `.resume` suppresses expiry independently of LAN
  mode. Undiscoverable in-game, hence written down.
- Corrected the README claim that "RCON admins can always resume" — true only
  after this release, and only for non-live pauses.

## [0.10.148] - 2026-08-02

Built for the 2026 LAN after the LAN-1 halftime incident (2026-08-01): a tech
issue during the halftime window couldn't be paused for (`.tech` required a live
match), the halftime clock ran out, and the h2 context was lost with no way to
reconstruct it. One recovery tool and two prevention changes.

### Added

#### `.setstate <half> <allies> <axis> <h1team1> <h1team2>` — direct match-state override (ADMIN_RCON)

Sets `g_currentHalf`, both cumulative scoreboard totals, and the saved 1st-half
split in one shot, then persists the full context to localinfo (`_ktp_mid`,
`_ktp_map`, `_ktp_mode`, `_ktp_live`, `_ktp_state`, `_ktp_h1`, `_ktp_h2`,
team names, `_ktp_mtyp`) so the corrected state survives a map change. Scores
are written immediately via `dodx_set_team_score()` when gamerules is valid,
with the deferred `g_pendingScoreAllies/Axis` + `schedule_score_restoration()`
path as the fallback when it is not — never a bare score write in a changelevel
window. The deferred path is deliberately NOT armed unconditionally: its 12s
delay is tuned to `.restarthalf`'s round restart, which `.setstate` does not do,
so re-broadcasting later would silently revert any flag capped in between.

- `allies`/`axis` are the current cumulative totals; `h1team1`/`h1team2` are by
  **team identity** (team 1 started Allies). For half 2 the command derives the
  per-team 2nd-half split (`team1H2 = axis - h1team1`, `team2H2 = allies -
  h1team2`) and refuses if either is negative; for half 1 the totals must equal
  the H1 pair. Values are digits-only, ≤ 999, exactly five of them.
- Confirmation mirrors `.restarthalf` (retype within 10s) but is keyed on slot
  **and** authid captured at request time — a recycled slot inside the window is
  refused — and the retype must carry identical values or the window re-arms
  with the new ones. Latch cleared in `plugin_init()`, on requester disconnect,
  and by a negative-gametime-delta guard (map-change clock reset).
- Sets the `g_teamName[]` side mapping for the chosen half (same mapping the h2
  restore path applies), so displays don't invert.
- Requires a live, non-OT, non-intermission match (OT → `.forcereset`; the
  half-end intermission is refused because `g_matchLive` stays true there and
  a confirm would persist LIVE=1 + H2 scores that the next map load finalizes
  as a completed match). All state gates re-checked on the confirm pass. Logs
  `SETSTATE_REQUESTED/REJECTED/EXECUTED/CONTEXT_SAVED` with admin
  name/steamid/ip and full before/after values; deferred Discord embed
  (task 55633). Confirm latch cleared in `plugin_init()`, on requester
  disconnect, in `end_match_cleanup()` and in `.forcereset`.
- The deferred `g_pendingScoreAllies/Axis` + `schedule_score_restoration()`
  path is the **fallback** for a briefly-invalid gamerules pointer, not armed
  unconditionally — `.setstate` performs no round restart, so an unconditional
  12s re-broadcast would revert any flag capped in the interim (deliberate
  deviation from `execute_restart_half`, where the delay is load-bearing).
- Chat-only (`.setstate`/`/setstate`, say + say_team) — routed through the say
  hooks because it takes arguments.

#### `ktp_lan_mode` cvar — indefinite tech pauses for LAN events (default 0)

Deliberately a cvar rather than a ktp.ini key so it can be flipped live over
rcon (ktp.ini is only read at plugin startup). Read live via `is_lan_mode()` at
every decision point — flipping it mid-pause immediately changes expiry
behavior. When 1:

- Tech pauses never expire: no 30s/10s warnings, no auto-unpause
  (`check_pause_timer_realtime` returns early for tech pauses).
- The team budget neither gates `.tech`/auto-DC nor gets charged — both
  deduction sites (unpause-countdown finish, `.resume` freeze) skip the
  arithmetic and log `TECH_BUDGET_DEDUCT_SKIPPED`/`TECH_BUDGET_FREEZE_SKIPPED`.
  The `.resume` freeze timestamp is still recorded (stops the HUD clock and
  keeps the countdown-finish path from double-processing).
- Pause HUD shows `Remaining: NO LIMIT (LAN)`; the pending-phase HUDs show
  `Pause Time: no limit (LAN mode)` — no misleading countdown.
- `g_pauseDurationSec` gets a 300s floor when the budget is 0 so the
  `execute_pause` broken-gate tripwire doesn't false-alarm (the value is
  display/fallback-only while LAN mode is on).

When 0, every added branch is dead and behavior is unchanged.

### Changed

#### `.tech` allowed in non-live match windows

The live-only gate (`!g_matchLive` → refuse) is now
`!g_matchLive && !g_matchPending && !g_preStartPending` → refuse. This opens
`.tech` during pre-start confirm, ready-up pending, and the post-map-change
halftime/OT gap (the restore path re-enters `g_matchPending`) — the exact
window the LAN-1 match died in. Still refused with no match context. The
half-end intermission gets its own explicit refusal
(`g_matchLive && is_in_intermission()`): `g_matchLive` is still true there, so
the flag gate alone never covered it (true in 0.10.147 as well), and pausing
would fight the queued changelevel and the halftime watchdog. The same refusal
gates `.setstate`. Supporting fix: `g_inIntermission` is now cleared per map in
`plugin_init()` — it is set on the H1-end path and was previously only cleared
at go-live/forcereset, so as a persistent extension-mode global it stayed true
through the halftime map change (a bare intermission gate would have re-closed
the exact halftime gap this release opens; the `g_matchLive` term is the
backstop if the flag lifecycle ever regresses).

- Pre-match (`g_currentHalf == 0`, not a h2/OT continuation): budgets aren't
  seeded until go-live, so both teams are lazily seeded from
  `ktp_tech_budget_seconds` on first pre-match `.tech`
  (`TECH_BUDGET_PREMATCH_SEED`). The `!g_secondHalfPending` term matters: OT
  pending also parks `g_currentHalf` at 0, and seeding there would refill a
  genuinely consumed OT budget.
- **Non-live tech time is never charged.** All three non-live exits agree:
  go-live (full pause-session clear via new `clear_pause_session_state()`,
  which also stops a pending-phase `.tech` leaking `g_isTechPause`/start time
  into the live half), non-live `.resume`, and expiry
  (`TECH_BUDGET_DEDUCT_SKIPPED reason=non_live`).
- `.resume` during pending/pre-start now unpauses directly (logged
  `NONLIVE_RESUME`), **locked to the pause-owning team** — no-owner pauses
  (admin `ktp_pause`) and RCON admins pass; anyone else gets a refusal naming
  the owning team (`NONLIVE_RESUME_DENIED`). Rationale: in LAN mode expiry is
  off, so a pre-start pause would otherwise have no player-accessible exit
  (`.go` is also refused pre-start), but the exit must not let the other team
  cut a tech fix short. All three `.cancel` teardown branches (pre-start,
  pending, 2nd-half-pending) now run the central `clear_pause_session_state()`
  — the old inline lists missed `g_isTechPause` and a still-running pre-pause
  countdown, which could fire `execute_pause` on the reset (or gone-live)
  state as a full-duration tactical pause. The same pre-pause-countdown kill
  is in the go-live clear.
- Non-live `.tech` uses the pre-match countdown cvar
  (`trigger_pause_countdown(..., !g_matchLive, ...)`), matching
  `cmd_rcon_pause`'s auto-detect.
- The manual-`.tech`-charges-its-pre-pause / auto-DC-punishment-free asymmetry
  is untouched for live pauses.

---

## [0.10.147] - 2026-07-19

The pre-start `.confirm` HUD (and `.prestatus`) now shows a confirmer's current name
instead of the name they had when they typed `.confirm`. The engine half of this
class (`get_user_name()` refreshing on a mid-session rename) landed in ReHLDS .929;
this is the plugin display-site half.

### Fixed

#### Stale confirmer name in the pre-start HUD

`g_confirmAlliesBy`/`g_confirmAxisBy` cache the `get_who_str` "Name[authid]" string
captured at `.confirm` time, and both the live pre-start HUD and `.prestatus` printed
it verbatim — so a player who renamed after confirming showed their old name until
match start. The two display sites now render the cached string through a new
`resolve_who_live()` helper: it re-reads the current name of that exact player (matched
on the embedded authid, so slot reuse can't mis-resolve it) and falls back to the
cached string unchanged once they disconnect. Display-only; no new match-scoped state,
so no teardown-exit coverage change. The `.kick` menu and CvarChecker logs in this same
class already read `get_user_name()` live, so ReHLDS .929 fixed those with no plugin edit.

### Added

#### "Waiting on" line on the pending HUD

The ready-up HUD (both the 1st-half pending HUD and the 2nd-half/OT continuation HUD)
now lists the players who still need to `.ready`, by side, e.g. `Waiting on: Allies bob |
Axis jim`. Previously the HUD showed only counts ("Allies: 4/6"), and who was missing was
only surfaced by the 30s chat "Waiting for" reminder. The reminder's list-builder is
factored into a shared `build_unready_names()` so the HUD and the chat reminder always
agree, and the HUD line is rebuilt each tick with live names (rename-safe). No behavior
change to the chat reminder.

## [0.10.146] - 2026-07-16

Four fixes from the 2026-07-15 comprehensive stack review, plus the plugin half of
the KTPAntiCheat NEW-1 investigation. Two of them are the same bug pointing in
opposite directions, so they are fixed together, structurally.

### Fixed

#### Any player could cancel a live official overtime match (P1)

`.cancel` is blocked during a live match and, once the 1st half is complete, for
"official" matches — but that check only recognised `.ktp` (`MATCH_TYPE_COMPETITIVE`).
`g_secondHalfPending` doubles as the OT-pending flag, so the branch is reachable
mid-overtime, and `.ktpOT` is password-gated and treated as official everywhere else
(pause gating, the `ktp_match_competitive` cvar) — just not here. Any connected
player could type `.cancel` during a live `.ktpOT` and wipe the match id, roster,
scores and localinfo, with no confirmation step and no admin flag.

"Official" is now a single predicate (`is_official_match_type()`) covering
`.ktp` and `.ktpOT` rather than a comparison re-spelled per call site, which is how
the two drifted apart. `.draftOT` stays cancellable — it takes no password.
`.cancel` remains available to players for the pre-start and setup paths by design;
officialness is what gates it, not rank.

Same branch: it never cleared `ktp_match_competitive`, so KTPCvarChecker kept
enforcing competitive cvar rules into whatever casual play followed, until some
later match happened to reset it.

#### Overtime match ends never closed the match for HLStatsX (P1)

`process_ot_round_end_changelevel()`'s decisive-win and OT-round-limit branches
fired the `ktp_match_end` forward and cleaned up, but never flushed stats, never
logged `KTP_MATCH_END`, and never cleared the match context. Only the regulation
path did. The forward does not reach the Perl side — only the log line does — so for
any match decided in overtime, `ktp_matches.end_time` stayed NULL forever and
hlstats.pl kept the finished match as live context, attributing every post-match
warmup kill to it until the next match's `KTP_MATCH_START` overwrote it.

#### Cancelled and force-reset matches orphaned their KTPAntiCheat match row

The mirror image of the above. `.cancel`, `.forcereset`, and the abandoned-match
path logged `KTP_MATCH_END` but never called `send_ac_match_end()`, so
`ktp_ac_match_index.ended_at` stayed NULL forever. `/api/match/current` serves the
newest un-ended match, so the orphan became "current" again the moment a later
match closed properly — clients then stamped a dead match_id, queried their weapon
timeline against it, and received an empty result. This is the plugin half of the
AC's NEW-1 empty-weapon-timeline investigation; intermittent, and it predates the
0.7.x clients that surfaced it. The API-side backstop ships separately.

A fourth exit had the same hole and closed *neither* consumer: the map-load restore
path. `handle_first_half_end()` clears the live flag at halftime, so a changelevel
to a different map while the 2nd half is pending arrives with "not live" set and was
treated as a match that never started — dropping the match id with no `KTP_MATCH_END`
and no AC close, even though the 1st half had been played and announced. It now
closes both sinks when the saved mode is `h2`.

#### Team names from `.setallies`/`.setaxis` could corrupt the scoreboard

`set_team_name()` stored player-supplied names with only `remove_quotes()`+`trim()`,
unlike captain and roster names which are sanitized. A name containing a quote or
backslash makes `Info_SetValueForStarKey` reject the localinfo write silently — the
engine keeps the previous value and nothing checks the read-back — so the team name
shown on the scoreboard, in Discord and in the logs diverged after the next half's
map load. Now sanitized on the way in.

### Changed

#### One teardown path for both consumers

Two independent sinks must learn a match ended: HLStatsX (the `KTP_MATCH_END` log
line) and the KTPAntiCheat API (`send_ac_match_end`). That block was hand-rolled at
roughly eight teardown exits and they disagreed — each of the two bugs above is one
exit telling one sink and not the other. Every exit now routes through
`ktp_match_teardown_notify()`.

Deliberately not idempotent: `/api/match/end` already dedups server-side, and a
client-side latch would suppress a legitimate re-close. The per-exit `status`/`reason`
log keys are preserved verbatim rather than unified — hlstats.pl reads only `matchid`
and `map`, but log readers and greps see the rest. One deliberate gating change: the
`KTP_MATCH_END` line is now logged unconditionally, where the regulation exit had it
inside the dodx-natives guard and `finalize_abandoned_match` had it outside. Outside
is correct — HLStatsX closure must not depend on the stats module being loaded — and
there is no observable delta on the fleet, where those natives are always present.

The step order inside the stock is load-bearing and documented there: the AC close
must precede the match-context clear, because closing drains the final weapon-timeline
batch and that drain reads the context to tag its rows. Clearing first silently
discards the last flush interval of events — the end of the deciding round. The
regulation path had that bug already; centralising made it uniform, so it is fixed
here rather than standardised.

Routing every exit through one place also gave three of them a match-context clear
they never had, so dodx no longer keeps logging against a dead match id after an
abandoned or completed 2nd half until the next go-live.

## [0.10.145] - 2026-07-12

### Added

#### `.override_ready_limits`: SteamID allowlist + solo go-live capability

The steamid-gated ready-limit override (previously nein_ only, 1-per-team) now:

- accepts an allowlist of authorized SteamIDs (`OVERRIDE_ADMIN_SIDS[]`) — added
  Jimmy's ID for HUD Observer broadcast-clock validation;
- while armed, permits a **solo go-live**: a single team's `.confirm` completes
  Pre-Start (`PRESTART_COMPLETE_SOLO_OVERRIDE`), and one total ready satisfies
  the all-ready gate (`SOLO_OVERRIDE_GOLIVE`), driving the REAL production
  go-live path (exec_map_config + `mp_clan_restartround 1` + engine countdown +
  timer rebase) with one tester — the piece `amx_ktp_test_advance_live`
  deliberately shortcuts, needed to validate engine-timing behavior (e.g. the
  overlay half-clock rebase) on a live server without assembling 12 players.

Production-inert: the override is off by default and only allowlisted SteamIDs
can arm it. A central `disarm_ready_override()` (logged `READY_OVERRIDE_AUTO_DISARM
reason=…`) fires from every match-teardown exit — match end, `.forcereset`,
abandoned-match finalize, completed-2nd-half finalize, all three `.cancel`
branches (prestart / pending / second-half), the timelimit pending-cancel, and
the map-load context-abandon — plus when the arming player disconnects, so an
armed override can never survive into a later match (the disarm was previously
wired only into the happy-path match end, missing the abandon/cancel/timelimit
and map-load-restore exits a solo validation session most often takes). Half→half
and OT-continuation transitions correctly do NOT disarm (the override persists
within a live match). While armed the loosened confirm/ready
gates apply to everyone on a team, not just the armer (arming is loudly
announced). Normal matches (override off) evaluate the exact same gates as before.

---

## [0.10.144] - 2026-07-12

Score-persistence SAVE gate: tolerate the benign +1 death-counter divergence instead of refusing to persist. Follows the 2026-07-12 fleet sweep (first multi-instance data after KTPAMXX 2.7.21's exactly-once dodx activated) — the `observed=offset+1` class held at ~14% of saves on all three instances that played, proving it is NOT a dodx double-count (2.7.21 structurally cannot emit one) but a benign divergence between two independent death counters. ktp-code-review (fable) APPROVE-with-fixes; findings applied.

### Fixed

#### Score persistence: SAVE gate relaxed from exact-equality to a +1 plausibility band

The gate compared `dodx_get_user_deaths` (engine pdata `m_iDeaths`, the scoreboard truth) against `dodx_get_observed_deaths` (DODX's DeathMsg-broadcast counter) with exact equality, refusing to persist on any disagreement. But these are two independent mechanisms: a persistent +1 is one real death the DLL counts one way but not the other (a DLL death class that emits DeathMsg without bumping `m_iDeaths`, or the module's Damage-path death inference) — categorically not the gross-garbage signature of a wrong `score_deaths_offset` after an OS/binary struct shift, which is what the gate exists to catch.

The gate now tolerates `observed == offset + 1` and persists the pdata value (scoreboard truth), while still refusing a +2 (the 5/21 struct-shift incident was `offset=0/observed=2` — exactly 2 apart), any negative drift (protects the go-live baseline-failure path that intentionally leaves warmup deaths in pdata), and out-of-range reads (`< 0 || >= 200`). Tolerated divergences log a distinct `SCORE_DEATHS_DRIFT_TOLERATED` event so the fleet keeps measuring the rate; a rate change or a +2 appearing is the signal to chase the two candidate mechanisms. 2.7.21's structural exactly-once dodx stays as defense-in-depth (it did kill the `>+1` / `SAVE_OVERFLOW` / `observed<offset` classes).

Also corrected three stale comments in the touched area (the gate header block, the inline `== observedDeaths` identity notes, and the OBSERVED_RESYNC justification that claimed the dodx Disconnect reset was unreachable in extension mode — it is reachable post-2.7.20 via `DODX_OnSV_DropClient`).

---

## [0.10.143] - 2026-07-08

Wave B: the score-persistence baseline fixes from the 2026-07-08 production log analysis (the `observed=offset+1` / `observed<offset` residual classes), plus the W2-W8 warning tier from the 2026-07-07 plugin assessment, the 12-finding SUGG re-sweep, and the D1-D11 doc sweep. Companion to KTPAMXX 2.7.20 (uses its `dodx_set_user_deaths` re-baseline semantics); no new native dependencies.

### Fixed

#### Score persistence: deaths baseline pinned at go-live (the `observed=offset+1` class)

`dodx_reset_all_stats()` zeroes the DODX observed-death counters ~1s before `mp_clan_restartround` actually executes, so death events landing in that window — and warmup deaths the restart leaves in pdata — skewed the SAVE validation gate for the whole match. The 2026-07-07 production sweep showed a uniform +1 across 6/7 of a match's roster (constant baseline skew, not per-death races). `task_roundlive_match_context` now pins pdata deaths AND the observed counter to 0 for every connected player at the go-live instant via `dodx_set_user_deaths(id, 0)` (fires on both the RoundState=1 and timeout paths, one-shot per half/OT round; logs `SCORE_PERSIST_BASELINE`). Also closes the `observed<offset` class (warmup pdata deaths surviving into the match) and the warmup-death checklist case.

#### Score persistence: observed-counter resync at team-pick (rejoin accumulation)

The DODX `Disconnect()` observed-counter reset is not reachable in extension mode, and only a *successful* restore re-baselines the counter — a player whose save was rejected accumulated skew across rejoins until every later save failed the gate (STEAM_0:1:16016464 on 2026-07-07: 13 → 25 across two disconnects). `dod_client_changeteam` now re-aligns the observed counter to pdata after the restore attempt (pdata is the scoreboard truth), with a plausibility clamp (0..199) so a struct-shifted garbage read can never be blessed — the offset-validation gate keeps its OS-bump canary role. Logs `SCORE_PERSIST_OBSERVED_RESYNC`.

#### W5: score row not invalidated after restore

A successful restore left the row validated and findable — a later team re-pick restored the same stale snapshot over the player's newer scoreboard. Rows are now one-shot: cleared immediately after a successful restore (freed slot reusable by the next save).

#### W2: `ktp_match_competitive` never reset on normal match end

`end_match_cleanup()` reset the match type but not the cvar, so KTPCvarChecker kept enforcing competitive rules on pub play after every match until the next `.forcereset` or restart. Now reset alongside the match type.

#### W3: double-`.tech` in the pre-pause countdown flipped pause ownership

A second `.tech` during the 5s pre-pause countdown overwrote `g_pauseOwnerTeam`/duration/start-time before `trigger_pause_countdown`'s re-entry check ran — the pause executed under the second caller's team and budget. `cmd_tech_pause` now rejects while a countdown is in progress.

#### W4: match-type menus mutated state without an in-progress re-check

The scrim-duration, 12man-duration, and 12man-type menu handlers mutated `g_matchType`/`g_scrimDuration`/queue-ID state at selection time with no guard — a match starting while the menu sat open got its type clobbered (the say-path guard only ran at menu-open). All three handlers now re-check `g_matchLive || g_preStartPending || g_matchPending` at selection.

#### W6: Discord JSON escaping routed through the strict shared escaper

The include-local `escape_for_json` and the inline `send_discord_message` escaper passed invalid UTF-8 through and could truncate mid-sequence — a crafted player name 400'd the match embed for the rest of the match. Both now delegate to `ktp_discord_escape_json` (RFC 3629-strict, drop-don't-pass, sequence-safe truncation).

#### W8: `update_match_scores_from_dodx` gated on `dodx_has_gamerules()`

A failed gamerules read returned 0-0 and clobbered `g_matchScore` — which feeds MATCH_END, the Discord finals, and the `ktp_match_end` forward. Reads are now skipped (cached values kept) when the gamerules pointer is invalid; logs `SCORE_FROM_DODX_SKIPPED`.

#### Re-sweep #5: `extract_base_hostname` missing PENDING/OT/MATCH patterns

The strip table had no `" - KTP OT - PENDING"` / `" - DRAFT OT - PENDING"` / OT-PAUSED / `" - MATCH - *"` / bare `" - PENDING"` entries, so a fresh explicit-OT hostname was never stripped and pollution compounded on every update. Table completed (full OT-PAUSED patterns added ahead of the generic tail so `" - KTP OT"` can't be left behind).

#### Re-sweep #12: OT round 2+ lost the Discord message/channel IDs

`save_ot_state_for_next_round` omitted the two localinfo keys the first-round save persists — after the OT round 2 map change the match embed could no longer be edited. Both keys now re-saved every round.

#### Re-sweep #3: `_ktp_ots` silently truncated by the engine's 127-byte localinfo cap

Deep OT (~10+ rounds) overflowed `MAX_KV_LEN` mid-pair, making the restore parse garbage. The writer now cuts at the last complete round boundary and logs `OT_SCORES_LOCALINFO_TRUNCATED`; `append_ot_score` is all-or-nothing per round (`OT_SCORES_APPEND_SKIPPED`).

#### Re-sweep #4: `\'` literals in 15 log format strings

Pawn's escape character is `^`, so `\'` rendered as literal backslash-quote in every affected log line. Replaced with plain quotes.

### Changed

#### W1: `.otbreak` no longer advertises a break that never comes

The OT-break subsystem's start path was never built (`g_otBreakActive` has no setter; the vote-check task is never scheduled) — `.otbreak` collected votes and announced a 10-minute break that never happened. The command now replies honestly that breaks aren't supported, and `.otbreak`/`.skip` are removed from the command list. Vote/extension state scaffolding retained for a future implementation.

#### `.ext` only advertised when pause extensions are enabled

`ktp_pause_max_extensions` defaults to 0 (disabled), but the pause HUD, pause announcement, and 30s warning all advertised `.ext` unconditionally. All three sites are now conditional on the cvar.

#### Re-sweep #7: dead "Pauses Left" HUD stat removed

Pause-count budgets were retired when `.tech` (time budget) became the only pause type; the stat rendered meaningless numbers on every pause HUD.

### Added

#### W7/#1/#8: weapon-timeline loss observability

`AC_WEAPON_TIMELINE_SEND` now reports buffered vs emitted vs truncated (`sw_buf`/`hit_buf`/`trunc_sw`/`trunc_hit`) alongside the existing ring-overflow drop counters — the JSON-headroom truncation was previously invisible (the send log counted only emitted entries) and hid up to ~35% of peak-engagement hits from the AC recoil detector. Header comment corrected (the code drops newest, not oldest). Buffer resizing deferred until this instrumentation sizes the real loss (W7 gate).

#### msg_TeamScore h2 observation log

`TEAMSCORE_H2_OBSERVE` records raw score + `skip_adjust` + h1 scores on every 2nd-half TeamScore — one live h2 flag cap settles the double-count-vs-transient question the assessment could not decide statically. No behavior change.

### Internal

- Shared `team1_current_side()` helper — single source of truth for roster↔side mapping (ready counts, half captains, roster writes); exact-equivalence substitutions only.
- Dead `score_refresh_broadcast` stock deleted (carried the AMX `message_begin` pattern that segfaulted ATL:27019).
- `parse_ot_scores` magic `31` → `MAX_OT_ROUNDS` (#9).
- 14 hardcoded line-number comment citations replaced with function-name references (#10); 12man 5-ready/team documented as deliberate.
- Double-fire re-attribution: the 2026-07-08 `DEFERRED_FWD_SUPPRESSED count=2` captures show 8 SCHEDULED / 8 FIRED / 1 SUPPRESSED — one `set_task` produced two executions. That is a platform-level (CTask) one-shot double-fire, not a caller double-schedule; no plugin change (the 0.10.137 guard is the correct defense and held both times). Routed to the KTPAMXX 2.7.21 investigation.

## [0.10.142] - 2026-07-07

Two CRITICAL overtime/changelevel bugs from the 2026-07-07 full-surface plugin assessment, plus the coupled OT roster-mapping fix (fixing the first critical un-masks it). Independent of the score-persistence wave; no DODX dependency.

### Fixed

#### CRITICAL: explicit-OT round 2+ state clobber

The OT-init block in `cmd_ready` ran on every all-ready of a `.ktpOT`/`.draftOT` match, with no guard against already being in overtime. Restored OT rounds re-hit it and reset `g_otRound` to 1, zeroed the regulation and OT running scores, cancelled the side swap, and regenerated the match ID mid-match (forking HLTV/HLStatsX/AC onto a fresh match). Every multi-round overtime was affected — each round became independent sudden-death with no accumulation and no side swap. Now guarded on `!g_inOvertime`: only the first OT round initializes; restored rounds keep the round number, side, and totals they carry in localinfo. As a side benefit the guard stops the block from clearing `g_secondHalfPending`, which the go-live OT branch needs true to restore the grand-total scoreboard.

#### CRITICAL: pfnChangeLevel debounce latch never reset

`g_pfnChangeLevelProcessed` (the per-intermission debounce that stops the game DLL's ~9000 changelevel calls/sec from reprocessing) was never cleared. The in-code comment claimed it "resets on each map load (AMXX reinits globals)" — false in extension mode, where globals persist across map changes. After the first intermission on any map it latched true for the whole process life, permanently disabling: the primary changelevel hook's match-end handling (the redundant secondary hook masked this), the timelimit-expired-during-ready-up pending cleanup (NY1 2026-03-18 protection), and the general changelevel watchdog. Now cleared per map in `plugin_init` alongside its sibling guards, and the comment corrected.

#### OT roster/ready side-mapping followed the hardcoded 2nd-half swap

`get_ready_counts`, the persistent-roster update, and the half-captain fallback mapped roster team 1 to the Axis side unconditionally when a swap context was active. That is only correct in the 2nd half and on OT rounds where team 1 currently occupies Axis; on rounds where team 1 starts as Allies it inverted the ready counts and mis-rostered new joiners. Previously unreachable (the round-2+ clobber above kept the round counter pinned at 1), so fixing the clobber exposed it. All three sites now map by `g_otTeam1StartsAs` when in overtime — behavior-identical to the old code for the 2nd half and even OT rounds (where team 1 is on Axis), corrected for odd OT rounds (where team 1 is back on Allies).

## [0.10.141] - 2026-07-05

Plugin-side half of the score-persistence fix wave from the 2026-07-05 full-stack code review (companion to KTPAMXX 2.7.20's DODX-side `g_observedDeaths` lifecycle fixes). Deploy alongside or after 2.7.20 — the validation gate only starts passing once the DODX counter resets land.

### Fixed

#### Score persistence: slot leak on failed validation (P0 #5)

A save that failed the offset-validation gate zeroed the row's SID but never freed the slot, and `find_or_alloc_score_slot` only appended — so every failure permanently burned one of the 16 rows. One half-end mass-DC burst of failures filled the table (`SCORE_PERSIST_SAVE_OVERFLOW count=16`, observed NYC 2026-07-04 18:51) and legitimate mid-half disconnect saves were dropped for the rest of the match. Freed rows (empty SID) are now reused before appending.

#### Score persistence: half-end mass saves + cross-half stale rows (P0 #6)

`save_player_score` ran for the whole roster on the half-end changelevel mass disconnect (match still flagged live). Those saves are boundary noise — and because Pawn globals survive the map change in extension mode, they persisted into half 2 as stale rows. Sides swap between halves, so a stale h1 row could pass the same-team-number gate and restore h1 frags/deaths onto the fresh h2 scoreboard (masked until now only because validation rejected everything). Three-part fix:

- saves are skipped during intermission (same `is_in_intermission()` gate the auto-DC path uses);
- `g_inIntermission` is now also set on the **first-half** changelevel branch — it was only ever set on the 2nd-half/OT branch, so the h1 boundary (the exact boundary in the stale-restore hazard) wasn't covered, and as a pre-existing quirk a disconnect during the h1 scoreboard could start an auto-DC tech-pause countdown;
- `clear_saved_scores()` runs in the same frame `g_matchLive` flips true at go-live (Phase 0 — deferring it to Phase 1 left a ~100ms window where a rejoining player's team-pick could restore stale rows) and at half restart (`task_restarthalf_stats`).

#### Persistent roster never survived the half — localinfo 127-byte cap (P0 #4)

`save_roster_to_localinfo` wrote each team's roster as one `name|sid;name|sid;...` string (~210 bytes for 6v6), but the engine caps a single info value at 127 bytes and rejects longer ones with only a console print — `_ktp_r1`/`_ktp_r2` never actually persisted for a real match. Rosters are now chunked one entry per key (`_ktp_r1_<i>`, ≤79 bytes each), unused keys are written empty so shrinking rosters can't leave stale tails, and both clear sites use a shared `clear_roster_localinfo()` (which also clears the legacy whole-team keys). `sanitize_name_for_localinfo` additionally strips `"` and `\` and collapses `.` runs — the engine silently rejects any info value containing `..`, which a player name could trigger. Every roster write is read-back verified (`event=ROSTER_SAVE_KEY_REJECTED` + a `failed=` count on the save log line) so a rejected write — e.g. the 4KB total localinfo buffer filling on a pathological 24+24 roster — is visible instead of silently truncating the restore at the gap, the exact failure mode that hid the v1 bug.

#### Per-map cvar overrides of KTP tunables silently didn't work (P1 #10)

`cmd_ready`'s comment claimed cvars are re-synced "when configs are executed," but nothing called `ktp_sync_config_from_cvars()` after `exec_map_config()` — a map cfg setting `ktp_tech_budget_seconds` etc. changed the cvar but never the cached values the pause system reads. Now re-synced at the end of `task_apply_match_config_and_start`, and because Phase 0 seeds `g_techBudget[]` from the cache 50ms before the config executes, a changed `ktp_tech_budget_seconds` also re-seeds the budgets (`event=TECH_BUDGET_RESEED`) — guarded to a fresh 1st-half match with untouched budgets, since budget is per-match and a consumed budget must never refill. Pause duration/extension cvars are read from the cache at pause time and apply same-match without re-seeding. Scope note: pending-phase reminder intervals were scheduled before the config exec and still pick up overrides one cycle late.

#### `.whoneedsready` was a phantom command

Listed in the `.commands` help text for years with no handler registered anywhere. Now a real command: prints both teams' unready lists (the data the periodic reminder already builds) to the requester during the pending phase.

### Changed

- **ReAPI hook registration order + guards** — the changelevel hooks (match-state persistence) now register before the cosmetic pause-HUD hook, so a runtime error in a later registration can't skip them; every `RegisterHookChain` result is checked and a failure logs `event=HOOK_REGISTER_FAILED` instead of passing silently.
- **`execute_pause` zero-budget fallback is now loud** — a zero/negative duration reaching the 300s fallback logs `event=PAUSE_DURATION_FALLBACK` (for a tech pause that means an upstream budget gate broke and a free 300s was just granted; unreachable today).
- **AC timeline gate no longer calls `dodx_get_match_id()` per damage event** — match-context state is a cached bool maintained by the new `ktp_set_match_context()` wrapper (all seven `dodx_set_match_id` call sites routed through it); the baseline-mode pcvar check stays live since it can flip via rcon.
- **`.commands` list corrections** — `.changemap` moved from Status & Info to the admin section with `(KTPAdminAudit)` attribution (it is admin-gated and lives in that plugin); `.h2restart` alias now shown next to `.restarthalf`.
- **Weapon-timeline flush task uses a dedicated task ID** (was bare `0`).
- **`add_to_match_roster` overflow now logs** `event=ROSTER_ADD_OVERFLOW` instead of returning false silently.

### Removed

- **Orphaned `handle_pause_chat_relay` / `handle_pause_chat_relay_team`** — never registered; the say hooks call `relay_pause_chat()` directly.

## [0.10.140] - 2026-05-30

### Added

#### `firedAtUtc` per weapon-timeline event (AC recoil clock-bridge v2)

Each weapon switch + hit in the `/api/match/weapon-timeline-batch` payload now carries `firedAtUtc` — the wall-clock unix seconds captured at record time via `get_systime()` (NTP-synced through chrony on the game hosts). New parallel arrays `g_swFiredAt[]` / `g_hitFiredAt[]` populated alongside the existing `get_gametime()` capture.

The AC's `SuspiciousRecoilControlAnalyzer` previously bridged client burst times against `ingested_at` (the API's batch-receipt time, lagging actual fire by up to the 30s flush interval). `firedAtUtc` gives it a per-event wall-clock anchor accurate to the second, so weapon attribution during a spray burst is no longer smeared by batch latency. Backward compatible: the API stores it nullable and falls back to `ingested_at` when absent, so this plugin works against both old and new API builds.

Carries forward the 0.10.139 Bug A fix (`hostport` endpoint). Supersedes the 0.10.139 `.new`.

## [0.10.139] - 2026-05-30

### Fixed

#### AC match-linkage: announce the real listen port, not `:27015` (Bug A)

`g_acServerEndpoint` (sent in every `/api/match/announce` + `/api/match/end` payload, and the key AC clients query via `/api/match/current`) was built from `get_cvar_num("port")`. That cvar holds the **default 27015 on every instance regardless of `-port`** (verified on chicago2: `port`=`27015` but `hostport`=`27016`). So the entire fleet announced `<ip>:27015`, and AC clients connecting to instances on ports 27016–27019 could never match their match-current lookup — `match_id` linkage silently failed for 4 of every 5 instances. Confirmed 2026-05-30 via arachnid's 5/28 chicago2 scrims (`1780015195-CHI2` / `1780018306-CHI2` both announced `:27015`; client resolved no match).

- Endpoint now reads `get_cvar_num("hostport")` (the actual `-port` listen port), falling back to `port` → `27015` only if unset.
- The match_id alias (`…-CHI2`) was already correct — it's hostname-derived (`generate_match_id` → `get_short_hostname_code`), independent of the port cvar. Only the endpoint was wrong.
- Server-side linkage (AC API) remains the authoritative backstop for sessions that start before the match; this fix restores the client-side endpoint path as a correct secondary signal.

---

## [0.10.138] - 2026-05-29

### Added (diagnostics only — no behavior change)

#### Caller-identifying diagnostics for the `task_deferred_discord_fwd` multi-fire

The 0.10.137 symptom guard catches re-entry but doesn't reveal what triggered it. 0.10.138 adds three targeted diagnostics so the next organic occurrence pins root cause definitively, without shipping a speculative behavioral fix.

- **`g_deferredDiscordFwdFired` promoted bool → int** as `g_deferredDiscordFwdCount`. First entry bumps to 1 and runs the body; count ≥ 2 emits the existing SUPPRESSED log with the actual count attached. Distinguishes "scheduled 1x, fired 5x" (engine-level set_task bug) from "scheduled 5x, suppressed 4x" (caller re-entry bug).
- **`g_lastDeferredScheduleSrc[24]`** — caller stamp set immediately before every `set_task(..., "task_deferred_discord_fwd", ...)` site (`cmd_ready` all-ready entry stamps `"cmd_ready_all_ready"`; test-mode `cmd_test_advance_live` stamps `"test_advance_live"`). Body's entry + suppression log lines carry `src=%s`, naming the trigger.
- **`event=DEFERRED_FWD_SCHEDULED`** log_ktp emit at each scheduler site (paired with the existing `DEFERRED_FWD_FIRED` / `DEFERRED_FWD_SUPPRESSED` body lines). Pair count vs schedule count to disambiguate the bug class.

New log shape on next occurrence:

```
event=DEFERRED_FWD_SCHEDULED src=cmd_ready_all_ready frame=… match_id=…
event=DEFERRED_FWD_FIRED match_id=… src=cmd_ready_all_ready frame=…
... body runs ...
event=DEFERRED_FWD_SUPPRESSED match_id=… reason=already_fired count=2 src=… frame=…
event=DEFERRED_FWD_SUPPRESSED match_id=… reason=already_fired count=3 src=… frame=…
...
```

**Scope:** purely additive log emits + a bool→int promotion. No control-flow change. Production binary stays gated on the 0.10.137 fix; this version layers diagnostics on top.

**Cross-reference:** `TODO.md` HLTV pipeline follow-up "Plugin-side root cause for `ktp_match_start` h1 double-fire" — root-cause investigation work-in-flight. Once the next re-fire is captured, the SUPPRESSED + SCHEDULED log pair names both the caller and whether the count matches the schedule count, which closes the open hypothesis space (engine bug vs. yet-unfound code path).

---

## [0.10.137] - 2026-05-28

### Fixed

#### Multi-fire of `ktp_match_start` downstream fan-out (defensive guard)

Production log evidence from ATL1 2026-05-08 (`1.3-5885-ATL1`) showed the whole Phase 2 deferred chain (`ROSTER_SNAPSHOT → HOSTNAME_UPDATE → DISCORD_MATCH_EMBED_CREATE → ROSTER_SAVED_1ST_HALF → MATCH_WINDOW_OPEN → FWD_MATCH_START → AC_MATCH_ANNOUNCE_SEND → PROACTIVE_CONTEXT_SAVE`) firing 5x within ~1s for a single match-start. The HLTV-renamer's existing dedup absorbed the user-visible cost, but every downstream consumer (KTPHLTVRecorder `/state` poll + `record` POST, KTPAntiCheat API `/match/announce`, KTPHudObserver `ktp_match_start` profiler warning) paid the duplicate work — ~12-15ms of wasted forward-fire per occurrence plus 4 redundant HTTP requests per match.

The upstream re-entry mechanism is still unidentified (only one production `set_task` site exists for this task and `remove_task` runs first), but the symptom is bounded by a one-shot guard at the function entry. Added `g_deferredDiscordFwdFired` global, reset on each cmd_ready all-ready entry (and in `cleanup_match_state` + the test-only `cmd_test_advance_live`), checked at the top of `task_deferred_discord_fwd`. Suppressed re-fires emit a single `event=DEFERRED_FWD_SUPPRESSED reason=already_fired` line so future investigation has a fingerprint.

**Scope:** purely defensive — no behavior change for the legitimate first fire. 2nd-half, OT-round, and fresh-match starts re-arm cleanly via the reset at the cmd_ready schedule site.

**Cross-reference:** `TODO.md` HLTV pipeline follow-up "Plugin-side root cause for `ktp_match_start` h1 double-fire" — symptom-side mitigation lands here; root-cause investigation remains open.

---

## [0.10.136] - 2026-05-24

### Added (test-mode only — production binary unchanged)

#### Three new test-mode rcons for Tier 2 coverage gaps

All gated by `#if defined KTP_TEST_MODE` — production-mode build is byte-equivalent to 0.10.135 modulo the version string. Code/data growth lands only in the `KTP_TEST_MODE=1` build (~11.8 KB code + 19.5 KB data added).

- **`amx_ktp_test_tech_pause`** — drives `execute_pause("KTP-TEST", "tech_pause")` directly, skipping the 5s prepause countdown UX and the player-id-based validation in `cmd_tech_pause`. Synthesizes the minimum tech-pause state (owner team, budget, start time) so the unpause path works cleanly afterward. Pair with the new driver helper `MatchDriver.tech_pause()`.
- **`amx_ktp_test_tech_unpause`** — sibling helper, drives `ktp_unpause_now("test")` directly. Clears tech-pause state on completion to match production unpause flow. Pair with `MatchDriver.tech_unpause()`.
- **`amx_ktp_test_abandon_match`** extended — accepts optional `<mode> [<reg_s1> <reg_s2>]` args. No-arg or `"h2"` preserves the existing 2nd-half-abandon shape (test 16 contract unchanged). `"ot1"` / `"ot2"` + optional regulation scores drives the OT-abandon production code path (`finalize_abandoned_match` line 4572) and emits the production-shape `"MATCH ENDED (OT%d) - Regulation: %s %d - %d %s (tied)"` embed update. Used by the new test 16b OT-abandon variant.

**Why now:** closes two of the five low-priority Tier 2 follow-up enhancements from the test-infrastructure plan (`TODO.md` § Tier 2 follow-up enhancements). Tests 10/11 were design-skipped 2026-05-05 (the original "pause emits Discord embed" spec turned out to be the feature not existing — production pause is HUD-only). Repurposed to **negative-path regression catchers**: assert that the production pause/unpause helpers do NOT emit any Discord traffic, so a future regression that wires `send_match_embed_update` into the pause path lands as a test failure rather than a silent matchday surprise. Test 16b extends test 16's coverage to the OT-abandon branch, completing the abandon-path embed-shape pinning across both 2nd-half + OT shapes.

**No production behavior change.** Production binary staged from this version differs from 0.10.135 only in the `PLUGIN_VERSION` constant.

---

## [0.10.135] - 2026-05-22

### Fixed

#### Baseline-mode events were dropped at the append step

0.10.134 added `ktp_ac_baseline_mode` and relaxed the match-id gate in `send_ac_weapon_timeline_batch()`, but missed a *second* match-id gate inside the forward handlers themselves (`dod_client_weaponswitch` line 2543, `client_damage` line 2567). Every weapon switch and damage event during a 0.10.134 baseline session was dropped at append time — the 30s flush then saw empty ring buffers and emitted nothing. Symptom: `AC_BASELINE_MATCH_ID_SYNTH` and `AC_WEAPON_TIMELINE_SEND` never logged regardless of player activity.

Caught during the first live baseline session on ATL5 (2026-05-22 ~23:55 ET).

**Fix:** extracted the append-time gate into a `ac_timeline_should_record()` stock that accepts either a real match_id OR `ktp_ac_baseline_mode > 0`. Both forwards now consult it instead of probing `dodx_get_match_id()` directly. Flush-side logic from 0.10.134 unchanged.

---

## [0.10.134] - 2026-05-22

### Added

#### `ktp_ac_baseline_mode` cvar for solo spray-baseline captures

Lets a single operator (no opposing team, no `.scrim` ready handshake) record per-weapon spray-pattern reference data that still reaches the AC API. When `ktp_ac_baseline_mode "1"`, `send_ac_weapon_timeline_batch()` synthesizes a stable `baseline-<hostname>-<unixts>` match_id and uploads under that instead of dropping the buffers as it does during regular warmup.

Use case: 0.5.0 SuspiciousRecoilControl baseline collection — the analyzer needs ground-truth weapon-equipped windows from the server to cross-reference against client mouse-input clusters, but the standard match flow requires both teams to `.confirm` + `.rdy` which a single tester can't satisfy. This cvar bypasses the gate purely for the upload path; nothing else in the match state machine is affected.

**Implementation:**
- New cvar `ktp_ac_baseline_mode` registered in `plugin_cfg` (default `"0"` — off).
- New `g_baselineMatchId[64]` cache; first batch after enable synthesizes the id, subsequent batches within the same session reuse it (so the API correlates them as one continuous capture). Cleared whenever the cvar reads 0 so re-enabling produces a fresh id.
- Synth uses `g_serverHostname` (the already-cached hostname cvar) + `get_systime()`.
- Logs `event=AC_BASELINE_MATCH_ID_SYNTH match_id=<id>` once per session for observability.

**Out-of-scope:** doesn't bypass the match-flow `.rdy` gate, doesn't emit pre-match-start / mid-match Discord events, doesn't satisfy any of the existing match-id-required code paths beyond the weapon timeline upload itself. If you start a real match while baseline_mode is on, the real `dodx_get_match_id()` takes precedence — the baseline id is only used as a fallback.

**Verification path:** `rcon ktp_ac_baseline_mode 1` → spawn solo → switch to weapon → fire → wait 30s → tail log for `event=AC_WEAPON_TIMELINE_SEND match_id=baseline-...`.

---

## [0.10.133] - 2026-05-22

### Added

#### Weapon timeline enrichment for KTPAntiCheat 0.5.0 (SuspiciousRecoilControl v1 prerequisite)

Hooks `dod_client_weaponswitch` + `client_damage` forwards into ring buffers, flushes batched to the AC API every 30s via amxxcurl POST to `/api/match/weapon-timeline-batch`. Feeds the v1 SuspiciousRecoilControl detector (in `KTPAntiCheat.Desktop`'s `InputMonitorService`) which gates the negative-dY mouse-burst signature on a known-spray-pattern weapon window — gives the detector enough context to distinguish "recoil-controller on MP44" from "player aiming down at a low target."

**Architectural constraint that drove the design (per memory `extension_mode_no_fakemeta.md`):** production KTPAMXX runs in REHLDS extension mode without Metamod, so `RegisterHam Ham_Weapon_PrimaryAttack` is unavailable (fakemeta / hamsandwich won't load). Per-shot tracking via Ham was the original sketch; replaced with existing DODX forwards which work in extension mode.

**State:**
- `g_swSteamId[64][32]` / `g_swWeaponId[64]` / `Float:g_swTimestamp[64]` — switch ring buffer
- `g_hitAttSteamId[128][32]` / `g_hitVicSteamId[128][32]` / `g_hitWeaponId[128]` / `Float:g_hitTimestamp[128]` / `g_hitDamage[128]` / `g_hitHitplace[128]` / `g_hitTeamAttack[128]` — hit ring buffer
- `g_swDropped` / `g_hitDropped` counters for buffer-overflow observability (logged on each flush)
- `g_weaponTimelineJsonBuf[14336]` — preallocated 14KB JSON scratch (NEVER on stack)

**Gating:**
- AC integration disabled (no `ac.ini` or missing keys) → forwards no-op immediately, zero overhead
- Player dead / spectator → not captured
- No active `dodx_get_match_id` → not captured (warmup events silently dropped)
- Buffer at cap → drop new entry + bump dropped-counter (LIFO drop; prefer losing 0.01% to back-pressure on the game tick)

**Flush:**
- Periodic `task_flush_weapon_timeline` every 30s via `set_task(WEAPON_FLUSH_INTERVAL, ..., "b")`
- Match-end: `send_ac_match_end()` now calls `send_ac_weapon_timeline_batch()` FIRST, so pending events are attributed to the closing match before `dodx_get_match_id` clears
- Half-end: no explicit flush yet — events carry their own timestamps and the next 30s periodic flush picks them up; `dodx_get_match_id` stays stable across half boundary so the events still get the right match-id attribution. (If we observe gaps in production, half-end becomes a future flush trigger.)

**JSON payload format (`POST /api/match/weapon-timeline-batch`):**
```json
{"matchId":"1768174986-ATL1",
 "switches":[{"steamId":"STEAM_0:1:1234","weaponId":7,"tsMs":152340},...],
 "hits":[{"attSteamId":"STEAM_0:1:1234","vicSteamId":"STEAM_0:0:5678",
          "weaponId":7,"tsMs":152892,"damage":35,"hitplace":2,"teamAttack":0},...]}
```

Buffer truncates safely if JSON would exceed 14KB headroom (256-byte tail margin reserved for closing braces). At 12-player matchday peaks the worst-case 30s flush is ~14KB; sub-cap flushes are typical.

**Observability:** every flush logs `event=AC_WEAPON_TIMELINE_SEND match_id=<m> sw=<count> hit=<count> dropped_sw=<n> dropped_hit=<n> bytes=<size>`.

**Cross-repo dependency:** KTPAntiCheat 0.5.0 SQL migration `2026-05-23-weapon-timeline.sql` creates the `ktp_ac_weapon_switches` + `ktp_ac_weapon_hits` tables on the data server. Until that migration is applied, the plugin POSTs land 500 (table missing) and amxxcurl logs `event=AC_HTTP_ERROR http=500` — no crash, no game-side impact. Plugin can ship before the migration runs; events just get dropped on the API side.

Design doc: `KTPAntiCheat/docs/WEAPON_ID_ENRICHMENT_DESIGN.md`.

---

## [0.10.132] - 2026-05-21

### Added

#### Mid-match score persistence (frags + DoD score column + deaths) — disconnect/reconnect restore

New 244-line subsystem captures `pev->frags` + DoD's `m_iObjScore` + `m_iDeaths` per-player at `client_disconnect` and writes them back on `dod_client_changeteam` when a player rejoins to the same team. Steam-ID keyed, in-memory only, cleared on `end_match_cleanup` + `.forcereset`. Capacity 16 (12 players + churn slack).

**Three-field restore path:**
- Frags via ReAPI `set_entvar(var_frags)` (engine-level entvar, float).
- Deaths via `dodx_set_user_deaths` (new in KTPAMXX 2.7.17, writes `pvPrivateData + STEAM_PDOFFSET_DEATHS`).
- Score via `dodx_set_user_score` (new in KTPAMXX 2.7.17, writes `pvPrivateData + STEAM_PDOFFSET_SCORE`).

**Validation gate at SAVE time:** compares `dodx_get_user_deaths` (pdata-offset read) against `dodx_get_observed_deaths` (DODX-internal counter incremented from every engine death broadcast). Mismatch ⇒ log `event=SCORE_DEATHS_OFFSET_MISMATCH`, skip persist, clear slot. Validated flag persists into the saved row so RESTORE refuses to write back from un-validated rows. Guards against silent wrong-value SAVE that occurred on the 5/21 first-iteration test (spike captured `score=2 deaths=0` vs scoreboard `score=3 deaths=2` — caught by the gate once `g_observedDeaths` ground truth was wired).

**Scoreboard refresh:** after the three pdata writes, calls `dodx_broadcast_scoreboard(id)` (new in KTPAMXX 2.7.17 — sends `ScoreShort` via direct engine-func `MESSAGE_BEGIN`, matches DoD's native format byte-for-byte). Client scoreboard reflects restored values within ~100ms of team-pick, no kill-trigger needed. Earlier iteration (v1.3.1) tried calling the AMX `message_begin` Pawn native here; that path segfaulted ATL:27019 with a vtable lookup crash at `ktpamx_i386.so+0x561c3` (documented historically in CLAUDE.md since v0.10.20: "AMX message natives crashed; DODX native works from C++ level" — the same lesson the operator learned then, accidentally re-discovered here).

**Trigger semantics:** restore fires from `dod_client_changeteam` (not `client_putinserver`). At `client_putinserver` time the player is still on team 0 (pre team-pick menu), so the same-team gate inside `task_restore_player_score` always failed. `dod_client_changeteam` fires after the player picks Allies/Axis, which is the right semantic moment.

**Tested 2026-05-21 on ATL:27019 baremetal:** full SAVE (`score=2 deaths=1 validated=1`) → disconnect → reconnect → RESTORE (`score=2 deaths=1`) with immediate scoreboard refresh. End-to-end validation passed. Five deploy/test/rollback cycles between v1.0 (5/11) and v1.3.3 (5/21) — see `research/OFFSETS_RESEARCH_2026-05-21.md` for the architecture findings.

#### `research/` scratch dir + `scripts/{deploy,rollback,check}_*.py` + `scripts/recon_*.sh`

Reusable tooling from the spike work, kept around as the canonical pattern for future score-persistence-style spike + deploy + validate work:
- `deploy_spike_atl27019.py` + `rollback_spike_atl27019.py` — stop/SCP/backup/md5-verify/start cycle (Windows + WSL path autodetect, monitor-lockfile re-create, pgrep guard).
- `check_atl27019_players.py` — A2S_INFO + A2S_PLAYER UDP probe with challenge handshake.
- `recon_dod_offsets.sh` + `disas_score_funcs.sh` + `disas_death_funcs.sh` — objdump-based pdata-offset research (the workflow that confirmed `m_iObjScore` at byte 0x780, `m_iDeaths` at byte 0x784 on Ubuntu 24.04).
- `research/OFFSETS_RESEARCH_2026-05-21.md` + `research/disas.txt` + `research/disas_death.txt` + `research/crash_20260521_restore_bt.txt` + `research/ktpamx_i386.so.atl-postrollback-20260521` — disassembly outputs and the crash backtrace from v1.3.1.
- `research/dod_i386.so.atl-24.04` — production DoD binary pulled for offline analysis (md5 `4f4727b2…`).

### Notes

**Branch state:** ships on `main` but the DODX-side natives (`dodx_get_observed_deaths`, `dodx_broadcast_scoreboard`, `dodx_get/set_user_deaths`, `dodx_get/set_user_score`, separate `g_iScoreDeathsOffsetAdjust`) live on KTPAMXX branch `feature/dodx-score-persistence-spike-v1.2` and have not landed on KTPAMXX master yet. Compiling 0.10.132 against an older KTPAMXX include will fail. Fleet deploy is pending operator decision — needs (a) merge of the KTPAMXX spike branch to master + ktpamx rebuild + module deploy, AND (b) local→fleet `.new` push pipeline (currently broken — fleet is uniformly on 0.10.121 since ~Apr 30 with no `.new` files ever staged for subsequent versions).

**Production fleet impact: zero today.** 24/24 active fleet instances still on 0.10.121 + pre-spike `dodx_ktp_i386.so` (md5 `cb670f75…`). ATL:27019 spike binaries were rolled back after each test iteration; production state is consistent across the fleet.

---

## [0.10.131] - 2026-05-06

### `tests`: Tier 2 first-fire fixes — score-propagation + log_message-mirror

Two test-mode rcon bug fixes surfaced by the first end-to-end Tier 2 run on the newly-registered self-hosted runner. **Production-mode binary unaffected** (all changes inside `#if defined KTP_TEST_MODE`-gated blocks).

**1. `cmd_test_end_first_half` score clobber.** The rcon set `g_firstHalfScore[]` from args then called `handle_first_half_end()` → `save_first_half_scores()` → `update_match_scores_from_dodx()`, which **read from gamerules and overwrote** the test-supplied scores. Test gamerules score is 0-0 (no actual rounds played), so `g_firstHalfScore[]` got clobbered to 0 between the test driver call and the resulting embed. Tier 2 first-fire log evidence: `event=TEST_END_FIRST_HALF match_id=… scores=3-1` followed by `event=TEST_RESTARTHALF match_id=… h1=0-0` — same match_id, different scores within seconds. Affected tests 13 / 16 / restarthalf-resets — all asserted on h1 scores (3-1, 7-4, 3-1) and saw 0-0.

Fix: in test-mode `cmd_test_end_first_half`, also call `dodx_set_team_score(1, s1)` and `dodx_set_team_score(2, s2)` BEFORE `handle_first_half_end()` so the gamerules read-back returns the test-supplied values. Bonus: also pre-set `g_matchScore[]` for the same reason.

**2. `cmd_test_fire_match_start_log` log dir mismatch.** The rcon called `log_message("KTP_MATCH_START …")` which writes to the engine log directory `dod/logs/L*.log`. But `tests/integration/log_tail.py:_logs_dir` polls the AMXX log directory `dod/addons/ktpamx/logs/L*.log`. Production is fine (the engine path is the load-bearing route to HLStatsX UDP via `logaddress_add`); the test was looking in the wrong dir.

Fix: `cmd_test_fire_match_start_log` now ALSO calls `log_amx("KTP_MATCH_START …")` so the same line lands in the AMXX log dir that `wait_for_log_substring` polls. Append `[test-mode mirror]` suffix on the log_amx variant so an operator reading both logs concurrently can tell them apart.

#### Cross-references

- KTPInfrastructure Tier 2 first-fire artifacts (uploaded as `tier2-failure-artifacts-25454115479` on 2026-05-06)
- KTPInfrastructure `tests/integration/test_match_flow_spine.py:42` — version pin bumped 0.10.130 → 0.10.131 in lockstep

---

## [0.10.130] - 2026-05-05

### Added
- **Test-mode `amx_ktp_test_forcereset` rcon** — bypasses the production `.forcereset` chat-confirmation flow (which requires the admin to type the command twice within 10s) and calls `execute_force_reset()` (KTPMatchHandler.sma:6513-6703) directly with synthetic admin metadata ("test_admin"/STEAM_0:0:99999999/127.0.0.1). Unblocks Tier 2 Match-flow Session 4b admin-recovery tests.
- **Test-mode `amx_ktp_test_restarthalf` rcon** — bypasses the `.restarthalf` chat-confirmation flow and calls `execute_restart_half()` (KTPMatchHandler.sma:6772-6834). Enforces production preconditions (live, half=2, not-OT) at the rcon layer with `KTP_TEST_RESTARTHALF: ERROR <reason>` responses for clean test failures.

### Notes
- Production-mode binary BYTE-IDENTICAL to 0.10.129 except for the version string. Both new rcons + handlers are inside `#if defined KTP_TEST_MODE`-gated blocks; production builds (no flag) compile to zero bytes.
- KTPInfrastructure Tier 2 Session 4b consumes these — see `tests/integration/test_match_flow_admin_recovery.py`.

---

## [0.10.129] - 2026-05-05

### Changed
- **Test-mode `cmd_test_setup_match` now sets `g_disableDiscord` per match type** — mirrors production:
  - `MATCH_TYPE_SCRIM` → `g_disableDiscord = true` (matches `cmd_start_scrim` line 5850; Discord notifications skipped entirely for scrim)
  - All other types (`COMPETITIVE`, `12MAN`, `DRAFT`, `KTP_OT`, `DRAFT_OT`) → `g_disableDiscord = false`
- Unblocks Tier 2 Match-flow Session 4 alt-match-type tests (`test_match_flow_match_types.py`): scrim now correctly produces zero Discord POSTs in test mode (it didn't before — the flag stayed at the prior test's value, leading to spurious posts when running scrim after a non-scrim test).

### Notes
- Production-mode binary BYTE-IDENTICAL to 0.10.128 except for the version string. The new logic is inside `cmd_test_setup_match` which is wrapped in `#if defined KTP_TEST_MODE`-gated blocks; production builds (no flag) compile to zero bytes.

---

## [0.10.128] - 2026-05-05

### Added
- **Test-mode `cmd_test_end_match` now calls `send_ac_match_end(g_matchId)`** — mirrors production match-end (`KTPMatchHandler.sma:785`). Unblocks Tier 2 Match-flow Session 3 Phase 2c test 17 (AC `/api/match/end` POST). FakeRelay 2026-05-05 added the `/api/match/end` route to support this.

### Notes
- Production-mode binary BYTE-IDENTICAL to 0.10.127 except for the version string. The new `send_ac_match_end()` call is inside `cmd_test_end_match` which is wrapped in `#if defined KTP_TEST_MODE`-gated blocks; production builds (no flag) compile to zero bytes.

---

## [0.10.127] - 2026-05-05

### Added
- **Test-mode `amx_ktp_test_fire_match_start_log` rcon** — emits the `KTP_MATCH_START` `log_message` (HLStatsX UDP + L*.log) and `event=ROUNDLIVE_MATCH_START_LOG` `log_ktp` line that production fires from `task_roundlive_match_context()` (`KTPMatchHandler.sma:1480-1499`) on engine round-live. The production task gates on the engine's `RoundState=1` event which doesn't fire in test environment without a real round; this rcon lets Tier 2 tests assert the log-line emission directly. Half-text format mirrors production: "1st"/"2nd"/"OTN".
- **Unblocks Tier 2 Match-flow Session 3 Phase 2b test 8** (HLStatsX `KTP_MATCH_START` log line via log_tail). Test 7 (DODX `event=FWD_MATCH_START` log_ktp) needs no plugin change — production's `task_deferred_discord_fwd` (already scheduled by `cmd_test_advance_live`) emits it.

### Notes
- Production-mode binary BYTE-IDENTICAL to 0.10.126 except for the version string. The new rcon and its handler are inside `#if defined KTP_TEST_MODE`-gated blocks; production builds (no flag) compile to zero bytes.

---

## [0.10.126] - 2026-05-05

### Added
- **Test-mode `amx_ktp_test_abandon_match` rcon** — emits the production-shape 2nd-half-abandon Discord embed update ("MATCH ENDED (2nd half) - 1st half: %s %d - %d %s" — `KTPMatchHandler.sma:4284-4288`) using the currently-set `g_team1Name`/`g_team2Name`/`g_firstHalfScore[1/2]` state. Unblocks Tier 2 Match-flow Session 3 Phase 2a test 16 (abandon-shape embed assertion). The full localinfo-driven abandon-detection path (production runs from `plugin_cfg`/map-load) is too complex to drive from a single test rcon; the player-visible Discord-update side-effect — which is what test 16 pins — is shipped here. HLStatsX `abandoned_2nd_half` log + `dodx_flush_all_stats() type=abandoned_2nd_half` flushing remain operator-checked manually during real matchday recovery drills.

### Notes
- Production-mode binary BYTE-IDENTICAL to 0.10.125 except for the version string. The new rcon and its handler are inside `#if defined KTP_TEST_MODE`-gated blocks; production builds (no flag) compile to zero bytes.

---

## [0.10.125] - 2026-05-05

### Added
- **Test-mode `amx_ktp_test_end_first_half <s1> <s2>` rcon** — drives the production `handle_first_half_end()` path (`KTPMatchHandler.sma:939-1023`) with the supplied half-1 scores. Sets `g_firstHalfScore[1/2]`, calls `handle_first_half_end()` to emit the "1st Half Complete - Score: X-Y" Discord embed update + KTP_HALF_END HLStatsX log + `dod_stats_flush(id)` per-client via `dodx_flush_all_stats()`, then immediately `remove_task()`s the halftime watchdog so the test environment doesn't get a forced map reload after 10s. Unblocks Tier 2 tests 13/14 (half-transition Discord embed assertions).

### Notes
- Production-mode binary BYTE-IDENTICAL to 0.10.124 except for the version string. The new rcon and its handler are inside `#if defined KTP_TEST_MODE`-gated blocks (registration at line 3680, handler near `cmd_test_end_match`); production builds (no flag) compile to zero bytes.
- KTPInfrastructure Tier 2 Match-flow Session 3 Phase 2a tests 13/14/15 consume this — see `tests/integration/test_match_flow_discord.py`.

---

## [0.10.124] - 2026-05-05

### Changed
- **Test-mode `amx_ktp_test_end_match` now calls `dodx_flush_all_stats()`** — mirrors the production match-end flow per CLAUDE.md "Match Flow" section, which calls the native at half/match end to fire `dod_stats_flush(id)` per connected player for HLStatsX correlation. Previously the test rcon only fired `g_fwdMatchEnd` but left the DODX side untouched, which meant the Tier 2 `test_dod_stats_flush_fires_on_match_end` integration test had no way to drive that forward without a separate dispatch primitive. Test-mode-only behavior change — `cmd_test_end_match` is fully gated by `#if defined KTP_TEST_MODE`, so production binary stays byte-identical to 0.10.123 (only the version string differs).

### Notes
- Production-mode binary BYTE-IDENTICAL to 0.10.123 except for the version string. `dodx_flush_all_stats()` call is inside `cmd_test_end_match` which is wrapped in `#if defined KTP_TEST_MODE` — production builds (no flag) compile to zero bytes for the entire test-mode block.
- KTPInfrastructure Tier 2 Phase 4 (DODX forward-firing) consumes this — see `tests/integration/DODX_FORWARD_FIRING_DESIGN.md`.

---

## [0.10.123] - 2026-05-05

### Changed
- **Test-mode `amx_ktp_test_advance_live` now schedules the production Phase-2 deferred-fwd task** — previously the rcon fired `ExecuteForward(g_fwdMatchStart, ...)` inline and explicitly skipped `task_deferred_discord_fwd`, on the theory that the deferred path needed real DODX state. Confirmed safe to schedule on an empty server: `capture_roster_snapshot()` no-ops with zero connected players, `update_server_hostname()` is pure string-ops, and `send_match_embed_create()` is the path KTPInfrastructure integration test 9 needs to assert on. The rcon now `set_task(0.2, "task_deferred_discord_fwd", ...)` and removes the inline `ExecuteForward` (the deferred task fires it on line 7426 — keeping both would double-fire the multi-forward and double-log to KTPWitness JSONL). `task_deferred_stats` still skipped (real DODX context required for `dodx_flush_all_stats` / `dodx_reset_all_stats`).
- **Test-mode `amx_ktp_test_advance_pending` now emits `PENDING_BEGIN` log line for production-shape parity** — the real production event lives inside `task_enter_pending_phase` (line 7287), which the test rcon bypasses (it calls `enter_pending_phase()` directly to avoid the 0.1s deferred delay). Downstream log scrapers + integration test 4 gate on the `PENDING_BEGIN` event name; previously the rcon only emitted `PENDING_ENFORCE`, leaving test 4 timing out on a log line that was never logged in the test path.
- **Test-mode `amx_ktp_test_end_match` now emits the production-shape match-end Discord embed update** — calls `send_match_embed_update("MATCH COMPLETE - Final: %d-%d - %s")` mirroring `KTPMatchHandler.sma:776`. The update is gated on `g_discordMatchMsgId` being set (no-op with `event=DISCORD_EDIT_SKIP reason=no_msg_id` if create-side hasn't run first). Required for KTPInfrastructure integration test 9b (paired create+edit assertion).
- **Test-mode `amx_ktp_test_reset` now resets Discord-emission globals** — sets `g_disableDiscord = false` (insulates Discord-emission tests from match-type ordering — `.scrim` sets `g_disableDiscord = true`, and without an explicit reset a SCRIM-before-COMPETITIVE test order would silently lose the embed POST), clears `g_discordMatchMsgId` + `g_discordMatchChannelId` (prevents a stale message ID from a prior test's create-side from accidentally PATCHing through the next test's `send_match_embed_update`), and resets `g_lastEmbedScore[1]/[2]` to sentinel `-1` (prevents a future test that exercises `task_periodic_score_save` from suppressing the first 0-0 embed-update as "no change" from a stale prior-test 100-50). Code-review-flagged 2026-05-05 — latent trap, no current test triggers it but hardening prevents future regressions.

### Added
- **Test-mode `amx_ktp_test_reload_discord_config` rcon** — calls `load_discord_config()` to pick up a swapped `discord.ini` without a full plugin_init re-fire (which requires changelevel + ~15s round trip). Intended for integration test 9c (auth-secret rotation negative-path), but discovered during 0.10.123 wiring that secret rotation at runtime is structurally blocked: `g_curlHeaders` is a persistent curl slist (`KTPMatchHandler.sma:3728-3730`, built once at plugin_init, never freed for UAF safety per memory `amxxcurl_shutdown_race_2026-05-04`). The rcon DOES correctly re-read the file into globals — it's just that the X-Relay-Auth header in the slist stays frozen at the boot-time secret. Test 9c is now skip-marked with that explanation; auth-rejection routing is covered by the 11 FakeRelay mock-side smokes in `tests/integration/test_fake_relay.py`. Rcon useful for future tests that swap channel IDs or relay URLs (those don't hit the slist freeze).

### Notes
- **Production binary byte-identical** to 0.10.122 — every change lives entirely inside the `#if defined KTP_TEST_MODE`-gated block (line 7665-7889 + the test-mode rcon registrations at lines 3664-3688 in `KTPMatchHandler.sma`).
- **Test consumers must allow ~200ms post-rcon polling** for the forward-fire side-effects (KTPWitness JSONL row, `log_ktp event=FWD_MATCH_START` line, Discord embed POST). Existing `wait_for_witness_event` and `wait_for_log_event` use ≥3s timeouts so they tolerate the delay; `EXPECTED_KTPMATCHHANDLER_VERSION` in `tests/integration/test_match_flow_spine.py` bumped to 0.10.123.
- **Test 9b also requires waiting for async msg-ID capture** — the `/reply` POST returns a fake message ID in the response body, and `discord_embed_callback` parses it into `g_discordMatchMsgId` on the next frame after curl resolves. Tests poll on the `_ktp_dmsg` localinfo mirror to know when capture has completed, then trigger end_match.

### Result
- **Tier 2 integration suite: 17 passed, 1 skipped** (test 9c the documented skip). Spine tests 1/3/4/6 + Discord tests 9/9b green end-to-end against real `hlds_linux` on WSL ext4. First fully-validated Tier 2 run in the project's history.

---

## [0.10.122] - 2026-05-02

### Added
- **Test-mode build flag (`-DKTP_TEST_MODE`)** — adds RCON commands that drive the match-flow state machine directly + read back internal state. Disabled in production builds. Required for KTPInfrastructure Tier 2 match-flow integration tests.
  - **Design:** state-machine direct manipulation with synthetic captains, NO fake clients. Production servers run KTPAMXX in REHLDS extension mode (no Metamod) with only `amxxcurl` / `reapi` / `dodx` modules loaded; fakemeta is unavailable, so `EngFunc_CreateFakeClient` / `DLLFunc_ClientPutInServer` are off-limits. The test-mode rcons set `g_matchType` / `g_preStartPending` / `g_matchLive` / `g_currentHalf` / synthetic `g_captain1_*` + `g_captain2_*` directly and fire the same `ktp_match_start` + `ktp_match_end` multi-forwards production code fires. Integration tests assert on forward-firing + state transitions; chat-layer routing is out of scope for Tier 2 v1 (Tier 1 smoke covers plugin-load + rcon path).
  - `compile.sh` accepts `KTP_TEST_MODE=1` env var. When set, passes `KTP_TEST_MODE=1` positional arg to amxxpc and outputs to `compiled/test/KTPMatchHandler.amxx`. Default (no env var) byte-identical to prior behavior; production deploys remain unaffected.
  - **State-machine rcons:** `amx_ktp_test_setup_match <matchType> [<map>]` (sets PRESTART + synthetic captains + match_id `<systime>-TEST`), `amx_ktp_test_advance_pending` (calls `enter_pending_phase("test_harness")`), `amx_ktp_test_advance_live <half>` (sets matchLive + fires `ktp_match_start`), `amx_ktp_test_end_match <s1> <s2>` (fires `ktp_match_end` + logs `KTP_MATCH_END`), `amx_ktp_test_reset` (clears all state for test teardown).
  - **State readback rcons:** `amx_ktp_test_get_state` (one-line JSON of `matchType`/`currentHalf`/`matchLive`/`isPaused`/`matchId`/`score1`/`score2`/`techBudget1`/`techBudget2`/`matchPending`/`captain1`/`captain2`/`readyCount`), `amx_ktp_test_get_localinfo <key>` (read-through to `get_localinfo` for `_ktp_h1`/`_ktp_state`/`_ktp_otst` inspection).
  - **Test-mode cvar:** `ktp_test_skip_ready_count` (default 0; `1` → `get_required_ready_count()` returns 1 — only relevant if a future test exercises chat-layer ready dispatch via real clients).
  - All rcons gated `ADMIN_RCON` so they cannot be issued from chat. Test-mode block compiles to zero bytes when `-DKTP_TEST_MODE` is not defined; production binary is byte-identical to 0.10.121's pre-flag state.

---

## [0.10.121] - 2026-04-28

### Fixed
- **2nd-half / OT continuation `.ready` prompt missed by players in role-select VGUI** — investigation triggered by user-reported "spotty .ready HUD" on NY1 04/26 dod_armory_b6 match (Play4Fun vs nein2five). Restoration timeline forensic on the engine log showed the bug clearly: `restore_match_context_from_localinfo` runs synchronously inside `plugin_cfg`, which fires **before** any client has reconnected to the new map (`entered the game` events come 1-3s later in the engine log). The previous code's `announce_all` block ("=== 2nd HALF ===" / "Type .ready" / etc.) was broadcast into a server with zero connected clients — and HL1/DoD chat is not replayed for late arrivals, so nobody ever saw it. Players then auto-rejoined teams (engine memory) and landed in DoD's **role-select VGUI menu**, which obscures the pending HUD at `y=0.15`. Result: until a player picked a class and spawned in, they had no surface telling them to type `.ready`. Time-from-restore-to-first-ready stretched to **48s on match 4** and **54s on match 5** (vs 8-11s on matches with faster role-pickers).
- **Fix:** defer the announce block to `+3s` post-restoration via two new public callbacks (`task_continuation_announce` for the full banner, `task_continuation_reminder` for shorter "Type .ready" pings). Schedule additional reminders at `+13s` and `+23s` so a player still cycling through role-select gets at least 3 chat hits before the standard 30s `unready_reminder_tick` cadence kicks in. Chat overlays VGUI menus in DoD even when HUDs don't, so chat is the reliable surface during the role-select window. Both 2nd-half and OT-round restoration paths get the same treatment (the OT path's announce block was longer — regulation score, OT total, side-mapping line, ".ready for OT round X" — but suffered identically from the synchronous-broadcast-into-empty-server timing). The "=== 2nd HALF DETECTED ===" `set_hudmessage` (8s holdtime) stays synchronous; if the player is still in role-select 8s in, the chat path covers them.
- New task IDs `g_taskContinuationAnnounceId = 55629` and `g_taskContinuationReminderId = 55630` (uses +1 for the second reminder slot). All three removed in `plugin_end` to prevent leaks across plugin reloads.

### Notes
- This does **not** alter the synchronous in-engine state restoration (matchPending=1, roster, scores, captains, Discord IDs, tech budgets, etc.) — those still happen at `plugin_cfg` time exactly as before. Only the player-visible `announce_all` chat is deferred. State restoration is plugin-internal and happens correctly regardless of client connection state.
- Investigation forensics (75 fleet 2nd halves audited; 4 zero-ready abandoned, all NewYork weekday 1.3 Community 12mans; deep dive on user's NY1 04/26 16:40:13 match showing the team-rejoin-then-stuck-in-role-select pattern) captured in the conversation that produced this fix. The earlier suspect — `PFN_CHANGELEVEL_CANCEL_PENDING` watchdog spuriously firing during 2nd-half pending — was empirically disproved (zero `pending=1` fires fleet-wide, 7-day window).

---

## [0.10.120] - 2026-04-28

### Refactored
- **Extracted `dispatch_changelevel_match_end()` from `OnChangeLevel` + `OnPfnChangeLevel`** — both hooks duplicated the first-half-end / OT-round-end / second-half-end decision tree (`process_*_changelevel` calls, `SetHookChainArg` redirects, `g_changeLevelHandled` reset semantics). The intentional divergence (pfn-only debounce + watchdog + prestart-cancel) stays in the per-hook bodies; only the shared dispatch was hoisted into a single helper that takes an `isPfnHook` flag for log-tag selection. ~70 lines deduplicated. All log-event names preserved verbatim (`CHANGELEVEL_*` from `OnChangeLevel`, `PFN_*` from `OnPfnChangeLevel`) so post-mortem log greps and parsers are unaffected. Closes the deferred item from 0.10.118's review-pass notes.

### Added
- **Tie-end recovery hint announces the OT command + password syntax** — when a match ends tied (regulation), chat now shows the exact command players need to start overtime: `.ktpOT <password>` for competitive matches, `.draftOT` for draft matches. Prior behavior: `MATCH COMPLETE!  Match tied!` chat block, then silence — players had to remember the exact command and case. Closes Issue 2 of the CHI2 2026-04-26 incident (silent-rejection UX) at the leverage point: players who don't have to guess the syntax are far less likely to mistype it. The deeper "fuzzy-match `.kpt` typos to `.ktp`" gap remains open as documented in TODO; that's `Low` priority and acceptable to defer. Hint also fires from `finalize_completed_second_half` (post-restart recovery path), so a server crash during intermission still surfaces the recovery command on relaunch. No-op for scrim/12man (no OT recovery path).

---

## [0.10.119] - 2026-04-28

### Changed
- **GAME PAUSED HUD moved from left edge (x=0.01) to right side (x=0.55)** — admin reported during 2026-04-27 matchday that AMXX's `.kick` menu (left-side overlay) overlapped the pause HUD when kicking a disconnected player during an auto-DC pause, making both unreadable simultaneously. Right-side positioning clears the menu space. Leading 2-char indents on each HUD line removed since they were left-edge margin and no longer serve a purpose at x=0.55. Very long player names in the "By:" line may clip near the right edge — acceptable trade-off; left-side overlap with the kick menu was the worse failure mode.

### Cleanup (added by amend, same release)
- **Re-inlined `_cmd_ready_*` stage helpers back into `cmd_ready`** — 0.10.114 (2026-04-23) had split `cmd_ready` into 5 public helpers (`_cmd_ready_prechecks`, `_cmd_ready_identity`, `_cmd_ready_track_captain`, `_cmd_ready_update_roster`, `_cmd_ready_broadcast`) so AMXX's function-level profiler could name the culprit stage on the next ~163ms `will_start=0` `.rdy` spike. 2026-04-28 fleet-wide grep across 96h post-JIT data (including Sunday matchday): **0 events vs ~6 expected at pre-JIT baseline**. Verdict: JIT activation alone (fleet-wide `debug` flag strip 2026-04-23) killed the spikes — the cost was Pawn-compute-dominant (announce_all loop, log formatting, get_ready_counts 32-slot scan), running interpreted, made ~5-10× cheaper by JIT. Helpers were vestigial (the AMXX function profiler is debug-flag-gated and that flag was stripped fleet-wide same day). Re-inlined as a mechanical undo — zero logic change. Engine-level `[KTP_OPCODE]` alerts remain functional on the outer `cmd_ready` if regression ever recurs.

### Notes
- Other pause-related HUDs (pending HUD x=0.01 line 3093, prestart HUD x=0.01 line 3188, continuation HUD centered line 3177) NOT moved. They run during `.ready` / pre-confirm phases where admin kicks are uncommon. If overlap reports come in for those phases, mirror this change.
- DoD's centered "Paused" text remains suppressed by `ktp_silent_pause=1` (set in `execute_pause`).
- `.confirm` path also clean post-JIT — 63 `event=PRECONFIRM` invocations on NY alone in the same 96h window, 0 spike alerts. `cmd_pre_confirm` validated, no further action needed.

---

## [0.10.118] - 2026-04-28

### Fixed (post-review pass)
- **Tech budget persistence in 2nd half / OT** — `save_state_to_localinfo()` was guarded behind `if (g_currentHalf == 1)` at two sites where tech-pause budgets get deducted: the unpause-countdown finish path (`KTPMatchHandler.sma:2940`) and `handle_resume_request`'s freeze-on-resume path (`KTPMatchHandler.sma:4633`). For 2nd-half and OT pauses, the deduction lived in-memory only — a server crash between `.resume` and the actual unpause-end returned the spent tech budget to the team. Competitive integrity issue in OT where budgets are tight by design. Removed both guards; localinfo write is cheap (single `set_localinfo`) and now happens unconditionally on each tech-budget mutation.
- **`escape_for_json` missing tab + control-char handling** (`ktp_matchhandler_discord.inc:185-198`) — escapes `"` / `\` / `\n` and drops `\r`, but tab characters (0x09) fell through verbatim, producing invalid JSON if a player name happened to contain a tab byte (rare, but possible via some client exploits). Added explicit `\t` → `\\t` escape and a defensive filter that silently drops other ASCII control chars (0x01-0x08, 0x0B-0x0C, 0x0E-0x1F). Without this, a single bad name would 400 the entire Discord embed.

### Process notes (no code change)
A `ktp-code-review` audit pass on 2026-04-28 surfaced 14 candidate findings; 2 were real and fixed above (A3, D2). The other 12 turned out to be agent false-positives — manual verification against the source showed each was either already handled, misread, or based on fabricated AMXX semantics. No regression-worthy issues left from that pass. One real-but-deferred item: `OnChangeLevel` and `OnPfnChangeLevel` share ~50% of their match-end dispatch bodies; the divergence between them is intentional (pfn-only debounce + watchdog) but the shared portion would benefit from extraction. Filed as a separate TODO — too risky for a ride-along commit on a fix branch.

---

## [0.10.117] - 2026-04-28

### Fixed
- **`.ktpOT <password>` and `.draftOT` silently rejected when typed with arguments** — root-caused 2026-04-26 from CHI2 incident `1777258229-CHI2`: 299-299 tied draft, players spent 6 minutes typing `.ktpot seasonNein` (lowercase, correct password) with zero plugin response. Eventually `.ktpOT seasonNein` (case-correct) worked. Investigation confirmed the bug is broader than case-sensitivity:
  - `register_clcmd("say .ktpOT", "cmd_start_ktp_ot")` matches `CMD_ARGV(1)` against the registered `.ktpOT` token via `stricmp` — already case-insensitive at the AMXX level.
  - **But** the engine packages chat content as a single quoted token, so `say ".ktpOT seasonNein"` sets `CMD_ARGV(1)=".ktpOT seasonNein"` (the FULL chat string). `stricmp(".ktpOT", ".ktpOT seasonNein")` ≠ 0 → no match, regardless of case.
  - The `.ktpOT seasonNein` form that worked at 23:41:55 only triggered through an accidental fallthrough in `cmd_say_hook`'s `.ktp` 4-char prefix check, which then failed its `args[4]==' '` guard and didn't actually fire `cmd_match_start` either. The `PRESTART_BEGIN` at 23:42:02 came from a different code path (still narrowing).
- **Fix:** route `.ktpot`/`.ktpOT`/`.draftot`/`.draftOT` (and `/ktpot`/`/draftot`) through `cmd_say_hook` and `cmd_say_team_hook` using `equali` prefix matching, the same pattern `.ktp <password>` already uses successfully. Handles all case variants (`.ktpOT`, `.ktpot`, `.KTPOT`, `.KtPoT`, etc.) and both no-args + with-args forms.
- **Match password comparison made case-insensitive** — `cmd_match_start` previously used `equal()` (case-sensitive) for `.ktp` / `.ktpOT` password validation. Match-day passwords are typed under tournament pressure; capitalization mistakes (`seasonNein` vs `seasonneiN` vs `Seasonnein`) shouldn't gate the entire OT flow. Now uses `equali()`. ktp.ini's `match_password` value remains the canonical form for documentation; any case variant accepted at runtime. Same chichi 2026-04-26 incident — beyond the case-sensitive command name, the password attempts also varied in case (`seasonneiN`, `seasonnein`, etc) and would all silently fail; this side of the fix removes that source of confusion too.
- **Out of scope (filed for follow-up):** silent-rejection UX for malformed `.kt*`/`.draft*` commands, and the `.ktpOT` continuation-vs-fresh-start semantics question. See TODO.md "KTPMatchHandler: `.ktpOT` UX issues" for issues 2 and 3.

### Notes
- Pre-existing `register_clcmd("say .ktpOT", ...)` and `.ktpot` lines kept for the no-args bare-command case (which works correctly since `CMD_ARGV(1)=".ktpOT"` exactly). They're now redundant for chat (cmd_say_hook handles both cases) but cover console invocations and don't hurt.

---

## [0.10.116] - 2026-04-25

### Added
- **`amx_ktp_versions` rcon command** via new shared include `ktp_version_reporter` (lives in `KTPAMXX/plugins/include/`). Each KTP plugin that adopts the include calls `KTP_RegisterVersion(PLUGIN_NAME, PLUGIN_VERSION)` from `plugin_init()`. The first-loaded plugin registers the rcon command (ADMIN_RCON); all subsequent plugins append their info to a shared localinfo registry. Output is a fixed-width table: `name | version | build SHA | build time (UTC)`.
- **Build-time SHA + time injection** — `compile.sh` now generates a temp `build_info.inc` containing `#define KTP_BUILD_SHA "..."` and `#define KTP_BUILD_TIME "..."` from `git rev-parse --short HEAD` + `date -u`. The shared include uses `#tryinclude` with "unknown" fallback so off-toolchain compiles still work. SHA is suffixed `-dirty` if the working tree has uncommitted changes.

### Why
- First concrete deliverable for the test infrastructure plan (`KTPInfrastructure/TEST_INFRASTRUCTURE_PLAN.md`). Also a Tier 2 prerequisite — pre-deploy integration tests need to assert "the plugin we tested is the plugin that's loaded."
- Useful standalone for ops: `rcon amx_ktp_versions` answers "is what's actually running what we deployed?" without SSH'ing the host.
- Distinct from the existing `/ops versions` AdminBot command (which md5sums 3 specific files); this is a per-plugin reporter that scales across the whole KTP plugin set.

### Adoption
- KTPMatchHandler is the canary (this release). Other KTP plugins (KTPHLTVRecorder, KTPCvarChecker, KTPFileChecker, KTPAdminAudit, KTPGrenades, KTPPracticeMode, KTPScoreTracker) will adopt in subsequent releases — onboarding is two lines: `#include <ktp_version_reporter>` + `KTP_RegisterVersion(PLUGIN_NAME, PLUGIN_VERSION);` in `plugin_init`, plus the compile.sh build_info template.

### Bugfix
- **`compile.sh` temp-dir nesting fix** — `cp -r "$KTPAMXX_INCLUDES" "$TEMP_BUILD/include"` had `cp -r src dst` semantics that nest the source dir inside `dst` if `dst` already exists. Pre-existing copies of old includes survived from the first-ever run; new shared includes added later landed at `/tmp/ktpbuild/include/include/...` and were invisible to amxxpc. Added `rm -rf "$TEMP_BUILD"` before the first `mkdir`. This bug almost certainly affects every other KTP plugin's compile.sh that follows the same template — apply the same fix when onboarding subsequent plugins to `ktp_version_reporter`.

---

## [0.10.115] - 2026-04-24

### Added
- **KTPAntiCheat API integration (Gap 2 — match_id linkage)** — Plugin now announces match start and end to the KTPAntiCheat API so uploaded AC session ZIPs can be correlated to specific KTP matches. AC client polls the API to learn which match a player is in based on the `server_endpoint` it resolved from the DoD process cmdline.
  - **New config file** `<configsdir>/ac.ini` with `api_base_url` and `server_secret` keys. **Optional — absent file means AC integration is a silent no-op.** Template at repo root.
  - **New plugin_cfg initialization**: builds `{ip}:{port}` server endpoint once, loads `ac.ini`, initializes a persistent curl slist with `X-Server-Secret` header (separate from the Discord slist to avoid async header-lifecycle issues — same design as the KTPHLTVRecorder v1.5.1 fix).
  - **New stocks**: `load_ac_config()`, `send_ac_match_announce(matchId)`, `send_ac_match_end(matchId)`, `ac_callback(curl, code)` — all gated on `#if defined HAS_CURL`.
  - **Announce call** fires after each `ExecuteForward(g_fwdMatchStart, ...)` (1st half, 2nd half, and each OT round). Idempotent on API side (upsert keyed on `match_id + server_endpoint`), clears `ended_at` so the match row stays active across halves.
  - **End calls** fire after every `ExecuteForward(g_fwdMatchEnd, ...)` site — 6 total, covering regulation end, OT completion, OT round-limit fallback, 2nd-half-abandoned restoration, OT-abandoned restoration, and alternate cleanup path. API only updates rows with `ended_at IS NULL`, so double-fires are safe no-ops.
  - Every AC HTTP event emits a `log_ktp("event=AC_*")` line for observability — `AC_CONFIG_LOAD`, `AC_SERVER_ENDPOINT`, `AC_CURL_HEADERS_INIT`, `AC_MATCH_ANNOUNCE_SEND`, `AC_MATCH_END_SEND`, `AC_HTTP_OK`, `AC_HTTP_ERROR`, `AC_CURL_ERROR`.
  - **Zero behavior change when ac.ini is absent** — existing fleet continues working unchanged until the file is deployed.

### Notes
- This is Phase 1 of the KTPAntiCheat integration plan documented in `KTPAntiCheat/docs/INTEGRATION_PLAN.md`. Phases 2+ (HWID bans, Discord verdicts, admin bot, .ready enforcement) will follow in subsequent releases.
- Plugin version visible in logs at `plugin_init`; no user-facing commands added.

---

## [0.10.114] - 2026-04-23

### Added
- **Per-stage AMXX profiling for `cmd_ready` will_start=0 path** — Split the monolithic `cmd_ready` into five discrete public helpers (`_cmd_ready_prechecks`, `_cmd_ready_identity`, `_cmd_ready_track_captain`, `_cmd_ready_update_roster`, `_cmd_ready_broadcast`) so AMXX's built-in function-level profiler will report per-stage execution times when the recurring ~163ms mid-count `.rdy` spike next fires. 0.10.113's defer patch covered only the `will_start=1` match-start branch (verified with 2026-04-22 ATL1 match-start = 4.7ms), but fleet telemetry since 2026-04-17 shows persistent ~163ms ± 0.5ms spikes on NY2/NY3 during `will_start=0` mid-count handling (ORTIN 163.576ms, uuuuuuksiiGp 163.125ms × 2, BurNNNNN's 164.358ms, zG.-- 163.404ms, by! 163.414ms). The tight clustering at ~163ms smells like a deterministic blocking call (sync HTTPS RTT, disk flush, or peer-plugin say hookchain) rather than compute variance — per-stage profiling will name the offender instead of blaming the whole function.
- No behavior change: the helpers are mechanical cuts of the original code. Once the profiler identifies the offending stage, we'll fix the specific call site and likely re-inline the stages. If NO helper fires ≥50ms on the next spike but `cmd_ready` itself still does, the cost is outside any profiled Pawn function (i.e., a peer-plugin `say` hookchain handler running in the same `clc_stringcmd` dispatch), which will redirect the investigation.

---

## [0.10.113] - 2026-04-19

### Changed
- **Defer match-start `exec_map_config` + `mp_clan_restartround` server_exec to a +0.05s task** — 2026-04-18 fleet telemetry (NY1 `say ".rdy"` 140.5ms, NY1 `say ".ready"` 162.0ms, and similar on NY2) showed `cmd_ready`'s match-start branch synchronously running a map config file exec and a restartround broadcast inside the player's `clc_stringcmd` dispatch. That blocked the engine's per-packet processing for 140-162ms, which showed up as read-dominant `[KTP_SPIKE]` events and was misidentified as a "frag=0 single heavy packet" engine issue on initial review. Root cause is plugin-side: `exec_map_config()`'s internal `server_exec()` was parsing a ktp_*.cfg with dozens of cvar sets, plus the separate `mp_clan_restartround 1; server_exec()` broadcast to all clients, all synchronously in the handler path.
  - New `task_apply_match_config_and_start` runs at +0.05s (Phase 0.5, slotted between Phase 0's synchronous state mutations and Phase 1's 0.1s deferred stats flush).
  - OT state setup stays sync because subsequent code in the same frame reads `g_inOvertime` / `g_otRound`.
  - 50ms delay between `.rdy` response and restart countdown start is imperceptible (round countdown is ~1s).
  - Expected telemetry impact after deploy: `[KTP_OPCODE] ... cmd="say .ready" time=Xms` drops from 140-162ms to low single digits; the config/restart work moves to a separate (non-KTP_OPCODE) frame visible via `[KTP_PROFILE]` / `[KTP_SPIKE]` without a corresponding `KTP_OPCODE` line.

---

## [0.10.112] - 2026-04-02

### Fixed
- **OT scores buffer overflow** — `ot_scores[256]` was too small for `MAX_OT_ROUNDS` (31) rounds of serialized scores. Each round needs ~12 bytes (`65535,65535|`), requiring up to 372 bytes. Increased to 512. Triggered in extended OT matches (round 16+) causing stack corruption and potentially corrupted localinfo state.

---

## [0.10.111] - 2026-04-03

### Fixed
- **Pause chat relay broken since KTPAMXX dedup (v2.7.3)** — `handle_pause_chat_relay` was silently dropped because KTPAMXX's command dedup prevents the same plugin from registering two handlers for the same command string ("say"). Both `cmd_say_hook` and `handle_pause_chat_relay` registered for "say" — the second was deduped. Merged pause chat relay logic directly into `cmd_say_hook` and new `cmd_say_team_hook`. Non-command chat (no `.` or `/` prefix) is now relayed via `client_print` during pause with the player's name.

---

## [0.10.110] - 2026-03-26

### Fixed
- **Score persistence broken since v0.10.104 — root cause: `dod_get_team_score()` returns 0 in extension mode** — `update_match_scores_from_dodx()` used `dod_get_team_score()` which reads DODX's message-tracked `AlliesScore`/`AxisScore` variables. In KTPAMXX extension mode, DODX's `Client_TeamScore` message handler never receives TeamScore messages (message dispatch doesn't reach the C++ handler), so these variables stay permanently 0. Switched to `dodx_get_team_score()` which reads team scores directly from gamerules memory — always has correct live values regardless of message dispatch. Also restored `update_match_scores_from_dodx()` call in `save_first_half_scores()` since the gamerules read is safe during changelevel (gamerules isn't zeroed until after the hook chain completes).
- **Removed v0.10.108 incorrect fix** — The v0.10.108 removal of `update_match_scores_from_dodx()` from `save_first_half_scores()` was based on wrong diagnosis (assumed DODX zeroed scores during changelevel). The real issue was `dod_get_team_score()` always returning 0, not DODX zeroing at changelevel.
- **Removed v0.10.109 diagnostic logging** — `PERIODIC_SCORE_DEBUG` and `HALFTIME_SCORE_DEBUG` removed now that root cause is confirmed.

---

## [0.10.109] - 2026-03-26

### Added
- **Diagnostic logging for score tracking** — Unconditional `PERIODIC_SCORE_DEBUG` log in `do_periodic_score_save()` that always prints raw `dod_get_team_score()` values alongside `g_matchScore` state, regardless of whether scores changed. Also added `HALFTIME_SCORE_DEBUG` log in `save_first_half_scores()` to capture raw DODX values at the exact moment of halftime save. Purpose: determine whether DODX native returns 0 during live play (DODX message dispatch broken) or returns correct values (KTPMatchHandler state tracking broken).

---

## [0.10.108] - 2026-03-25

### Fixed
- **Halftime scores saved as 0-0 — root cause found** — `save_first_half_scores()` called `update_match_scores_from_dodx()` which read scores from DODX via `dod_get_team_score()`. By the time halftime fires (during changelevel processing), DODX has already zeroed its internal scores — so the read returns 0 and overwrites `g_matchScore` that was correctly tracked from `msg_TeamScore` messages. Fix: removed the `update_match_scores_from_dodx()` call from `save_first_half_scores()`. Now uses `g_matchScore` directly, which is kept current by the `msg_TeamScore` handler throughout the half.

---

## [0.10.107] - 2026-03-24

### Fixed
- **`g_matchScore` tracking moved before `!g_matchLive` gate** — v0.10.106 regression: the early exit in `msg_TeamScore` blocked score tracking during intermission. TeamScore messages with final scores arrive after `g_matchLive` transitions to false but before halftime save runs.

---

## [0.10.106] - 2026-03-24

### Changed
- **`msg_TeamScore` early exit when no match live** — Hoisted `!g_matchLive` guard to the top of the handler, before any DODX native calls, `log_ktp` writes, or string formatting. Eliminates all work during the ~9000/sec TeamScore storm that fires during DoD intermission, and avoids unnecessary filesystem I/O on every objective capture when no match is active.
- **Removed debug `log_ktp` from `msg_TeamScore`** — Three `log_ktp` calls (TEAMSCORE_MSG debug dump, TEAMSCORE_ADJUSTED, SCORE_UPDATE) removed from the message handler. These wrote to disk on every flag capture during live play. Score tracking and adjustment still function correctly without the diagnostic logs.
- **Removed debug `log_ktp` from Discord routing** — `DISCORD_CHANNEL_ROUTE`, `DISCORD_SEND_ATTEMPT`, and `DISCORD_SKIPPED` log calls removed from `ktp_matchhandler_discord.inc`. These fired on every Discord send attempt, writing to disk unnecessarily.

---

## [0.10.105] - 2026-03-24

### Added
- **`.scrim` duration menu** — `.scrim` now shows a duration selection menu (20 minutes standard / 15 minutes) matching the `.12man` duration menu. Selected duration overrides `mp_timelimit` after map config execution.

### Fixed
- **`.12man` 1.3 Community Queue ID input can no longer get stuck** — Added 60-second auto-timeout for Queue ID input. If no input is received within 60s, the flow auto-cancels with HUD and chat notification. Timeout is properly cleared on cancel, confirmation, mismatch retry, and captain disconnect. Previously, the flow could hang indefinitely waiting for chat input with no escape besides typing "cancel".
- **Discord embed JSON truncation with full rosters** — `g_rosterEmbedPayload` buffer increased from 2048 to 4096 bytes. With 12 players and long names, the worst-case JSON payload exceeded 2048 chars, causing `formatex` to silently truncate mid-JSON. The relay received malformed JSON and the embed silently failed to update.
- **Negative 2nd-half scores displayed in chat** — If `g_firstHalfScore` was stale from a crashed 1st half, the 2nd-half score difference could be negative and displayed to players. Now clamped to 0 minimum.
- **OT round limit (31) safety exit now fires match end forward** — Previously, hitting the OT round limit called `end_match_cleanup()` without firing `ktp_match_end` forward, so HLStatsX wouldn't flush stats and KTPHLTVRecorder wouldn't stop recording. Now fires `ExecuteForward(g_fwdMatchEnd)` before cleanup.
- **`save_ot_state_for_next_round` now explicitly saves match ID, map, and team names** — Previously relied on stale-but-correct localinfo from earlier saves. Now writes all four keys explicitly for defense in depth.
- **Dead variable in `save_ot_context`** — Removed unnecessary `otScoresStr` copy; `generate_ot_scores_string` now writes directly to the log buffer.
- **Discord embed scores field empty during OT** — `build_scores_field` now shows regulation total and current OT round score instead of raw Allies/Axis with no context.
- **Discord embed color changed from blue to KTP green** — Initial match embed now uses color 5763719 (KTP green) instead of 3447003 (Discord blue) for visual consistency.
- **O(n²) `strlen` in roster build loops** — Both `build_roster_with_tags` and `build_roster_from_stored` now track running output length instead of recalculating `strlen(output)` on every iteration.
- **`discordChannelId` buffer size mismatch** — Local `discordChannelId[32]` buffers in `finalize_abandoned_match` and `finalize_completed_second_half` increased to `[64]` to match the source `g_discordMatchChannelId[64]`.

---

## [0.10.104] - 2026-03-23

### Fixed
- **Periodic score save caused 5.1ms inter-frame gaps every 30 seconds** — The `task_periodic_score_save` repeating task was firing every 30s during live matches, and each execution's `log_amx()` filesystem I/O caused a 5.1ms gap between `SV_Frame_Internal` calls on isolated CPUs. Fix: increased interval from 30s to 120s, and skip `set_localinfo()` + `log_ktp()` entirely when scores haven't changed since last save. Most ticks now do zero I/O (scores only change on flag captures).

---

## [0.10.103] - 2026-03-19

### Fixed
- **Timelimit expiry during ready-up caused permanent score log spam** — When `mp_timelimit` expired while a match was in pending/ready-up state (not yet live), the changelevel hook blocked every `pfnChangeLevel` call indefinitely. The game DLL stayed in `g_fGameOver` state, logging `"TeamName" scored "X"` every server frame (~2000 lines/sec), generating multi-GB log files until the next scheduled restart. NY1 incident (2026-03-18): 35M scored lines, 2GB game log + 3.4GB console log over 11 hours. Fix: detect first changelevel call during pending state, cancel the pending match, notify players, and allow the map change to proceed normally.

---

## [0.10.102] - 2026-03-17

### Fixed
- **Periodic score save repeating task never fired** — The 30-second repeating `PERIODIC_SCORE_SAVE` task was silently dying after the initial 2-second one-shot. Root cause: KTP's SP forward dedup returned the same forward handle when `set_task` was called from within a task callback using the same function name. The one-shot's self-cleanup unregistered the shared forward, killing the repeating task. Fix: split into `task_initial_score_save` (one-shot) and `task_periodic_score_save` (repeating) so each gets its own SP forward. Matches now get ~30-40 score snapshots per half instead of 1.
- **HLTV recording failed when Practice Mode was active** — Match ID contained `ATL2 -` instead of `ATL2` because `extract_base_hostname` didn't strip ` - PRACTICE` from the hostname suffix, and `get_short_hostname_code` copied trailing non-digit characters (` -`) into the server number. The space in the demo filename (`record ktp_...-ATL2 -_h1`) caused HLTV to reject the command with `Syntax: record <filename>`. Fix: added ` - PRACTICE` to the hostname strip patterns and changed server number extraction to copy only digit characters.

### Changed
- **Phase 0 frame stall reduction** — Deferred `capture_roster_snapshot()` and `update_server_hostname()` from Phase 0 to Phase 2, removing ~15-40ms of work (player loop + `server_exec()` flush) from the `.ready` command frame. Removed redundant `server_exec()` for 2nd half `amx_nextmap` command (flushed naturally at next engine frame). Net Phase 0 savings: ~25-60ms.

---

## [0.10.101] - 2026-03-16

### Added
- **Round-state filtering for HLStatsX accuracy** — Hooks `RoundState` engine message to pause DODX stats during round-freeze periods (post-capture freeze, pre-round freeze). Eliminates ~1% phantom kill over-counting vs in-game scoreboard. Three-layer defense:
  - DODX `dodx_set_stats_paused()` native pauses C++ stat accumulation
  - `KTP_ROUND_FREEZE`/`KTP_ROUND_LIVE` log events for HLStatsX daemon
  - Event-driven match context setup (replaces fixed 1.4s/2.0s delays) with 5s safety timeout
- **Map-change stats pause safety** — `plugin_init()` unconditionally calls `dodx_set_stats_paused(0)` to clear C++ global that persists across map changes

---

## [0.10.100] - 2026-03-13

### Changed
- **`cmd_say_hook` fast path** — Added prefix check before string processing. All KTP commands start with `.` or `/`, so ordinary chat messages (~99% of say traffic) now return immediately after reading only 4 bytes, skipping `remove_quotes`/`trim` entirely.
- **Pause relay early guard** — `handle_pause_chat_relay` and `handle_pause_chat_relay_team` now check `g_isPaused` before calling `relay_pause_chat()`, avoiding function call overhead for ~99% of invocations (when not paused).

---

## [0.10.99] - 2026-03-13

### Changed
- **Deferred pending phase after confirm** — `cmd_pre_confirm` now defers `enter_pending_phase()` + logging + RCON print to a 0.1s task when both teams confirm. Reduces the confirm command frame by ~15-20ms (multiple `announce_all` broadcasts + log I/O). The pending phase starts on the next server frame, invisible to players. Task is guarded by `g_pendingPhaseInitiator` and cleaned up on `.forcereset`.

---

## [0.10.98] - 2026-03-13

### Changed
- **Discord channel routing: separate default channel** — Added `discord_channel_id_default` config key for general/operational notifications (`.forcereset`, match cancellations). Previously these routed to `discord_channel_id` (the competitive `.ktp` channel), polluting it with non-match messages. Now:
  - `discord_channel_id` → `.ktp` and `.ktpOT` matches only
  - `discord_channel_id_default` → non-match notifications (`.forcereset`, cancellations, etc.)
  - Falls back to `discord_channel_id` if `discord_channel_id_default` is not configured (backward compatible)
  - Also added explicit `MATCH_TYPE_KTP_OT` and `MATCH_TYPE_DRAFT_OT` cases to channel routing (previously hit `default` branch)

---

## [0.10.97] - 2026-03-13

### Changed
- **Deferred match start work (3-phase)** — `cmd_ready` match start path previously did all work synchronously in a single frame (~160ms stall). Now split into 3 phases:
  - **Phase 0 (immediate):** State changes, round restart, unpause, announcements, HUD (~60-80ms, unavoidable engine work)
  - **Phase 1 (+0.1s):** Stats flush/reset, match ID setup (~20-40ms, dominated by `dodx_flush_all_stats` firing `log_message` per weapon per player)
  - **Phase 2 (+0.2s):** Discord embed, `ktp_match_start` forward, proactive context save (~10-15ms)
  - Net effect: player's `.ready` command frame drops from ~160ms to ~60-80ms. Deferred work is invisible during the 1-second round restart countdown.
  - All deferred tasks have `g_matchLive` guards and are cleaned up on `.forcereset`.
- **Deferred `.restarthalf` work (3-phase)** — Same pattern applied to `execute_restart_half()`. Stats flush/reset deferred to +0.1s, Discord notification to +0.2s.

---

## [0.10.96] - 2026-03-12

### Fixed
- **OT timelimit set after restart round** — `mp_timelimit 5` was queued after `mp_clan_restartround 1`, so the first game tick of an OT round could use the previous timelimit. Now set before the restart.
- **Missing `server_exec()` in `start_overtime_round()`** — `server_cmd("changelevel")` was not followed by `server_exec()`, inconsistent with every other changelevel path.
- **Static pause cache stale on sub-second re-pause** — `show_pause_hud_message` and `check_pause_timer_realtime` keyed their static caches on `g_pauseStartTime` (Unix timestamp). Two pauses starting in the same second reused stale cached values. Now uses a monotonic `g_pauseSequence` counter.
- **Redundant `server_exec()` calls in match start** — 12man/draft timelimit overrides each called `server_exec()` independently. Now queued and flushed with a single `server_exec()` alongside the restart round command.
- **Match start log timing too tight** — `schedule_match_start_log` delay increased from 1.6s to 2.0s (0.5s gap after `set_match_id` at 1.5s, was 0.1s) to prevent task coalescing under load.
- **Roster `contain()` false positive** — `get_player_roster_team` and `add_to_match_roster` used substring matching (`contain()`) on "name|steamid" entries. Now extracts the SteamID after the pipe delimiter and uses exact `equal()` comparison.
- **Roster pipe-position guard skipped index-zero entries** — The new exact-match code used `pipePos > 0` which skipped entries where the pipe was at position 0 (empty player name after sanitization). Changed to `pipePos != -1` in all four roster lookup loops.
- **Roster localinfo buffer overflow** — `save_roster_to_localinfo` and `restore_roster_from_localinfo` used 1024-byte buffers, but 24 roster entries at 80 chars each requires ~1943 bytes. Increased to 2048 to prevent silent truncation of roster tails (especially in 12-man matches).
- **Unpause reminder cache not migrated to `g_pauseSequence`** — `check_unpause_reminder_realtime` still used `g_pauseStartTime` as its session discriminator while the other two pause cache sites were updated. Now uses `g_pauseSequence` for consistency.
- **`is_in_intermission()` false positive from `get_gametime()`** — The timelimit-elapsed fallback used `get_gametime()` which returns time since server process start, not map start. On long-running servers this always exceeded `mp_timelimit`, making the branch always true. Removed the dead branch — the `g_inIntermission` flag set by the changelevel hook is sufficient.
- **`.ktp`-specific user messages** — "Use .ktp to begin" messages in `cmd_ready`, `cmd_pre_confirm`, and `cmd_status` now list all match types: `.ktp, .draft, .12man, or .scrim`.
- **Cancel message said ".ktp match"** — Changed to "competitive match" since the restriction applies to the match type, not the command name.
- **HUD match start only showed for competitive** — Score/half HUD announcement at match start was gated behind `MATCH_TYPE_COMPETITIVE`. Now shows for all match types.

### Changed
- **`MAX_OT_ROUNDS` constant** — Replaced magic number `32`/`31` with `#define MAX_OT_ROUNDS 31` for `g_otScores` array and overflow guard.

---

## [0.10.95] - 2026-03-09

### Fixed
- **Warmup kills counted toward match stats** — `handle_first_half_end()` flushed stats but never cleared the DODX match_id before the halftime map change. Warmup kills on the new map were tagged with the active match_id and recorded in HLStatsX. Now calls `dodx_set_match_id("")` before the changelevel to clear match context during halftime warmup.
- **Countdown kills counted toward match stats** — `cmd_ready()` set `dodx_set_match_id()` immediately before `mp_clan_restartround 1`, but the round restart has a ~1-second engine delay. Kills during the countdown were tagged with the match_id. Now delays `dodx_set_match_id()` by 1.5 seconds via `task_delayed_set_match_id`, firing after the round restart completes. `schedule_match_start_log` delay increased from 0.01s to 1.6s to fire after match_id is set.

---

## [0.10.94] - 2026-03-06

### Fixed
- **`[KTP] Waiting for:` unready reminder spammed every second during pending phase** — `unready_reminder_tick()` repeating task fired far more frequently than its configured 30-second interval (likely engine timing quirk during map load/round restart). Added `get_systime()` rate-limit guard: messages are never sent more frequently than the configured `ktp_unready_reminder_secs` interval, with a 10-second safety floor.

---

## [0.10.93] - 2026-03-02

### Fixed
- **`.score` showed swapped team scores during OT alternate-side rounds** — `cmd_score` used `g_matchScore[1]`/`g_matchScore[2]` directly (Allies/Axis side scores), but during OT rounds where Team 1 plays Axis (`g_otTeam1StartsAs == 2`), scores were displayed next to the wrong team names. Added OT-aware branch that maps side scores to team identity and shows grand totals (regulation + previous OT rounds + current round).
- **Stale `g_autoConfirmLeft` after countdown cancel caused premature unpause** — `handle_countdown_cancel` did not reset `g_autoConfirmLeft` or remove the auto-confirm task. If the auto-confirm timer was counting down in `OnPausedHUDUpdate` when the countdown was cancelled, it continued decrementing and could trigger an unpause countdown without the owner having requested unpause. Now clears `g_autoConfirmLeft` and removes the task on cancel.
- **`is_in_intermission()` missed OT rounds** — Timelimit expiry check only triggered for `g_currentHalf == 2`, but OT rounds use `g_currentHalf = 1`. A disconnect during the brief window between OT timelimit expiry and the changelevel hook could trigger a false auto-DC tech pause. Now also checks `g_inOvertime`.
- **`.skip` triggered redundant changelevel during OT pending** — The `!g_matchLive` fallthrough in `cmd_ot_skip` was reachable during normal OT ready-up (when no break vote was pending), causing a full map reload. Added `task_exists(g_taskOtBreakVoteId)` guard so `.skip` only fires when a break vote is actually active.

---

## [0.10.92] - 2026-03-02

### Fixed
- **OT tech budget not persisted across OT rounds** — `save_ot_state_for_next_round()` and `save_ot_context()` saved from stale `g_otTechBudget` instead of active `g_techBudget`. Teams got full budget back each OT round. Now syncs `g_otTechBudget` after every tech budget deduction during overtime (both HUD-path and resume-path).
- **Auto-DC tech pause uses wrong duration** — Disconnect auto-pause skipped setting `g_pauseDurationSec` to the team's remaining tech budget, so HUD and timeout used stale values (default 300s or last manual pause). Now sets duration from `g_techBudget[team]` before `execute_pause`.
- **Tech pause corrupts tactical pause duration** — `.tech` set `g_pauseDurationSec` to the tech budget, which persisted into subsequent tactical pauses. Now `execute_pause()` restores `g_pauseDurationSec` from the CVAR cache for non-tech pauses.
- **`g_unpauseConfirmedOther` not reset on countdown cancel** — If the other team `.go`'d and the owner cancelled, the confirmation persisted. Next `.resume` immediately started countdown, bypassing the 60-second wait. Now cleared in `handle_countdown_cancel`.
- **Idle hint not restarted after prestart/pending/secondhalf cancel** — `cmd_match_start` removed the idle hint task, but `.cancel` paths never restarted it, leaving hints permanently stopped until next map change. Added restart in all three cancel paths.
- **Pending cancel leaks 1.3 Community state** — If a 1.3 Community 12man entered pending and was cancelled, `g_is13CommunityMatch`, `g_13QueueId`, and `g_matchMap` persisted. Next non-12man match could use stale state. Now calls `clear_match_id()` in pending cancel.
- **`ktp_pause_max_extensions` CVAR of 0 can't disable extensions** — Sync check `if (v7 > 0)` prevented CVAR value of 0 from overriding cached default of 2. Changed to `if (v7 >= 0)`.
- **Pause 30s/10s warnings missed on clock skip** — Warnings required `remaining` to be in a narrow 1-second window. If the per-second tick skipped a value due to timing jitter, the warning never fired. Widened windows to `(10, 30]` and `(0, 10]`, relying on the per-pause guard to prevent repeats.
- **`g_forceResetPending`/`g_restartHalfPending` not cleared on disconnect** — If the admin disconnected after requesting a force reset or half restart, a new player getting the same slot could accidentally confirm. Now cleared in `on_client_left`.
- **`cmd_pre_notconfirm` gave no feedback to spectators** — Spectators calling `.unconfirm` got no message. Added "You must be on Allies or Axis to un-confirm."
- **`g_readyOverride` survived force reset** — Debug override persisted through `.forcereset`, silently lowering ready requirements. Now cleared in `execute_force_reset`.
- **Unpause reminder fired early on new pause** — `lastReminderTime` static persisted across pause sessions. First reminder of a new pause could fire based on old pause timing. Now resets when `g_pauseStartTime` changes.
- **Dead guard in `cmd_match_start`** — Duplicate `g_matchPending || g_preStartPending` check at line 5033 was unreachable (already returned at lines 4963/4967). Removed.

### Changed
- **Map sort early-return guard** — Added `if (g_mapRows < 2) return` before the sort loop to avoid `g_mapRows - 1` underflow when no map entries are loaded.
- **`cmd_ready` uses `get_identity` + cached `g_currentMap`** — Replaced `get_full_identity` (which calls `get_mapname()`) with `get_identity` and the pre-cached `g_currentMap`, saving an engine call per `.ready` invocation.

---

## [0.10.91] - 2026-03-02

### Added
- **Idle command hint** — Repeating chat message every 120 seconds when no match is active, showing available match types (`.ktp`, `.12man`, `.draft`, `.scrim`, `.practice`) and pointing players to `.commands`. Suppressed during matches, practice mode, and when the server is empty. Stops when a match starts, resumes after match end or force reset.

---

## [0.10.90] - 2026-03-02

### Fixed
- **Discord cancel notifications routed to wrong channel** — Both second-half cancel and pending cancel reset `g_matchType = MATCH_TYPE_COMPETITIVE` before sending Discord notifications. Since `get_discord_channel_id()` routes based on match type, 12man/draft/scrim cancel messages went to the competitive channel. Moved Discord sends before the match type reset.
- **Second-half cancel leaves orphaned DODX/HLStatsX match** — After first half, DODX retains the match ID and HLStatsX has an open match record. Cancelling at halftime cleared `g_matchId` but never flushed stats, logged `KTP_MATCH_END`, or called `dodx_set_match_id("")`. Warmup kills after cancel were attributed to the cancelled match.
- **Force reset leaves orphaned DODX/HLStatsX match** — Same class as above. `execute_force_reset` now flushes stats, logs `KTP_MATCH_END (status "forcereset")`, and clears DODX match context before clearing state.
- **Stale player ID in disconnect auto-pause HUD** — `execute_pause()` set `g_lastPauseById = g_prePauseInitiatorId`, but the disconnect auto-pause path bypasses `trigger_pause_countdown` (which sets that variable). The stale ID from a previous manual pause could show the wrong player name in the pause HUD. Now explicitly cleared to 0 before calling `execute_pause`.
- **Server hostname not updated during pause** — `execute_pause()` (the active pause function) never called `update_server_hostname()`. Hostname showed "LIVE" during the entire pause duration. Added the call after `g_isPaused = true`.
- **1.3 Community Queue ID input state not cleared on captain disconnect** — If the captain disconnected mid-Queue-ID-input, `g_13InputState` and `g_13CaptainId` persisted. The next player assigned that slot ID had their chat silently consumed by the Queue ID handler. Added cleanup in `on_client_left`.
- **Spectator could trigger unpause** — `handle_resume_request` recovery path set `g_pauseOwnerTeam = 0` for spectators, then the `teamId != g_pauseOwnerTeam` guard (0 != 0) passed, allowing spectators to request unpauses. Added early spectator rejection.

### Changed
- **Force reset uses `clear_match_id()` and `reset_team_names()`** — Replaced inline clearing of `g_matchId`, 1.3 Community state, and team names with the shared helpers, preventing future divergence.

### Removed
- **Dead `ktp_pause_now()` function** — Superseded by `execute_pause()`, never called.
- **Dead `g_taskPauseHudId` task ID** — Declared and used in 4 `remove_task()` calls, but no `set_task` ever created a task with this ID. All calls were no-ops.
- **Dead OT break entry functions** — `trigger_overtime()`, `task_check_ot_break_votes()`, `start_ot_break()`, `task_ot_break_tick()` (~150 lines). The old in-map OT trigger was replaced by changelevel-based OT (`.ktpOT`). The reachable OT functions (`end_ot_break`, `start_overtime_round`, `save_ot_context`) are retained for the `.skip` command path.

---

## [0.10.89] - 2026-03-02

### Fixed
- **Queue ID mismatch log always empty** — `g_13QueueIdFirst` was cleared to `EOS` before the `log_ktp` call that logs it, so the `first=` field was always empty. Moved the clear to after the log statement.
- **Second-half cancel leaks 1.3 Community state** — Used `g_matchId[0] = EOS` directly instead of `clear_match_id()`, leaving `g_is13CommunityMatch`, `g_13QueueId`, `g_13InputState`, and `g_13CaptainId` with stale values. Next non-1.3 match could generate a malformed match ID using the stale queue ID.
- **Second-half cancel leaks custom team names** — Reset `g_team1Name`/`g_team2Name` but not `g_teamName[]`. Custom team names bled into the next match when `reset_match_scores()` copied them back. Now uses `reset_team_names()`.
- **Pending cancel leaks custom team names** — Same issue as second-half cancel but in the pending-cancel path. Added `reset_team_names()`.
- **Abandoned OT forward passes first-half scores instead of regulation totals** — `ktp_match_end` forward in `finalize_abandoned_match` always passed `firstHalf1`/`firstHalf2`. For abandoned OT matches, `regScore1`/`regScore2` are the correct values. Split the forward call into per-branch with correct scores.
- **OT context saved log shows wrong data** — `buf` was reused across `generate_ot_scores_string`, `format_ot_state`, and `format_state` calls, but the log labeled the final `buf` contents as `ot_scores`. Saved OT scores string separately before overwrite.
- **No bounds check on `g_otRound`** — `g_otScores[32][3]` supports indices 0-31, but `g_otRound` was incremented with no upper bound. After 31 OT rounds, out-of-bounds array write. Added bounds check that ends the match at round 31.
- **Sort swap buffer truncation** — `tmpKey[64]` was too small for `g_mapKeys[][96]` entries during map config sort. Increased to `tmpKey[96]`.
- **Missing upper-bound on auto-request re-arm** — `handle_countdown_cancel` checked `secs < AUTO_REQUEST_MIN_SECS` but not `secs > AUTO_REQUEST_MAX_SECS`, inconsistent with `setup_auto_unpause_request()`. Added the upper-bound check and `remove_task` before `set_task`.
- **Disconnect state not cleared in OnPausedHUDUpdate unpause path** — When unpause completed through the HUD update path, disconnect tracking state and auto-request tasks were not cleaned up (unlike the task-based fallback path). Added matching cleanup.
- **Double "LIVE" announcement in task-based countdown fallback** — Both `"=== LIVE! ==="` and `"Live! (Unpaused by %s)"` were announced. Consolidated into single `"=== LIVE! === (Unpaused by %s)"`.
- **`save_ot_context()` didn't persist `LOCALINFO_MATCH_TYPE`** — Relied on stale value surviving from regulation. Now explicitly saves it for robustness.
- **Hardcoded "60 second" in auto-confirm message** — Replaced with `AUTO_CONFIRM_SECS` constant used in both the timer assignment and the announcement.
- **`save_ot_state_for_first_round()` bypassed `format_state()` helper** — Manual `formatex` with the same format string. Replaced with `format_state()` call for consistency.

### Changed
- **Consolidated `cmd_setteamallies`/`cmd_setteamaxis`** — Near-identical 50-line functions replaced with shared `cmd_setteam()` helper parameterized by team ID, label, and usage string.

### Removed
- **Redundant `clear_localinfo_match_context()` calls** — Removed from two sites that called it immediately after `end_match_cleanup()`, which already calls it internally.

---

## [0.10.88] - 2026-03-02

### Fixed
- **Changelevel permanently blocked if map change fails to complete** — `g_changeLevelHandled` flag had no safety timeout. If set to `true` but the map never loaded (preventing plugin reinit), all subsequent changelevel hooks would skip processing permanently. Added `g_changeLevelHandledTime` timestamp; both `OnChangeLevel()` and `OnPfnChangeLevel()` now reset the flag with a warning log if it has been set for >15 seconds.
- **General changelevel watchdog didn't reset `g_changeLevelHandled`** — `task_general_changelevel_watchdog()` forced `server_cmd("map ...")` but never reset the flag first, unlike the halftime watchdog which did. Added the reset for consistency.
- **`g_changeLevelHandled` reset in `plugin_init()` was implicit** — The flag relied on AMXX's automatic global reinitialization on map load. Added explicit reset in `plugin_init()` as defense in depth.

---

## [0.10.87] - 2026-02-26

### Fixed
- **Discord embed message ID never captured — all embed updates skipped** — Discord API returns the `"id"` field *after* all embed content in the JSON response (e.g., at byte offset 361+ for simple embeds, 2000+ for match embeds with rosters). The response buffer `g_discordResponseBuf` was only 512 characters, truncating before the `"id"` field was reached. This caused `DISCORD_MSG_ID_NOT_FOUND` on every embed create, and all subsequent updates were skipped with `DISCORD_EDIT_SKIP reason=no_msg_id`. Increased buffer from 512 to 4096 characters to capture the full Discord API response including the message ID.

---

## [0.10.86] - 2026-02-26

### Fixed
- **Discord embed not updating with scores during live matches** — `task_periodic_score_save()` ran every 30 seconds pulling current scores from DODX, but only persisted them to localinfo for crash recovery. It never called `send_match_embed_update()`. Added score change detection via `g_lastEmbedScore[]` tracking array and Discord embed update when scores differ. Embeds now refresh every ~30s during gameplay with correct status ("1st Half - Match Live", "2nd Half - Match Live", "OVERTIME ROUND N - Match Live").

---

## [0.10.85] - 2026-02-25

### Fixed
- **Discord embed footer shows "PENDING" instead of "LIVE"** — `send_match_embed_create()` was called before the state transition (`g_matchPending = false`, `g_matchLive = true`) and before `update_server_hostname()`. The hostname baked into the embed footer was still in PENDING state. Moved the Discord embed block to after `update_server_hostname()` so the footer correctly shows "LIVE - 1ST HALF".

---

## [0.10.84] - 2026-02-25

### Fixed
- **No HTTP response code validation in Discord callbacks** — Both `discord_callback` and `discord_embed_callback` only checked `CURLcode` transport-level success, never the HTTP response code. Discord relay returning 401/500 was silently treated as success. Now checks `CURLINFO_RESPONSE_CODE` and logs HTTP errors with status code.
- **OT break state not cleared in force reset** — `execute_force_reset()` didn't clear `g_otBreakActive`, `g_otBreakTimeLeft`, `g_otBreakVotes[]`, `g_otBreakExtensions[]`, or remove OT break vote/tick tasks. Force-resetting during an OT break left stale state that could interfere with subsequent matches.
- **Dead conditions in Discord message escape logic** — Default branch in `send_discord_message()` escape switch checked `message[i] == 10 || message[i] == 13 || message[i] == 9`, but these values are already handled by explicit switch cases above and can never reach the default. Simplified to `message[i] >= 32`.

### Removed
- **`g_readyRequired` variable and `ktp_ready_required` cvar** — Variable was synced from cvar but `get_required_ready_count()` uses hardcoded values by match type (6 for KTP/KTP OT, 5 for all others), never referencing the cvar. Removed variable, cvar pointer, cvar registration, and cvar sync.
- **`send_discord_with_hostname()`** — Never called; replaced by embed-based messaging.
- **`send_player_roster_to_discord()`** (~90 lines) — Never called; replaced by consolidated embed system (`send_match_embed_create`/`send_match_embed_update`).

---

## [0.10.83] - 2026-02-25

### Fixed
- **Tied match incorrectly reported as Team 2 win** — `finalize_completed_second_half()` used a two-way if/else where the `else` clause caught both "team2 wins" and "tied" cases, reporting ties as Team 2 victories in Discord embeds and logs. Added three-way if/else-if/else with explicit tie case.
- **Variable shadowing in `OnPausedHUDUpdate()`** — Inner `new currentTime` shadowed the outer variable, causing the tech budget countdown to use a stale value. Removed the inner declaration.
- **Malformed backslash check in `exec_map_config()`** — Character literal `'\'` was a compiler-specific undefined behavior. Replaced with hex literal `0x5C`.
- **Match type lost across halftime map change** — `g_matchType` was never saved to localinfo, resetting to COMPETITIVE after map change. Draft/scrim/12man matches fired wrong match type in `ktp_match_start`/`ktp_match_end` forwards, affecting HLStatsX and HLTVRecorder. Added `_ktp_mtyp` localinfo persistence.
- **Discord channel ID not set for simple embeds** — `send_discord_simple_embed()` relied on callers to pre-populate `g_discordChannelIdBuf`. Moved `get_discord_channel_id()` call inside the function and removed all 7 caller-side calls.
- **Pipe delimiter collision in roster serialization** — Player names containing `|` or `;` could corrupt the `name|steamid;name|steamid` localinfo format. Added `sanitize_name_for_localinfo()` that strips these characters from names before serialization.

### Changed
- **OT break tasks use dedicated IDs** — Both OT break vote and tick tasks shared default ID 0, making `remove_task()` from `.otskip` unreliable. Assigned unique IDs 55617 and 55618.
- **Optimized roster restore** — Cached `strlen(buf)` before both roster restore loops to eliminate O(n²) rescanning on every iteration.
- **Dual static buffers in `safe_sid()`** — Alternating two buffers prevents stale pointer reuse when called twice in the same expression.
- **Removed unused `tname[16]` buffer** from `get_user_team_id()`.

### Removed
- **Dead code cleanup (~165 lines)** — Removed `start_changelevel_countdown()`/`task_changelevel_countdown()` (superseded by watchdog system), `cmd_client_pause()` (never registered), `unpause_reminder_tick()`/`start_unpause_reminder()`/`stop_unpause_reminder()` (superseded by `OnPausedHUDUpdate` real-time hook), `auto_confirmunpause_tick()` (never scheduled), and associated variables/call sites.
- **Unreachable tech budget deduction** — 57 lines in `countdown_tick()` that could never execute because AMXX tasks don't fire during engine pause.

### Refactored
- **Discord code extracted to `ktp_matchhandler_discord.inc`** — ~980 lines of Discord messaging, embeds, roster tracking, and config loading moved to a separate include file. Purely organizational — identical compiled output (561,212 bytes).
- **`compile.sh` updated** — Now copies local `.inc` files to the temp build directory with CR/LF stripping, and adds `-i.` for local include resolution.

---

## [0.10.82] - 2026-02-25

### Fixed
- **pfnChangeLevel hook firing millions of times during intermission** — Game DLL calls `pfnChangeLevel` for every map in the mapcycle during intermission (~9000 calls/sec). v0.10.78's rate-limiting only throttled logging but the hook handler still executed every call, generating 26M+ log entries and 3.7 GB log files on ATL1 alone. Added `g_pfnChangeLevelProcessed` debounce flag — only the first call per intermission cycle is processed, all subsequent calls return immediately with zero overhead. Flag resets on map load. Prestart/pending still blocks every call (HC_SUPERCEDE). Cleaned ~10 GB of bloated logs from ATL and NY.

---

## [0.10.81] - 2026-02-25

### Fixed
- **Discord score updates not posting (stack overflow in callback)** - v0.10.80 introduced `new responseBuffer[4096]` as a local variable inside `discord_embed_callback`. In Pawn, local arrays are stack-allocated — 4096 cells = 16KB, exceeding the available stack space. Every match embed POST crashed the callback with runtime error 3 (stack error) before it could parse the Discord message ID. Without the message ID, all subsequent edits (half-time scores, final scores, match complete status) were silently skipped. Moved to a 512-cell global buffer `g_discordResponseBuf`. Confirmed hitting ATL4 (3 crashes on Feb 24) and CHI2 (1 crash).

---

## [0.10.80] - 2026-02-23

### Fixed
- **Recurring discord_curl_write segfaults** - Eliminated Pawn-level `discord_curl_write` WRITEFUNCTION callback entirely. The `MF_ExecuteForward` → `amx_Allot` path could fail silently under memory pressure, writing response data to an uninitialized pointer and corrupting the heap. Now uses KTPAmxxCurl 1.3.0's built-in C++ response body capture (`curl_get_response_body` native) — response is buffered safely in `std::string` and read in the completion callback. Removes `g_discordResponseBuffer`, `g_discordResponseBufPos` globals and the `discord_curl_write` function.

### Changed
- **Requires KTPAmxxCurl 1.3.0-ktp** - Uses new `curl_get_response_body()` native for Discord embed response capture.

---

## [0.10.78] - 2026-02-22

### Fixed
- **1GB+/day AMXX log spam from pfnChangeLevel hook** - v0.10.72 added `RH_PF_changelevel_I` hook that logged every call. DoD game DLL calls pfnChangeLevel for every map in the mapcycle during intermission (~10 maps/frame × 900fps = ~9000 calls/sec), generating 6.85M log entries/day. Rate-limited to first 3 calls + every 10000th.
- **Stuck server after failed map change (no match active)** - Added 15-second general changelevel watchdog for the no-match passthrough case. If the engine's changelevel doesn't complete (SV_SpawnServer fails silently), the watchdog forces `map` command which uses a separate engine path. Previously only halftime had a watchdog.
- **Forcereset leaving dangling tasks** - `execute_force_reset()` didn't clean up `g_taskScoreRestoreId`, `g_taskMatchStartLogId`, `g_taskHalftimeWatchdogId`, or `g_taskGeneralWatchdogId`. Also didn't clear `g_pendingScoreAllies/Axis`, `g_delayedMatchId/Map/Half`, or reset `g_changeLevelHandled`. These stale tasks/state could interfere with a new match started within seconds of a forcereset.

---

## [0.10.77] - 2026-02-21

### Fixed
- **Discord curl use-after-free causing crashes** - All 5 Discord send functions (`send_discord_message`, `send_discord_simple_embed`, `send_discord_embed_raw`, `send_match_embed_create`, `send_match_embed_update`) shared a single `g_curlHeaders` slist that was freed and recreated on every request. When async requests overlapped (e.g., match start fires embed create + stats flush simultaneously), the second request's `curl_slist_free_all` destroyed headers the first curl handle was still pointing to — use-after-free. Both callbacks (`discord_callback`, `discord_embed_callback`) also freed the shared headers. Fixed by creating headers once at plugin init and reusing the persistent slist. Same pattern as KTPHLTVRecorder v1.5.1 fix. NY1 crash at 22:01 ET (segfault in `_IO_flush_all_linebuffered`) was preceded by `discord_curl_write` memory errors earlier in the day — likely heap corruption from this bug.

---

## [0.10.76] - 2026-02-21

### Fixed
- **Half text truncation in KTP_MATCH_START log** - `g_delayedHalf[8]` buffer was too small for "1st half" (8 chars + null = 9 bytes needed). `charsmax()` returned 7, truncating to "1st hal". Increased to `g_delayedHalf[16]`. Affected HLStatsX match parsing.

---

## [0.10.75] - 2026-02-21

### Fixed
- **Menu crash from stale callback after map change** - `menu_12man_type_handler` and `menu_12man_duration_handler` could be invoked with garbage menu handles (e.g., -6989007) after a map change. Added `menu < 0` guard and broadened item validation from `== MENU_EXIT` to `< 0` to catch all negative sentinel values.

---

## [0.10.72] - 2026-02-17

### Fixed
- **Timelimit map changes bypassing match state handler** - The game DLL calls `pfnChangeLevel()` when timelimit expires, which queues a `changelevel` command via the command buffer. KTPMatchHandler only hooked `RH_Host_Changelevel_f` (the console command handler), which for unknown reasons never fired for these queued commands in some cases (e.g., match 1.3-5379 on ATL1). Added `RH_PF_changelevel_I` hook as the primary interception point — fires directly when the game DLL requests a level change, before the command buffer. The existing `Host_Changelevel_f` hook remains as a secondary handler for admin/RCON-initiated changelevel commands.

### Added
- **Prestart/pending map change guard** - When timelimit expires during match setup (prestart or pending state), the PF hook now redirects to the same map instead of dumping players to the mapcycle rotation. Players stay on the correct map and can re-initiate the match.

---

## [0.10.71] - 2026-02-17

### Fixed
- **12man/scrim/draft Discord embeds posting to competitive channel** - `cmd_say_hook` unconditionally set `g_matchType = MATCH_TYPE_COMPETITIVE` when anyone typed `.ktp`, even if a non-competitive match was already in progress. This silently corrupted the match type, causing `get_discord_channel_id` to route embeds to the competitive channel instead of the 12man/scrim/draft channel. The overwrite happened before `cmd_match_start` could check for an active match, and HLDS doesn't log say commands intercepted with `PLUGIN_HANDLED`, making this invisible in logs. Fixed by guarding the type assignment with match state checks.

### Added
- **Discord channel routing debug log** - `get_discord_channel_id` now logs `DISCORD_CHANNEL_ROUTE` for non-competitive match types, showing the resolved channel ID for easier diagnosis of misrouted embeds.

---

## [0.10.70] - 2026-02-16

### Fixed
- **Discord embed not updating for 12man matches** - The embed callback used `fgets()` to read the Discord API response from a temp file, but `fgets()` stops at the first newline character. Discord's JSON response contains literal `\n` in embed field values (player rosters), causing `fgets` to return empty. Message ID was never captured, so all subsequent updates (halftime, 2nd half, match end) edited the wrong message. Replaced with `fread_blocks()` to read the entire response file.

---

## [0.10.69] - 2026-02-05

### Added
- **KTP_HALF_END log event for HLStatsX** - Logs accurate H1 end timestamp
  - Fires at the moment gameplay ends (scoreboard appears), before map change/warmup
  - Allows HLStatsX to set H1's `end_time` correctly, preventing warmup kills from being attributed to H1
  - Format: `KTP_HALF_END (matchid "xxx") (map "xxx") (half "1st")`

---

## [0.10.68] - 2026-02-04

### Fixed
- **Team names not clearing on .forcereset** - Both `g_teamName[1]`/`g_teamName[2]` (display names) and `g_team1Name`/`g_team2Name` (persistent names) now reset to "Allies"/"Axis" when force resetting

### Added
- **`ktp_match_competitive` cvar** - Indicator for other plugins (KTPCvarChecker) to know match type
  - Set to 1 for competitive modes (`.ktp`, `.ktpOT`)
  - Set to 0 for casual modes (`.12man`, `.scrim`, `.draft`)
  - Reset to 0 on `.forcereset`
- **Debug logging for Discord curl write callback** - Traces response capture for 12man message ID investigation

---

## [0.10.67] - 2026-02-02

### Fixed
- **HLStatsX stats timing** - Reduced KTP_MATCH_START delay from 100ms to 10ms
  - Original 100ms delay caused 1-2 kills at match start to be missed
  - 10ms still provides buffer for engine stability while reducing lost kills window
- **Abandoned match stats loss** - Added `dodx_flush_all_stats()` before KTP_MATCH_END
  - Previously, abandoned matches (2nd half, OT) logged KTP_MATCH_END without flushing
  - Pending stats for abandoned matches are now properly captured
  - Affects: `finalize_abandoned_match()`, `finalize_completed_second_half()`

### Added
- **Enhanced changelevel debug logging** - Better diagnostics for map transition issues
  - Added `CHANGELEVEL_HOOK_FIRED` log for every hook call (confirms hook is firing)
  - Added `CHANGELEVEL_PASSTHROUGH` log when returning early due to !g_matchLive
  - Logs all relevant state (matchLive, half, handled, inOT) to diagnose failures
  - Logs all state (g_matchMap, g_currentMap, map) during first half end
  - Fallback: If g_matchMap is empty, uses g_currentMap to prevent redirect failure
  - Added pre-redirect logging to track SetHookChainArg behavior
  - Investigation on ATL3 VPS (01/31) showed hook not firing - this will help diagnose

---

## [0.10.66] - 2026-01-27

### Fixed
- **HLStatsX first half stats not recording** - KTP_MATCH_START log now uses delayed task
  - `log_message()` UDP send fails when called immediately after `dodx_flush_all_stats()`
  - Engine state/timing issue prevents reliable UDP transmission in that context
  - Added 0.1s delay via `set_task()` which allows engine to stabilize before sending
  - This ensures HLStatsX daemon receives KTP_MATCH_START for both halves

---

## [0.10.65] - 2026-01-24

### Added
- **Silent pause mode integration** - Uses KTP-ReHLDS `ktp_silent_pause` cvar
  - Sets `ktp_silent_pause 1` before pausing (skips `svc_setpause` to clients)
  - Sets `ktp_silent_pause 0` after unpausing (ready for next pause)
  - Prevents blocky "PAUSED" overlay while custom HUD countdown still works
  - Requires KTP-ReHLDS 3.22.0+

### Removed
- **Pause overlay restore** - No longer calls `showpause 1` on unpause
  - Silent pause mode eliminates need for overlay management
  - Cleaner pause experience with only custom HUD countdown

### Fixed
- **Debug code removed** - Re-enabled match live requirement for `.tech` pause
  - Tech budget check restored
  - Match `.go` confirmation requirement restored

---

## [0.10.64] - 2026-01-24

### Added
- **Pause chat relay** - Chat now works during pause via `client_print` bypass
  - Normal `say` broadcast is blocked by engine during pause
  - This relays chat using `client_print` which bypasses the block (same mechanism as HUD updates)
  - Team chat (`say_team`) relays only to teammates
  - Commands (starting with `.` or `/`) still processed normally
  - Registered after specific command handlers to avoid conflicts

### Changed
- **DEBUG: `.tech` match requirement removed** - Temporarily disabled for testing pause chat relay
  - `.tech` can now be called without a live match (for debugging only)
  - Re-enable the check before production deployment

---

## [0.10.63] - 2026-01-23

### Added
- **`.grenade` in `.commands`** - Practice mode commands now listed in help output

### Fixed
- **Hostname caching on startup** - Fixed hostname showing "Half-Life" on first load
  - Server configs run AFTER `plugin_cfg`, so hostname cvar wasn't set yet
  - Now uses delayed task (1 second) to refresh hostname after configs load

---

## [0.10.62] - 2026-01-22

### Added
- **Draft match duration** - `.draft` matches now use 15-minute halves instead of 20 minutes
  - Sets `mp_timelimit 15` after map config execution (same pattern as 12man duration)

---

## [0.10.61] - 2026-01-20

### Fixed
- **Ready team label display** - `.ready` message showed wrong team label in 2nd half
  - Previously displayed team identity name (e.g., "Axis") instead of current side name
  - Example: Player on Allies side in 2nd half saw "Axis 1/6" instead of "Allies 1/6"
  - Ready count labels now always show "Allies" / "Axis" (current side) instead of team identity names
  - Affected commands: `.ready`, `.unready`, `.status`, and all pending HUD displays
  - Reported by acetamino, January 20 2026

### Changed
- **Discord embed footers** - Now include map name in footer (Match: xxx | Map: xxx | Server: xxx)
- **HLStatsX logging** - Changed `log_amx` to `log_message` for KTP_MATCH_START/END events

---

## [0.10.60] - 2026-01-13

### Added
- **Expanded `.commands` output** - Added missing commands to help listing
  - Admin Commands: `.restarthalf`, `.hltvrestart`
  - New "Other KTP Plugin Commands" section: `.kick`, `.ban`, `.restart`, `.quit` (from KTPAdminAudit)

---

## [0.10.59] - 2026-01-13

### Changed
- **Version sync** - Aligned header comment with PLUGIN_VERSION define

---

## [0.10.58] - 2026-01-13

### Changed
- **Discord embed titles now include `:ktp:` emoji** - Consistent branding across all Discord notifications
  - Match Cancelled, Match Setup Cancelled, Server Force Reset embeds updated

---

## [0.10.57] - 2026-01-13

### Changed
- **`.tech` cancels active auto-DC countdown** - Manual `.tech` pause now supersedes auto-DC countdown
  - If a player disconnects and auto-DC countdown is active, calling `.tech` immediately cancels it
  - Logs cancellation event with previous countdown value and disconnected player info
  - Prevents confusing state where both manual tech pause and auto-DC countdown are running
- **Reduced auto-DC countdown reminder spam** - Messages now appear at key intervals only
  - Every 5 seconds when countdown > 10 (30, 25, 20, 15)
  - Every second for last 10 seconds (10, 9, 8, 7, 6, 5, 4, 3, 2, 1)
  - Reduces total messages from 30 to 14

---

## [0.10.56] - 2026-01-13

### Added
- **`.restarthalf` admin command** - Restart live 2nd half to 0-0 while preserving 1st half scores
  - Requires ADMIN_RCON permission
  - Two-step confirmation (type twice within 10 seconds)
  - Only works during live 2nd half (not OT)
  - Aliases: `.h2restart`, `/restarthalf`, `/h2restart`
  - Flushes and resets DODX stats for clean 2nd half
  - Sends Discord notification with score information

### Changed
- **`.cancel` blocked for `.ktp` matches during 2nd half pending** - Competitive matches can no longer be cancelled after 1st half
  - Players see helpful message directing them to `.forcereset`
  - Other match types (`.scrim`, `.draft`, `.12man`) can still use `.cancel`
  - Protects competitive match integrity after significant time investment

---

## [0.10.55] - 2026-01-13

### Added
- **`.cancel` now works during second half pending** - Players can cancel a match after first half ends but before second half starts
  - Immediate cancel (no confirmation required) - use `.forcereset` if confirmation is desired
  - Clears all match state including scores, team names, rosters, and localinfo persistence
  - Sends Discord embed notification with first half score
- **Uniform Discord embed format** - All status notifications now use rich embeds matching `ktp_discord.inc` format
  - Match cancelled (second half): Red embed with first half score
  - Match setup cancelled (pending): Orange embed
  - Server force reset: Orange embed
  - Includes server hostname and map in footer for consistency with AdminAudit/CvarChecker

### Changed
- **`.cancel` blocked during live match** - Players attempting to cancel during live match now receive helpful message pointing to `.forcereset` for admins
- **Match start commands improved** - `.ktp`/`.scrim`/`.12man`/`.draft` during live match now correctly points to `.forcereset` instead of `.cancel`

---

## [0.10.54] - 2026-01-12

### Added (Experimental)
- **Pause overlay disable** - Server now sends `showpause 0` to clients when pause activates
  - Attempts to hide the pause screen overlay that blocks players' view during pause
  - Sends `showpause 1` on unpause to restore default behavior
  - Note: This is experimental - clients may reject the command if it's protected

---

## [0.10.53] - 2026-01-12

### Changed
- **Auto-DC countdown increased to 30 seconds** - Players now have 30 seconds to reconnect before auto tech pause (was 10 seconds)
- **Auto-DC only for competitive match types** - Auto-DC pauses now only trigger for `.ktp`, `.ktpOT`, `.draft`, and `.draftOT` matches
  - Scrims (`.scrim`) and 12mans (`.12man`) no longer trigger auto-DC pauses on disconnect
  - Manual tech pauses (`.tech`) still available for all match types
- **`.draftOT` no longer requires password** - Only `.ktp` and `.ktpOT` require the KTP match password

### Added
- `is_auto_dc_enabled()` helper function for match-type-based auto-DC filtering

---

## [0.10.52] - 2026-01-12

### Fixed
- **Changelevel guard flag stuck bug** - First half end processing no longer skipped due to stale guard flag
  - Root cause: `g_changeLevelHandled` flag was not reset between matches
  - When KTPAdminAudit's `.changemap` blocked a changelevel with HC_SUPERCEDE during a match, KTPMatchHandler's hook still fired and set the flag, but the map never changed (plugin never reinit), leaving the flag stuck
  - On the next match's first half end, the changelevel hook saw the stale flag and skipped processing
  - Fix: Reset `g_changeLevelHandled = false` when match goes live
  - Reference: Atlanta 4 scrim bug 01/11/2026 - KTP-1768187394-dod_harrington

---

## [0.10.51] - 2026-01-12

### Fixed
- **Roster cross-team duplicate bug** - Players no longer appear in both team rosters on Discord
  - Issue: After halftime map change, players who hadn't switched game teams were added to the wrong roster
  - `add_to_match_roster()` now checks BOTH rosters before adding a player
  - Prevents the same SteamID from appearing under both Team 1 and Team 2 in Discord embeds

---

## [0.10.50] - 2026-01-11

### Fixed
- **2nd half ready counter bug** - `.rdy` command now correctly counts players by team identity
  - Previously, players who hadn't switched game teams after map change were counted under wrong team name
  - Now uses roster-based SteamID lookup to determine team identity during 2nd half pending
  - Added `get_player_roster_team()` helper for roster-based team lookup
  - Half captain tracking also uses roster-based identity in 2nd half
  - Roster addition for new players correctly handles side swap during 2nd half pending

---

## [0.10.49] - 2026-01-11

### Changed
- **Standard AMXX logging** - `log_ktp()` now uses `log_amx()` with [KTP] prefix
  - Logs now auto-rotate daily via standard AMXX log rotation
  - No more single large `ktp_match.log` file

### Removed
- **ktp_match_logfile cvar** - No longer needed with standard AMXX logging

---

## [0.10.48] - 2026-01-11

### Removed
- **Dead code cleanup** - Removed ~190 lines of unreachable/unused code
  - Old OT round handler (`handle_ot_round_end_OLD`) wrapped in `#if 0`
  - Unreachable tactical pause logic (disabled but code remained after early return)
  - Unused legacy variables (`g_gameEndEventCount`, `g_gameEndTaskId`)
  - Orphaned task removal code referencing deleted variables

### Fixed
- **Compiler warnings** - All warnings resolved
  - Added `#pragma unused` for intentionally unused parameters
  - Removed unreachable code blocks

### Added
- **Admin Commands in .commands** - `.forcereset` now appears in `.commands` output under "Admin Commands (RCON flag)" section

---

## [0.10.47] - 2026-01-10

### Added
- **Force reset admin command** - `.forcereset` command for recovering abandoned servers
  - Requires ADMIN_RCON flag (highest admin level)
  - Confirmation step required: type command twice within 10 seconds
  - Clears ALL match state: live, pending, prestart, pause, scores, rosters, localinfo
  - Sends Discord notification when executed
  - Logs all reset attempts and executions for audit trail

---

## [0.10.46] - 2026-01-10

### Added
- **Match type-specific ready requirements** - Different match types now require different player counts
  - KTP and KTP OT: 6 players per team
  - Scrim, 12man, Draft, Draft OT: 5 players per team
- **Debug ready override** - `.override_ready_limits` command for testing (restricted to SteamID 0:1:25292511)
  - Toggles requirement to 1 player per team for debug purposes
  - Logs enable/disable events for audit trail

---

## [0.10.45] - 2026-01-10

### Added
- **Dynamic server hostname** - Server hostname now reflects match state in real-time
  - Format: `{BaseHostname} - {MatchType} - {State}`
  - Match types: KTP, SCRIM, 12MAN, DRAFT, KTP OT, DRAFT OT
  - States: PENDING, PAUSED, LIVE - 1ST HALF, LIVE - 2ND HALF, LIVE - OT1, etc.
  - Base hostname cached at plugin init from `servernamedefault.cfg` pattern
  - Hostname resets to base when match ends or is cancelled
  - Match ID generation uses only base hostname (excludes dynamic suffixes)

### Changed
- **ktpbasic.cfg** - No longer execs `servername.cfg`; hostname managed dynamically by plugin

---

## [0.10.44] - 2026-01-10

### Fixed
- **Intermission auto-DC pauses** - Players leaving during intermission (scoreboard after timelimit) no longer trigger auto tech pauses
  - Added `g_inIntermission` flag set when changelevel hook detects second half end
  - Added `is_in_intermission()` helper that checks if timelimit has expired in 2nd half
  - Prevents spurious pause triggers when many players disconnect at match end

---

## [0.10.43] - 2026-01-10

### Added
- **Explicit overtime commands** - New `.ktpOT` and `.draftOT` commands for manually starting overtime rounds
  - Overtime is no longer triggered automatically at end of tied 2nd halves
  - Requires same password as `.ktp` (captains control OT initiation)
  - New match types: `MATCH_TYPE_KTP_OT` and `MATCH_TYPE_DRAFT_OT`
  - OT rounds use 5-minute timelimit with competitive.cfg
  - Independent OT rounds - no regulation score carryover
  - HLTV demos named `ktpOT_<matchid>.dem` or `draftOT_<matchid>.dem`

### Changed
- **Match flow simplified** - Regular matches are now h1 → h2 → done (no automatic OT detection)
- **Tie announcement** - When match ends in tie, announces "Match tied X-X! Use .ktpOT or .draftOT for overtime."

### Fixed
- **Changelevel recursion bug** - Removing automatic OT triggering eliminates the root cause of the recursion issues

---

## [0.10.42] - 2026-01-10

### Added
- **Persistent player roster tracking** - Discord match reports now show all players who participated, even if they disconnected before match end
  - Roster captured at match start and when players .ready mid-match
  - Player data stored as "Name|SteamID" format in arrays
  - Roster persists through map changes via localinfo
  - Resolves "No players" issue in final match reports

### Fixed
- **Auto-DC technicals disabled after match ends** - Players leaving after match conclusion no longer trigger automatic DC technical timeouts
  - New `g_matchEnded` flag set true in `end_match_cleanup()`
  - Flag cleared when new match goes live
  - Prevents spurious technical penalties during post-match departures

---

## [0.10.41] - 2026-01-09

### Fixed
- **Map config prefix matching bug** - Shorter map keys incorrectly matched before longer specific keys
  - Example: `dod_railroad` config matched for `dod_railroad2_s9a` because it appeared first in INI
  - Now sorts map keys by length descending after loading, so `dod_railroad2_s9a` matches before `dod_railroad`

---

## [0.10.40] - 2026-01-09

### Fixed
- **First half changelevel recursion bug** - Same issue as OT: guard flag was reset before hook returned, causing multiple firings
- **All match types now stay on same map for 2nd half** - 12man, draft, scrim, and competitive all properly redirect changelevel to same map

### Added
- **Queue ID cancel option** - Type "cancel" or "abort" during Queue ID entry to cancel and restart with .12man
- Cancel hint added to Queue ID prompts

---

## [0.10.39] - 2026-01-09

### Fixed
- **OT recursion bug** - Guard flag `g_changeLevelHandled` was being reset to `false` before returning `HC_CONTINUE` in the OT-still-tied path, allowing the hook to fire recursively
- When `SetHookChainArg` modified the target map and hook returned, it fired again with the guard already reset and `g_otRound` already incremented

### Changed
- **`ktp_match_start` forward now fires on all halves/OT** - Previously only fired on 1st half
- Forward signature updated to include 4th parameter `half` (1=1st half, 2=2nd half, 101+=OT rounds)

### Technical
- Plugins hooking `ktp_match_start` must handle new signature: `ktp_match_start(matchId[], map[], MatchType:type, half)`
- KTPHLTVRecorder updated to v1.0.5 for new forward signature with idempotent recording

---

## [0.10.38] - 2026-01-07

### Added
- **1.3 Community Discord 12man support** - New option when starting 12man matches
  - Initial menu asks: "Standard 12man" vs "1.3 Community Discord 12man"
  - If 1.3 Community selected, captain enters Queue ID in chat
  - Queue ID must be entered twice for confirmation (prevents typos)
  - HUD displays "12man QUEUE ID: {id}" during input and after confirmation
  - Match ID format changes from `KTP-{timestamp}` to `1.3-{queueId}`
  - Example: `1.3-ABC123-dod_anzio-KTP_Atlanta_1`
  - Length validation ensures match ID stays under 64 chars
  - Input sanitized to alphanumeric, dash, underscore only

### Technical
- New globals: `g_is13CommunityMatch`, `g_13QueueId`, `g_13QueueIdFirst`, `g_13InputState`, `g_13CaptainId`
- Chat input intercepted via `cmd_say_hook` when `g_13InputState > 0`
- `generate_match_id()` checks `g_is13CommunityMatch` flag for format selection
- `clear_match_id()` now also resets 1.3 Community state

---

## [0.10.37] - 2026-01-07

### Changed
- **Match ID now includes server hostname** - Format changed from `KTP-{timestamp}-{map}` to `KTP-{timestamp}-{map}-{hostname}`
  - Allows differentiation between matches on different servers (e.g., Atlanta 1 vs New York 1)
  - Example: `KTP-1736280000-dod_anzio-KTP_Atlanta_1`

### Added
- `sanitize_hostname_for_match_id()` function that:
  - Strips dynamic suffixes: "- LIVE", "- PAUSED", "- Match in Progress", "- PRE-MATCH", "- WARMUP", "- OT", "- OVERTIME", "[LIVE]", "[PAUSED]", "[MATCH]"
  - Replaces spaces and special characters with underscores
  - Collapses consecutive underscores into one
  - Trims leading/trailing underscores

---

## [0.10.36] - 2026-01-06

### Added
- **Discord support for 12man matches** - Sends to `discord_channel_id_12man` if configured
- **Discord support for draft matches** - Sends to `discord_channel_id_draft` if configured
- New config key `discord_channel_id_draft` in discord.ini

### Changed
- 12man/draft/scrim matches no longer fall back to default Discord channel
  - They require explicit channel config; if not configured, Discord is silently skipped
- Removed `g_disableDiscord = true` for 12man and draft match types

---

## [0.10.35] - 2026-01-06

### Changed
- **Tactical pauses disabled** - Only tech pauses (`.tech`) allowed; `.pause`/`.tac` now rejected
  - Players see: "[KTP] Tactical pauses are disabled. Use .tech for technical issues."
- **Pause extensions disabled** - `ktp_pause_max_extensions` default changed from 2 to 0
  - Can be re-enabled via server cvar if needed
- **Tech budget is per-match** - 5 minutes total for regulation (1st half + 2nd half), reset at overtime
  - This was already the behavior; documenting for clarity

### Notes
- Tech pause budget stops counting when pause owner types `.resume` (not when game actually unpauses)
- This freeze-on-resume behavior was already implemented in v0.10.x

---

## [0.10.34] - 2026-01-06

### Fixed
- **OT recursive loop crash (for real this time)** - Replaced `server_cmd` + guard flag with `SetHookChainArg`
  - Root cause: `server_cmd("changelevel")` is **asynchronous** - queues command for later execution
  - Guard flag fired for the **wrong map** (original target, not our redirect)
  - After guard cleared, the queued changelevel triggered another hook call → infinite loop
  - Solution: Use `SetHookChainArg(1, ATYPE_STRING, g_matchMap)` to modify the map **in-place**
  - Then return `HC_CONTINUE` to let the changelevel proceed with modified target
  - No recursive changelevel calls, no guard flags needed, clean single map change

### Changed
- Removed `g_otForcedChangelevel` guard flag variable (no longer needed)
- `OT_FORCE_SAME_MAP` log event renamed to `OT_REDIRECT_CHANGELEVEL`

---

## [0.10.33] - 2026-01-06

### Added
- **Half captain tracking** - First `.ready` player per team becomes "half captain" for that half
  - Tracks who actually readied up first (may differ from original captains)
  - Logged in `MATCH_START` event as `half_captain1`/`half_captain2`
  - Original captains preserved for Discord embed and chat announcements

- **Original captain persistence** - Captains who started the match are preserved across map changes
  - New `LOCALINFO_CAPTAINS` key stores `name1|sid1|name2|sid2`
  - Restored on 2nd half and OT round continuation
  - Ensures Discord always shows who initiated the match

### Changed
- `MATCH_START` log event now shows `half_captain1`/`half_captain2` instead of original captains
- Chat announcement "All players ready. Captains: ..." still uses original captains

---

## [0.10.32] - 2026-01-05

### Fixed
- **OT recursive loop crash** - OT rounds no longer process in infinite loop when tied
  - Root cause: `server_cmd("changelevel")` triggers `OnChangeLevel` hook **synchronously** before `HC_SUPERCEDE` returns
  - Previous fix (v0.10.31) set `g_changeLevelHandled = false` before returning, allowing recursive calls
  - Solution: New `g_otForcedChangelevel` guard flag checked FIRST in `OnChangeLevel()`
  - Guard flag set before `server_cmd`, cleared when forced changelevel passes through
  - Prevents runaway score accumulation and array index out of bounds crash at round 32

- **OT Discord embed creates new message** - OT rounds now update existing embed instead of creating new
  - Root cause: OT sets `g_currentHalf = 1` which triggered `send_match_embed_create()`
  - Solution: Check `g_inOvertime` first and use `send_match_embed_update()` for OT rounds

- **Abandoned match pending state** - Match state now properly cleared after abandoned match detection
  - Root cause: `finalize_abandoned_match()` didn't reset state flags (g_matchPending, etc.)
  - Solution: Reset all match state flags to ensure `ktp_is_match_active()` returns false
  - Allows `.changemap` to work after match is abandoned

### Changed
- `process_ot_round_end_changelevel()` returns `bool` - true if OT continues (still tied)
- `OnChangeLevel()` now checks `g_otForcedChangelevel` flag before any other processing
- Guard flag pattern prevents hook re-entry during forced changelevel execution

---

## [0.10.30] - 2026-01-01

### Added
- **`.commands` / `.cmds` command** - Prints categorized command list to console
  - Match Setup, Ready System, Pause System, Overtime, Team Names, Status & Info sections
  - Chat message directs player to check console
- **HLTV reminders** - Added connection reminders before match start
  - Pre-start phase: Reminder when `.ktp` command is used
  - Pending phase: Reminder when entering pending phase
  - 2nd half/OT: Reminder to verify HLTV still connected before resuming
- **2nd half pending HUD** - Repeating HUD shows "=== 2ND HALF - Type .ready ===" with scores
  - HUD task now properly started during 2nd half restoration
  - Shows team names and 1st half scores while waiting for readies

### Fixed
- **Intermission freeze** - Server no longer freezes at end of 2nd half/OT
  - Root cause: `HC_SUPERCEDE` during intermission blocked changelevel, leaving game stuck
  - Solution: Use `HC_CONTINUE` and let changelevel proceed after processing
- **OT trigger stays on same map** - Match now correctly stays on current map for overtime
  - Root cause: Changelevel proceeded to next map in rotation instead of same map
  - Solution: When OT triggered, save OT state to localinfo, force changelevel to same map with `HC_SUPERCEDE`
  - New function: `save_ot_state_for_first_round()` - Persists OT state for map reload

### Removed
- **Debug commands** - Removed `.sbtest` and `.teamtest` admin commands (no longer needed)

### Technical
- `process_second_half_end_changelevel()` now returns `bool` - true if OT triggered
- `OnChangeLevel()` handles OT case specially - forces changelevel to same map
- Pending HUD task started during 2nd half and OT restoration in `check_match_context()`

---

## [0.10.28] - 2026-01-01

### Added
- **Delayed changelevel with announcements** - Complete match finalization before map change
  - 2nd half and OT round ends now SUPERSEDE the engine changelevel (`HC_SUPERCEDE`)
  - Winner/OT announcement in chat with detailed score breakdown
  - Brief HUD (3 seconds) so players can see scoreboard
  - Discord embed update with match result BEFORE map change
  - 5-second countdown before manual map change with HUD display
  - Manual changelevel after countdown using `server_cmd("changelevel %s")`

### Fixed
- **Match end never processed** - Logevents fire at exact moment of map change
  - Root cause: Logevent-based detection was unreliable (events never processed)
  - Solution: Changelevel hook intercepts BEFORE map change, not during
  - 2nd half being skipped is now FIXED - state is finalized before map change

### Changed
- Removed logevent-based game end detection (was source of the bug)
- `handle_map_change()` replaced by specialized functions:
  - `handle_first_half_end()` - 1st half, allows immediate changelevel
  - `process_second_half_end_changelevel()` - 2nd half, supersedes with countdown
  - `process_ot_round_end_changelevel()` - OT rounds, supersedes with countdown
- `handle_ot_round_end()` replaced by `process_ot_round_end_changelevel()`

### Technical
- `OnChangeLevel()` now branches based on match state (1st half vs 2nd/OT)
- Uses `g_pendingChangeMap` to store target map during countdown
- Countdown task `task_changelevel_countdown()` shows HUD and executes changelevel
- OT tie (another round needed) saves state and immediately changelevel (no countdown)

---

## [0.10.27] - 2026-01-01

### Added
- **Changelevel hook integration** - Reliable match state finalization
  - Uses new `RH_PF_changelevel_I` hook from KTP-ReHLDS/KTP-ReAPI
  - Intercepts ALL map changes BEFORE they happen (not after like logevents)
  - Guarantees `handle_map_change()` runs before map actually changes
  - Extensive logging: `CHANGELEVEL_HOOK`, `CHANGELEVEL_INTERCEPT`, `CHANGELEVEL_FINALIZED`
  - ~~Fallback: Logevent detection still active as backup~~ (Removed in 0.10.28)

### Technical
- Hook registered in `plugin_init()` via `RegisterHookChain(RH_PF_changelevel_I, ...)`
- `OnChangeLevel(map[], landmark[])` handler properly finalizes match state
- Prevents double-processing with `g_changeLevelHandled` flag
- Cancels pending logevent tasks when changelevel hook fires first

---

## [0.10.26] - 2025-12-31

### Fixed
- **False overtime trigger after 1st half** - Critical bug fix
  - Root cause: Logevents for "scored" fire at exact moment of map change, never processed by plugin
  - Previous fixes (0.10.24, 0.10.25) relied on `handle_map_change()` running, but it never does
  - New detection: Check for `_ktp_h2` scores to distinguish 1st half end from 2nd half end
  - If `mode='h2'` + `live='1'` but NO h2 scores → 1st half just ended, restore for 2nd half
  - If `mode='h2'` + `live='1'` AND has h2 scores → 2nd half ended, finalize match

---

## [0.10.25] - 2025-12-31

### Fixed
- **Race condition in game end detection** - Critical bug fix
  - Previous fix (0.10.24) didn't work because `handle_map_change()` never ran
  - Root cause: Map changes in same second as scored events, 0.5s delayed task never executes
  - Fix: Call `handle_map_change()` synchronously on 2nd scored event instead of via delayed task
  - Backup task still scheduled on 1st event in case 2nd event is missed

---

## [0.10.24] - 2025-12-31

### Fixed
- **False overtime trigger on 2nd half load** - Critical bug fix
  - `_ktp_live` flag now cleared when 1st half ends (in `handle_map_change()`)
  - Prevents false "2nd half ended" detection when 2nd half map loads
  - Flow: 1st live sets flag → 1st end clears flag → 2nd live sets flag

---

## [0.10.23] - 2025-12-31

### Added
- **Robust match end detection** - Handles matches when `plugin_end()` doesn't run (extension mode)
  - `LOCALINFO_H2_SCORES` (`_ktp_h2`) - Persists 2nd half running scores during periodic save
  - `amx_nextmap` set to current map during 2nd half start - ensures map cycles back
  - `finalize_completed_second_half()` - Full match finalization with OT support
  - Overtime triggers correctly from finalize if scores are tied
- **Custom team name native** - `dodx_set_scoreboard_team_name(team, name[])` in DODX module
  - Sends TeamInfo message to all clients for each player on specified team
  - `.teamtest` admin command to test custom team names

### Technical
- Map cycling back to same map + `_ktp_live="1"` = 2nd half ended (not pending)
- 2nd half scores now persisted to localinfo every 30 seconds for crash/end detection

---

## [0.10.22] - 2025-12-31

### Fixed
- **Score calculation for 2nd half** - Accounts for restored 1st half scores in DODX
  - `.score` command now correctly subtracts restored 1st half from DODX totals
  - `handle_map_change()` 2nd half score calculation fixed (same formula)
  - Formula: `team1SecondHalf = g_matchScore[2] - g_firstHalfScore[1]`

### Added
- `LOCALINFO_LIVE` (`_ktp_live`) - Tracks when match is live for abandoned match detection
- `finalize_abandoned_match()` - Handles matches that end on different map
- Discord notification and `ktp_match_end` forward for abandoned matches

### Technical
- Mode is no longer cleared after restoration (kept until match actually ends)
- Enables detection of abandoned matches when plugin loads on new map

---

## [0.10.21] - 2025-12-31

### Fixed
- **2nd half restoration** - Players can now `.ready` after map change
  - `g_matchPending = true` set during 2nd half restoration
  - `g_matchLive = false` set explicitly to prevent "match in progress" error
  - Captain display fixed to show correct team names after side swap

### Added
- "Type .ready to start 2nd half" announcement after restoration
- OT restoration also sets `g_matchPending = true` for consistency

---

## [0.10.20] - 2025-12-31

### Fixed
- **TeamScore broadcast now works** - Proper scoreboard updates for 2nd half
  - Added `dodx_broadcast_team_score()` native to DODX module (C++ level)
  - Native properly sends TeamScore messages from module level (avoids AMX crash)
  - Native sets gamerules score AND broadcasts to clients in one operation
  - Updated `broadcast_team_score()` to use new native
  - Added `g_skipTeamScoreAdjust` flag to prevent double-adjustment
  - Scoreboard now shows correct cumulative scores immediately after 2nd half start

### Technical
- DODX module now exports `dodx_broadcast_team_score(team, score)` native
- Message format: BYTE(team) + SHORT(score) sent via MESSAGE_BEGIN/MESSAGE_END
- Avoids server crashes that occurred with AMX message_begin/write_byte/message_end

---

## [0.10.19] - 2025-12-31

### Fixed
- **Disabled TeamScore broadcast** - Prevents server crashes
  - Both `write_byte(teamnum)` and `write_string("teamname")` formats caused crashes
  - DODX `dodx_set_team_score()` still sets internal gamerules score
  - Scoreboard updates naturally on next flag touch or round event
  - Chat confirmation message still works

---

## [0.10.18] - 2025-12-31

### Added
- **Match start protection** - Prevents starting a new match when one is in progress
  - Blocks `.ktp`, `.scrim`, `.12man`, `.draft` during live matches
  - Blocks during pre-start phase (waiting for confirms)
  - Blocks during pending phase (waiting for readies)
  - 2nd half and OT still work (g_matchLive=false between halves)

---

## [0.10.17] - 2025-12-31

### Fixed
- **Critical**: Server crash on TeamScore broadcast - wrong message format
  - DoD TeamScore expects `write_string("Allies")` not `write_byte(1)`
  - Was using byte team number instead of team name string
- **Overlapping HUD messages at 2nd half start**
  - Removed redundant "RESTORING 1ST HALF SCORES" HUD (match start HUD already shows scores)
  - Shortened "2nd HALF DETECTED" prestart HUD from 8s to 4s
  - Changed delayed score confirmation from HUD to chat message

---

## [0.10.16] - 2025-12-31

### Fixed
- **Critical**: Score restoration timing - increased delay from 5s to 12s
  - Root cause: `mp_clan_timer=10` means round actually restarts 10s after trigger
  - With 5s delay, scores were restored DURING countdown, then reset on round restart
  - Now waits 12s to ensure round restart has completed

### Added
- **Comprehensive safety checks in score restoration**
  - `DELAYED_SCORE_RESTORE_START` - logs all state before starting
  - `DELAYED_SCORE_RESTORE_ABORT` - if match not live or invalid scores
  - `DODX_SCORE_SET` - logs before/after values for DODX set_team_score
  - `DODX_SCORE_SET_VERIFY_FAIL` - if verification fails
  - `BROADCAST_SCORE_PRECHECK` - logs connected count and msgid
  - `BROADCAST_SCORE_ATTEMPT` - logs all values before broadcast
  - `BROADCAST_SCORE_SENT` - after each TeamScore message
  - `BROADCAST_SCORE_COMPLETE` - when done
- Re-enabled TeamScore broadcast (was disabled in v0.9.15 due to crashes)
  - With 12s delay, clients are connected and round restart is done
  - Validates msgId and connected player count before broadcast

---

## [0.10.15] - 2025-12-31

### Fixed
- **Critical**: Periodic score tracking now runs in 2nd half (was only 1st half)
  - `PERIODIC_SCORE_SAVE_STARTED` now logs for both halves
  - Keeps `g_matchScore` updated for `.score` command and match end detection

### Added
- **Game end logevent hook** as backup for `plugin_end()` which may not fire in KTPAMXX extension mode
  - Hooks team "scored" logevents at map end ("Allies" scored "X" with "Y" players)
  - Triggers `handle_map_change()` to finalize match, update Discord, flush stats
  - Logs: `GAME_END_LOGEVENT`, `GAME_END_DETECTED`

---

## [0.10.14] - 2025-12-31

### Changed
- `.score` command now broadcasts to all players instead of just the requester
- Captain display now uses actual team names instead of generic "t1/t2"
  - Before: `All players ready. Captains: nein_ (t1) vs scurryfunge (t2)`
  - After: `All players ready. Captains: nein_ (Team1Name) vs scurryfunge (Team2Name)`

---

## [0.10.12] - 2025-12-31

### Fixed
- **Critical**: `.score` command math in 2nd half was completely wrong
  - DODX resets on `mp_clan_restartround`, so `g_matchScore` is 2nd-half-only, not cumulative
  - Was subtracting 1st half from 2nd-half-only scores (always showed 0 until exceeding 1st half)
  - Now correctly: `total = firstHalfScore + secondHalfScore`
- **Critical**: Match end score calculation had the same bug
  - Final scores were calculated incorrectly
  - Discord embed never updated with correct final score

### Added
- Debug logging in `plugin_end()` to trace why match completion wasn't triggering
  - `PLUGIN_END_START` and `PLUGIN_END_COMPLETE` events

---

## [0.10.11] - 2025-12-30

### Added
- **2nd half HUD alert on prestart** - Shows HUD again when match command is used
  - Players who missed map load announcement now see it on `.ktp`/`.12man`/etc.
  - Same "2nd HALF DETECTED" message with team swap info

---

## [0.10.10] - 2025-12-30

### Added
- **2nd half detection HUD alert** - Prominent center-screen notification on map load
  - Shows "2nd HALF DETECTED" with team swap info
  - Displays which team is now Allies/Axis
  - Notes that pause budgets carried over
  - Yellow text, 8 second display duration

---

## [0.10.9] - 2025-12-30

### Added
- **Enhanced TeamScore debug logging** - Diagnose scoreboard sync issues
  - Logs game score vs DODX internal score on every TeamScore message
  - Logs before/after DODX scores in delayed score restore
  - Includes timestamps for timing analysis

---

## [0.10.8] - 2025-12-30

### Added
- **Match type in HUD messages** - Pre-Start and Pending HUD now shows match type
  - Pre-Start: "KTP Pre-Start (12man): Waiting for .confirm..."
  - Pending: "KTP 12man Pending..." / "KTP Scrim Pending..." / etc.
- Added `get_match_type_label()` helper function for consistent type display

---

## [0.10.7] - 2025-12-30

### Reverted
- **REVERTED**: `broadcast_team_score()` calls - caused server crashes
  - TeamScore MSG_ALL crashes server even with 5s delay
  - Scoreboard will update via game's native flag touch events instead
  - Added HUD note: "Scoreboard syncs on flag touch"

---

## [0.10.6] - 2025-12-30

### Fixed
- **Critical**: Config path doubled (`configs/configs/ktp_anzio.cfg`) causing map configs to fail
  - `ktp_maps.ini` entries already include `configs/` prefix
  - `exec_map_config()` was prepending it again
  - Match would start without proper timelimit/restart

---

## [0.10.5] - 2025-12-30

### Fixed
- **Critical**: Task ID collision between pause reminder and disconnect countdown tasks
  - Both used ID 55608, causing tasks to overwrite each other
  - Disconnect countdown now uses 55609
- **Bug**: Regulation HUD argument order was swapped (`score2, g_team2Name` instead of `g_team2Name, score2`)
  - Caused wrong scores displayed next to team names during 2nd half
- Updated version header comment to match PLUGIN_VERSION

### Changed
- Removed 4 unused variables (dead code cleanup):
  - `g_lastUnpauseById`, `g_confirmAlliesById`, `g_confirmAxisById` (never read)
  - `g_ktpDiscordConfigLoaded` (redundant with `g_ktpDiscordEnabled`)
- Fixed tag mismatch warning in mode detection
- Compiles with zero warnings

---

## [0.10.4] - 2025-12-30

### Changed
- 12man duration selection now announces to all players (not just the captain)
  - Example: `[KTP] PlayerName started a 12man match (20 minutes)`

### Fixed
- Fixed 21 instances of duplicate `[KTP][KTP]` prefix in announcements
  - All `announce_all()` calls with embedded `[KTP]` prefix now use bare messages
  - Affected: pause/unpause messages, OT break messages, team name reset, pre-confirm

---

## [0.10.3] - 2025-12-29

### Fixed
- **Critical**: Match start now always triggers `mp_clan_restartround 1` even if no map config is found
  - Previously, if map config lookup failed, players wouldn't respawn and timelimit wasn't set
  - Affected 12man/scrim matches on maps without dedicated config files

---

## [0.10.2] - 2025-12-29

### Changed
- Pre-Start announcement now includes match type (Match/Scrim/12man/Draft)
  - Example: `[KTP] Pre-Start (Scrim) by Player on dod_anzio`

### Fixed
- Removed duplicate `[KTP]` prefix from Pre-Start announcements
- Team name prompt (`.setallies`/`.setaxis`) now only shown for `.ktp` and `.draft` matches
  - Scrims and 12mans no longer prompt for custom team names

---

## [0.10.1] - 2025-12-23

### Added
- **Overtime System** - Complete OT implementation for competitive matches
  - Triggers automatically when regulation ends tied
  - 60-second voting period for optional 10-minute break (`.otbreak` / `.skip`)
  - 5-minute extensions during break (`.ext`, 2x per team max)
  - 5-minute OT rounds (mp_timelimit 5)
  - Teams swap sides each OT round (OT1: Team1=Allies, OT2: Team1=Axis, etc.)
  - Tech budget resets once at OT start (full budget for both teams)
  - Infinite OT rounds until winner determined
  - Grand total scores carried over to scoreboard each OT round
  - Full state persistence across map changes via localinfo

- **OT Localinfo Keys** - New keys for OT state persistence
  - `_ktp_reg` - Regulation totals
  - `_ktp_ots` - OT scores per round (pipe-separated)
  - `_ktp_otst` - OT state (tech budgets + starting side)

- **OT Commands**
  - `.otbreak` - Vote for 10-minute break before OT
  - `.skip` - Skip break voting or end break early
  - `.ext` - Extend break by 5 minutes (2x per team)

- **HUD Announcements**
  - OT triggered with voting options (60 sec display)
  - OT break countdown (updates every 30 sec)
  - OT round start with grand totals
  - OT winner announcement with score breakdown
  - Regulation winner HUD announcement

### Fixed
- OT HUD argument order (team names and scores)
- Score restoration unified for 2nd half and OT using pending score variables

### Technical
- New globals: `g_inOvertime`, `g_otRound`, `g_regulationScore[]`, `g_otScores[][]`
- New globals: `g_otTechBudget[]`, `g_otTeam1StartsAs`, `g_otBreakExtensions[]`
- New globals: `g_pendingScoreAllies`, `g_pendingScoreAxis`
- Functions: `trigger_overtime()`, `handle_ot_round_end()`, `save_ot_context()`
- Functions: `start_ot_break()`, `task_ot_break_tick()`, `end_ot_break()`
- Functions: `cmd_otbreak()`, `cmd_ot_skip()`, `cmd_ot_extend()`
- Helper functions for OT score string formatting/parsing

---

## [0.9.16] - 2025-12-21

### Changed
- Version bump for consistency across source and documentation

---

## [0.9.15] - 2025-12-21

### Fixed
- **Server Crash on 2nd Half Start** - Fixed crash during map exec
  - Cause: `broadcast_team_score()` sending network messages during map load when players not connected
  - Solution: Only broadcast in delayed tasks (5s+), use `dodx_set_team_score()` for immediate set

---

## [0.9.14] - 2025-12-21

### Fixed
- **/score Command Double-Counting** - Command no longer double-counts 1st half scores in 2nd half
  - Root cause: Treated cumulative scoreboard as 2nd-half-only, then added 1st half again
  - Solution: Use same calculation as `build_scores_field()` - subtract 1st half from cumulative

---

## [0.9.13] - 2025-12-21

### Fixed
- **Scoreboard Client Update** - Scoreboard now updates for all clients on 2nd half score restoration
  - Root cause: `dodx_set_team_score()` only set internal server value, not broadcast to clients
  - Clients only saw update when next flag was capped (triggering game's TeamScore message)
  - Solution: Send TeamScore message to all clients after setting internal score

### Added
- `broadcast_team_score()` - Sends TeamScore message (MSG_ALL) to force client scoreboard update
- `set_and_broadcast_score()` - Combined function for score restoration (set + broadcast)

### Technical
- Uses DoD TeamScore format: BYTE team (1=Allies, 2=Axis), SHORT score
- Called after each `dodx_set_team_score()` in delayed restoration tasks

---

## [0.9.12] - 2025-12-21

### Fixed
- **Discord Embed 2nd Half Score** - Embed now shows correct 0-0 score at 2nd half start
  - Root cause: Subtraction logic caused wrong values (e.g., 10-6 became 4 instead of 0)
  - Solution: Sync `g_matchScore` immediately after score restoration

### Changed
- Multiple restoration attempts at 5s, 8s, 12s, 15s after 2nd half start

---

## [0.9.11] - 2025-12-21

### Fixed
- **Discord Newlines** - Embed uses `^n` for newlines (properly escaped to `\n` in JSON)

---

## [0.9.10] - 2025-12-21

### Changed
- **Score Save Timing** - Initial periodic score save at 2 seconds (was 30 seconds)
  - Ensures 0-0 is persisted early in case of early map change

---

## [0.9.9] - 2025-12-21

### Removed
- Redundant plain text Discord message at match start (only embed message sent now)

---

## [0.9.2] - 2025-12-21

### Fixed
- **Discord Message ID Capture** - Fixed curl response handling for embed editing
  - Root cause: `CURLOPT_WRITEDATA` was passed file path string instead of file handle
  - Solution: Open file with `fopen()`, set `CURLOPT_WRITEFUNCTION` callback, pass handle to curl
  - Discord message ID now properly captured and stored in localinfo for 2nd half editing
  - New function: `discord_curl_write()` - Writes response data to file handle
  - New global: `g_discordResponseHandle[]` - File handle array for curl callback

- **Scoreboard Restoration After Round Restart** - Scores now persist after 2nd half starts
  - Root cause: DoD round restart resets scoreboard immediately after `dodx_set_team_score()` call
  - Solution: 3-second delayed restoration task runs after round restart completes
  - New function: `task_delayed_score_restore()` - Restores scores after round restart
  - New function: `schedule_score_restoration()` - Schedules delayed restoration
  - New task ID: `g_taskScoreRestoreId` (55613)

- **TeamScore Message Format** - Fixed DoD-specific message parsing
  - Root cause: Code used `get_msg_arg_string()` expecting team name like CS/HL
  - Reality: DoD sends BYTE team index (1=Allies, 2=Axis), not string
  - Fix: Changed to `get_msg_arg_int(1)` for correct team index parsing
  - `TEAMSCORE_RAW` and `SCORE_UPDATE` events now properly logged

### Technical
- Curl write callback properly integrated with AMX curl module
- File handle cleanup in `discord_embed_callback()` prevents resource leaks
- Score restoration uses task-based delay for timing consistency

---

## [0.9.1] - 2025-12-20

### Added
- **Discord Embed Roster** - Player roster now displays as a rich embed
  - Title shows date + team names: "12/20/2025 Team A vs Team B"
  - Teams shown in side-by-side inline fields with player counts
  - Players listed with bullet format: "- PlayerName (STEAM_0:1:xxx)"
  - Footer shows Match ID and Server hostname
- **Periodic Score Saving** - Scores saved to localinfo every 30 seconds during 1st half
  - `task_periodic_score_save()` runs during live 1st half
  - Ensures score persistence even if `plugin_end` doesn't run (ReHLDS extension mode)
  - New log event: `event=PERIODIC_SCORE_SAVE allies=X axis=Y half=1`
- **Score Sync to Game Ticks** - `msg_TeamScore` hook persists scores on every game scoring tick
  - Synced to `mp_clan_scoring_delay` (default 30 seconds)
  - Immediate persistence when game updates scores

### Fixed
- **Discord Message Formatting** - Removed code block wrapper so markdown renders properly
  - Bold text (`**text**`) and newlines now display correctly
- **Score Persistence in ReHLDS Extension Mode** - Scores now persist across map changes
  - Root cause: `plugin_end()` doesn't reliably fire in extension mode
  - Solution: Proactive score saving every game tick + periodic backup
- **Newline Escaping** - Proper JSON escape sequences for embed field values

### Verified
- **Full Match Flow Tested on VPS** - 1st half → map change → 2nd half restoration
  - Scores correctly restored (2-5 from 1st half)
  - Team names preserved across map change
  - Match ID persisted across halves
  - Tech budget and pause counts preserved

### Technical
- New function: `escape_for_json()` - Handles quotes, backslashes, and newlines for JSON strings
- New function: `send_discord_embed_raw()` - Sends raw JSON payload for embeds
- New function: `start_periodic_score_save()` / `stop_periodic_score_save()` - Task management
- New task ID: `g_taskScoreSaveId` (55612) for periodic score saves
- Global buffers: `g_rosterAlliesEscaped`, `g_rosterAxisEscaped`, `g_rosterEmbedPayload`, `g_serverHostnameEscaped`

---

## [0.9.0] - 2025-12-18

### Added
- **KTP Season Control** - Password-protected command to enable/disable competitive season
  - `/ktpseason` - Check current season status
  - `/ktpseason <password>` - Toggle season active/inactive
  - When off-season, `/start` and `/ktp` are disabled
  - `/draft`, `/12man`, and `/scrim` always available regardless of season
- **Match Password Protection** - Competitive matches require password
  - `/start <password>` and `/ktp <password>` require password entry
  - Failed attempts logged with player info for security audit
  - Prevents unauthorized match starts
- **MATCH_TYPE_DRAFT** - New match type category
  - `/draft` is now its own match type (separate from COMPETITIVE)
  - Always allowed regardless of season status
  - Uses competitive config but no Discord notifications

### Changed
- Match type system expanded from 3 to 4 types: COMPETITIVE, SCRIM, 12MAN, DRAFT
- `/draft` command now uses dedicated `cmd_start_draft` handler

### Security
- Season toggle password: Admin-only access
- Match password: Captain-only access (distributed to team captains)
- Failed password attempts logged with SteamID and IP

---

## [0.8.0] - 2025-12-18

### Added
- **Match Score Tracking** - Live score tracking via TeamScore message hook
  - Cumulative scores across both halves
  - First half scores saved at halftime
  - Final scores logged at match end
- **Discord Match End Notification** - Automatic Discord notification with final score
  - Shows team names, final score, and half breakdown
  - Winner announcement
- **Team Name Support** - Custom team names instead of Allies/Axis
  - `/setteamallies <name>` - Set custom name for Allies team
  - `/setteamaxis <name>` - Set custom name for Axis team
  - `/teamnames` - Show current team names
  - `/resetteamnames` - Reset to default Allies/Axis
  - Team names used in all announcements and Discord messages
- **Score Command** - `/score` shows current match score with half breakdown
- **Configurable Reminder Intervals**
  - `ktp_unready_reminder_secs` - Interval for unready player reminders (default 30s)
  - `ktp_unpause_reminder_secs` - Interval for unpause confirmation reminders (default 15s)
- **Unpause Reminder Notifications** - Periodic reminders when waiting for unpause confirmation
  - Reminds team that hasn't confirmed to `/confirmunpause` or `/resume`
- **Captain Team Name Prompt** - Captains are prompted to set team name when they `/confirm`
  - Only prompted if team name is still default (Allies/Axis)
  - Shows example usage: `/setteamallies KTP`

### Fixed
- **Side Swap Score Calculation** - Scores now correctly tracked when teams swap sides at halftime
  - Team identity preserved across halves via `g_team1Name` / `g_team2Name` variables
  - First half scores and team names persisted via localinfo
  - Final scores properly calculated: Team1 = 1st half (Allies) + 2nd half (Axis)
  - Discord notifications show correct team totals

### Technical
- TeamScore message hook for DoD score tracking
- Score reset at match start (1st half only)
- Team names reset to defaults after match ends
- New stock functions: `reset_match_scores()`, `save_first_half_scores()`, `get_match_score_string()`
- New localinfo keys: `_ktp_score_t1`, `_ktp_score_t2`, `_ktp_teamname1`, `_ktp_teamname2`
- Team identity variables: `g_team1Name`, `g_team2Name` (persisted across side swap)

---

## [0.7.1] - 2025-12-18

### Added
- Match context persistence via localinfo - Match ID, pause counts, and tech budget survive map changes
- Per-match pause limits - Tactical pauses and tech budget now persist across halves
- 2nd half announcements showing match ID and pause usage status

### Fixed
- Match ID now properly restored when 2nd half starts
- Pause count persistence - counts carry over from 1st to 2nd half
- Tech budget persistence - remaining budget carries over to 2nd half

### Technical
- Localinfo keys: `_ktp_match_id`, `_ktp_half_pending`, `_ktp_pause_allies/axis`, `_ktp_tech_allies/axis`
- Context saved in `handle_map_change()`, restored in `plugin_cfg()`

---

## [0.7.0] - 2025-12-17

### Added
- HLStatsX integration for clean separation of warmup vs match stats
- DODX natives: `dodx_flush_all_stats()`, `dodx_reset_all_stats()`, `dodx_set_match_id()`
- `KTP_MATCH_START` log marker for HLStatsX daemon parsing
- `KTP_MATCH_END` log marker for HLStatsX daemon parsing
- `(matchid "xxx")` property in weaponstats log lines

### Improved
- Automatic stats flushing at half/match end with appropriate matchid
- Warmup stats logged without matchid before match starts

### Requirements
- DODX module with HLStatsX natives (KTPAMXX)
- HLStatsX daemon with KTP event handlers (KTPHLStatsX)

---

## [0.6.0] - 2025-12-16

### Added
- Unique match ID system - Format: `KTP-{timestamp}-{mapname}`
- Match ID persistence across both halves for MySQL/stats correlation
- Match ID displayed in Discord notifications (code block)
- `/whoneedsready` command - shows unready players with Steam IDs
- `/unready` alias for `/whoneedsready`
- Steam IDs now displayed in READY/NOTREADY announcements
- Periodic unready player reminder every 30 seconds during ready phase

### Improved
- Half tracking now logs match_id in HALF_START and HALF_END events
- Streamlined match flow - goes LIVE immediately when all ready (no pause)

### Removed
- Automatic pause during ready phase
- Unpause countdown at match start

---

## [0.5.2] - 2025-12-03

### Fixed
- Dynamic config paths using `get_configsdir()` for automatic path resolution
- Removed hardcoded `addons/amxmodx` paths for KTP AMX compatibility
- ReAPI availability message changed from WARNING to informational note

### Improved
- Cross-platform support for both AMX Mod X and KTP AMX without modification
- Better user feedback when optional features are unavailable

---

## [0.5.1] - 2025-12-02

### Fixed
- **[CRITICAL]** cURL header memory leak causing accumulation on every Discord message
- **[CRITICAL]** Tech pause budget integer underflow from system clock adjustments
- **[HIGH]** Buffer overflow in player roster concatenation with 12+ players per team
- **[HIGH]** Inconsistent team ID validation before g_techBudget array access
- **[MEDIUM]** Various state cleanup and validation improvements

---

## [0.5.0] - 2025-11-24

### Added
- Match type system - COMPETITIVE, SCRIM, 12MAN modes with distinct behaviors
- Per-match-type configs - Auto-load `mapname_12man.cfg` or `mapname_scrim.cfg` with fallback
- Per-match-type Discord channels - Route to different channels based on match type
- Half tracking system - Automatic 1st/2nd half detection and logging
- Automatic map rotation - Sets next map to current map for 2nd half
- Half number in messages - Discord shows "(1st half)" or "(2nd half)"
- Player roster logging - Full team lineups logged to Discord at match start (competitive only)
- Dot command aliases - All commands now work with `.` prefix (`.pause`, `.ready`, etc.)
- `/draft` command - Alias for `/start` and `/ktp`

### Changed
- `/startmatch` renamed to `/ktp` (kept `/start`)
- `/start12man` renamed to `/12man` with `.12man` alias
- `/startscrim` renamed to `/scrim` with `.scrim` alias
- Removed `ready` and `ktp` word aliases (conflict resolution)

### Improved
- Discord routing with match-type-specific channels and graceful fallback
- Config selection tries match-type-specific configs first, falls back to standard
- Player accountability with full roster (SteamIDs and IPs) for competitive matches

---

## [0.4.6] - 2025-11-22

### Fixed
- Match start entering uncontrollable tactical pause instead of LIVE countdown
- Team confirmation triggering pre-pause countdown (wrong flow)
- Countdown task not running during pause (tasks don't execute when paused)

### Changed
- Countdown handling moved to `OnPausedHUDUpdate()` hook (runs during pause)
- Confirmation now directly executes pause (no countdown)
- Ready completion stays paused, starts countdown for smooth transition

---

## [0.4.5] - 2025-11-22

### Added
- `/startscrim` and `/start12man` commands (skip Discord notifications)
- `g_disableDiscord` flag to control Discord webhook calls

### Fixed
- Missing task cleanup before pre-pause countdown (race condition)
- Missing pre-pause task cleanup in `plugin_end()` (memory leak)
- Tech budgets not reset on match cancel (state carry-over)
- Pre-pause state not cleared on match cancel
- Double timestamp assignment race condition in pause flow
- Disconnect state not cleared after unpause
- Missing countdown task cleanup before `set_task()` (duplicate tasks)
- Multiple simultaneous disconnects overwriting first disconnect info

### Optimized
- Removed duplicate config loading in `plugin_init()` (~25ms faster startup)

---

## [0.4.4] - 2025-11-21

### Optimized
- Eliminated 8 redundant `get_mapname()` calls (use cached `g_currentMap`)
- Cached `g_pauseDurationSec` and `g_preMatchPauseSeconds` CVARs
- Index-based `formatex` in `cmd_status()` (30-40% faster string building)
- Switch statement in `get_ready_counts()` for cleaner team ID handling
- 15-20% reduction in string operations during logging
- 5-10% faster pause initialization with cached CVARs

---

## [0.4.3] - 2025-11-20

### Added
- `send_discord_with_hostname()` helper function
- Hostname prefix to all Discord notifications

### Changed
- Disabled non-essential Discord notifications
- Only 3 essential notifications kept: Match start, Player pause, Disconnect auto-pause

---

## [0.4.2] - 2025-11-20

### Fixed
- Discord notifications not working (curl.inc was disabled)
- Compilation errors with backslash character constants
- JSON string escaping in formatex
- Invalid cURL header constant

### Requirements
- `curl_amxx.dll` module enabled in `modules.ini`
- `discord.ini` with relay URL, channel ID, and auth secret

---

## [0.4.1] - 2025-11-17

### Removed
- All pausable cvar manipulation code (no longer needed with ReAPI)
- `ktp_force_pausable` cvar
- `g_pcvarPausable` and `g_cvarForcePausable` variables

### Improved
- Cleaner code (~33 lines removed)
- Simpler client messages ("Game paused" vs "Pause enforced")

---

## [0.4.0] - 2025-11-17

### Added
- ReAPI pause natives - `rh_set_server_pause()` for direct control
- Works with `pausable 0` - Block engine pause, use KTP system only
- Unified countdown system - ALL pause entry points use countdown
- Pre-pause countdown - 5-second warning before pause
- Pause extensions - `/extend` adds 2 minutes (max 2x)
- Real-time HUD updates - MM:SS timer via ReAPI hook
- Auto-warnings at 30-second and 10-second marks
- Auto-unpause when timer expires
- Disconnect auto-pause with 10-second cancellable countdown
- Discord relay integration for webhooks
- New section-based map INI format
- Comprehensive logging (AMX + KTP log + Discord)

### Changed
- Pause implementation uses ReAPI natives instead of `server_cmd("pause")`
- Removed `pause` command registration (no conflicts)
- Platform degradation with graceful fallback for non-ReAPI servers

### Fixed
- `Cmd_AddMallocCommand` error - No more pause command conflicts
- HUD during pause - Real-time updates using `get_systime()`
- Server messages during pause - rcon say and events work with KTP-ReHLDS
- Ready system bugs - Undefined variable warnings
- Unsafe task removal - All `remove_task()` calls now safe

### Performance
- CVAR caching - Reduced ~180 lookups/sec during pause
- Static variables to prevent duplicate warnings
- Optimized HUD - Only updates when needed

### Documentation
- `DISCORD_GUIDE.md` - Complete KTP stack guide
- `REAPI_PAUSE_IMPLEMENTATION.md` - ReAPI pause technical guide
- `SERVER_TROUBLESHOOTING.md` - Debugging guide
- `PAUSE_SYSTEM_REDESIGN.md` - v0.4.0 pause system overview

---

## [0.3.3] - Previous Stable

- Two-team unpause confirmation
- Per-team tactical pause limits
- Technical pause budget system
- Disconnect detection
- Pre-start confirmation
- Discord webhook integration (direct)
