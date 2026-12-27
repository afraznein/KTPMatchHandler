/* KTP Match Handler
 * Comprehensive match management system with ReAPI pause integration
 *
 * AUTHOR: Nein_
 *
 * ========== MAJOR FEATURES ==========
 * - Match workflow: Pre-Start -> Pending -> Ready-up -> LIVE
 * - Match types: Competitive (.ktp), Scrim, 12-man, Draft with distinct configs
 * - Half tracking with context persistence across map changes
 * - Overtime system via .ktpOT/.draftOT commands
 * - ReAPI Pause Integration: Direct pause control via rh_set_server_pause()
 * - Technical pauses with per-team budget tracking
 * - Real-time HUD updates during pause (KTP-ReHLDS + KTP-ReAPI)
 * - Disconnect auto-pause with 30-second cancellable countdown
 * - Discord integration: Real-time match notifications via webhook relay
 * - HLStatsX integration: Stats separation, match context, auto-flushing
 * - HLTV recording integration via KTPHLTVRecorder forwards
 * - Comprehensive logging: AMX log + Discord webhooks
 *
 * ========== REQUIREMENTS ==========
 * - KTPAMXX 2.6.2+ with DODX module
 * - KTP-ReAPI 5.29.0.362-ktp+ (for RH_SV_UpdatePausedHUD hook)
 * - KTP-ReHLDS 3.22.0+ (for pause HUD and ktp_silent_pause)
 * - cURL extension (optional, for Discord notifications)
 *
 * See CHANGELOG.md for version history.
 */

#include <amxmodx>
#include <amxmisc>
#include <ktp_discord>
#include <ktp_version_reporter>

// KTP: DODX for HLStatsX stats integration
// Provides: dodx_flush_all_stats(), dodx_reset_all_stats(), dodx_set_match_id()
#tryinclude <dodx>
#if defined _dodx_included
    #define HAS_DODX 1
#endif

// Runtime check for DODX HLStatsX natives (set in plugin_cfg)
new bool:g_hasDodxStatsNatives = false;

// Optional: ReAPI for enhanced pause HUD hooks
// Enables RH_SV_UpdatePausedHUD hook when combined with KTP-ReHLDS
// Standard ReAPI doesn't include this hook - requires KTP-ReHLDS fork
#tryinclude <reapi>

// Optional: cURL for Discord notifications
#tryinclude <curl>
#if defined _curl_included
    #define HAS_CURL 1
#endif

// Test-mode build (-DKTP_TEST_MODE on amxxpc cmdline) — adds RCON commands
// that drive the match-flow state machine directly + read back internal
// state, for the KTPInfrastructure Tier 2 match-flow integration tests.
//
// Production servers run KTPAMXX in REHLDS extension mode (no Metamod); the
// only modules loaded in production are amxxcurl, reapi, dodx (per
// configs/modules.ini). fakemeta is NOT loaded in extension mode, so the
// test-mode block is restricted to AMXX core + DODX + ReAPI surface — same
// modules the production code path uses.
//
// Design choice: rather than synthesize fake clients (which would require
// fakemeta's CreateFakeClient + ClientPutInServer), the test-mode rcons set
// the internal state machine directly with synthetic captain identities and
// fire the same multi-forwards production code fires. Integration tests
// assert on forward-firing + state transitions; chat-layer routing is out
// of scope for Tier 2 v1 (Tier 1 smoke covers plugin-load and rcon path
// directly).
//
// NEVER enabled for production deploys; compile.sh emits these binaries to
// compiled/test/ rather than compiled/. Production builds compile to byte-
// identical output as before this flag landed (verified at v0.10.122).

#define PLUGIN_NAME    "KTP Match Handler"
#define PLUGIN_VERSION "0.10.203"
#define PLUGIN_AUTHOR  "Nein_"

// Minutes per OT half (ruleset §1.10). Bounds exist because mp_timelimit 0 means
// "no limit" — an OT half that never ends and no scoreboard event to end it.
#define OT_TIMELIMIT_DEFAULT 10
#define OT_TIMELIMIT_MIN     1
#define OT_TIMELIMIT_MAX     60

// ---------- CVARs ----------
new g_cvarCfgBase;
new g_cvarMapsFile;
new g_cvarCountdown;          // unpause countdown seconds (ktp_pause_countdown)
new g_cvarPrePauseSec;        // pre-pause chat countdown for live matches (ktp_prepause_seconds)
new g_cvarPreMatchPauseSec;   // pre-pause countdown for pre-match pauses (ktp_prematch_pause_seconds)
new g_cvarTechBudgetSec;      // technical pause budget per team per match (ktp_tech_budget_seconds)
new g_cvarDiscordIniPath;     // path to discord.ini (ktp_discord_ini)
// NOTE: pausable cvar variables removed - ReAPI pause bypasses pausable entirely
new g_cvarPauseDuration;      // pause duration seconds (ktp_pause_duration)
new g_cvarPauseExtension;     // pause extension seconds (ktp_pause_extension)
new g_cvarMaxExtensions;      // max pause extensions (ktp_pause_max_extensions)
new g_cvarUnreadyReminderSec; // unready reminder interval (ktp_unready_reminder_secs)
new g_cvarUnpauseReminderSec; // unpause reminder interval (ktp_unpause_reminder_secs)
new g_cvarLanMode;            // LAN event mode (ktp_lan_mode): cvar not ktp.ini so it can be
                              // flipped live over rcon without a restart; read live per call
new g_cvarOtTimelimit;        // minutes per OT half (ktp_ot_timelimit); read live per call, never
                              // cached — see ktp_ot_timelimit_mins()

#if defined KTP_TEST_MODE
new g_cvarTestSkipReadyCount; // test-mode: when 1, get_required_ready_count() returns 1 so
                              // a single fake client can drive match-start (ktp_test_skip_ready_count)
new g_cvarTestMatchEnabled;
new bool:g_testMatchActive = false;
new g_testMatchTargetPerTeam = 6;
new g_testMatchPolls = 0;
new g_testMatchError[64];
new g_taskTestMatchFillId = 55671;
new g_taskTestMatchReadyId = 55672;
new g_taskTestMatchLiveId = 55673;
#endif

// ---------- Discord Config (loaded from INI) ----------
new g_discordRelayUrl[256];          // Discord relay endpoint URL
new g_discordChannelId[64];          // Discord channel ID (competitive .ktp/.ktpOT only)
new g_discordChannelIdDefault[64];   // Discord channel ID for general/operational notifications (fallback: g_discordChannelId)
new g_discordChannelId12man[64];     // Discord channel ID for 12man matches (optional)
new g_discordChannelIdScrim[64];     // Discord channel ID for scrim matches (optional)
new g_discordChannelIdDraft[64];     // Discord channel ID for draft matches (optional)
new g_discordAuthSecret[128];        // X-Relay-Auth header value

// ---------- KTP Anti-Cheat API Config (loaded from INI, Gap 2 — match_id linkage) ----------
// Optional — if ac.ini absent or empty, AC integration is a no-op.
new g_acApiBaseUrl[192];             // e.g. "http://<data-server>:<port>"
new g_acServerSecret[128];           // X-Server-Secret header value
new g_acServerSecretHeader[160];     // pre-formatted "X-Server-Secret: ..." (persistent)
new g_acServerEndpoint[48];          // "ip:port" of THIS server, built at plugin_cfg
new g_acAnnouncePayload[512];        // JSON body buffer for POST /api/match/announce
new g_acEndPayload[256];             // JSON body buffer for POST /api/match/end
// The end POST is sent one frame before a blocking map load, so it gets one retry on
// the next map. Globals outlive the changelevel; a later end replaces the pending one.
new g_acEndMatchId[64];              // match_id of the end awaiting a 2xx; empty = none
new g_acEndAttempts;
#define AC_END_MAX_ATTEMPTS 2
#define AC_END_RETRY_DELAY 10.0      // past the 3s timeout, so the first callback has landed
new g_taskAcEndRetryId = 55635;
// Announce delivery state. The announce is one POST per half at a 3s timeout, so a
// dropped packet loses the match_id linkage permanently; these carry it to the
// callback (which cannot see the caller's locals) and hold it for re-announce.
new g_acAnnounceMatchId[64];         // match_id of the announce in flight / awaiting confirmation
new g_acAnnounceAttempts;            // POSTs made for g_acAnnounceMatchId; 0 = idle
new bool:g_acAnnounceConfirmed;      // latch: a 2xx came back, stop re-announcing
// ~20 min of 30s carriers. The measured loss clusters on whole evenings, not on
// single packets, so this bounds an outage rather than a retransmit.
#define AC_ANNOUNCE_MAX_ATTEMPTS 40
// Live-session roster read at go-live. Report only — nothing here can refuse a
// `.ready` or a go-live on any path.
new g_acRosterMatchId[64];           // match_id the in-flight roster POST belongs to
// Wire keys the roster reply is parsed on. Named so the advance past one is
// strlen of the same literal that found it, and so every buffer holding one is
// self-sized — a hand-sized buffer truncates the key silently and then matches it.
#define AC_ROSTER_SID_TAG "^"steamId^":^""
#define AC_ROSTER_TTL_TAG "^"ttlSeconds^":"
#define AC_ROSTER_SESSIONS_TAG "^"sessions^":["
#define AC_ROSTER_ACTIVE_TAG "^"active^":"
// The API refuses a longer list outright, so the roster is bounded under its cap at
// compile time instead of clamped at run time — a clamp would drop a player from the
// reading and then report the remainder as the whole team.
// NOT tied to the API's constant by anything mechanical: it is a copy, and the
// consequence of drift is a 400 reported as AC_ROSTER_REFUSED.
#define AC_LIVE_API_MAX_IDS 64
#define AC_LIVE_MAX_IDS MAX_PLAYERS
#assert AC_LIVE_MAX_IDS <= AC_LIVE_API_MAX_IDS
// The ids this server ASKED about, captured when the request is built and never
// re-derived: every reply row is matched back against the exact bytes sent, so no
// second spelling of an account exists on this side to disagree with the API's.
// Every array here and in the render is sized from the cap rather than from
// MAX_PLAYERS, so raising the cap cannot overflow one with the assert still passing.
#define AC_LIVE_ID_SIZE 44
new g_acLiveIds[AC_LIVE_MAX_IDS][AC_LIVE_ID_SIZE];
// Slot that owned each id when it was sent. Slots recycle, so the callback re-reads
// the authid and compares before it names anybody.
new g_acLiveSlots[AC_LIVE_MAX_IDS];
new g_acLiveNum;                     // ids in the request in flight; 0 = none asked
new g_acLiveUnsendable;              // players on teams whose authid carries no account part
// Request arithmetic as constants, same rule as the announce body above: the buffer
// is DERIVED from the worst case, so a full roster cannot truncate it.
#define AC_LIVE_ID_BYTES (AC_LIVE_ID_SIZE - 1)
#define AC_LIVE_ROW_MAX (AC_LIVE_ID_BYTES + 3)   // the quotes and the leading separator
#define AC_LIVE_LITERAL_BYTES 15                 // the object and array braces, and the key
#define AC_LIVE_BODY_MAX (AC_LIVE_LITERAL_BYTES + (AC_LIVE_MAX_IDS * AC_LIVE_ROW_MAX))
new g_acLiveBody[AC_LIVE_BODY_MAX + 1];
// Reply sized the same way rather than estimated — this route answers about every
// id submitted, not only the live ones, so a full server is the ordinary case and
// the old estimate would have refused every one of them. clientVersion is
// client-supplied and unbounded, so a body that still fills this is reported as
// truncated and the reading refused, never read as a short roster.
#define AC_ROSTER_ROW_LITERAL_BYTES 132
#define AC_ROSTER_CLIENTVER_BYTES 48
#define AC_ROSTER_LASTSEEN_BYTES 10
#define AC_ROSTER_ROW_FIELD_BYTES (AC_ROSTER_CLIENTVER_BYTES + AC_ROSTER_LASTSEEN_BYTES)
// The +1 is the comma BETWEEN rows, and leaving it out is why a hand count is not
// a budget: the literal above measures one row's own braces and keys, and a reply
// of them needs a separator each. Evaluated by a test rather than counted again.
#define AC_ROSTER_ROW_SEPARATOR_BYTES 1
#define AC_ROSTER_ROW_MAX (AC_ROSTER_ROW_LITERAL_BYTES + AC_LIVE_ID_BYTES + AC_ROSTER_ROW_FIELD_BYTES + AC_ROSTER_ROW_SEPARATOR_BYTES)
#define AC_ROSTER_ENVELOPE_BYTES 32
#define AC_ROSTER_BODY_SIZE (AC_ROSTER_ENVELOPE_BYTES + (AC_LIVE_MAX_IDS * AC_ROSTER_ROW_MAX) + 1)
new g_acRosterBody[AC_ROSTER_BODY_SIZE];
// Widest match-type key the AC wire vocabulary can hold, plus EOS.
#define AC_MATCH_TYPE_SIZE 16
// Worst-case body: every field at full width. matchId is g_matchId[64] and the
// endpoint is g_acServerEndpoint[48], so 63 + 47 usable chars.
//   {"matchId":"","serverEndpoint":"","matchType":""}  = 49 literal bytes
#define AC_BODY_LITERAL_BYTES 49
#define AC_BODY_MAX_BYTES (AC_BODY_LITERAL_BYTES + 63 + 47 + (AC_MATCH_TYPE_SIZE - 1))
// formatex truncates silently, so the budget is asserted at compile time rather
// than trusted. Both buffers must hold the worst case plus its EOS.
#assert AC_BODY_MAX_BYTES + 1 <= 512
#assert AC_BODY_MAX_BYTES + 1 <= 256
// AC auto-start arm, official matches only. Report-only, like the roster read.
#define AC_ARM_INTERVAL 30               // seconds between re-sends through pre-start and pending
#define AC_ARM_ROSTER_DEBOUNCE 5         // a roster change re-sends no sooner than this after the last send
#define AC_ARM_MAX_IDS 32                // the API refuses a longer steamIds list
#assert MAX_PLAYERS <= AC_ARM_MAX_IDS
// The nudge read reuses the live-sessions request and reply buffers, which are sized for AC_LIVE_MAX_IDS.
#assert AC_ARM_MAX_IDS <= AC_LIVE_MAX_IDS
#define AC_ARM_PHASE_SIZE 12
#define AC_ARM_NONCE_SIZE 20
//   {"serverEndpoint":"","matchType":"","phase":"","nonce":"","steamIds":[]}  = 72 literal bytes
#define AC_ARM_LITERAL_BYTES 72
#define AC_ARM_BODY_MAX (AC_ARM_LITERAL_BYTES + 47 + (AC_MATCH_TYPE_SIZE - 1) + (AC_ARM_PHASE_SIZE - 1) + (AC_ARM_NONCE_SIZE - 1) + (AC_ARM_MAX_IDS * AC_LIVE_ROW_MAX))
new g_acArmBody[AC_ARM_BODY_MAX + 1];
new bool:g_acArmActive;                  // an official pre-start/pending episode is open
new g_acArmNonce[AC_ARM_NONCE_SIZE];     // opaque id of the episode; fresh per pending phase
new g_acArmPhase[AC_ARM_PHASE_SIZE];     // the episode's phase marker: prestart, pending or live
new g_acArmLastSent;                     // get_systime() of the last send; 0 = none this episode
new g_acArmSig;                          // on-team roster fingerprint at the last send
new g_acArmSigNum = -1;                  // and its size, so an empty roster still has a fingerprint
new g_acArmIds[AC_ARM_MAX_IDS][AC_LIVE_ID_SIZE];
new g_acArmSlots[AC_ARM_MAX_IDS];
new g_acArmNum;
new g_acArmUnsendable;
// Ready-up nudge. Authids already told this pending phase, so nobody hears it twice.
#define AC_NUDGE_MEMO_MAX 64
new g_acNudged[AC_NUDGE_MEMO_MAX][AC_LIVE_ID_SIZE];
new g_acNudgedNum;
// The read in flight: who it asked about, the slot each id was read from, and the
// episode it belongs to, so a reply that lands after the phase moved nudges nobody.
new g_acNudgeAskIds[AC_ARM_MAX_IDS][AC_LIVE_ID_SIZE];
new g_acNudgeAskSlots[AC_ARM_MAX_IDS];
new g_acNudgeAskNum;
new g_acNudgeAskNonce[AC_ARM_NONCE_SIZE];
new g_acNudgeBody[AC_LIVE_BODY_MAX + 1];
new g_acNudgeSeq;                        // bumped per read; the reply carries it back to prove which read it answers
// When each id was first armed this episode. A client needs time to see the arm, start
// and send its first beat, so the nudge does not ask about an id until this long after.
#define AC_NUDGE_ARM_GRACE AC_ARM_INTERVAL
new g_acArmSeenIds[AC_NUDGE_MEMO_MAX][AC_LIVE_ID_SIZE];
new g_acArmSeenAt[AC_NUDGE_MEMO_MAX];
new g_acArmSeenNum;
#if defined HAS_CURL
new curl_slist: g_acCurlHeaders = SList_Empty;  // persistent headers slist (never freed — async safety)
#endif

// ---------- 0.5.0 Weapon Timeline Enrichment ----------
// Ring buffers for the dod_client_weaponswitch + client_damage forwards.
// Flushed every WEAPON_FLUSH_INTERVAL seconds via amxxcurl POST to
// /api/match/weapon-timeline-batch. Two independent losses exist and they are
// not interchangeable: ring overflow (never buffered) and the JSON headroom
// guard (buffered, not emitted). Both are surfaced on AC_WEAPON_TIMELINE_SEND
// as dropped_* / trunc_*, and that log line is the only live evidence of either.
//
// SIZED FROM FLEET MEASUREMENT, NOT FROM A PER-PLAYER ESTIMATE. The estimate
// this block used to carry — switches at a few per player per minute — was off
// by multiples in the direction that loses data, and the switch ring ran pinned
// at its cap for weeks: every saturated flush reported a sent count exactly
// equal to the buffer size, which is the tell that a cap, not the game, set the
// number. Re-derive the same way before changing any size here: sum sw/dropped_sw
// per flush off AC_WEAPON_TIMELINE_SEND across the fleet and size above the
// observed worst, not above the mean. Switches are by far the highest-rate of
// the three streams; hits are the lowest and have never overflowed.
//
// The ring sizes and the payload buffer are ONE decision, not two — a ring the
// payload cannot carry converts dropped_* into trunc_* and changes nothing else.
// TL_JSON_BUF_SIZE below is therefore derived from these constants rather than
// written as a literal, so the two cannot drift apart.
//
// Design doc: KTPAntiCheat/docs/WEAPON_ID_ENRICHMENT_DESIGN.md
#define WEAPON_FLUSH_INTERVAL 30.0
#define WEAPON_SW_BUFFER_SIZE 512
#define WEAPON_HIT_BUFFER_SIZE 48

// Payload arithmetic as constants, same rule as the aim-geometry and weapon-fire
// batches below: every hand-computed literal in this plugin has been wrong at
// least once. Widths are the storage bounds the code actually enforces, not the
// values seen in practice — the enforced bound is the only one that holds.
#define TL_AUTHID_BYTES     31   // g_swSteamId / g_hitAttSteamId capacity, less the terminator
#define TL_WEAPON_BYTES      3   // DODW_* id
#define TL_TSMS_BYTES       10   // gametime ms since boot, at int32 width
#define TL_FIREDAT_BYTES    10   // unix seconds, at int32 width
#define TL_DAMAGE_BYTES      6
#define TL_HITPLACE_BYTES    3
#define TL_TEAMATK_BYTES     3
// Literal bytes of one rendered row, its leading separator included.
#define TL_SW_LITERAL_BYTES   49
#define TL_HIT_LITERAL_BYTES 104
#define TL_SW_ROW_MAX  (TL_SW_LITERAL_BYTES + TL_AUTHID_BYTES + TL_WEAPON_BYTES + TL_TSMS_BYTES + TL_FIREDAT_BYTES)
#define TL_HIT_ROW_MAX (TL_HIT_LITERAL_BYTES + 2 * TL_AUTHID_BYTES + TL_WEAPON_BYTES + TL_TSMS_BYTES + TL_DAMAGE_BYTES + TL_HITPLACE_BYTES + TL_TEAMATK_BYTES + TL_FIREDAT_BYTES)
// Opening shell at worst: a 63-char matchId plus its literals.
#define TL_HEADER_BYTES 96
// The literal between the two arrays.
#define TL_MID_BYTES    10
// The closing literal, with all four loss counters at full digit width.
#define TL_TAIL_BYTES  120
// What the headroom guard must leave free. It tests pos < headroom BEFORE
// writing a row, so the buffer has to absorb a whole row after that test and
// still close the JSON. Reserve too little and the tail is cut MID-TOKEN: the
// API rejects the payload for every player and the log still reports nothing
// shed. Identical trap to AIM_ROW_MAX and FIRE_TAIL_BYTES.
#define TL_END_RESERVE (TL_HIT_ROW_MAX + TL_MID_BYTES + TL_TAIL_BYTES)
#define TL_JSON_BUF_SIZE (TL_HEADER_BYTES + WEAPON_SW_BUFFER_SIZE * TL_SW_ROW_MAX + TL_MID_BYTES + WEAPON_HIT_BUFFER_SIZE * TL_HIT_ROW_MAX + TL_TAIL_BYTES + TL_END_RESERVE)

// Parallel-array storage (Pawn has no structs). steam_id stored as authid string
// because that's the canonical AC ID; weapon_id maps to DODW_* enum from dodconst.inc.
// Timestamps are floats from get_gametime() (monotonic from server boot); the API
// stores them as BIGINT ms — multiply by 1000 at JSON build time.
new g_swSteamId[WEAPON_SW_BUFFER_SIZE][32];
new g_swWeaponId[WEAPON_SW_BUFFER_SIZE];
new Float:g_swTimestamp[WEAPON_SW_BUFFER_SIZE];
// v2 (firedAtUtc): NTP-synced wall-clock unix seconds at record time — gives the AC
// recoil detector a per-event anchor accurate to the second vs ingested_at's ~30s lag.
new g_swFiredAt[WEAPON_SW_BUFFER_SIZE];
new g_swCount = 0;
// Index of the oldest retained switch. The ring drops the OLDEST on overflow, so
// entries are only contiguous from here — read them as (g_swHead + n) % SIZE and
// never as [0..g_swCount).
new g_swHead = 0;
new g_swDropped = 0;                            // observability for buffer-overflow events

new g_hitAttSteamId[WEAPON_HIT_BUFFER_SIZE][32];
new g_hitVicSteamId[WEAPON_HIT_BUFFER_SIZE][32];
new g_hitWeaponId[WEAPON_HIT_BUFFER_SIZE];
new Float:g_hitTimestamp[WEAPON_HIT_BUFFER_SIZE];
new g_hitFiredAt[WEAPON_HIT_BUFFER_SIZE];   // v2 firedAtUtc — unix seconds at record time
new g_hitDamage[WEAPON_HIT_BUFFER_SIZE];
new g_hitHitplace[WEAPON_HIT_BUFFER_SIZE];
new g_hitTeamAttack[WEAPON_HIT_BUFFER_SIZE];
new g_hitCount = 0;
new g_hitDropped = 0;

// Drop the retained window. Deliberately leaves the loss counters alone: a drain
// is not a report, and every caller below either has just logged them or never
// will, so zeroing here would erase drops the SEND line never printed.
// Consequence for the counters that now ship with the batch: they are per-report,
// not per-batch. An unreported interval (no match id, or curl init failed) carries
// its drops into the next shipped batch, so a non-zero droppedSwitches does not
// prove those switches belonged to that batch's interval.
stock timeline_buffers_drain() {
    g_swCount = 0;
    g_swHead  = 0;
    g_hitCount = 0;
}

new g_weaponTimelineJsonBuf[TL_JSON_BUF_SIZE];  // JSON payload scratch — preallocated, NEVER on stack
// Aim-geometry payload. Bounded by PLAYERS x KEEP_WINDOWS rather than by event
// rate, but the previous 4KB was sized from an arithmetic error and truncated at
// 11-12 players -- silently, and always dropping the highest-indexed one, so a
// full 6v6 left one player permanently unsampled. Sized now against the real
// per-player cost (a header plus KEEP_WINDOWS bracketed quads) at the loop's own
// MAX_PLAYERS bound rather than at an assumed roster size. Preallocated for the
// same reason as the buffer above -- never on the stack.
//
// Sized FROM the constants below rather than from a measured example, because the
// last two times this was a hand-computed literal it was wrong in one direction or
// the other. Change AIM_KEEP_WINDOWS to match DODX and both the buffer and the
// headroom guard follow.
new g_aimGeometryJsonBuf[24576];
// Rotating start slot. Truncation must not always fall on the same player: a fixed
// scan order turns "the payload was full" into "this one player is never measured".
new g_aimFlushCursor = 1;
// One-shot: a module/plugin retention mismatch is a build-pairing fault, not an event.
new bool: g_aimKeepMismatchLogged = false;

// Payload arithmetic, kept as constants so the headroom guard cannot drift from the
// buffer the way a bare literal did. Must match DODX's KTPAim::KEEP_WINDOWS.
#define AIM_KEEP_WINDOWS   16
// One window renders as [dur,slope,rms,n] plus its separator: 5 brackets/commas +
// 6 + 8 + 9 + 6 digits at their practical maxima.
#define AIM_WINDOW_BYTES   35
// Header at its worst: a 39-char authid, three ints at 11, and 67 bytes of literals.
#define AIM_HEADER_BYTES   139
// What one player can cost, which is exactly what the guard must reserve. Leaving
// this as a literal is how it ended up 67 bytes from overflowing: a row cut mid-token
// yields MALFORMED JSON, the API rejects the whole payload for every player, and the
// log still says truncated=0 because nothing was shed.
#define AIM_ROW_MAX        (AIM_HEADER_BYTES + AIM_KEEP_WINDOWS * AIM_WINDOW_BYTES + 8)

// Baseline recording mode — when ktp_ac_baseline_mode is 1, weapon-timeline
// batches upload under a synthetic match_id ("baseline-<host>-<unixts>")
// instead of being dropped during warmup. Lets a single operator capture
// per-weapon spray references without the .scrim two-team-ready ceremony.
// The synthesized id is stable across flushes within one session (so the API
// can correlate them) and is cleared as soon as the cvar reads 0 again.
new g_cvarAcBaselineMode;
new g_baselineMatchId[64];

// ---------- Match Types ----------
enum MatchType {
    MATCH_TYPE_COMPETITIVE = 0,  // Regular competitive match (Discord enabled, competitive config) - blocked off-season
    MATCH_TYPE_SCRIM = 1,        // Scrim match (Discord disabled, scrim config) - always allowed
    MATCH_TYPE_12MAN = 2,        // 12-man match (Discord disabled, 12man config) - always allowed
    MATCH_TYPE_DRAFT = 3,        // Draft match (Discord disabled, competitive config) - always allowed
    MATCH_TYPE_KTP_OT = 4,       // Explicit KTP overtime (requires password; ktp_ot_timelimit per half)
    MATCH_TYPE_DRAFT_OT = 5      // Explicit Draft overtime (no password; ktp_ot_timelimit per half)
};

// ---------- State ----------
new bool: g_isPaused = false;
new bool: g_matchPending = false;
new bool: g_countdownActive = false;
new bool: g_matchLive = false;              // becomes true after first LIVE
new bool: g_roundLive = true;              // Is current round in live play? (false during freeze)
new bool: g_awaitingRoundLive = false;     // Waiting for RoundState=1 after match start?
new bool: g_matchEnded = false;             // true after match ends - disables auto-DC technicals until new match
new bool: g_inIntermission = false;         // set when the changelevel hook fires at a half end - disables auto-DC during scoreboard
new bool: g_disableDiscord = false;         // when true, skip all Discord notifications
new MatchType: g_matchType = MATCH_TYPE_COMPETITIVE; // Current match type
new g_12manDuration = 20; // 12man match duration in minutes (20 or 15)

// Match types allowed to turn on the stats plugin's shot-registration
// diagnostics, as a bitmask of (1 << MatchType). Default 4 = 12-mans only.
// The diagnostics cost a DODX native call on every weapon actuation, so they
// are opt-in per match type rather than fleet-wide.
new g_cvarShotDetailTypes;
new g_scrimDuration = 20; // Scrim match duration in minutes (20 or 15)

// ---------- 1.3 Community 12man Queue ID System ----------
new bool: g_is13CommunityMatch = false;         // True if this is a 1.3 Community Discord 12man
new g_13QueueId[32];                            // The queue ID entered by captain
new g_13QueueIdFirst[32];                       // First entry (for confirmation comparison)
new g_13InputState = 0;                         // 0=none, 1=waiting first input, 2=waiting confirm
new g_13CaptainId = 0;                          // Player ID of captain entering queue ID
// Words a captain types at this prompt by reflex; any of them would become the Queue ID.
// tests/config_parse/test_13_queue_id_guard.py holds this to every chat command registered here.
new const g_13ReservedWords[][] = {
    "12man", "abort", "cancel", "cfg", "cmd", "cmds", "commands", "confirm", "draft",
    "draftot", "ext", "extend", "forcereset", "go", "h2restart", "ktp", "ktpot", "names", "no",
    "nodc", "notconfirm", "notready", "otbreak", "override_ready_limits", "pause", "prestatus",
    "rdy", "ready", "reserved", "resetnames", "restarthalf", "resume", "resvoverride", "score",
    "scrim", "setallies", "setaxis", "setstate", "skip", "status", "stopdc", "tac", "tactical",
    "tech", "technical", "testmatch", "unready", "whoneedsready", "yes"
};

// ---------- Force Reset Confirmation ----------
new g_forceResetPending = 0;                    // Player ID who initiated force reset (0 = none)
new Float:g_forceResetTime = 0.0;               // Time when force reset was initiated (expires after 10s)

// ---------- Score Persistence (mid-match disconnect/rejoin) ----------
// v1 scope: frags + deaths + DoD score column. Reads/writes m_iScore + m_iDeaths
// in pvPrivateData via DODX dodx_get/set_user_* natives; reads pev->frags via
// AMXX get_user_frags / set_entvar. In-memory only; cleared at end_match_cleanup
// + .forcereset. Steam-ID keyed.
//
// VALIDATION GATE 2026-05-21: at SAVE time, cross-check dodx_get_user_deaths
// (pdata offset) vs dodx_get_observed_deaths (DODX DeathMsg-broadcast counter).
// These are two independent counters; they drift by a benign +1 (one death the
// DLL counts one way but not the other). Gate tolerates observed==offset+1 and
// persists pdata (scoreboard truth); a +2 / negative drift / out-of-range read
// -> log + skip persist + clear slot. Validated flag persists into the saved row
// so RESTORE refuses to write back from un-validated rows. Guards against silent
// wrong-value SAVE that happened when the spike v1.2 mis-read offsets (5/21
// incident: SAVE captured score=2 deaths=0 vs scoreboard score=3 deaths=2 =
// offset/observed 2 apart, which the +1-only band still refuses).
//
// Capacity 16 = max 12 players + spare slots for churn during a match.
#define SAVED_SCORE_MAX 16
new g_savedScoreSid[SAVED_SCORE_MAX][44];
new g_savedScoreTeam[SAVED_SCORE_MAX];
new g_savedScoreFrags[SAVED_SCORE_MAX];
new g_savedScoreDeaths[SAVED_SCORE_MAX];
new g_savedScoreScore[SAVED_SCORE_MAX];     // DoD's per-player Score column (caps + kills + bonus aggregate)
new bool:g_savedScoreValidated[SAVED_SCORE_MAX];  // Offset-validation result; sticky for row lifetime
new g_savedScoreCount = 0;

// ---------- Restart Half Confirmation ----------
new g_restartHalfPending = 0;                   // Player ID who initiated restart half (0 = none)
new Float:g_restartHalfTime = 0.0;              // Time when restart half was initiated (expires after 10s)
new g_setStatePending = 0;                      // Player ID with a pending .setstate confirmation (0 = none)
new g_setStatePendingSid[44];                   // Authid captured at request time — a slot alone is not an identity
new Float:g_setStateTime = 0.0;                 // Time when .setstate was requested (expires after 10s)
new g_setStateArgs[5];                          // Pending values: half, allies, axis, h1team1, h1team2

new g_techBudget[3] = {0, 0, 0}; // [1]=Allies, [2]=Axis; set once at match start, carried across the half swap

// ---------- Half Tracking ----------
// An OT round is a period in its own right (ruleset §1.10: one OT round is one
// OT half), so it gets its own code rather than borrowing 1. Sharing 1 is what
// made a live OT round write regulation-shaped persistence.
const OT_HALF_BASE = 100;       // OT round N is OT_HALF_BASE + N — the same encoding the ktp_match_start forward publishes
new g_currentHalf = 0;          // 0 = no match, 1 = first half, 2 = second half, 100+N = OT round N
new g_matchMap[32];             // Map name for the current match (to detect if we're on same map for 2nd half)
new bool: g_secondHalfPending = false; // True after 1st half completes, waiting for 2nd half to start

// ---------- Localinfo Keys (persist match context across map change) ----------
// These keys store match state so 2nd half / OT can continue the same match
// Keys are shortened to minimize serverinfo buffer usage
new const LOCALINFO_MATCH_ID[]     = "_ktp_mid";      // Match ID
new const LOCALINFO_MATCH_MAP[]    = "_ktp_map";      // Map name
new const LOCALINFO_MODE[]         = "_ktp_mode";     // "" | "h2" | "ot1" | "ot2" | ... (replaces half_pending)
new const LOCALINFO_LIVE[]         = "_ktp_live";     // "1" if match is live (for abandoned match detection)
new const LOCALINFO_STATE[]        = "_ktp_state";    // "pauseA,pauseX,techA,techX" (consolidated)
new const LOCALINFO_H1_SCORES[]    = "_ktp_h1";       // 1st half scores: "score1,score2"
new const LOCALINFO_H2_SCORES[]    = "_ktp_h2";       // 2nd half running scores (for abandoned match detection)
new const LOCALINFO_REG_BASE[]     = "_ktp_h2b";      // g_regScoreBase "allies,axis": how much of _ktp_h2 is the restored 1st half
new const LOCALINFO_TEAMNAME1[]    = "_ktp_t1n";      // Team 1 name (started as Allies)
new const LOCALINFO_TEAMNAME2[]    = "_ktp_t2n";      // Team 2 name (started as Axis)
new const LOCALINFO_DISCORD_MSG[]  = "_ktp_dmsg";     // Discord embed message ID
new const LOCALINFO_DISCORD_CHAN[] = "_ktp_dch";      // Discord channel ID
new const LOCALINFO_CAPTAINS[]     = "_ktp_caps";     // Original captains: "name1|sid1|name2|sid2"
new const LOCALINFO_MATCH_TYPE[]   = "_ktp_mtyp";     // Match type (0=competitive, 1=scrim, 2=12man, etc.)

// OT-specific keys (only used during overtime)
new const LOCALINFO_REG_SCORES[]   = "_ktp_reg";      // Regulation totals: "score1,score2"
new const LOCALINFO_OT_SCORES[]    = "_ktp_ots";      // OT rounds: "t1,t2|t1,t2|..." per round
new const LOCALINFO_OT_STATE[]     = "_ktp_otst";     // "techA,techX,side" (OT tech budgets + starting side)

// Persistent roster keys (survives map changes)
new const LOCALINFO_ROSTER1[]      = "_ktp_r1";       // Team 1 roster key prefix: _ktp_r1_<i> = "name|sid" (chunked; whole-team values blew the 127-byte info cap)
new const LOCALINFO_ROSTER2[]      = "_ktp_r2";       // Team 2 roster key prefix: _ktp_r2_<i> = "name|sid"
new const LOCALINFO_HANDOFF_IN[]  = "_ktp_hin";      // A 2nd half moved here: "<handoff id>|<claimed epoch>|<source label>"
new const LOCALINFO_HALF_MINUTES[] = "_ktp_hmin";    // Half length a moved 2nd half carries (12man/scrim duration is otherwise a global)

// ---------- Match ID System ----------
new g_matchId[64];              // Unique match identifier (format: KTP-{timestamp}-{mapname})

// ---------- Captains (original - set during pre-start, persisted for Discord) ----------
new g_captain1_name[64];
new g_captain1_sid[44];
new g_captain1_team; // 1=Allies, 2=Axis
new g_captain2_name[64];
new g_captain2_sid[44];
new g_captain2_team; // 1=Allies, 2=Axis

// ---------- Half Captains (per-half - first .ready player per team) ----------
new g_halfCaptain1_name[64];  // First .ready on team 1 (Allies side this half)
new g_halfCaptain1_sid[44];
new g_halfCaptain2_name[64];  // First .ready on team 2 (Axis side this half)
new g_halfCaptain2_sid[44];

new g_taskCountdownId = 55601;
new g_taskPendingHudId = 55602;
new g_taskPrestartHudId = 55603;
// 55604 / 55606 retired with the owner-timeout auto-unpause request (0.10.165) —
// tasks never run while the server is paused, so neither could ever fire.
new g_taskUnreadyReminderId = 55607;  // Periodic reminder of unready players
// g_taskUnpauseReminderId removed — reminder handled by OnPausedHUDUpdate real-time check

// ---------- Forwards (for external plugins) ----------
new g_fwdMatchStart;    // ktp_match_start(matchId[], map[], matchType, half) - half: 1,2,101+
new g_fwdMatchSideMap;  // ktp_match_side_map(matchId[], map[], matchType[], half, alliesSlot, axisSlot)
new g_fwdMatchEnd;      // ktp_match_end(matchId[], map[], matchType, team1Score, team2Score)
new g_fwdMatchAborted;  // ktp_match_aborted(matchId[], map[], matchType, reason[]) - closes with no result: 2nd-half .cancel, .forcereset, abandon on map change
new g_fwdHalfEnd;       // ktp_half_end(matchId[], map[], matchType, half, team1Score, team2Score) - a period that ends without ending the match (pre-changelevel)

// ---------- Team Names (customizable) ----------
new g_teamName[3][32] = {"", "Allies", "Axis"};  // [1]=Current Allies name, [2]=Current Axis name

// ---------- Team Identity (persisted across side swaps) ----------
// These track team identity by who started on which side in 1st half
new g_team1Name[32] = "Allies";  // Name of team that started as Allies (persisted)
new g_team2Name[32] = "Axis";    // Name of team that started as Axis (persisted)

// ---------- Match Score Tracking ----------
new g_matchScore[3];          // [1]=Current Allies score, [2]=Current Axis score (resets each map)
new g_firstHalfScore[3];      // [1]=Team1's 1st half score, [2]=Team2's 1st half score (by team identity)
new g_lastEmbedScore[3];      // Last scores sent to Discord embed (avoid redundant updates)
new g_pendingScoreAllies = 0; // Pending score to restore to Allies (for deferred restoration)
new g_pendingScoreAxis = 0;   // Pending score to restore to Axis (for deferred restoration)

// ---------- Overtime State ----------
new bool:g_inOvertime = false;      // Currently in overtime
new g_otRound = 0;                  // Current OT round (1, 2, 3...)
new g_regulationScore[3];           // Regulation totals [1]=team1, [2]=team2
#define MAX_OT_ROUNDS 31
new g_otScores[MAX_OT_ROUNDS + 1][3]; // OT scores per round [round][team] - indices 1..MAX_OT_ROUNDS
new g_otTechBudget[3];              // OT tech budgets (reset once at OT start)
// Per-SIDE scoreboard value this OT round started from. go-live restores grand
// totals to the scoreboard, so round end must subtract this or g_otScores[]
// compounds from round 2 on. Zero means nothing was restored, so nothing to
// subtract -- keep it that way if the dodx restore below does not run.
new g_otScoreBase[3];
// Per-SIDE first-half score the 2nd-half scoreboard carries. Set only once a restore
// is verified (or written directly), so a restore that failed leaves it 0 and the
// final adds the first half back instead of trusting a scoreboard that never got it.
new g_regScoreBase[3];
new g_otTeam1StartsAs = 0;          // Which side team1 starts on this OT round (1=Allies, 2=Axis)

// ---------- Tunables (defaults; CVARs can override at runtime) ----------
new g_countdownSeconds = 5;    // unpause countdown
new g_prePauseSeconds = 5;     // pre-pause countdown for live pauses
new g_preMatchPauseSeconds = 5;  // OPTIMIZED: Cached from g_cvarPreMatchPauseSec (Phase 5 optimization)
new g_techBudgetSecs = 300;    // 5 minutes tech budget per team, per match (spans both halves)
new bool:g_readyOverride = false;  // Debug override: when true, only 1 player needed per team
new g_readyOverrideArmerSid[44];   // SteamID that armed the override (for armer-disconnect disarm)

// ---------- Blocked-cvar refusal (KTPCvarChecker bridge) ----------
// A client blocking cvar corrections (typically cl_filterstuffcmd 1) may not
// ready for a match. The checker is optional: its native is filtered in
// plugin_natives and every call goes through cvar_bridge_available().
#define KTP_CVAR_LIBRARY      "ktp_cvar_checker"
#define KTP_CVAR_PLUGIN_TITLE "KTP Cvar Checker"
native ktp_cvar_get_blocked(id, cvar[], cvarLen, required[], requiredLen);
// Bitmask of (1 << MatchType). 61 = every type except scrim (bit 1).
new g_cvarBlockedCvarTypes;
// Set while go-live is held, so an already-ready player's .ready re-checks it.
new bool:g_cvarGoliveHeld = false;
new g_countdownLeft = 0;

// ---------- OPTIMIZED: Cached CVAR values (Phase 2 optimization) ----------
new g_pauseExtensionSec = 120;     // cached from g_cvarPauseExtension
new g_pauseMaxExtensions = 2;      // cached from g_cvarMaxExtensions
new g_serverHostname[64];          // cached from "hostname" cvar
new g_baseHostname[64];            // base hostname (without match state suffixes) for match ID and dynamic updates
new Float:g_unreadyReminderSecs = 30.0;  // cached from g_cvarUnreadyReminderSec
new Float:g_unpauseReminderSecs = 15.0;  // cached from g_cvarUnpauseReminderSec

// ---------- Constants ----------
#define IDLE_HINT_INTERVAL 120.0  // seconds between command hints when no match active
#define MAX_PLAYERS 32
// Auto-DC grace window length. Hard-coded (no cvar) by design — see comments at
// cmd_tech_pause and disconnect_countdown_tick for the budget-clock
// asymmetry between this 30s grace and the 5s `.tech` pre-pause. Auto-DC pauses
// are "punishment-free" (budget clock starts AFTER the grace), while `.tech`
// charges the 5s pre-pause to the team's budget. If you change one, reconsider
// the other.
const DISCONNECT_COUNTDOWN_SECS = 30;
const AUTO_CONFIRM_SECS = 60;

// ---------- Weapon-fire batch (miss denominator) ----------
// Ring buffer for the dod_client_weapon_fire forward: every weapon actuation,
// including the pure misses the client_damage hits-stream never sees — the
// denominator that makes accuracy computable. TRANSPORT ONLY, same rule as the
// aim-geometry batch: this repo is public, so what the counts mean is decided
// in the private consumer. Everything the forward reports is shipped
// (grenades/rockets included); the consumer filters by weapon id.
//
// Rows carry a roster index, never a slot: a slot is not an identity, so the
// authid is captured at fire time into a per-batch roster and the slot is not
// read again. A mid-interval substitute gets a fresh roster entry and the
// previous occupant's shots keep their own name.
// (This section sits below the Constants block because it sizes on MAX_PLAYERS.)

// Sized independently of the hit buffer. It used to be WEAPON_HIT_BUFFER_SIZE*3
// on the reasoning that shots contain hits, but that made the SHOT DENOMINATOR a
// side effect of the hit buffer: resizing hits silently rescales this buffer and
// FIRE_JSON_BUF_SIZE with it, which is an accuracy bug wearing a memory-tuning
// hat. The two streams have different peak rates and different loss costs, so
// they get their own constants and their own evidence.
#define FIRE_BUFFER_SIZE   384
// One entry per identity that fired this interval; doubled over the slot count
// so a mid-interval reconnect gets its own entry instead of evicting someone.
#define FIRE_ROSTER_SIZE   (MAX_PLAYERS * 2)

// Payload arithmetic as constants, so the buffer and the headroom guard cannot
// drift apart the way the aim buffer's hand-computed literal once did.
// One shot renders as [weapon,tsMs,firedAtUtc] plus separator, digits at their
// practical maxima.
#define FIRE_SHOT_BYTES    27
// A shot with geometry widens to 9 cells. Each geometry field's digit width at
// its own bound, named so the sum below is checkable against the dodx contract
// rather than hand-counted:
#define FIRE_D_ERR       9    // err_udeg: an angle is <= 180 deg = 180,000,000 micro-deg
#define FIRE_D_RANGE     5    // world units: coords are +/-16384, so no distance reaches 6 digits
#define FIRE_D_ANGVEL    10   // tgt_angvel_mdps: module clamps at int32 headroom; "-1" fits inside
#define FIRE_D_GAP       10   // sight_gap_ms: same clamp, same -1
#define FIRE_D_HITGROUP  3    // studio hitgroup
#define FIRE_D_STARTOFF  5    // trace_start_units: same coordinate bound as range
// Six extra fields cost six separators plus their digits.
#define FIRE_GEOM_EXTRA_BYTES (6 + FIRE_D_ERR + FIRE_D_RANGE + FIRE_D_ANGVEL + FIRE_D_GAP + FIRE_D_HITGROUP + FIRE_D_STARTOFF)
#define FIRE_SHOT_GEOM_BYTES  (FIRE_SHOT_BYTES + FIRE_GEOM_EXTRA_BYTES)
// Value ceilings the digit widths above imply (10^digits - 1), enforced by the
// demote guard so a module regression overflows into a NULL row, not into a
// formatex truncation that malforms the whole payload. The two 10-digit fields
// need no ceiling — every int32 fits in 10 digits.
#define FIRE_MAX_ERR       999999999
#define FIRE_MAX_RANGE     99999
#define FIRE_MAX_HITGROUP  999
#define FIRE_MAX_STARTOFF  99999
// Row shell at worst: the authid plus the steamId/shots field literals.
#define FIRE_ROW_BYTES     66
// Opening shell at worst: 63-char matchId, 47-char server endpoint, literals.
#define FIRE_HEADER_BYTES  160
// Closing literal with both loss counters at full digit width.
#define FIRE_TAIL_BYTES    56
// Sized to hold the worst case the constants above describe — every shot at the
// 9-wide width — so headroom truncation is the safety net for this arithmetic
// rather than a normal event.
#define FIRE_JSON_BUF_SIZE (FIRE_HEADER_BYTES + FIRE_TAIL_BYTES + FIRE_ROSTER_SIZE * FIRE_ROW_BYTES + FIRE_BUFFER_SIZE * FIRE_SHOT_GEOM_BYTES)

new g_fireRosterIdx[FIRE_BUFFER_SIZE];        // roster index, never a live slot
new g_fireWeaponId[FIRE_BUFFER_SIZE];
new Float:g_fireTimestamp[FIRE_BUFFER_SIZE];  // the forward's gametime — capture time, not handler time
new g_fireFiredAt[FIRE_BUFFER_SIZE];          // wall-clock unix seconds, same role as the timeline's firedAtUtc
// Shot geometry (dodx_get_shot_geom). g_fireHasGeom is the ONLY thing that makes
// a g_fireGeom row readable: it is assigned for every recorded shot, from this
// shot's own read result and nothing else, so a slot recycled from a previous
// interval can never leak a stale sample into a 9-wide row.
new g_fireGeom[FIRE_BUFFER_SIZE][6];
new bool:g_fireHasGeom[FIRE_BUFFER_SIZE];
new g_fireCount = 0;
new g_fireDropped = 0;                        // shots never buffered (ring or roster full)
// Deliberately log-only, unlike dropped/truncatedShots: it does not distort the
// denominator, and widening the payload envelope is an API-side change first.
new g_fireGeomRejected = 0;                   // 1-returns demoted to NULL by the self-consistency check

new g_fireRosterAuthid[FIRE_ROSTER_SIZE][32];
new g_fireRosterSlot[FIRE_ROSTER_SIZE];       // slot at capture — flush-rotation fairness key only
new g_fireRosterShots[FIRE_ROSTER_SIZE];      // per-entry count, feeds the exact headroom need
new g_fireRosterGeomShots[FIRE_ROSTER_SIZE];  // how many of them are 9-wide — the headroom delta
new g_fireRosterCount = 0;
new g_fireSlotCache[MAX_PLAYERS + 1];         // slot -> roster idx this interval; -1 = unmapped.
                                              // Compile-time zero would alias every slot to roster
                                              // entry 0, so plugin_init unmaps before any client exists.
// Rotating start slot: JSON truncation must not always fall on the same player
// (same fairness rule, and same monotonicity caveat, as the aim-geometry cursor).
new g_fireFlushCursor = 1;
new g_fireJsonBuf[FIRE_JSON_BUF_SIZE];        // preallocated, never on the stack

// Full interval reset: buffers, loss counters, roster, and the slot cache.
// The cache MUST clear with the roster or a stale index would alias the next
// interval's shots onto whoever lands in that roster row first.
stock fire_batch_reset() {
    g_fireCount = 0;
    g_fireDropped = 0;
    g_fireGeomRejected = 0;
    g_fireRosterCount = 0;
    for (new i = 0; i <= MAX_PLAYERS; i++) g_fireSlotCache[i] = -1;
}

// Unpause attribution
new g_lastUnpauseBy[80];

// Track who paused (for HUD display)
new g_lastPauseBy[80];
new g_lastPauseById = 0;

// Ready flags per player
new bool: g_ready[33];

// cURL headers (created once at init, persistent for all async requests)
new curl_slist:g_curlHeaders = SList_Empty;

// ---------- Global buffers for stack-heavy functions ----------
// These are declared globally instead of locally to avoid AMX stack overflow (16KB limit)
// Discord message buffers
new g_discordChannelIdBuf[64];
new g_discordEscapedMsg[512];
new g_discordPayload[768];
new g_discordAuthHeader[192];
// Roster buffers for Discord (embed format uses newlines between players)
new g_rosterAllies[512];
new g_rosterAxis[512];
new g_rosterEmbedPayload[4096];  // Buffer for embed JSON (must fit full roster + scaffold)
new g_discordResponseBuf[4096];  // Response buffer for Discord API callbacks (must be global — stack too small; Discord puts "id" after embed content)

// Discord message editing support
new g_discordMatchMsgId[32];         // Message ID of the consolidated match embed
new g_discordMatchChannelId[64];     // Channel where match embed was sent
new g_discordEmbedReqMatchId[64];    // Match that issued the pending embed create (async identity check)
// Roster tracking for 2nd half comparison (detect new players)
new g_firstHalfRosterAllies[16][44]; // SteamIDs of players on Allies in 1st half (max 16)
new g_firstHalfRosterAxis[16][44];   // SteamIDs of players on Axis in 1st half (max 16)
new g_firstHalfRosterAlliesCount = 0;
new g_firstHalfRosterAxisCount = 0;

// Persistent match roster - stores all players who participated (survives disconnects/map changes)
// Format: "name|steamid" for each entry, allows building roster even after players leave
#define MAX_ROSTER_ENTRIES 24
new g_matchRosterTeam1[MAX_ROSTER_ENTRIES][80]; // Team 1 players: "PlayerName|STEAM_X:X:XXXXX"
new g_matchRosterTeam2[MAX_ROSTER_ENTRIES][80]; // Team 2 players
new g_matchRosterTeam1Count = 0;
new g_matchRosterTeam2Count = 0;
// Unready player lists
new g_unreadyAllies[512];
new g_unreadyAxis[512];

// HUD
new g_hudSync;

const HUD_R = 255;
const HUD_G = 170;
const HUD_B = 0;
const Float: HUD_X = 0.38;
const Float: HUD_Y = 0.20;

// Cached map name
new g_currentMap[32];

// AMX defines EOS as end of string

// INI map→cfg cache
#define MAX_MAP_ROWS 128
new g_mapKeys[MAX_MAP_ROWS][96];
new g_mapCfgs[MAX_MAP_ROWS][128];
new g_mapRows = 0;

// ---------- KTP Season Control ----------
// When season is inactive, /start and /ktp are disabled (only /12man, /scrim, and /draft work)
new bool: g_ktpSeasonActive = true;  // Default to active (loaded from ktp.ini)
new g_ktpMatchPassword[64] = "ktpmatch";  // Password for .ktp command (loaded from ktp.ini)

// ---------- Pre-Start (two-team confirm) ----------
new bool: g_preStartPending = false;
new bool: g_preConfirmAllies = false;
new bool: g_preConfirmAxis   = false;
new g_confirmAlliesBy[80];
new g_confirmAxisBy[80];

// ---------- Pause ownership & limits ----------
new g_pauseOwnerTeam = 0;                   // 0 none, 1 allies, 2 axis (live-match pauses only)
new bool: g_unpauseRequested = false;       // owner (or auto) has requested unpause
new bool: g_unpauseConfirmedOther = false;  // other team has confirmed
new g_pauseCountTeam[3];                    // index by teamId (1..2). Tactical pause count. Reset at new half or when PRE-START begins
new bool: g_isTechPause = false;            // true if current pause is technical, false if tactical
new g_techPauseStartTime = 0;               // systime when tech pause started (for budget tracking)
new g_techPauseFrozenTime = 0;              // systime when owner did /resume (freezes budget at this point)
new g_taskAutoConfirmId = 55611;            // task ID for auto-confirmunpause after 60s
new g_autoConfirmLeft = 0;                  // seconds left until auto-confirmunpause
new g_taskDisconnectCountdownId = 55609;    // task ID for disconnect countdown
new g_disconnectCountdown = 0;              // seconds left in disconnect countdown
new g_disconnectedPlayerName[32];           // name of player who disconnected
new g_disconnectedPlayerTeam = 0;           // team of player who disconnected
new g_disconnectedPlayerSteamId[44];        // SteamID of player who disconnected

// ---------- Pause Timing System ----------
new g_pauseStartTime = 0;                   // Unix timestamp when pause began
new g_pauseSequence = 0;                    // Unique pause counter (for static cache invalidation)
new g_pauseDurationSec = 300;               // 5 minutes default pause duration
new g_pauseExtensions = 0;                  // How many extensions have been used
// Note: Extension seconds and max extensions are read from CVARs dynamically
new bool: g_prePauseCountdown = false;      // Pre-pause countdown active
new g_prePauseLeft = 0;                     // Seconds left in pre-pause countdown
new g_prePauseReason[64];                   // Reason for pause (for logging)
new g_prePauseInitiator[32];                // Who initiated the pause
new g_prePauseInitiatorId = 0;              // Player ID of pause initiator (for dynamic name lookup)
// Note: Pause timer ID not needed when using ReAPI hook (only for fallback)
new g_taskPrePauseId = 55610;               // Task ID for pre-pause countdown
new g_taskScoreSaveId = 55612;              // Task ID for periodic score saves to localinfo
new g_taskScoreRestoreId = 55613;           // Task ID for delayed score restoration after round restart
// Set by cmd_ready, consumed by task_apply_match_config_and_start: the restore delay must read
// the mp_clan_timer the map config sets, not the one in effect when .ready lands.
new bool:g_scoreRestoreAfterConfig = false;
new g_taskMatchStartLogId = 55614;          // Task ID for delayed KTP_MATCH_START logging to HLStatsX
new bool:g_matchStartLogFired = false;      // One-shot guard: prevents task_delayed_match_start_log from firing multiple times
new g_taskHalftimeWatchdogId = 55615;       // Task ID for halftime changelevel watchdog
new g_taskGeneralWatchdogId = 55616;        // Task ID for general (no-match) changelevel watchdog
new g_taskIdleHintId = 55619;               // Task ID for idle command hint
new g_task13InputTimeoutId = 55627;         // Task ID for 1.3 Community Queue ID input timeout
new g_taskSetMatchIdId = 55620;             // Task ID for delayed dodx_set_match_id after round restart
new g_taskDeferredStatsId = 55621;          // Task ID for deferred stats flush/reset (phase 1, 0.1s)
new g_taskDeferredDiscordFwdId = 55622;     // Task ID for deferred Discord + forward (phase 2, 0.2s)
new g_deferredDiscordFwdCount = 0;          // Fire counter (0.10.137 was bool guard; promoted to int 0.10.138
                                            // so DEFERRED_FWD_SUPPRESSED log lines carry count=N — distinguishes
                                            // "scheduled 1x, fired 5x" (engine bug) from "scheduled 5x, suppressed
                                            // 4x" (caller bug). Reset on each all-ready entry; first invocation
                                            // bumps to 1 and runs the body; count>=2 suppresses.
new g_lastDeferredScheduleSrc[24];          // Caller-identifying stamp set at every set_task(..., task_deferred_
                                            // discord_fwd, ...) site (cmd_ready, cmd_test_advance_live, future
                                            // callers). Logged at body entry + on suppression so the next
                                            // multi-fire occurrence names the trigger.
new g_taskMatchConfigApplyId = 55628;       // Task ID for deferred map-config exec + restartround (phase 0.05s)
new g_taskRestartHalfStatsId = 55623;       // Task ID for deferred restarthalf stats (phase 1, 0.1s)
new g_taskRestartHalfDiscordId = 55624;     // Task ID for deferred restarthalf Discord (phase 2, 0.2s)
new g_taskPendingPhaseId = 55625;           // Task ID for deferred enter_pending_phase after confirm
new g_taskRoundLiveTimeoutId = 55626;      // Task ID for roundlive timeout fallback
new g_taskRoundFreezeWatchdogId = 55634;   // Task ID for the round-freeze stats-pause watchdog
new Float:g_roundLiveArmedAt = 0.0;        // Gametime the go-live wait was armed (for the RoundState log)
new bool:g_roundResetSeen = false;         // The clan restart's round reset arrived during the go-live wait
#define ROUND_FREEZE_WATCHDOG_SECS 30.0
new g_taskContinuationAnnounceId = 55629;  // Task ID for deferred 2nd-half/OT announce (clients reconnect window)
new g_taskContinuationReminderId = 55630;  // Task ID base for early ".ready" chat reminders (uses +1 for 2nd reminder)
new g_taskWeaponFlushId = 55632;           // Task ID for repeating AC weapon-timeline flush (55631 reserved: reminder base +1)
new g_taskSetStateDiscordId = 55633;       // Task ID for deferred setstate Discord embed (0.2s)

// Delayed match start log data (for HLStatsX UDP timing issue)
new g_delayedMatchId[64];                   // Match ID for delayed log
new g_delayedMap[64];                       // Map name for delayed log
new g_delayedHalf[16];                      // Half text for delayed log
new g_deferredHalfText[16];                 // Half text for deferred match start task
new g_restartHalfByName[64];                // Admin name for deferred restarthalf Discord embed
new g_setStateByName[64];                   // Admin name for deferred setstate Discord embed
new g_pendingPhaseInitiator[64];            // Initiator name for deferred enter_pending_phase
new g_generalWatchdogMap[64];               // Map for general changelevel watchdog
new bool:g_generalWatchdogArmed = false;    // Whether watchdog has been armed this map cycle
new g_generalWatchdogPhase = 0;             // match_phase_bits() when it was armed
new bool:g_pfnChangeLevelProcessed = false; // Debounce: skip all pfnChangeLevel calls after the first

// ================= Utilities =================
stock log_ktp(const fmt[], any:...) {
    // Static keeps this off the plugin stack; the size is held by test_log_ktp_buffer.py.
    static msg[512];
    vformat(msg, charsmax(msg), fmt, 2);
    log_amx("[KTP] %s", msg);
}

// ================= MATCH SCORE TRACKING =================
// Scores come from gamerules (update_match_scores_from_dodx), never from TeamScore
// messages: register_message is not dispatched in extension mode, and the game's
// TeamScore is already the grand total once the 2nd half restores the h1 score.

// ================= GAME END DETECTION =================
// NOTE: The logevent-based game end detection has been REMOVED.
// Problem: Logevents fire at the exact moment of map change and are never processed.
// Solution: The changelevel hook (OnChangeLevel) now intercepts ALL map changes
// before they happen, allowing proper match state finalization.
// See: OnChangeLevel(), process_second_half_end_changelevel(), process_ot_round_end_changelevel()

// ================= CHANGELEVEL HOOK (KTP-ReHLDS) =================
// Intercepts ALL map changes before they happen, allowing us to properly
// finalize match state. This is more reliable than logevents which fire
// at the exact moment of map change and may not be processed in time.
new bool:g_changeLevelHandled = false;  // Prevent double-processing
new Float:g_changeLevelHandledTime = 0.0;  // Timestamp when flag was set (for safety timeout)
new g_pendingChangeMap[64];             // Map to change to (for logging)

public OnChangeLevel(const map[], const landmark[]) {
    log_ktp("event=CHANGELEVEL_HOOK_FIRED map=%s matchLive=%d half=%d handled=%d inOT=%d",
            map, g_matchLive, g_currentHalf, g_changeLevelHandled, g_inOvertime);

    // If already handled by PF_changelevel_I hook, just pass through
    // Safety timeout: if flag has been set for >15s, something is stuck — reset and reprocess
    if (g_changeLevelHandled) {
        new Float:age = get_gametime() - g_changeLevelHandledTime;
        if (age > 15.0) {
            log_amx("[KTP] WARNING: g_changeLevelHandled stuck for %.1fs, resetting (map=%s)", age, map);
            log_ktp("event=CHANGELEVEL_HANDLED_TIMEOUT age=%.1f map=%s", age, map);
            g_changeLevelHandled = false;
            // Fall through to normal processing
        } else {
            log_ktp("event=CHANGELEVEL_SKIP reason=handled_by_pfn age=%.1f map=%s", age, map);
            return HC_CONTINUE;
        }
    }

    // If we're not in a live match, allow the changelevel
    if (!g_matchLive) {
        log_ktp("event=CHANGELEVEL_PASSTHROUGH reason=not_live map=%s", map);
        return HC_CONTINUE;
    }

    // Mark as handled to prevent re-entry
    g_changeLevelHandled = true;
    g_changeLevelHandledTime = get_gametime();

    return dispatch_changelevel_match_end(map, false);
}

// ================= PFN_CHANGELEVEL HOOK (KTP-ReHLDS) =================
// PRIMARY hook - fires when game DLL calls pfnChangeLevel (timelimit, objectives).
// This is more reliable than Host_Changelevel_f which only fires for the console
// changelevel command. The game DLL path is:
//   pfnChangeLevel() -> PF_changelevel_I [this hook] -> Cbuf_AddText("changelevel map\n")
//   ... next frame: Host_Changelevel_f [secondary hook] -> actual map change
// By hooking here, we intercept at the source before the command buffer.
public OnPfnChangeLevel(const map[], const landmark[]) {
    // DEBOUNCE: Game DLL calls pfnChangeLevel for every map in the mapcycle during
    // intermission (~10 calls/frame x 900fps = ~9000 calls/sec). The engine's spawncount
    // guard silently drops all but the first, but this hook fires for every single one.
    // Only the first call per intermission cycle needs processing.
    // g_pfnChangeLevelProcessed is cleared per map in plugin_init — extension-mode
    // globals persist across map changes, so without that reset this latch would
    // stay true for the whole process life after the first intermission.

    // === PRESTART or PENDING: cancel the match, ALLOW the changelevel ===
    // Nothing is blocked here — this branch returns HC_CONTINUE. A timelimit that
    // expires during a first-half ready-up cancels the pending match and lets the
    // map change through; blocking it would strand the game DLL in g_fGameOver.
    // A 2nd-half or OT ready-up is redirected to its own map instead, as the live
    // first-half exit is: the restore brings that ready-up back with a fresh clock.
    // Admin .changemap goes through Host_Changelevel_f, not here.
    //
    // IMPORTANT: If already processed (g_pfnChangeLevelProcessed), we already cancelled
    // the pending match on the first call — just debounce the remaining ~9000/sec calls.
    // Without this, the game DLL stays in g_fGameOver forever, logging team scores every
    // frame and generating multi-GB log files (NY1 incident 2026-03-18).
    if (!g_matchLive && (g_preStartPending || g_matchPending)) {
        if (g_pfnChangeLevelProcessed) {
            return HC_CONTINUE;
        }
        g_pfnChangeLevelProcessed = true;

        // g_secondHalfPending also marks an OT ready-up. The played halves are a
        // result worth keeping, and cancelling here lost them at the next map load.
        // With nobody left to play it, it closes here instead of reloading forever. A
        // half being moved to another server is empty on purpose and has its own deadline.
        if (g_secondHalfPending && g_matchMap[0] && !handoff_active() && !pending_match_has_players()) {
            close_empty_pending_match(map);
            arm_changelevel_watchdog(map);
            return HC_CONTINUE;
        }
        if (g_secondHalfPending && g_matchMap[0]) {
            log_amx("[KTP] WARNING: Timelimit expired during %s ready-up — reloading %s, match stays pending",
                    g_inOvertime ? "OT" : "2nd half", g_matchMap);
            log_ktp("event=PFN_CHANGELEVEL_RELOAD_PENDING original=%s target=%s inOT=%d otRound=%d",
                    map, g_matchMap, g_inOvertime, g_otRound);
            client_print(0, print_chat, "[KTP] Timelimit expired. Reloading %s - the match is still on, type .ready again.", g_matchMap);
            arrayset(g_ready, 0, sizeof g_ready);
            SetHookChainArg(1, ATYPE_STRING, g_matchMap);
            arm_changelevel_watchdog(g_matchMap);
            return HC_CONTINUE;
        }

        // First-half ready-up: cancel the pending match and let the map change.
        log_amx("[KTP] WARNING: Timelimit expired during %s — cancelling and allowing map change to %s",
                g_preStartPending ? "prestart" : "ready-up", map);
        log_ktp("event=PFN_CHANGELEVEL_CANCEL_PENDING map=%s prestart=%d pending=%d",
                map, g_preStartPending, g_matchPending);
        client_print(0, print_chat, "[KTP] Timelimit expired. Pending match cancelled.");
        g_preStartPending = false;
        g_preConfirmAllies = false;
        g_preConfirmAxis = false;
        g_matchPending = false;
        arrayset(g_ready, 0, sizeof g_ready);
        disarm_ready_override("timelimit_pending_cancel");
        remove_task(g_taskPrestartHudId);
        remove_task(g_taskPendingHudId);
        remove_task(g_taskUnreadyReminderId);
        arm_changelevel_watchdog(map);
        return HC_CONTINUE;
    }

    // Skip all calls after the first — zero overhead per-frame
    if (g_pfnChangeLevelProcessed) {
        return HC_CONTINUE;
    }
    g_pfnChangeLevelProcessed = true;

    log_ktp("event=PFN_CHANGELEVEL_FIRED map=%s matchLive=%d prestart=%d pending=%d half=%d inOT=%d",
            map, g_matchLive, g_preStartPending, g_matchPending, g_currentHalf, g_inOvertime);

    // === NO MATCH STATE: pass through with watchdog ===
    if (!g_matchLive) {
        arm_changelevel_watchdog(map);
        return HC_CONTINUE;
    }

    // === LIVE MATCH ===
    // Safety timeout: if flag has been set for >15s, something is stuck — reset and reprocess
    if (g_changeLevelHandled) {
        new Float:age = get_gametime() - g_changeLevelHandledTime;
        if (age > 15.0) {
            log_amx("[KTP] WARNING: g_changeLevelHandled stuck for %.1fs, resetting (map=%s)", age, map);
            log_ktp("event=PFN_CHANGELEVEL_HANDLED_TIMEOUT age=%.1f map=%s", age, map);
            g_changeLevelHandled = false;
            // Fall through to normal processing
        } else {
            log_ktp("event=PFN_CHANGELEVEL_SKIP reason=already_handled age=%.1f map=%s", age, map);
            return HC_CONTINUE;
        }
    }
    g_changeLevelHandled = true;
    g_changeLevelHandledTime = get_gametime();

    return dispatch_changelevel_match_end(map, true);
}

// Whether this client keeps a 2nd-half or OT ready-up alive: anyone still loading in,
// anyone on a team, and a rostered player even while spectating.
stock holds_pending_match(id) {
    if (is_user_hltv(id)) return 0;
    if (is_user_connecting(id)) return 1;
    if (!is_user_connected(id)) return 0;
    return (on_match_team(id) || get_player_roster_team(id) > 0) ? 1 : 0;
}

stock pending_match_has_players() {
    for (new id = 1; id <= MaxClients; id++) {
        if (holds_pending_match(id)) return 1;
    }
    return 0;
}

// A ready-up everyone left has no result, so it closes as aborted, never through
// ktp_match_end. The halves already played were flushed when they ended.
stock close_empty_pending_match(const nextMap[]) {
    log_amx("[KTP] No players left during %s ready-up — closing match %s as abandoned",
            g_inOvertime ? "OT" : "2nd half", g_matchId);
    log_ktp("event=PFN_CHANGELEVEL_CLOSE_EMPTY match_id=%s map=%s next=%s inOT=%d otRound=%d h1=%d-%d",
            g_matchId, g_matchMap, nextMap, g_inOvertime, g_otRound, g_firstHalfScore[1], g_firstHalfScore[2]);

    if (g_inOvertime) {
        // The scoreboard still holds the round before; without this the embed
        // shows that round's score against the one nobody played.
        g_otScoreBase[1] = g_matchScore[1];
        g_otScoreBase[2] = g_matchScore[2];
        new mode[8], savedMap[32];
        formatex(mode, charsmax(mode), "ot%d", g_otRound);
        copy(savedMap, charsmax(savedMap), g_matchMap);
        finalize_abandoned_match(mode, savedMap);
    } else {
        ktp_match_teardown_notify(g_matchId, g_matchMap, "h2_pending_abandoned", "status", "abandoned_pending");
        fire_match_aborted(g_matchId, g_matchMap, "abandoned_pending");
        #if defined HAS_CURL
        new abandonedStatus[128];
        formatex(abandonedStatus, charsmax(abandonedStatus), "MATCH ABANDONED at halftime - 1st half: %s %d - %d %s",
                g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
        send_match_embed_update(abandonedStatus);
        #endif
    }

    clear_competitive_match_flags("empty_pending_close");
    h2_pending_state_clear("empty_pending_close");
    clear_discord_match_identity();
}

// Shared match-end dispatch for OnChangeLevel + OnPfnChangeLevel.
// Both hooks land here after their per-hook guards (debounce, watchdog,
// handled-flag) are settled; the actual decision tree (first half /
// OT round / second half end) is identical.
//
// Log-event prefix differs (CHANGELEVEL vs PFN_CHANGELEVEL) so post-mortem
// log greps can still tell which hook drove the dispatch — preserved
// verbatim from the pre-refactor implementations to keep parsers stable.
stock dispatch_changelevel_match_end(const map[], const bool:isPfnHook) {
    // ----- First half end: redirect to same map for 2nd half -----
    if (g_currentHalf == 1 && !g_inOvertime) {
        // Intermission starts here for the h1 boundary too — without this,
        // the h1-end mass disconnect still ran the auto-DC countdown and
        // score saves (the flag was only set on the 2nd-half/OT branch
        // below). Cleared at go-live and force-reset like that branch's.
        g_inIntermission = true;
        if (isPfnHook) {
            if (!g_matchMap[0]) {
                copy(g_matchMap, charsmax(g_matchMap), g_currentMap);
            }
            handle_first_half_end();
            log_ktp("event=PFN_CHANGELEVEL_REDIRECT_H2 original=%s target=%s", map, g_matchMap);
        } else {
            log_ktp("event=CHANGELEVEL_FIRST_HALF original_map=%s matchId=%s g_matchMap=%s g_currentMap=%s",
                    map, g_matchId, g_matchMap, g_currentMap);
            if (!g_matchMap[0]) {
                log_ktp("event=CHANGELEVEL_ERROR reason=g_matchMap_empty falling_back_to=%s", g_currentMap);
                copy(g_matchMap, charsmax(g_matchMap), g_currentMap);
            }
            handle_first_half_end();
            log_ktp("event=CHANGELEVEL_REDIRECT before_redirect=%s target=%s", map, g_matchMap);
        }
        SetHookChainArg(1, ATYPE_STRING, g_matchMap);
        // Do NOT reset g_changeLevelHandled — guard prevents recursion if hook
        // re-fires before plugin reinit on the redirected map load.
        return HC_CONTINUE;
    }

    // ----- Second half / OT round end -----
    g_inIntermission = true;
    copy(g_pendingChangeMap, charsmax(g_pendingChangeMap), map);

    if (g_inOvertime) {
        if (isPfnHook) {
            log_ktp("event=PFN_CHANGELEVEL_OT map=%s otRound=%d", map, g_otRound);
        } else {
            log_ktp("event=CHANGELEVEL_OT_ROUND map=%s otRound=%d matchId=%s",
                    map, g_otRound, g_matchId);
        }
        new bool:stillTied = process_ot_round_end_changelevel();
        if (stillTied) {
            if (isPfnHook) {
                log_ktp("event=PFN_OT_REDIRECT original=%s target=%s round=%d",
                        map, g_matchMap, g_otRound);
            } else {
                log_ktp("event=OT_REDIRECT_CHANGELEVEL original_target=%s redirecting_to=%s next_round=%d",
                        map, g_matchMap, g_otRound);
            }
            SetHookChainArg(1, ATYPE_STRING, g_matchMap);
            arm_changelevel_watchdog(g_matchMap);
            // Don't reset g_changeLevelHandled — recursion guard until plugin reinit.
            return HC_CONTINUE;
        }
        arm_changelevel_watchdog(map);
        g_changeLevelHandled = false;
        return HC_CONTINUE;
    }

    // Regulation second half end. OT is never automatic; it starts with .ktpOT/.draftOT.
    if (isPfnHook) {
        log_ktp("event=PFN_CHANGELEVEL_H2_END map=%s matchId=%s", map, g_matchId);
    } else {
        log_ktp("event=CHANGELEVEL_SECOND_HALF map=%s matchId=%s", map, g_matchId);
    }
    new bool:otTriggered = process_second_half_end_changelevel();
    if (otTriggered) {
        if (isPfnHook) {
            log_ktp("event=PFN_OT_REDIRECT original=%s target=%s", map, g_matchMap);
        } else {
            log_ktp("event=OT_REDIRECT_CHANGELEVEL original_target=%s redirecting_to=%s",
                    map, g_matchMap);
        }
        SetHookChainArg(1, ATYPE_STRING, g_matchMap);
        arm_changelevel_watchdog(g_matchMap);
    } else {
        arm_changelevel_watchdog(map);
    }
    g_changeLevelHandled = false;
    return HC_CONTINUE;
}

// Process second half end with announcements and delayed changelevel
// Returns: true if OT was triggered (caller should force changelevel to same map)
//          false if match ended normally (caller should let changelevel proceed)
stock bool:process_second_half_end_changelevel() {
    // =============== KTP: HLStatsX Stats Integration ===============
    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        // Resume stats accumulation (may be paused from round-freeze) so the
        // state is consistent for whatever runs next — the flush itself does not
        // consult the pause flag, which only gates accumulation.
        dodx_set_stats_paused(0);
        g_roundLive = true;
    }
    #endif
    ktp_match_teardown_notify(g_matchId, g_matchMap, "match_end");

    // Get current scores from dodx
    update_match_scores_from_dodx();

    // Teams swapped sides: team 1 is on Axis, team 2 on Allies.
    if (!g_regScoreBase[1] && !g_regScoreBase[2] && (g_firstHalfScore[1] || g_firstHalfScore[2])) {
        log_ktp("event=REG_SCORE_BASE_UNSET match_id=%s h1=%d-%d allies=%d axis=%d",
                g_matchId, g_firstHalfScore[1], g_firstHalfScore[2], g_matchScore[1], g_matchScore[2]);
    }
    new team1SecondHalf = g_matchScore[2] - g_regScoreBase[2];
    new team2SecondHalf = g_matchScore[1] - g_regScoreBase[1];
    if (team1SecondHalf < 0 || team2SecondHalf < 0) {
        log_ktp("event=REG_SCORE_UNDERFLOW match_id=%s allies=%d axis=%d base=%d,%d",
                g_matchId, g_matchScore[1], g_matchScore[2], g_regScoreBase[1], g_regScoreBase[2]);
    }
    if (team1SecondHalf < 0) team1SecondHalf = 0;
    if (team2SecondHalf < 0) team2SecondHalf = 0;
    new team1Total = g_firstHalfScore[1] + team1SecondHalf;
    new team2Total = g_firstHalfScore[2] + team2SecondHalf;

    log_ktp("event=HALF_END half=2nd map=%s match_id=%s score=%s_%d-%d_%s",
            g_matchMap, g_matchId, g_team1Name, team1SecondHalf, team2SecondHalf, g_team2Name);
    log_ktp("event=MATCH_END match_id=%s final_score=%s_%d-%d_%s half1=%d-%d half2=%d-%d",
            g_matchId, g_team1Name, team1Total, team2Total, g_team2Name,
            g_firstHalfScore[1], g_firstHalfScore[2], team1SecondHalf, team2SecondHalf);

    // Check for tie - announce but do NOT auto-trigger OT
    // (OT is now explicit via .ktpOT or .draftOT commands)
    if (team1Total == team2Total) {
        log_ktp("event=TIE_DETECTED triggering_ot=false score=%d-%d (use .ktpOT or .draftOT)", team1Total, team2Total);
        // Don't auto-trigger OT - fall through to normal match end
    }

    // Winner or non-competitive tie - announce result
    new winner[64];
    if (team1Total > team2Total) {
        formatex(winner, charsmax(winner), "%s wins!", g_team1Name);
    } else if (team2Total > team1Total) {
        formatex(winner, charsmax(winner), "%s wins!", g_team2Name);
    } else {
        copy(winner, charsmax(winner), "Match tied!");
    }

    // Announce in chat
    announce_all("========================================");
    announce_all("  MATCH COMPLETE!");
    announce_all("  %s", winner);
    announce_all("  Final Score: %s %d - %d %s", g_team1Name, team1Total, team2Total, g_team2Name);
    announce_all("  (1st Half: %d-%d | 2nd Half: %d-%d)",
            g_firstHalfScore[1], g_firstHalfScore[2], team1SecondHalf, team2SecondHalf);
    announce_all("========================================");

    if (team1Total == team2Total) announce_tie_recovery_hint();

    // Brief HUD (3 seconds so scoreboard is visible)
    set_hudmessage(0, 255, 0, -1.0, 0.3, 0, 0.0, 3.0, 0.5, 0.5, -1);
    show_hudmessage(0, "=== MATCH COMPLETE ===^n^n%s^n^n%s %d - %d %s",
        winner, g_team1Name, team1Total, team2Total, g_team2Name);

    // Update Discord embed
    #if defined HAS_CURL
    if (!g_disableDiscord) {
        new finalStatus[128];
        formatex(finalStatus, charsmax(finalStatus), "MATCH COMPLETE - Final: %d-%d - %s",
                team1Total, team2Total, winner);
        send_match_embed_update(finalStatus);
    }
    #endif

    // Fire ktp_match_end forward (the match was already closed for both sinks
    // by the teardown notify at the top of this function).
    {
        new ret;
        ExecuteForward(g_fwdMatchEnd, ret, g_matchId, g_matchMap, g_matchType, team1Total, team2Total);
    }

    end_match_cleanup();

    // NOTE: No countdown needed - game is already in intermission showing scoreboard
    // Let the changelevel proceed naturally by returning HC_CONTINUE from OnChangeLevel
    log_ktp("event=MATCH_END_PROCESSED allowing_changelevel=true map=%s", g_pendingChangeMap);
    return false;  // Match ended normally, let changelevel proceed
}

// Process OT round end with announcements
// Returns: true = OT continues (still tied, caller should force same map)
//          false = match complete (caller should let changelevel proceed)
stock bool:process_ot_round_end_changelevel() {
    // Get current scoreboard scores
    update_match_scores_from_dodx();

    // The scoreboard carries GRAND totals -- go-live restored them -- so this
    // round's score is the delta since then, not the raw value. Without the
    // subtraction g_otScores[] compounds from round 2 and every announcement,
    // embed, .score and _ktp_ots value is inflated. The winner is unaffected
    // (diffs telescope), which is why wrong numbers survived this long.
    new alliesRound = g_matchScore[1] - g_otScoreBase[1];
    new axisRound   = g_matchScore[2] - g_otScoreBase[2];
    if (alliesRound < 0 || axisRound < 0) {
        // Guards a mid-round score reset, but it can also HIDE a failed restore: the
        // base is the value go-live intended, while the write happens 12s later in
        // task_delayed_score_restore, which can abort. A swallowed round keeps the
        // totals tied, so OT just runs another round. Never clamp silently.
        log_ktp("event=OT_ROUND_SCORE_UNDERFLOW round=%d allies=%d axis=%d base=%d,%d",
                g_otRound, g_matchScore[1], g_matchScore[2], g_otScoreBase[1], g_otScoreBase[2]);
    }
    if (alliesRound < 0) alliesRound = 0;
    if (axisRound   < 0) axisRound   = 0;

    // Determine this round's scores based on which side team1 is on
    new team1RoundScore, team2RoundScore;
    if (g_otTeam1StartsAs == 1) {
        team1RoundScore = alliesRound;
        team2RoundScore = axisRound;
    } else {
        team1RoundScore = axisRound;
        team2RoundScore = alliesRound;
    }

    // Record this round's scores
    g_otScores[g_otRound][1] = team1RoundScore;
    g_otScores[g_otRound][2] = team2RoundScore;

    // Calculate total scores (regulation + all OT rounds)
    new team1Total = g_regulationScore[1];
    new team2Total = g_regulationScore[2];
    for (new r = 1; r <= g_otRound; r++) {
        team1Total += g_otScores[r][1];
        team2Total += g_otScores[r][2];
    }

    log_ktp("event=OT_ROUND_END match_id=%s round=%d round_score=%d-%d total=%d-%d team1=%s team2=%s",
            g_matchId, g_otRound, team1RoundScore, team2RoundScore,
            team1Total, team2Total, g_team1Name, g_team2Name);

    // Announce OT round result
    announce_all("========================================");
    announce_all("  OT ROUND %d COMPLETE", g_otRound);
    announce_all("  Round Score: %s %d - %d %s", g_team1Name, team1RoundScore, team2RoundScore, g_team2Name);
    announce_all("  Total Score: %s %d - %d %s", g_team1Name, team1Total, team2Total, g_team2Name);
    announce_all("========================================");

    // Check if tie is broken
    if (team1Total != team2Total) {
        // WINNER DETERMINED!
        new winner[64];
        new winScore, loseScore;
        if (team1Total > team2Total) {
            copy(winner, charsmax(winner), g_team1Name);
            winScore = team1Total;
            loseScore = team2Total;
        } else {
            copy(winner, charsmax(winner), g_team2Name);
            winScore = team2Total;
            loseScore = team1Total;
        }

        announce_all("========================================");
        announce_all("  %s WINS!", winner);
        announce_all("  Final Score: %d - %d", winScore, loseScore);
        announce_all("  (Regulation: %d-%d + OT: %d-%d)",
                g_regulationScore[1], g_regulationScore[2],
                team1Total - g_regulationScore[1], team2Total - g_regulationScore[2]);
        announce_all("========================================");

        // Brief HUD (3 seconds so scoreboard is visible)
        set_hudmessage(0, 255, 0, -1.0, 0.3, 0, 0.0, 3.0, 0.5, 0.5, -1);
        show_hudmessage(0, "=== MATCH COMPLETE ===^n^n%s WINS!^n^n%d - %d^n^n(Regulation: %d-%d | OT: %d-%d)",
            winner, winScore, loseScore,
            g_regulationScore[1], g_regulationScore[2],
            team1Total - g_regulationScore[1], team2Total - g_regulationScore[2]);

        log_ktp("event=MATCH_END_OT match_id=%s winner=%s final=%d-%d reg=%d-%d ot_rounds=%d",
                g_matchId, winner, winScore, loseScore,
                g_regulationScore[1], g_regulationScore[2], g_otRound);

        // Update Discord
        #if defined HAS_CURL
        if (!g_disableDiscord) {
            new finalStatus[128];
            formatex(finalStatus, charsmax(finalStatus), "MATCH COMPLETE (OT) - %s WINS %d-%d", winner, winScore, loseScore);
            send_match_embed_update(finalStatus);
        }
        #endif

        // Close the match for BOTH sinks. This path used to tell the AC API and
        // nothing else — no flush, no KTP_MATCH_END — so hlstats.pl kept the
        // finished match as live context and mis-tagged every post-match kill.
        ktp_match_teardown_notify(g_matchId, g_matchMap, "ot_match_end");

        // Fire ktp_match_end forward
        {
            new ret;
            ExecuteForward(g_fwdMatchEnd, ret, g_matchId, g_matchMap, g_matchType, team1Total, team2Total);
        }

        end_match_cleanup();

        log_ktp("event=OT_MATCH_COMPLETE_PROCESSED allowing_changelevel=true");
        return false;  // Let changelevel proceed - match is over
    } else {
        // STILL TIED - Another OT round needed
        log_ktp("event=OT_STILL_TIED match_id=%s total=%d-%d next_round=%d", g_matchId, team1Total, team2Total, g_otRound + 1);

        announce_all("STILL TIED %d - %d! Another overtime round required.", team1Total, team2Total);

        set_hudmessage(255, 255, 0, -1.0, 0.3, 0, 0.0, 5.0, 0.5, 0.5, -1);
        show_hudmessage(0, "=== STILL TIED ===^n^n%d - %d^n^nAnother OT round required!", team1Total, team2Total);

        // Update Discord
        #if defined HAS_CURL
        if (!g_disableDiscord) {
            new status[128];
            formatex(status, charsmax(status), "OT Round %d Complete - STILL TIED %d-%d", g_otRound, team1Total, team2Total);
            send_match_embed_update(status);
        }
        #endif

        // Prepare for next OT round (swap sides, increment round)
        if (g_otRound >= MAX_OT_ROUNDS) {
            log_amx("[KTP] ERROR: OT round limit reached (%d) — ending match to prevent overflow", g_otRound);
            log_ktp("event=OT_ROUND_LIMIT match_id=%s round=%d score=%d-%d", g_matchId, g_otRound, team1Total, team2Total);

            // Same gap as the OT-decisive branch: the forward alone never reached
            // HLStatsX. The old comment claimed firing the forward made HLStatsX
            // flush — it does not; only the KTP_MATCH_END log line does.
            ktp_match_teardown_notify(g_matchId, g_matchMap, "ot_round_limit");

            // Fire match end forward so HLTV stops recording
            new ret;
            ExecuteForward(g_fwdMatchEnd, ret, g_matchId, g_matchMap, g_matchType, team1Total, team2Total);

            end_match_cleanup();
            return false;  // End match — cannot safely continue
        }

        // Close the round like a first-half end, so the next round's warmup is not
        // booked to the match. The AC send has to precede the context clear.
        #if defined HAS_CURL
        send_ac_batches();
        #endif
        #if defined HAS_DODX
        if (g_hasDodxStatsNatives) {
            dodx_set_stats_paused(0);
            new flushed = dodx_flush_all_stats();
            new cleared = ktp_reset_all_wstats();
            log_ktp("event=STATS_FLUSH type=ot_round players=%d cleared=%d match_id=%s round=%d",
                    flushed, cleared, g_matchId, g_otRound);
            ktp_set_match_context("");
            log_ktp("event=MATCH_ID_CLEARED reason=ot_round_tied");
        }
        #endif
        log_message("KTP_HALF_END (matchid ^"%s^") (map ^"%s^") (half ^"OT%d^") (event_epoch ^"%d^")",
                    g_matchId, g_matchMap, g_otRound, get_systime());

        // Before g_otRound moves: half must be the value this round's ktp_match_start sent.
        {
            new ret;
            ExecuteForward(g_fwdHalfEnd, ret, g_matchId, g_matchMap, g_matchType, g_currentHalf, team1RoundScore, team2RoundScore);
        }

        g_otRound++;
        g_otTeam1StartsAs = (g_otTeam1StartsAs == 1) ? 2 : 1;  // Swap sides

        // Save OT state for next map - this persists to localinfo
        // Next map load will detect OT context and restore the ready phase
        save_ot_state_to_localinfo();

        log_ktp("event=OT_NEXT_ROUND_PREPARED next_round=%d forcing_same_map=true", g_otRound);
        return true;  // Still tied - caller should force changelevel to same map
    }
}

// KTP: clear the weapon accumulators every connected player's stats were just
// emitted from. MUST follow every dodx_flush_all_stats().
//
// `flush` does NOT reset -- it only fires the dod_stats_flush forward, and the
// emitter reads through get_user_wstats, which is read-only. So a second emission
// with no reset between re-logs byte-identical weaponstats lines: same shots, hits,
// damage, same second. That is 21% of hlstats_Events_Statsme (66,804 duplicated
// groups), inflating kills on the PUBLIC stats site by 35%.
//
// TWO emitters make this reachable more often than the flush sites alone suggest:
// stats_logging.sma logs from the dod_stats_flush forward AND from
// client_disconnected, so a match-end flush followed by players leaving at map
// change re-emits everything a second time.
//
// ⚠️ reset_user_wstats PER PLAYER, deliberately NOT dodx_reset_all_stats().
// Both clear weapons[] identically, but the all-players native ALSO zeroes
// g_observedDeaths for every slot -- and the score-persistence SAVE gate compares
// dodx_get_observed_deaths against pdata dodx_get_user_deaths and refuses any
// NEGATIVE drift. Zeroing only the observed side leaves pdata holding real deaths,
// so every on_client_left between here and the next go-live re-baseline would be
// refused and its slot cleared. That is the mid-match-rejoin feature this gate
// exists to protect, broken by the fix for an unrelated bug.
stock ktp_reset_all_wstats() {
    new players[32], num, cleared = 0;
    get_players(players, num, "ch");   // connected, skip bots
    for (new i = 0; i < num; i++) {
        if (reset_user_wstats(players[i])) cleared++;
    }
    return cleared;
}

#if defined KTP_TEST_MODE
// Lane B drives .testmatch with bots, so its teardown must clear the same bot
// accumulators it just flushed. Keep this separate from the production helper:
// production deliberately ignores bots, while test mode excludes only HLTV.
stock ktp_reset_test_wstats() {
    new players[32], num, cleared = 0;
    get_players(players, num, "h");
    for (new i = 0; i < num; i++) {
        if (reset_user_wstats(players[i])) cleared++;
    }
    return cleared;
}

// A projectile trace can land after test teardown's final reset even though
// DODX is paused: the native trace hook owns grenade-shot attribution and runs
// outside the normal paused-stat gate. Discard all native test state at both
// the accepted .testmatch entry and the last pre-live boundary. This emits
// nothing, so a stale accumulator cannot inherit the closed match context.
stock ktp_reset_test_native_state(const reason[]) {
    new weaponReset = 0;
    new aimReset = 0;

    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        weaponReset = dodx_reset_all_stats();
        for (new i = 1; i <= MAX_PLAYERS; i++) {
            if (is_user_connected(i) && dodx_reset_aim_stats(i)) aimReset++;
        }
    }
    #endif

    log_ktp("event=TESTMATCH_NATIVE_STATE_RESET reason=%s weapon_players=%d aim_players=%d",
        reason, weaponReset, aimReset);
    return weaponReset;
}
#endif

// Handle first half end (save state, allow immediate changelevel)
stock handle_first_half_end() {
    g_secondHalfPending = true;
    g_roundLive = false;  // Round is frozen at half end

    // Before the context clear below, or the half's last seconds are discarded.
    #if defined HAS_CURL
    send_ac_batches();
    #endif

    // Flush 1st half stats WITH matchid (same matchid continues to 2nd half)
    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        // Unpause stats before flush (may be paused from round-freeze)
        dodx_set_stats_paused(0);

        new flushed = dodx_flush_all_stats();
        new cleared = ktp_reset_all_wstats();
        log_ktp("event=STATS_FLUSH type=half1 players=%d cleared=%d match_id=%s", flushed, cleared, g_matchId);

        // Clear match context BEFORE map change to prevent warmup kills on the new map
        // from being tagged with the match_id. It will be re-set when players .rdy for half 2.
        ktp_set_match_context("");
        log_ktp("event=MATCH_ID_CLEARED reason=halftime");
    }
    #endif

    // Log KTP_HALF_END for HLStatsX to set accurate end_time
    // This fires at the actual moment gameplay ends (scoreboard appears), BEFORE map change/warmup
    // Without this, H1's end_time gets set to H2's start_time (after warmup), causing warmup kills
    // to be incorrectly attributed to H1
    // event_epoch is the capture streams' clock, so the daemon can close the half
    // when it ended rather than when it got round to reading this line.
    log_message("KTP_HALF_END (matchid ^"%s^") (map ^"%s^") (half ^"1st^") (event_epoch ^"%d^")", g_matchId, g_matchMap, get_systime());

    // Save first half scores
    save_first_half_scores();

    // Pre-changelevel, so consumers can snapshot the half before the map change
    // wipes context. Scores are the 1st half's (team1=Allies, team2=Axis here).
    {
        new ret;
        ExecuteForward(g_fwdHalfEnd, ret, g_matchId, g_matchMap, g_matchType, 1, g_firstHalfScore[1], g_firstHalfScore[2]);
    }

    log_ktp("event=HALF_END half=1st map=%s next_map=%s match_id=%s score=%s_%d-%d_%s",
            g_matchMap, g_matchMap, g_matchId,
            g_teamName[1], g_firstHalfScore[1], g_firstHalfScore[2], g_teamName[2]);

    // Persist match context via localinfo
    new buf[32];
    set_localinfo(LOCALINFO_MATCH_ID, g_matchId);
    set_localinfo(LOCALINFO_MATCH_MAP, g_matchMap);
    set_localinfo(LOCALINFO_MODE, "h2");
    set_localinfo(LOCALINFO_LIVE, "");

    format_state(buf, charsmax(buf),
        g_pauseCountTeam[1], g_pauseCountTeam[2],
        g_techBudget[1], g_techBudget[2]);
    set_localinfo(LOCALINFO_STATE, buf);

    format_scores(buf, charsmax(buf), g_firstHalfScore[1], g_firstHalfScore[2]);
    set_localinfo(LOCALINFO_H1_SCORES, buf);

    set_localinfo(LOCALINFO_TEAMNAME1, g_team1Name);
    set_localinfo(LOCALINFO_TEAMNAME2, g_team2Name);
    set_localinfo(LOCALINFO_DISCORD_MSG, g_discordMatchMsgId);
    set_localinfo(LOCALINFO_DISCORD_CHAN, g_discordMatchChannelId);
    set_localinfo(LOCALINFO_MATCH_TYPE, fmt("%d", _:g_matchType));

    // Save persistent roster to localinfo
    save_roster_to_localinfo();

    log_ktp("event=MATCH_CONTEXT_SAVED match_id=%s state=%s h1=%d,%d team1=%s team2=%s discord_msg=%s roster1=%d roster2=%d",
            g_matchId, buf, g_firstHalfScore[1], g_firstHalfScore[2],
            g_team1Name, g_team2Name, g_discordMatchMsgId, g_matchRosterTeam1Count, g_matchRosterTeam2Count);

    // Update Discord embed with 1st half completion status
    #if defined HAS_CURL
    if (!g_disableDiscord) {
        new halfStatus[64];
        formatex(halfStatus, charsmax(halfStatus), "1st Half Complete - Score: %d-%d",
                g_firstHalfScore[1], g_firstHalfScore[2]);
        send_match_embed_update(halfStatus);
    }
    #endif

    // Watchdog: if changelevel doesn't complete within 10 seconds, force map reload.
    // The normal flow: PF_changelevel_I_internal queues "changelevel <map>" in the command
    // buffer, which executes next frame via Host_Changelevel_f_internal -> SV_SpawnServer.
    // If SV_SpawnServer fails silently, the server stays in intermission forever, logging
    // team scores every frame (1,400/sec) and cycling through the mapcycle in a tight loop.
    // The "map" command bypasses both PF_changelevel_I and Host_Changelevel_f hooks,
    // using a completely separate engine path that avoids the spawncount guard.
    remove_task(g_taskHalftimeWatchdogId);
    set_task(10.0, "task_halftime_watchdog", g_taskHalftimeWatchdogId);
}

// Halftime watchdog: fires if changelevel didn't complete within 10 seconds.
// Forces "map" command which uses a separate engine path (Host_Map_f -> SV_SpawnServer),
// bypassing the PF_changelevel_I spawncount guard and all changelevel hooks.
public task_halftime_watchdog() {
    log_amx("[KTP] WARNING: Halftime changelevel watchdog fired - map change did not complete within 10s, forcing map reload");
    log_ktp("event=HALFTIME_WATCHDOG_FIRED matchId=%s matchMap=%s currentMap=%s", g_matchId, g_matchMap, g_currentMap);

    new target[64];
    if (g_matchMap[0]) {
        copy(target, charsmax(target), g_matchMap);
    } else {
        copy(target, charsmax(target), g_currentMap);
    }

    // Reset the handled flag so plugin_init on the new map starts clean
    g_changeLevelHandled = false;

    server_cmd("map %s", target);
    server_exec();
}

stock match_phase_bits() {
    return (g_matchLive ? 1 : 0) | (g_matchPending ? 2 : 0) | (g_preStartPending ? 4 : 0);
}

// One watchdog per map cycle for every changelevel exit except the first-half end,
// which has its own. Every later hook call returns at a debounce, so this is the
// only chance to arm it.
stock arm_changelevel_watchdog(const target[]) {
    if (g_generalWatchdogArmed) return;
    g_generalWatchdogArmed = true;
    g_generalWatchdogPhase = match_phase_bits();
    copy(g_generalWatchdogMap, charsmax(g_generalWatchdogMap), target);
    remove_task(g_taskGeneralWatchdogId);
    set_task(15.0, "task_general_changelevel_watchdog", g_taskGeneralWatchdogId);
}

// General changelevel watchdog: fires if a changelevel didn't complete within 15 seconds.
// This catches the case where the server gets stuck in intermission, endlessly cycling
// through the mapcycle calling pfnChangeLevel (spawncount guard drops all calls).
public task_general_changelevel_watchdog() {
    // Only a match that went live since the arm stands it down. A ready-up can be
    // typed during a stuck intermission, and standing down for one would leave the
    // server stuck behind the debounce.
    if (g_matchLive && !(g_generalWatchdogPhase & 1)) {
        log_ktp("event=GENERAL_WATCHDOG_SKIPPED reason=match_live armed_phase=%d phase=%d targetMap=%s",
                g_generalWatchdogPhase, match_phase_bits(), g_generalWatchdogMap);
        g_generalWatchdogArmed = false;
        return;
    }
    log_amx("[KTP] WARNING: General changelevel watchdog fired - map change did not complete within 15s, forcing map reload");
    log_ktp("event=GENERAL_WATCHDOG_FIRED targetMap=%s currentMap=%s", g_generalWatchdogMap, g_currentMap);

    new target[64];
    if (g_generalWatchdogMap[0]) {
        copy(target, charsmax(target), g_generalWatchdogMap);
    } else {
        copy(target, charsmax(target), g_currentMap);
    }

    // Reset the handled flag so plugin_init on the new map starts clean
    g_changeLevelHandled = false;

    server_cmd("map %s", target);
    server_exec();
}

// The ONE OT save — every key an OT round needs, for the round about to be
// played; called at go-live and at the tied-round handover. Splitting it
// per-round lost the Discord IDs on every round past the first (0.10.143).
stock save_ot_state_to_localinfo() {
    new buf[128];

    set_localinfo(LOCALINFO_MODE, fmt("ot%d", g_otRound));
    set_localinfo(LOCALINFO_MATCH_TYPE, fmt("%d", _:g_matchType));
    set_localinfo(LOCALINFO_MATCH_ID, g_matchId);
    set_localinfo(LOCALINFO_MATCH_MAP, g_matchMap);
    set_localinfo(LOCALINFO_TEAMNAME1, g_team1Name);
    set_localinfo(LOCALINFO_TEAMNAME2, g_team2Name);
    set_localinfo(LOCALINFO_DISCORD_MSG, g_discordMatchMsgId);
    set_localinfo(LOCALINFO_DISCORD_CHAN, g_discordMatchChannelId);

    // Through the helper so this stays paired with parse_ot_state()
    format_ot_state(buf, charsmax(buf), g_otTechBudget[1], g_otTechBudget[2], g_otTeam1StartsAs);
    set_localinfo(LOCALINFO_OT_STATE, buf);

    format_scores(buf, charsmax(buf), g_regulationScore[1], g_regulationScore[2]);
    set_localinfo(LOCALINFO_REG_SCORES, buf);

    // Original captains, preserved across all OT rounds
    new captainsBuf[256], safeCap1[64], safeCap2[64];
    sanitize_name_for_localinfo(g_captain1_name, safeCap1, charsmax(safeCap1));
    sanitize_name_for_localinfo(g_captain2_name, safeCap2, charsmax(safeCap2));
    formatex(captainsBuf, charsmax(captainsBuf), "%s|%s|%s|%s",
        safeCap1, g_captain1_sid, safeCap2, g_captain2_sid);
    set_localinfo(LOCALINFO_CAPTAINS, captainsBuf);

    // Save all OT round scores. The engine REJECTS localinfo values of
    // MAX_KV_LEN(127) chars or more outright (info.cpp) — max storable is
    // 126 — and a rejected write silently keeps the key's previous value.
    // Cut at the last complete round boundary and warn; the string builds
    // oldest-first, so the NEWEST rounds are the ones dropped past the cap.
    new ot_scores[512];  // build size; persisted portion is capped below
    new pos = 0;
    for (new r = 1; r < g_otRound; r++) {
        if (pos > 0) ot_scores[pos++] = '|';
        pos += formatex(ot_scores[pos], charsmax(ot_scores) - pos, "%d,%d", g_otScores[r][1], g_otScores[r][2]);
    }
    if (pos >= 127) {
        new cut = 126;
        while (cut > 0 && ot_scores[cut] != '|') cut--;
        ot_scores[cut] = EOS;
        log_ktp("event=OT_SCORES_LOCALINFO_TRUNCATED rounds=%d kept_bytes=%d of=%d", g_otRound - 1, cut, pos);
    }
    set_localinfo(LOCALINFO_OT_SCORES, ot_scores);

    log_ktp("event=OT_STATE_SAVED round=%d tech=%d,%d starting_side=%d reg=%d-%d",
            g_otRound, g_otTechBudget[1], g_otTechBudget[2], g_otTeam1StartsAs,
            g_regulationScore[1], g_regulationScore[2]);
}

// Broadcast TeamScore message to all clients to force scoreboard update
// Uses DODX native which sets gamerules score AND broadcasts to clients in one operation
// This avoids the server crashes caused by AMX message natives for TeamScore
stock broadcast_team_score(teamId, score) {
    #if defined HAS_DODX
    if (dodx_broadcast_team_score(teamId, score)) {
        log_ktp("event=BROADCAST_SCORE team=%d score=%d", teamId, score);
    } else {
        log_ktp("event=BROADCAST_SCORE_FAIL team=%d score=%d reason=dodx_native_failed", teamId, score);
    }
    #else
    log_ktp("event=BROADCAST_SCORE_SKIP team=%d score=%d reason=no_dodx", teamId, score);
    #endif
}

// Reset match scores (called at match start)
stock reset_match_scores() {
    g_matchScore[1] = 0;
    g_matchScore[2] = 0;
    g_firstHalfScore[1] = 0;
    g_firstHalfScore[2] = 0;
    g_lastEmbedScore[1] = 0;
    g_lastEmbedScore[2] = 0;
    // Save team identity names at match start (1st half)
    copy(g_team1Name, charsmax(g_team1Name), g_teamName[1]);  // Team on Allies = Team 1
    copy(g_team2Name, charsmax(g_team2Name), g_teamName[2]);  // Team on Axis = Team 2
}

// Update match scores from dodx module (reads actual game scores)
// Call this before any score calculations to ensure we have current values
stock update_match_scores_from_dodx() {
#if defined HAS_DODX
    // Without a valid gamerules pointer the reads return 0 and would clobber
    // g_matchScore to 0-0 — which feeds MATCH_END, the Discord finals, and
    // the ktp_match_end forward. Keep the cached values instead.
    if (!dodx_has_gamerules()) {
        log_ktp("event=SCORE_FROM_DODX_SKIPPED reason=no_gamerules half=%d", g_currentHalf);
        return;
    }
    // Use dodx_get_team_score (reads gamerules directly) instead of dod_get_team_score
    // (reads DODX message-tracked AlliesScore/AxisScore). In extension mode, DODX's
    // Client_TeamScore message handler never receives TeamScore messages, so the
    // message-tracked values stay 0. Gamerules always has the correct live scores.
    new alliesScore = dodx_get_team_score(1);
    new axisScore = dodx_get_team_score(2);

    // Only update if scores changed (avoid spam)
    if (alliesScore != g_matchScore[1] || axisScore != g_matchScore[2]) {
        g_matchScore[1] = alliesScore;
        g_matchScore[2] = axisScore;
        log_ktp("event=SCORE_FROM_DODX allies=%d axis=%d half=%d", alliesScore, axisScore, g_currentHalf);
    }
#endif
}

// Save first half scores (called at half time)
stock save_first_half_scores() {
    // Read latest scores from gamerules before saving.
    // Safe to call here because dodx_get_team_score reads gamerules directly
    // (not the message-tracked AlliesScore/AxisScore which may be zeroed).
    update_match_scores_from_dodx();

    // Save scores by team identity (team1 started as Allies, team2 started as Axis)
    g_firstHalfScore[1] = g_matchScore[1];  // Team 1's 1st half score (as Allies)
    g_firstHalfScore[2] = g_matchScore[2];  // Team 2's 1st half score (as Axis)

    // Persist to localinfo for 2nd half restoration after map change
    new buf[16];
    format_scores(buf, charsmax(buf), g_firstHalfScore[1], g_firstHalfScore[2]);
    set_localinfo(LOCALINFO_H1_SCORES, buf);

    log_ktp("event=FIRST_HALF_SCORES_SAVED team1=%d team2=%d (persisted to localinfo)", g_firstHalfScore[1], g_firstHalfScore[2]);
}

// Initial score save (one-shot, 2s after match start) — sets up the repeating task
// Uses a separate function name from the repeating task to avoid KTP SP forward dedup
// returning the same forward handle. If both tasks share the same forward, the one-shot's
// self-clear unregisters it, silently killing the repeating task.
public task_initial_score_save() {
    if (!g_matchLive)
        return;

    // Do the initial save
    do_periodic_score_save();

    // Start the repeating score save task (different function name = different SP forward)
    // 120s interval — crash recovery doesn't need 30s granularity, and the old 30s interval
    // caused 5.1ms inter-frame gaps on isolated CPUs due to filesystem I/O from log_amx()
    set_task(120.0, "task_periodic_score_save", g_taskScoreSaveId, _, _, "b");
}

// Repeating score save task (120s interval) - updates scores and saves to localinfo
// This ensures scores are persisted even if plugin_end doesn't run properly on map change
public task_periodic_score_save() {
    if (!g_matchLive)
        return;

    do_periodic_score_save();
}

// Shared score save logic used by both initial and repeating tasks
stock do_periodic_score_save() {
    // Update scores from dodx
    new prevAllies = g_matchScore[1];
    new prevAxis = g_matchScore[2];
    update_match_scores_from_dodx();

    new scoresChanged = (g_matchScore[1] != prevAllies || g_matchScore[2] != prevAxis);

    // Persist scores to localinfo for crash/abandoned match recovery
    // Only write when scores actually changed to avoid unnecessary engine string ops
    if (scoresChanged) {
        new buf[16];
        format_scores(buf, charsmax(buf), g_matchScore[1], g_matchScore[2]);
        // Regulation halves only — an abandoned OT closes as aborted with its score
        // rebuilt from _ktp_reg and _ktp_ots, so it needs no key here, and routing
        // the running OT score into _ktp_h1 is what used to overwrite the real
        // half-1 record.
        if (g_currentHalf == 1) {
            set_localinfo(LOCALINFO_H1_SCORES, buf);
        } else if (g_currentHalf == 2) {
            // Persist 2nd half scores for abandoned match detection
            // These are DODX scores which now include restored 1st half + 2nd half play
            set_localinfo(LOCALINFO_H2_SCORES, buf);
        }

        // Only log when scores changed — log_amx() filesystem I/O was causing 5.1ms
        // inter-frame gaps on isolated CPUs every time this task fired
        log_ktp("event=PERIODIC_SCORE_SAVE allies=%d axis=%d half=%d", g_matchScore[1], g_matchScore[2], g_currentHalf);
    }

    // Update Discord embed if scores changed since last embed update
    #if defined HAS_CURL
    if (g_matchScore[1] != g_lastEmbedScore[1] || g_matchScore[2] != g_lastEmbedScore[2]) {
        g_lastEmbedScore[1] = g_matchScore[1];
        g_lastEmbedScore[2] = g_matchScore[2];

        new status[64];
        if (g_inOvertime) {
            formatex(status, charsmax(status), "OVERTIME ROUND %d - Match Live", g_otRound);
        } else if (g_currentHalf == 1) {
            copy(status, charsmax(status), "1st Half - Match Live");
        } else {
            copy(status, charsmax(status), "2nd Half - Match Live");
        }
        send_match_embed_update(status);
    }
    #endif
}

// Start periodic score saving when match goes live
stock start_periodic_score_save() {
    // Remove any lingering task before creating a new one (prevents duplicate accumulation
    // if called while a previous task is still pending — defense against double-restart bugs)
    remove_task(g_taskScoreSaveId);

    // Immediate save after short delay, then repeating 120s task set up inside callback
    // For 1st half: persists 0-0 score early for crash recovery
    // For 2nd half: keeps g_matchScore updated for .score command and match end detection
    set_task(2.0, "task_initial_score_save", g_taskScoreSaveId);
    log_ktp("event=PERIODIC_SCORE_SAVE_STARTED initial_delay=2s interval=120s half=%d", g_currentHalf);
}

// Stop periodic score saving
stock stop_periodic_score_save() {
    remove_task(g_taskScoreSaveId);
}

// The 2nd-half scoreboard now carries the first half: Allies is team 2, Axis team 1.
stock set_reg_score_base() {
    g_regScoreBase[1] = g_firstHalfScore[2];
    g_regScoreBase[2] = g_firstHalfScore[1];
}

stock clear_reg_score_base() {
    g_regScoreBase[1] = 0;
    g_regScoreBase[2] = 0;
}

// Only from a live 2nd half: plugin_init clears the base on every map, and writing
// that would erase the copy a map-load finalize needs.
stock persist_reg_score_base() {
    new buf[16];
    format_scores(buf, charsmax(buf), g_regScoreBase[1], g_regScoreBase[2]);
    set_localinfo(LOCALINFO_REG_BASE, buf);
}

// The map-load finalize reads _ktp_h2 against _ktp_h2b, so a command that resets
// the scoreboard's meaning writes both. The restore still updates the base alone.
stock persist_h2_and_reg_base(h2Allies, h2Axis, baseAllies, baseAxis) {
    new buf[16];
    format_scores(buf, charsmax(buf), h2Allies, h2Axis);
    set_localinfo(LOCALINFO_H2_SCORES, buf);
    format_scores(buf, charsmax(buf), baseAllies, baseAxis);
    set_localinfo(LOCALINFO_REG_BASE, buf);
}

// Delayed score restoration for 2nd half or OT (waits for round restart to complete)
public task_delayed_score_restore() {
    log_ktp("event=DELAYED_SCORE_RESTORE_START matchLive=%d half=%d inOT=%d pendingAllies=%d pendingAxis=%d",
            g_matchLive ? 1 : 0, g_currentHalf, g_inOvertime ? 1 : 0, g_pendingScoreAllies, g_pendingScoreAxis);

    // Safety check: Only restore if we're still in a live match
    if (!g_matchLive) {
        log_ktp("event=DELAYED_SCORE_RESTORE_ABORT reason=match_not_live");
        return;
    }

    // Safety check: Validate pending scores are reasonable (non-negative)
    if (g_pendingScoreAllies < 0 || g_pendingScoreAxis < 0) {
        log_ktp("event=DELAYED_SCORE_RESTORE_ABORT reason=invalid_pending_scores allies=%d axis=%d",
                g_pendingScoreAllies, g_pendingScoreAxis);
        return;
    }

    #if defined HAS_DODX
    if (!dodx_has_gamerules()) {
        log_ktp("event=DELAYED_SCORE_RESTORE_FAIL reason=gamerules_unavailable");
        return;
    }

    // Log DODX scores BEFORE setting
    new beforeAllies = dodx_get_team_score(1);
    new beforeAxis = dodx_get_team_score(2);

    // Use dodx_broadcast_team_score to set gamerules scores AND broadcast to clients
    // This native properly sends TeamScore messages from the module level (avoids AMX message crash)
    broadcast_team_score(1, g_pendingScoreAllies);
    broadcast_team_score(2, g_pendingScoreAxis);

    // Log DODX scores AFTER setting to verify
    new afterAllies = dodx_get_team_score(1);
    new afterAxis = dodx_get_team_score(2);
    log_ktp("event=DODX_SCORE_BROADCAST before_allies=%d before_axis=%d set_allies=%d set_axis=%d after_allies=%d after_axis=%d time=%d",
            beforeAllies, beforeAxis, g_pendingScoreAllies, g_pendingScoreAxis, afterAllies, afterAxis, get_systime());

    // Verify scores were actually set
    if (afterAllies != g_pendingScoreAllies || afterAxis != g_pendingScoreAxis) {
        log_ktp("event=DODX_SCORE_BROADCAST_VERIFY_FAIL expected_allies=%d got=%d expected_axis=%d got=%d",
                g_pendingScoreAllies, afterAllies, g_pendingScoreAxis, afterAxis);
    }
    // Per side: a side whose write did not take keeps base 0 and gets its first half added back.
    if (!g_inOvertime && g_currentHalf == 2) {
        if (afterAllies == g_pendingScoreAllies) g_regScoreBase[1] = g_firstHalfScore[2];
        if (afterAxis == g_pendingScoreAxis) g_regScoreBase[2] = g_firstHalfScore[1];
        persist_reg_score_base();
    }
    #endif

    if (g_inOvertime) {
        // OT: Chat confirmation of score restoration
        log_ktp("event=DELAYED_OT_SCORE_RESTORE allies=%d axis=%d round=%d",
                g_pendingScoreAllies, g_pendingScoreAxis, g_otRound);

        announce_all("Scoreboard synced - Grand Total: %s %d - %d %s",
            g_team1Name,
            g_otTeam1StartsAs == 1 ? g_pendingScoreAllies : g_pendingScoreAxis,
            g_otTeam1StartsAs == 1 ? g_pendingScoreAxis : g_pendingScoreAllies,
            g_team2Name);
    } else {
        // 2nd half: Chat confirmation of score restoration (HUD already shown at match start)
        log_ktp("event=DELAYED_SCORE_RESTORE allies_score=%d axis_score=%d (team1_1st=%d, team2_1st=%d)",
                g_pendingScoreAllies, g_pendingScoreAxis, g_firstHalfScore[1], g_firstHalfScore[2]);

        announce_all("Scoreboard synced: %s %d - %d %s",
            g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
    }
}

// The clan restart lands when the mp_clan_timer countdown ends, so outwait the live cvar.
// The fallback has to outlast the restart's round reset so a working RoundState sees it;
// after the reset the round goes live a few seconds later, so it is re-armed from there.
#define ROUNDLIVE_FALLBACK_MARGIN_SECS 3.0
#define ROUNDLIVE_AFTER_RESET_SECS 15.0
#define SCORE_RESTORE_MARGIN_SECS 2.0
#define CLAN_RESTART_WAIT_FLOOR_SECS 2.0
#define CLAN_TIMER_MAX_SECS 255.0   // the countdown HUD message carries it in one byte
#define CLAN_RESET_EARLY_SECS 1.0   // slack for the arm landing a task tick after the countdown starts

stock Float:ktp_clan_timer_secs() {
    return floatclamp(get_cvar_float("mp_clan_timer"), 0.0, CLAN_TIMER_MAX_SECS);
}

stock Float:ktp_clan_restart_wait_secs(Float:margin) {
    return floatmax(ktp_clan_timer_secs() + margin, CLAN_RESTART_WAIT_FLOOR_SECS);
}

stock Float:ktp_arm_roundlive_fallback(Float:delay) {
    remove_task(g_taskRoundLiveTimeoutId);
    set_task(delay, "task_roundlive_timeout", g_taskRoundLiveTimeoutId);
    return delay;
}

#if defined HAS_DODX
// Every clan countdown leaves through here: a half start and .restarthalf alike.
// Stats stay paused until evt_RoundState or the fallback takes the round live.
stock ktp_await_initial_roundlive(const halfText[]) {
    dodx_set_stats_paused(1);
    g_roundLive = false;

    copy(g_delayedMatchId, charsmax(g_delayedMatchId), g_matchId);
    copy(g_delayedMap, charsmax(g_delayedMap), g_currentMap);
    copy(g_delayedHalf, charsmax(g_delayedHalf), halfText);

    g_awaitingRoundLive = true;
    g_matchStartLogFired = false;
    remove_task(g_taskSetMatchIdId);
    remove_task(g_taskMatchStartLogId);

    // Go-live is the first RoundState=1 after the clan restart's round reset.
    g_roundResetSeen = false;
    remove_task(g_taskRoundFreezeWatchdogId);
    g_roundLiveArmedAt = get_gametime();
    new Float:roundLiveTimeout = ktp_arm_roundlive_fallback(
        ktp_clan_restart_wait_secs(ROUNDLIVE_FALLBACK_MARGIN_SECS));

    log_ktp("event=STATS_PAUSED_AWAITING_ROUNDLIVE match_id=%s half=%s timeout=%.1fs",
            g_matchId, halfText, roundLiveTimeout);
}
#endif

// Schedule delayed score restoration (called from match start for 2nd half)
stock schedule_score_restoration() {
    remove_task(g_taskScoreRestoreId);
    // Restoring during the countdown is undone when the round actually restarts.
    new Float:delay = ktp_clan_restart_wait_secs(SCORE_RESTORE_MARGIN_SECS);
    set_task(delay, "task_delayed_score_restore", g_taskScoreRestoreId);
    log_ktp("event=SCORE_RESTORE_SCHEDULED delay=%.1fs", delay);
}

// Delayed KTP_MATCH_START logging for HLStatsX
// The UDP log isn't sent correctly when log_message() is called immediately after dodx_flush_all_stats()
// due to engine state timing issues. Adding a small delay allows the engine to stabilize.
public task_delayed_match_start_log() {
    // Same refusal as task_roundlive_match_context, because this is an independent
    // emitter of KTP_MATCH_START -- guarding only the other one leaves the hole open
    // on whichever path happens to run. See there for why an empty id is worse than
    // an absent one.
    if (!g_delayedMatchId[0]) {
        log_ktp("event=MATCH_START_REFUSED reason='empty_match_id' map=%s half=%s path=delayed",
                g_delayedMap, g_delayedHalf);
        return;
    }

    // One-shot guard: prevent rapid-fire if engine reentrancy causes multiple task fires
    if (g_matchStartLogFired) return;
    g_matchStartLogFired = true;

    log_message("KTP_MATCH_START (matchid ^"%s^") (map ^"%s^") (half ^"%s^") (type ^"%d^") (event_epoch ^"%d^")", g_delayedMatchId, g_delayedMap, g_delayedHalf, _:g_matchType, get_systime());
    log_ktp("event=DELAYED_MATCH_START_LOG matchid=%s map=%s half=%s type=%d", g_delayedMatchId, g_delayedMap, g_delayedHalf, _:g_matchType);
}

// Delayed dodx_set_match_id after round restart
// Called 1.5s after mp_clan_restartround 1 to ensure the round has restarted
// and no countdown kills are tagged with the match_id.
public task_delayed_set_match_id() {
    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        ktp_set_match_context(g_delayedMatchId);
        log_ktp("event=MATCH_ID_SET_DELAYED match_id=%s", g_delayedMatchId);
    }
    #endif
}

// Schedule delayed KTP_MATCH_START log (called after stats flush)
stock schedule_match_start_log(const matchId[], const map[], const halfText[]) {
    copy(g_delayedMatchId, charsmax(g_delayedMatchId), matchId);
    copy(g_delayedMap, charsmax(g_delayedMap), map);
    copy(g_delayedHalf, charsmax(g_delayedHalf), halfText);
    g_matchStartLogFired = false;  // Reset one-shot guard for new schedule
    remove_task(g_taskMatchStartLogId);
    // 2.0s delay: fires 0.5s after dodx_set_match_id (1.5s) to ensure match context
    // is set before the HLStatsX daemon receives KTP_MATCH_START.
    // Gap increased from 0.1s to 0.5s — under load both tasks could coalesce in same frame.
    set_task(2.0, "task_delayed_match_start_log", g_taskMatchStartLogId);
}

// =============== Round-State Filtering for Stats Accuracy ===============
// RoundState: BYTE. 1 comes only from RoundUnfreeze; 0 from a round reset (TeamWon,
// StartClanMatch, GoodToGo); 3 Allies / 4 Axis / 5 draw from a round result
// (CScoreEvent::Use, TimerExpired). Every non-1 is a freeze and pauses DODX stats.
public evt_RoundState() {
    new roundState = read_data(1);
    log_ktp("event=ROUNDSTATE state=%d match_live=%d round_live=%d awaiting=%d since_arm=%.1f",
            roundState, g_matchLive ? 1 : 0, g_roundLive ? 1 : 0, g_awaitingRoundLive ? 1 : 0,
            g_awaitingRoundLive ? get_gametime() - g_roundLiveArmedAt : -1.0);

    // Warmup rounds keep winning and resetting through the countdown, so only a 0 once it
    // has run out is the clan restart, and the 1 after it is go-live. A reset that beats the
    // arm (a timer under a second) leaves go-live to the fallback, inside the round's freeze.
    if (g_awaitingRoundLive) {
        if (roundState != 1) {
            if (!g_roundResetSeen) {
                new Float:sinceArm = get_gametime() - g_roundLiveArmedAt;
                if (roundState != 0 || sinceArm < ktp_clan_timer_secs() - CLAN_RESET_EARLY_SECS) {
                    log_ktp("event=ROUNDLIVE_RESET_IGNORED reason=warmup_round state=%d since_arm=%.1f match_id=%s",
                            roundState, sinceArm, g_delayedMatchId);
                    return PLUGIN_CONTINUE;
                }
                g_roundResetSeen = true;
                ktp_arm_roundlive_fallback(ROUNDLIVE_AFTER_RESET_SECS);
                log_ktp("event=ROUNDLIVE_RESET_SEEN state=%d since_arm=%.1f match_id=%s",
                        roundState, sinceArm, g_delayedMatchId);
            }
            return PLUGIN_CONTINUE;
        }
        if (!g_roundResetSeen) {
            log_ktp("event=ROUND_LIVE_IGNORED reason=before_clan_restart match_id=%s", g_delayedMatchId);
            return PLUGIN_CONTINUE;
        }
    }

    if (roundState == 1) {
        remove_task(g_taskRoundFreezeWatchdogId);
        // Round going live
        if (!g_roundLive && g_matchLive) {
            g_roundLive = true;
            #if defined HAS_DODX
            // Initial activation is handled below while g_awaitingRoundLive is
            // still true. Later round resumes must never reset live stats.
            if (g_hasDodxStatsNatives && !g_awaitingRoundLive) {
                dodx_set_stats_paused(0);
            }
            #endif
            ktp_log_round_live();
            log_ktp("event=ROUND_LIVE match_id=%s", g_matchId);
        }

        // Gate: if awaiting round-live for match start, fire deferred context now
        if (g_awaitingRoundLive) {
            remove_task(g_taskRoundLiveTimeoutId);
            task_roundlive_match_context();
            g_awaitingRoundLive = false;
        }
    } else {
        // Round frozen (post-capture or pre-round)
        if (g_roundLive && g_matchLive) {
            g_roundLive = false;
            #if defined HAS_DODX
            if (g_hasDodxStatsNatives) {
                dodx_set_stats_paused(1);
            }
            #endif
            log_message("KTP_ROUND_FREEZE (matchid ^"%s^")", g_matchId);
            log_ktp("event=ROUND_FREEZE match_id=%s state=%d", g_matchId, roundState);
            // A freeze whose RoundState=1 never comes must not pause the rest of the half.
            remove_task(g_taskRoundFreezeWatchdogId);
            set_task(ROUND_FREEZE_WATCHDOG_SECS, "task_round_freeze_watchdog", g_taskRoundFreezeWatchdogId);
        }
    }
    return PLUGIN_CONTINUE;
}

public task_round_freeze_watchdog() {
    if (g_roundLive || !g_matchLive || g_awaitingRoundLive) return;
    ktp_clear_round_freeze();
    // HLStatsX saw the freeze, and g_roundLive now swallows the late RoundState=1.
    ktp_log_round_live();
    log_ktp("event=ROUND_FREEZE_WATCHDOG match_id=%s after=%.0fs", g_matchId, ROUND_FREEZE_WATCHDOG_SECS);
}

stock ktp_log_round_live() {
    log_message("KTP_ROUND_LIVE (matchid ^"%s^")", g_matchId);
}

// Ends a round-freeze stats pause. Every match teardown routes through here via
// ktp_match_teardown_notify, so no exit can leave a freeze pause behind. It tells
// HLStatsX nothing: KTP_MATCH_END / KTP_HALF_END drop the daemon's round state anyway.
stock ktp_clear_round_freeze() {
    remove_task(g_taskRoundFreezeWatchdogId);
    g_roundLive = true;
    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) dodx_set_stats_paused(0);
    #endif
}

// One authoritative initial-activation boundary for both RoundState=1 and its
// timeout fallback. Test mode silently discards any accumulator that completed
// after the deferred reset, installs the replacement match context, re-baselines
// score persistence, and only then resumes native collection. Ordinary later
// round resumes do not call this helper and therefore never reset live stats.
stock ktp_activate_initial_roundlive_stats() {
    #if defined HAS_DODX
    if (!g_hasDodxStatsNatives) return;

    #if defined KTP_TEST_MODE
    if (g_testMatchActive && g_awaitingRoundLive) {
        ktp_reset_test_native_state("activation");
    }
    #endif

    ktp_set_match_context(g_delayedMatchId);
    log_ktp("event=MATCH_ID_SET_ROUNDLIVE match_id=%s", g_delayedMatchId);

    // Raise the stats plugin's shot diagnostics here, not in
    // task_delayed_set_match_id: that task is defined and its id is removed in
    // three places, but nothing ever schedules it, so it is dead code. This is
    // the authoritative activation boundary its own comment describes.
    ktp_apply_shot_detail(true);

    // Pin pdata deaths + the dodx observed counter to 0 for everyone at
    // the go-live instant. dodx_reset_all_stats zeroes the observed
    // counters a full clan countdown before the restart executes, so death
    // events in that window (and warmup deaths the restart leaves in
    // pdata) skew the SAVE validation gate for the whole match.
    // dodx_set_user_deaths re-baselines both sides atomically.
    new ids[32], num, fails;
    get_match_participants(ids, num);
    for (new i = 0; i < num; i++) {
        // Returns 0 on missing edict/pdata — a failed write leaves that
        // player's counters stale (the SAVE gate later refuses, safe).
        if (!dodx_set_user_deaths(ids[i], 0)) fails++;
    }
    log_ktp("event=SCORE_PERSIST_BASELINE players=%d fails=%d match_id=%s", num, fails, g_delayedMatchId);

    dodx_set_stats_paused(0);
    #endif
}

// Fires when round goes live after match start — sets match context in DODX and logs KTP_MATCH_START
public task_roundlive_match_context() {
    if (!g_matchLive) return;

    // Refuse to announce a half with no match id rather than logging an empty one.
    // hlstats' getProperties parses (matchid "") by slurping past the empty quote
    // pair to the NEXT one, so an empty id does not read as absent -- it becomes the
    // literal `") (map "dod_foo`, which then presents as a real match. Philly
    // 2026-08-02 spread exactly that across 13 tables / 721 rows. Loud, because a
    // half running unattributed is worse than a half that refuses to start clean.
    if (!g_delayedMatchId[0]) {
        log_ktp("event=MATCH_START_REFUSED reason='empty_match_id' map=%s half=%s",
                g_delayedMap, g_delayedHalf);
        return;
    }

    // One-shot guard: prevent rapid-fire if engine reentrancy causes multiple task fires
    if (g_matchStartLogFired) return;
    g_matchStartLogFired = true;

    // Read before activation: the go-live snapshot is stamped after this, so the
    // half's start can never land a second later than its own first events.
    new startEpoch = get_systime();

    ktp_activate_initial_roundlive_stats();

    // Log KTP_MATCH_START for HLStatsX (fires on round-live instead of fixed timer)
    log_message("KTP_MATCH_START (matchid ^"%s^") (map ^"%s^") (half ^"%s^") (type ^"%d^") (event_epoch ^"%d^")",
        g_delayedMatchId, g_delayedMap, g_delayedHalf, _:g_matchType, startEpoch);
    log_ktp("event=ROUNDLIVE_MATCH_START_LOG matchid=%s map=%s half=%s type=%d",
        g_delayedMatchId, g_delayedMap, g_delayedHalf, _:g_matchType);
}

// Fallback go-live: RoundState=1 cancels this; it fires only if that signal never arrives.
public task_roundlive_timeout() {
    if (!g_awaitingRoundLive) return;

    log_amx("[KTP] WARNING: no RoundState=1 by the end of the clan countdown, going live anyway");
    log_ktp("event=ROUNDLIVE_TIMEOUT match_id=%s", g_delayedMatchId);

    g_roundLive = true;  // Assume live to avoid permanent pause
    task_roundlive_match_context();
    g_awaitingRoundLive = false;
}

stock announce_all(const fmt[], any:...) {
    new msg[192];
    vformat(msg, charsmax(msg), fmt, 2);
    client_print(0, print_chat, "[KTP] %s", msg);
}

// Print tie-aftermath recovery hint naming the OT command (and password
// requirement) for the current match type. No-op for match types that
// don't have an OT recovery path (scrim, 12man, OT-already-running).
//
// Closes the silent-rejection gap from CHI2 2026-04-26 (Issue 2): players
// retyping `.ktpot pwd` from memory don't always know the exact syntax,
// and a typo (`.kpt`, `.ktpot ` with trailing space) gets no feedback at
// all. Surfacing the recovery command at tie-end means players don't
// have to guess.
stock announce_tie_recovery_hint() {
    switch (g_matchType) {
        case MATCH_TYPE_COMPETITIVE: {
            client_print(0, print_chat, "[KTP] Match tied. Type .ktpOT <password> to start KTP overtime.");
            client_print(0, print_chat, "[KTP] Contact a KTP admin if you don't have the password.");
        }
        case MATCH_TYPE_DRAFT: {
            client_print(0, print_chat, "[KTP] Match tied. Type .draftOT to start draft overtime (no password).");
        }
    }
}

// Minutes for one OT half. Deliberately NOT cached in ktp_sync_config_from_cvars():
// the value is consumed straight into mp_timelimit at the point of read, so unlike
// the tech budget there is no seeded copy that a map config can leave stale — and so
// no re-seed guard is needed here. Out-of-range falls back rather than propagating.
// Set this at server-config level only: the go-live announce reads it BEFORE
// exec_map_config() and the clock reads it after, so a map config setting it would
// make the chat line and the actual clock disagree. §1.10 is one league-wide value.
stock ktp_ot_timelimit_mins() {
    new mins = g_cvarOtTimelimit ? get_pcvar_num(g_cvarOtTimelimit) : OT_TIMELIMIT_DEFAULT;
    if (mins < OT_TIMELIMIT_MIN || mins > OT_TIMELIMIT_MAX) {
        log_ktp("event=OT_TIMELIMIT_INVALID value=%d using=%d", mins, OT_TIMELIMIT_DEFAULT);
        return OT_TIMELIMIT_DEFAULT;
    }
    return mins;
}

stock ktp_sync_config_from_cvars() {
    if (g_cvarCountdown)         { new v2 = get_pcvar_num(g_cvarCountdown);         if (v2 > 0) g_countdownSeconds = v2; }
    if (g_cvarPrePauseSec)       { new v3 = get_pcvar_num(g_cvarPrePauseSec);       if (v3 > 0) g_prePauseSeconds   = v3; }
    if (g_cvarPreMatchPauseSec)  { new v4 = get_pcvar_num(g_cvarPreMatchPauseSec);  if (v4 > 0) g_preMatchPauseSeconds = v4; }  // OPTIMIZED: Cache pre-match pause (Phase 5)
    if (g_cvarTechBudgetSec)     { new v5 = get_pcvar_num(g_cvarTechBudgetSec);     if (v5 > 0) g_techBudgetSecs    = v5; }
    if (g_cvarPauseDuration)     { new v9 = get_pcvar_num(g_cvarPauseDuration);     if (v9 > 0) g_pauseDurationSec = v9; }  // OPTIMIZED: Cache pause duration (Phase 5)

    // OPTIMIZED: Cache pause extension/limit cvars (Phase 2 optimization)
    if (g_cvarPauseExtension)    { new v6 = get_pcvar_num(g_cvarPauseExtension);    if (v6 > 0) g_pauseExtensionSec = v6; }
    if (g_cvarMaxExtensions)     { new v7 = get_pcvar_num(g_cvarMaxExtensions);     if (v7 >= 0) g_pauseMaxExtensions = v7; }

    // OPTIMIZED: Cache server hostname (Phase 2 optimization)
    get_cvar_string("hostname", g_serverHostname, charsmax(g_serverHostname));

    // Cache base hostname (strip any match state suffixes for use in match ID and dynamic updates)
    extract_base_hostname(g_serverHostname, g_baseHostname, charsmax(g_baseHostname));
    log_ktp("event=HOSTNAME_CACHED full='%s' base='%s'", g_serverHostname, g_baseHostname);

    // Cache reminder intervals
    if (g_cvarUnreadyReminderSec) {
        new v = get_pcvar_num(g_cvarUnreadyReminderSec);
        if (v >= 5 && v <= 300) g_unreadyReminderSecs = float(v);
    }
    if (g_cvarUnpauseReminderSec) {
        new v = get_pcvar_num(g_cvarUnpauseReminderSec);
        if (v >= 5 && v <= 120) g_unpauseReminderSecs = float(v);
    }
}

stock team_str(id, out[], len) {
    new tid = get_user_team(id);  // Just get ID, no name needed
    switch (tid) {
        case 1: copy(out, len, g_teamName[1]);
        case 2: copy(out, len, g_teamName[2]);
        case 3: copy(out, len, "Spec");
        default: copy(out, len, "Unknown");
    }
}

stock team_name_from_id(teamId, out[], len) {
    switch (teamId) {
        case 1: copy(out, len, g_teamName[1]);
        case 2: copy(out, len, g_teamName[2]);
        default: copy(out, len, "Unknown");
    }
}

// Set custom team name (called via /setteam command or config)
// Also updates team identity vars since names are set before match starts
// Team names come straight from player input (.setallies/.setaxis) and get
// written to localinfo (LOCALINFO_TEAMNAME1/2) to survive the half's map change.
// Sanitize on the way in, like captain and roster names already are: a '"' or
// backslash makes Info_SetValueForStarKey reject the write SILENTLY — the engine
// keeps the previous value, nothing checks the read-back, and the team name shown
// on the scoreboard, in Discord and in the logs diverges after the next map load.
stock set_team_name(teamId, const name[]) {
    if (teamId >= 1 && teamId <= 2 && name[0]) {
        new safe[64];
        sanitize_name_for_localinfo(name, safe, charsmax(safe));
        if (!safe[0]) return false;   // input was entirely delimiters/rejects

        copy(g_teamName[teamId], charsmax(g_teamName[]), safe);
        // Also update team identity (team names are set in pre-match, so side = identity)
        if (teamId == 1) {
            copy(g_team1Name, charsmax(g_team1Name), safe);
        } else {
            copy(g_team2Name, charsmax(g_team2Name), safe);
        }
        return true;
    }
    return false;
}

// Reset team names to defaults
stock reset_team_names() {
    copy(g_teamName[1], charsmax(g_teamName[]), "Allies");
    copy(g_teamName[2], charsmax(g_teamName[]), "Axis");
    copy(g_team1Name, charsmax(g_team1Name), "Allies");
    copy(g_team2Name, charsmax(g_team2Name), "Axis");
}

// Prompt all players on a team to set their team name (if still default)
stock prompt_team_to_set_name(teamId) {
    // Only show team name prompt for competitive (.ktp) and draft matches
    if (g_matchType != MATCH_TYPE_COMPETITIVE && g_matchType != MATCH_TYPE_DRAFT)
        return;

    new defaultName[8], cmd[12];
    if (teamId == 1) {
        copy(defaultName, charsmax(defaultName), "Allies");
        copy(cmd, charsmax(cmd), ".setallies");
    } else if (teamId == 2) {
        copy(defaultName, charsmax(defaultName), "Axis");
        copy(cmd, charsmax(cmd), ".setaxis");
    } else {
        return;
    }

    // Only prompt if team name is still default
    if (!equal(g_teamName[teamId], defaultName))
        return;

    // Send prompt to all players on this team
    for (new i = 1; i <= MaxClients; i++) {
        if (is_user_connected(i) && !is_user_bot(i) && get_user_team(i) == teamId) {
            client_print(i, print_chat, "[KTP] Set your team name: %s <name>", cmd);
        }
    }
}

stock get_identity(id, name[], nameLen, authid[], authLen, ip[], ipLen, team[], teamLen) {
    if (is_user_connected(id)) {
        get_user_name(id, name, nameLen);
        if (!get_user_authid(id, authid, authLen)) authid[0] = EOS;
        get_user_ip(id, ip, ipLen, 1);
        team_str(id, team, teamLen);
    } else {
        copy(name, nameLen, "server");
        authid[0] = EOS;
        ip[0] = EOS;
        copy(team, teamLen, "Unknown");
    }
}

// Compose "Name[STEAMID]" (or "Name[NA]" if no authid). Safe for any player index.
stock get_who_str(id, out[], len) {
    if (!is_user_connected(id)) {
        formatex(out, len, "server");
        return;
    }

    new name[32], sid[44];
    get_user_name(id, name, charsmax(name));
    if (!get_user_authid(id, sid, charsmax(sid)) || !sid[0]) {
        copy(sid, charsmax(sid), "NA");
    }

    formatex(out, len, "%s[%s]", name, sid);
}

// Get current player name dynamically - returns current name if connected, cached name otherwise
// This prevents stale names when players change their name mid-match
stock get_dynamic_name(playerId, const cachedName[], out[], maxlen) {
    if (playerId > 0 && playerId <= MAX_PLAYERS && is_user_connected(playerId)) {
        get_user_name(playerId, out, maxlen);
    } else if (cachedName[0]) {
        copy(out, maxlen, cachedName);
    } else {
        copy(out, maxlen, "Unknown");
    }
}

// Render a cached "Name[authid]" who-string (from get_who_str) with the player's
// CURRENT name, so a rename mid-confirm doesn't show stale in the pre-start HUD.
// Keyed on the embedded authid, not a slot, so slot reuse can't mis-resolve it;
// falls back to the cached string unchanged once that player has left.
stock resolve_who_live(const cachedWho[], out[], maxlen) {
    new open = -1, close = -1;
    for (new i = 0; cachedWho[i]; i++) {
        if (cachedWho[i] == '[') open = i;        // last '[' ...
        else if (cachedWho[i] == ']') close = i;  // ... and last ']' bound the authid
    }
    if (open >= 0 && close > open + 1) {
        new authid[44], want = close - open - 1;
        if (want > charsmax(authid)) want = charsmax(authid);
        copy(authid, want, cachedWho[open + 1]);

        // "NA" = authid was unresolved at confirm time; don't match it against
        // another player whose authid is also unresolved. Keep the cached string.
        if (equal(authid, "NA")) { copy(out, maxlen, cachedWho); return; }

        new players[32], num, curAuth[44];
        get_players(players, num);
        for (new i = 0; i < num; i++) {
            get_user_authid(players[i], curAuth, charsmax(curAuth));
            if (equal(curAuth, authid)) {
                new liveName[32];
                get_user_name(players[i], liveName, charsmax(liveName));
                formatex(out, maxlen, "%s[%s]", liveName, authid);
                return;
            }
        }
    }
    copy(out, maxlen, cachedWho);
}

stock strtolower_inplace(s[]) {
    for (new i = 0; s[i]; i++) if (s[i] >= 'A' && s[i] <= 'Z') s[i] += 32;
}

stock strip_bsp_suffix(s[]) {
    new n = strlen(s);
    if (n >= 4 && tolower(s[n-4])=='.' && tolower(s[n-3])=='b' && tolower(s[n-2])=='s' && tolower(s[n-1])=='p') {
        s[n-4] = EOS;
    }
    trim(s);
}


// OPTIMIZED: Changed to use caller-provided buffer to prevent buffer overwrite
// when function is called multiple times in same formatex()
stock fmt_seconds(sec, buf[], len) {
    if (sec < 60) formatex(buf, len, "%ds", sec);
    else formatex(buf, len, "%dm%02ds", sec / 60, sec % 60);
}

// OPTIMIZED: Helper to calculate total pause duration with extensions (Phase 5)
stock get_total_pause_duration() {
    return g_pauseDurationSec + (g_pauseExtensions * g_pauseExtensionSec);
}

// LAN event mode (ktp_lan_mode). Read live at every decision point — not cached —
// so an rcon flip changes behavior immediately, including mid-pause.
stock bool:is_lan_mode() {
    return bool:(g_cvarLanMode && get_pcvar_num(g_cvarLanMode) != 0);
}

// Clear the per-pause session state and timers. Central exit for the non-live
// pause paths (go-live, non-live .resume, prestart cancel); countdown_tick /
// OnPausedHUDUpdate / forcereset keep their historical inline copies.
stock clear_pause_session_state() {
    g_pauseOwnerTeam = 0;
    g_pauseStartTime = 0;
    g_unpauseRequested = false;
    g_unpauseConfirmedOther = false;
    g_isTechPause = false;
    g_techPauseStartTime = 0;
    g_techPauseFrozenTime = 0;
    g_disconnectedPlayerName[0] = EOS;
    g_disconnectedPlayerTeam = 0;
    g_disconnectedPlayerSteamId[0] = EOS;
    g_disconnectCountdown = 0;
    remove_task(g_taskDisconnectCountdownId);
    g_autoConfirmLeft = 0;
    g_countdownActive = false;
    g_countdownLeft = 0;
    // A pre-pause countdown still in flight would fire execute_pause AFTER this
    // clear — and with g_isTechPause freshly false it would grant a full
    // tactical-duration pause on whatever state comes next.
    g_prePauseCountdown = false;
    g_prePauseLeft = 0;
    remove_task(g_taskPrePauseId);
    remove_task(g_taskCountdownId);
    remove_task(g_taskAutoConfirmId);
}

// ---------- Localinfo State Helpers (consolidated format) ----------

// Format consolidated state: "pauseA,pauseX,techA,techX"
stock format_state(buf[], maxlen, pauseA, pauseX, techA, techX) {
    formatex(buf, maxlen, "%d,%d,%d,%d", pauseA, pauseX, techA, techX);
}

// Parse consolidated state: "pauseA,pauseX,techA,techX"
stock parse_state(const buf[], &pauseA, &pauseX, &techA, &techX) {
    pauseA = 0; pauseX = 0; techA = 0; techX = 0;
    if (!buf[0]) return;

    new parts[4][12];
    new count = explode_string(buf, ",", parts, 4, 11);
    if (count >= 1) pauseA = str_to_num(parts[0]);
    if (count >= 2) pauseX = str_to_num(parts[1]);
    if (count >= 3) techA  = str_to_num(parts[2]);
    if (count >= 4) techX  = str_to_num(parts[3]);
}

// Format score pair: "score1,score2"
stock format_scores(buf[], maxlen, score1, score2) {
    formatex(buf, maxlen, "%d,%d", score1, score2);
}

// Parse score pair: "score1,score2"
stock parse_scores(const buf[], &score1, &score2) {
    score1 = 0; score2 = 0;
    if (!buf[0]) return;

    new parts[2][12];
    new count = explode_string(buf, ",", parts, 2, 11);
    if (count >= 1) score1 = str_to_num(parts[0]);
    if (count >= 2) score2 = str_to_num(parts[1]);
}

// Format OT state: "techA,techX,side"
stock format_ot_state(buf[], maxlen, techA, techX, side) {
    formatex(buf, maxlen, "%d,%d,%d", techA, techX, side);
}

// Parse OT state: "techA,techX,side"
// Returns the field count so a caller can tell "never written" from "written as
// zero" -- "0,0,<side>" is what a fully-spent OT budget serializes to, and
// re-seeding on that would refill it.
stock parse_ot_state(const buf[], &techA, &techX, &side) {
    techA = 0; techX = 0; side = 1;
    if (!buf[0]) return 0;

    new parts[3][12];
    new count = explode_string(buf, ",", parts, 3, 11);
    if (count >= 1) techA = str_to_num(parts[0]);
    if (count >= 2) techX = str_to_num(parts[1]);
    if (count >= 3) side  = str_to_num(parts[2]);
    return count;
}

// Parse OT scores string into array, returns number of rounds
// scores[round][1] = team1 score, scores[round][2] = team2 score (1-indexed rounds)
stock parse_ot_scores(const buf[], scores[][3], maxrounds) {
    if (!buf[0]) return 0;

    new rounds[32][16];
    new numRounds = explode_string(buf, "|", rounds, maxrounds, 15);

    for (new r = 0; r < numRounds && r < maxrounds; r++) {
        new t1 = 0, t2 = 0;
        parse_scores(rounds[r], t1, t2);
        scores[r + 1][1] = t1;  // 1-indexed
        scores[r + 1][2] = t2;
    }
    return numRounds;
}

// ---------- End Localinfo State Helpers ----------

// ---------- Dynamic Hostname System ----------
// Base hostname is cached at plugin init, match state is appended dynamically

// Extract base hostname by stripping match state suffixes
// Input: "KTP - Atlanta 1 - KTP - LIVE - 1ST HALF" -> Output: "KTP - Atlanta 1"
stock extract_base_hostname(const input[], output[], maxlen) {
    copy(output, maxlen, input);

    // Match state patterns to strip (order matters - check longer patterns first)
    static const patterns[][] = {
        " - KTP OT - LIVE - OT",      // OT rounds (partial, will match OT1, OT2, etc.)
        " - KTP OT - PENDING",        // fresh explicit-OT sits in PENDING before round 1
        " - KTP OT - PAUSED",         // full match needed: the generic " - PAUSED" tail
                                      // would strip mid-string and leave " - KTP OT"
        " - KTP - LIVE - 1ST HALF",
        " - KTP - LIVE - 2ND HALF",
        " - KTP - PAUSED",
        " - KTP - PENDING",
        " - 12MAN - LIVE - 1ST HALF",
        " - 12MAN - LIVE - 2ND HALF",
        " - 12MAN - PAUSED",
        " - 12MAN - PENDING",
        " - SCRIM - LIVE - 1ST HALF",
        " - SCRIM - LIVE - 2ND HALF",
        " - SCRIM - PAUSED",
        " - SCRIM - PENDING",
        " - DRAFT - LIVE - 1ST HALF",
        " - DRAFT - LIVE - 2ND HALF",
        " - DRAFT - PAUSED",
        " - DRAFT - PENDING",
        " - DRAFT OT - LIVE - OT",
        " - DRAFT OT - PENDING",
        " - DRAFT OT - PAUSED",
        " - MATCH - LIVE",            // default typeStr fallback ("MATCH")
        " - MATCH - PENDING",
        " - MATCH - PAUSED",
        " - KTP Match In Progress",   // Legacy format
        " - Match in Progress",
        " - LIVE",
        " - PAUSED",
        " - PENDING",
        " - PRE-MATCH",
        " - WARMUP",
        " - PRACTICE"
    };

    for (new i = 0; i < sizeof(patterns); i++) {
        new pos = containi(output, patterns[i]);
        if (pos != -1) {
            output[pos] = EOS;
            break;  // Only strip first match
        }
    }

    // Trim trailing spaces
    new len = strlen(output);
    while (len > 0 && output[len - 1] == ' ') {
        output[--len] = EOS;
    }
}

// Update server hostname with current match state
// Called at: match start, half change, pause, unpause, OT, match end
stock update_server_hostname() {
    new hostname[128];

    // If no match active, reset to base hostname
    if (!g_matchLive && !g_matchPending && !g_preStartPending) {
        copy(hostname, charsmax(hostname), g_baseHostname);
    } else {
        // Build match type string
        new typeStr[16];
        switch (g_matchType) {
            case MATCH_TYPE_COMPETITIVE: copy(typeStr, charsmax(typeStr), "KTP");
            case MATCH_TYPE_SCRIM:       copy(typeStr, charsmax(typeStr), "SCRIM");
            case MATCH_TYPE_12MAN:       copy(typeStr, charsmax(typeStr), "12MAN");
            case MATCH_TYPE_DRAFT:       copy(typeStr, charsmax(typeStr), "DRAFT");
            case MATCH_TYPE_KTP_OT:      copy(typeStr, charsmax(typeStr), "KTP OT");
            case MATCH_TYPE_DRAFT_OT:    copy(typeStr, charsmax(typeStr), "DRAFT OT");
            default:                     copy(typeStr, charsmax(typeStr), "MATCH");
        }

        // Build state string
        new stateStr[32];
        if (g_matchPending || g_preStartPending) {
            copy(stateStr, charsmax(stateStr), "PENDING");
        } else if (g_isPaused) {
            copy(stateStr, charsmax(stateStr), "PAUSED");
        } else if (g_inOvertime) {
            formatex(stateStr, charsmax(stateStr), "LIVE - OT%d", g_otRound);
        } else if (g_currentHalf == 1) {
            copy(stateStr, charsmax(stateStr), "LIVE - 1ST HALF");
        } else if (g_currentHalf == 2) {
            copy(stateStr, charsmax(stateStr), "LIVE - 2ND HALF");
        } else {
            copy(stateStr, charsmax(stateStr), "LIVE");
        }

        formatex(hostname, charsmax(hostname), "%s - %s - %s", g_baseHostname, typeStr, stateStr);
    }

    // A cvar write, not server_cmd + server_exec: this runs inside the changelevel
    // hooks, and server_exec would run whatever else is queued in the same frame.
    set_cvar_string("hostname", hostname);
    log_ktp("event=HOSTNAME_UPDATE hostname='%s'", hostname);
}

// Generate short hostname code for match ID (e.g., "KTP - Atlanta 1" → "ATL1")
// Falls back to first 8 alphanumeric chars if pattern not recognized
stock get_short_hostname_code(output[], maxlen) {
    new cityCode[4];
    new serverNum[4] = "";

    // Extract server number from end of hostname (e.g., "KTP - Atlanta 1" → "1")
    // Scans backward to find the last group of consecutive digits
    new len = strlen(g_baseHostname);
    new numStart = -1, numEnd = -1;
    for (new i = len - 1; i >= 0; i--) {
        if (g_baseHostname[i] >= '0' && g_baseHostname[i] <= '9') {
            if (numEnd == -1) numEnd = i;
            numStart = i;
        } else if (numStart != -1) {
            break;
        }
    }
    if (numStart != -1 && numEnd != -1) {
        // Copy only the digit characters (not trailing non-digit chars)
        new numLen = numEnd - numStart + 1;
        if (numLen > charsmax(serverNum)) numLen = charsmax(serverNum);
        for (new j = 0; j < numLen; j++) {
            serverNum[j] = g_baseHostname[numStart + j];
        }
        serverNum[numLen] = EOS;
    }

    // Map city names to codes
    if (containi(g_baseHostname, "Atlanta") != -1) {
        copy(cityCode, charsmax(cityCode), "ATL");
    } else if (containi(g_baseHostname, "Dallas") != -1) {
        copy(cityCode, charsmax(cityCode), "DAL");
    } else if (containi(g_baseHostname, "Chicago") != -1) {
        copy(cityCode, charsmax(cityCode), "CHI");
    } else if (containi(g_baseHostname, "Denver") != -1) {
        copy(cityCode, charsmax(cityCode), "DEN");
    } else if (containi(g_baseHostname, "New York") != -1) {
        copy(cityCode, charsmax(cityCode), "NY");
    } else if (containi(g_baseHostname, "Seattle") != -1) {
        copy(cityCode, charsmax(cityCode), "SEA");
    } else if (containi(g_baseHostname, "Miami") != -1) {
        copy(cityCode, charsmax(cityCode), "MIA");
    } else if (containi(g_baseHostname, "Phoenix") != -1) {
        copy(cityCode, charsmax(cityCode), "PHX");
    } else if (containi(g_baseHostname, "Boston") != -1) {
        copy(cityCode, charsmax(cityCode), "BOS");
    } else {
        // Fallback: use first 3 uppercase letters from hostname
        new outPos = 0;
        for (new i = 0; i < len && outPos < 3; i++) {
            new ch = g_baseHostname[i];
            if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')) {
                cityCode[outPos++] = (ch >= 'a') ? (ch - 32) : ch; // uppercase
            }
        }
        cityCode[outPos] = EOS;
    }

    // Combine city code + server number
    if (serverNum[0]) {
        formatex(output, maxlen, "%s%s", cityCode, serverNum);
    } else {
        copy(output, maxlen, cityCode);
    }
}

// Generate unique match ID
// Standard format: {timestamp}-{shortHostname} (e.g., "1768174986-ATL1")
// 1.3 Community format: 1.3-{queueId}-{shortHostname} (e.g., "1.3-5031-ATL2")
// NOTE: Map is NOT included - HLTV appends it when recording
// Called at first half start; same matchID persists for second half
stock generate_match_id() {
#if defined KTP_TEST_MODE
    if (g_testMatchActive) {
        formatex(g_matchId, charsmax(g_matchId), "%d-TEST", get_systime());
        log_ktp("event=MATCH_ID_GENERATED match_id=%s type=testmatch", g_matchId);
        return;
    }
#endif

    // Re-fetch hostname to avoid timing issues where plugin loads before dodserver.cfg
    // This ensures hostname is current even if it wasn't set during plugin_cfg()
    get_cvar_string("hostname", g_serverHostname, charsmax(g_serverHostname));
    extract_base_hostname(g_serverHostname, g_baseHostname, charsmax(g_baseHostname));
    log_ktp("event=HOSTNAME_REFRESHED full='%s' base='%s'", g_serverHostname, g_baseHostname);

    new shortHostname[8];
    get_short_hostname_code(shortHostname, charsmax(shortHostname));

    if (g_is13CommunityMatch && g_13QueueId[0]) {
        // 1.3 Community format - use queue ID instead of timestamp
        formatex(g_matchId, charsmax(g_matchId), "1.3-%s-%s", g_13QueueId, shortHostname);
        log_ktp("event=MATCH_ID_GENERATED match_id=%s type=13community queue_id=%s hostname=%s", g_matchId, g_13QueueId, shortHostname);
    } else {
        // Standard format with timestamp
        new timestamp = get_systime();
        formatex(g_matchId, charsmax(g_matchId), "%d-%s", timestamp, shortHostname);
        log_ktp("event=MATCH_ID_GENERATED match_id=%s type=standard hostname=%s", g_matchId, shortHostname);
    }
}

// Clear match ID and 1.3 Community state (called when match ends or is cancelled)
stock clear_match_id() {
    g_matchId[0] = EOS;

    // Match identity is gone, so an unconfirmed announce for it can never be
    // resolved — drop the budget here rather than at each teardown exit, since
    // every one of them routes through this.
#if defined HAS_CURL
    ac_announce_state_reset();
#endif

    // Reset 1.3 Community state
    g_is13CommunityMatch = false;
    g_13QueueId[0] = EOS;
    g_13QueueIdFirst[0] = EOS;
    g_13InputState = 0;
    g_13CaptainId = 0;
}

stock get_full_identity(id, name[], nameLen, sid[], sidLen, ip[], ipLen, team[], teamLen, map[], mapLen) {
    get_identity(id, name, nameLen, sid, sidLen, ip, ipLen, team, teamLen);
    copy(map, mapLen, g_currentMap);  // OPTIMIZED: Use cached map name instead of get_mapname()
}

stock show_pause_hud_message(const pauseType[]) {
    if (!g_isPaused) return;

    // Get dynamic pause initiator name (updates if player changes name)
    new pausedByName[32];
    get_dynamic_name(g_lastPauseById, g_lastPauseBy, pausedByName, charsmax(pausedByName));

    // Calculate elapsed and remaining time
    // If tech pause budget is frozen (owner did /resume), use frozen time
    new elapsed;
    if (g_isTechPause && g_techPauseFrozenTime > 0) {
        // Budget frozen - show frozen elapsed time
        elapsed = g_techPauseFrozenTime - g_techPauseStartTime;
    } else {
        elapsed = get_systime() - g_pauseStartTime;
    }

    // Cache CVAR values (static so they persist across calls, only lookup once per pause)
    static cachedExtSec = 0, cachedMaxExt = 0, lastPauseSeq = -1;
    if (lastPauseSeq != g_pauseSequence) {
        // New pause started, refresh cached values
        cachedExtSec = g_pauseExtensionSec;
        if (cachedExtSec <= 0) cachedExtSec = 120;
        cachedMaxExt = g_pauseMaxExtensions;
        lastPauseSeq = g_pauseSequence;
    }

    new totalDuration = g_pauseDurationSec + (g_pauseExtensions * cachedExtSec);
    new remaining = totalDuration - elapsed;
    if (remaining < 0) remaining = 0;

    new elapsedMin = elapsed / 60;
    new elapsedSec = elapsed % 60;

    // LAN mode: an expiring MM:SS would be a lie (expiry is gated off)
    new remainStr[20];
    if (g_isTechPause && is_lan_mode()) {
        copy(remainStr, charsmax(remainStr), "NO LIMIT (LAN)");
    } else {
        formatex(remainStr, charsmax(remainStr), "%d:%02d", remaining / 60, remaining % 60);
    }

    // Build status line based on current state
    new statusLine[128];
    if (g_autoConfirmLeft > 0) {
        // Waiting for other team to confirmunpause
        new otherTeam = (g_pauseOwnerTeam == 1) ? 2 : 1;
        new otherTeamName[32];
        team_name_from_id(otherTeam, otherTeamName, charsmax(otherTeamName));
        formatex(statusLine, charsmax(statusLine), "  Waiting: %s (%ds to auto-confirm)", otherTeamName, g_autoConfirmLeft);
    } else if (g_unpauseRequested && !g_unpauseConfirmedOther) {
        formatex(statusLine, charsmax(statusLine), "  .go to resume");
    } else if (!g_unpauseRequested) {
        // Only advertise .ext when extensions are actually enabled
        // (ktp_pause_max_extensions defaults to 0 = disabled)
        if (cachedMaxExt > 0) {
            formatex(statusLine, charsmax(statusLine), "  .resume  |  .go  |  .ext");
        } else {
            formatex(statusLine, charsmax(statusLine), "  .resume  |  .go");
        }
    } else {
        formatex(statusLine, charsmax(statusLine), "  Resuming...");
    }

    // Show FROZEN indicator if budget is locked
    new frozenIndicator[16] = "";
    if (g_isTechPause && g_techPauseFrozenTime > 0) {
        copy(frozenIndicator, charsmax(frozenIndicator), " [LOCKED]");
    }

    // RIGHT side to avoid overlap with AMXX menus (admin .kick menu, etc.) which
    // display on the left during pauses. DoD's centered "Paused" text is
    // suppressed by ktp_silent_pause=1 (set in execute_pause), so center is no
    // longer competing for that space — but we don't use center here anyway
    // because it overlaps with score/timer in widescreen layouts.
    //
    // x=0.55 starts right of center; longest lines (~42 chars after leading-
    // space trim) extend to roughly 0.95-1.0. Very long player names in the
    // "By:" line may clip near the right edge — acceptable trade-off for
    // having the kick menu readable. Leading spaces on each line (formerly 2
    // chars at x=0.01) removed since they no longer serve as left-edge margin.
    set_hudmessage(255, 255, 255, 0.55, 0.25, 0, 0.0, 0.6, 0.0, 0.0, -1);
    ClearSyncHud(0, g_hudSync);
    // "Pauses Left" was dropped: pause-count budgets were retired when .tech
    // became the only pause type (time budget, not counts) — the stat was
    // rendering meaningless numbers.
    ShowSyncHudMsg(0, g_hudSync,
        "== GAME PAUSED ==^nType: %s^nBy: %s^n^nElapsed: %d:%02d%s | Remaining: %s^nExtensions: %d/%d^n^n%s",
        pauseType,
        pausedByName[0] ? pausedByName : "Server",
        elapsedMin, elapsedSec, frozenIndicator,
        remainStr,
        g_pauseExtensions, cachedMaxExt,
        statusLine);
}

stock get_user_team_id(id) {
    return get_user_team(id);
}

// Strip delimiter chars from player names before serialization to localinfo
// Prevents | and ; in names from breaking captain/roster parsing after map change
stock sanitize_name_for_localinfo(const src[], dest[], maxlen) {
    new j = 0;
    for (new i = 0; src[i] && j < maxlen; i++) {
        // our own delimiters, plus chars Info_SetValueForStarKey rejects
        // outright ('"' and backslash) — a rejected value vanishes silently
        if (src[i] == '|' || src[i] == ';' || src[i] == '"' || src[i] == '\')
            continue;
        // collapse '.' runs — the engine silently rejects values containing ".."
        if (src[i] == '.' && j > 0 && dest[j - 1] == '.')
            continue;
        dest[j++] = src[i];
    }
    dest[j] = EOS;
}

// Alternating static buffers allow up to 2 calls per expression safely
stock safe_sid(const sid[]) {
    static buf0[44], buf1[44];
    static which = 0;
    which = 1 - which;
    if (which == 0) {
        if (sid[0]) copy(buf0, charsmax(buf0), sid);
        else copy(buf0, charsmax(buf0), "NA");
        return buf0;
    }
    if (sid[0]) copy(buf1, charsmax(buf1), sid);
    else copy(buf1, charsmax(buf1), "NA");
    return buf1;
}

#if defined HAS_CURL
// Every outbound call carries a secret (X-Server-Secret, X-Relay-Auth), so the peer must prove its name.
// The CA bundle is the curl module's default (1.3.18-ktp+); an older module fails these with code 77.
stock ktp_curl_tls(CURL:curl) {
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 1);
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 2);
}

// A non-zero curl_easy_perform did not start the transfer, so the callback that frees the handle never runs.
stock ktp_curl_not_started(CURL:curl, const callback[], rc) {
    log_ktp("event=CURL_NOT_STARTED callback=%s perform=%d", callback, rc);
    curl_easy_cleanup(curl);
}
#endif

// Discord notifications, embeds, roster tracking, config loading
#include "ktp_matchhandler_discord"





// ================= KTP Config INI =================
// Loads general KTP settings from ktp.ini
stock load_ktp_config() {
    new configsDir[128], path[192];
    get_configsdir(configsDir, charsmax(configsDir));
    formatex(path, charsmax(path), "%s/ktp.ini", configsDir);

    new fp = fopen(path, "rt");
    if (!fp) {
        log_ktp("event=KTP_CONFIG_LOAD status=skip reason='file_not_found' path='%s' (using defaults)", path);
        return;
    }

    new line[256], key[64], val[64];
    new loaded = 0;

    while (!feof(fp)) {
        fgets(fp, line, charsmax(line));
        trim(line);
        if (!line[0] || line[0] == ';' || line[0] == '#') continue;

        new eq = contain(line, "=");
        if (eq <= 0) continue;

        copy(key, min(eq, charsmax(key)), line);
        trim(key);
        strtolower_inplace(key);

        copy(val, charsmax(val), line[eq + 1]);
        trim(val);

        if (!key[0]) continue;

        // Parse KTP config keys
        if (equal(key, "season_active")) {
            // Accept: 1, true, yes, on (case insensitive)
            strtolower_inplace(val);
            g_ktpSeasonActive = (equal(val, "1") || equal(val, "true") || equal(val, "yes") || equal(val, "on"));
            loaded++;
        }
        else if (equal(key, "match_password")) {
            if (val[0]) {
                copy(g_ktpMatchPassword, charsmax(g_ktpMatchPassword), val);
                loaded++;
            }
        }
    }
    fclose(fp);

    new status[16];
    copy(status, charsmax(status), g_ktpSeasonActive ? "ACTIVE" : "INACTIVE");
    log_ktp("event=KTP_CONFIG_LOAD status=ok loaded=%d season=%s password_set=%s path='%s'",
            loaded, status, g_ktpMatchPassword[0] ? "yes" : "no", path);
}

// ================= KTP Anti-Cheat API Config (Gap 2) =================
// Loads KTPAntiCheat API settings from ac.ini. File is optional; absence means AC integration is a no-op.
// Keys: api_base_url, server_secret
stock load_ac_config() {
    new configsDir[128], path[192];
    get_configsdir(configsDir, charsmax(configsDir));
    formatex(path, charsmax(path), "%s/ac.ini", configsDir);

    new fp = fopen(path, "rt");
    if (!fp) {
        log_ktp("event=AC_CONFIG_LOAD status=skip reason='file_not_found' path='%s' (AC integration disabled)", path);
        return;
    }

    new line[256], key[64], val[256];
    new loaded = 0;

    while (!feof(fp)) {
        fgets(fp, line, charsmax(line));
        trim(line);
        if (!line[0] || line[0] == ';' || line[0] == '#') continue;

        new eq = contain(line, "=");
        if (eq <= 0) continue;

        copy(key, min(eq, charsmax(key)), line);
        trim(key);
        strtolower_inplace(key);

        copy(val, charsmax(val), line[eq + 1]);
        trim(val);

        if (!key[0] || !val[0]) continue;

        if (equal(key, "api_base_url")) {
            copy(g_acApiBaseUrl, charsmax(g_acApiBaseUrl), val);
            // Strip trailing slash for consistent URL joining
            new len = strlen(g_acApiBaseUrl);
            if (len > 0 && g_acApiBaseUrl[len - 1] == '/') {
                g_acApiBaseUrl[len - 1] = EOS;
            }
            loaded++;
        }
        else if (equal(key, "server_secret")) {
            copy(g_acServerSecret, charsmax(g_acServerSecret), val);
            loaded++;
        }
    }
    fclose(fp);

    log_ktp("event=AC_CONFIG_LOAD status=ok loaded=%d api_url_set=%s secret_set=%s path='%s'",
            loaded,
            g_acApiBaseUrl[0] ? "yes" : "no",
            g_acServerSecret[0] ? "yes" : "no",
            path);
}

#if defined HAS_CURL

// The batches ac_callback answers for, and what each request carries to it.
enum { AC_BATCH_TIMELINE, AC_BATCH_AIM, AC_BATCH_FIRE };
new const AC_BATCH_ENDPOINTS[][] = { "weapon-timeline-batch", "aim-geometry-batch", "weapon-fire-batch" };
enum _:AcBatchRequest { AC_BATCH_KIND, AC_BATCH_BYTES };

// Shared callback for AC API calls. Same pattern as discord_callback — logs outcome, cleans handle.
public ac_callback(CURL:curl, CURLcode:code, const request[]) {
    if (code != CURLE_OK) {
        new error[128];
        curl_easy_strerror(code, error, charsmax(error));
        log_ktp("event=AC_CURL_ERROR curl_code=%d error='%s'", _:code, error);
    } else {
        new httpCode;
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, httpCode);
        // Compared with what went out, because amxxcurl can cut a long body without an error.
        new Float:sent;
        curl_easy_getinfo(curl, CURLINFO_SIZE_UPLOAD, sent);
        if (floatround(sent) < request[AC_BATCH_BYTES]) {
            log_ktp("event=AC_ERROR reason='body_cut' endpoint=%s built=%d sent=%d http=%d",
                AC_BATCH_ENDPOINTS[request[AC_BATCH_KIND]], request[AC_BATCH_BYTES], floatround(sent), httpCode);
        }
        if (httpCode >= 200 && httpCode < 300) {
            log_ktp("event=AC_HTTP_OK http=%d", httpCode);
        } else {
            log_ktp("event=AC_HTTP_ERROR http=%d", httpCode);
        }
    }
    curl_easy_cleanup(curl);
    // g_acCurlHeaders is persistent — never free here (async-safety, same principle as g_curlHeaders).
}

// Announce-only callback. The shared ac_callback names neither the endpoint nor the
// match, so a lost announce was indistinguishable from any other AC POST failing and
// left no log line to correlate against the missing ktp_ac_match_index row.
public ac_announce_callback(CURL:curl, CURLcode:code) {
    new httpCode = 0;
    new bool:ok = false;

    if (code != CURLE_OK) {
        new error[128];
        curl_easy_strerror(code, error, charsmax(error));
        log_ktp("event=AC_ANNOUNCE_FAILED reason=curl curl_code=%d error='%s' match_id=%s endpoint=%s attempt=%d",
            _:code, error, g_acAnnounceMatchId, g_acServerEndpoint, g_acAnnounceAttempts);
    } else {
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, httpCode);
        ok = (httpCode >= 200 && httpCode < 300);
        if (ok) {
            log_ktp("event=AC_ANNOUNCE_OK http=%d match_id=%s endpoint=%s attempt=%d",
                httpCode, g_acAnnounceMatchId, g_acServerEndpoint, g_acAnnounceAttempts);
        } else {
            log_ktp("event=AC_ANNOUNCE_FAILED reason=http http=%d match_id=%s endpoint=%s attempt=%d",
                httpCode, g_acAnnounceMatchId, g_acServerEndpoint, g_acAnnounceAttempts);
        }
    }

    // Latch on success only. Everything else leaves the re-announce armed.
    if (ok) g_acAnnounceConfirmed = true;

    curl_easy_cleanup(curl);
    // g_acCurlHeaders is persistent — never free here (async-safety, same principle as g_curlHeaders).
}

// Match-type key for the anti-cheat match index. Deliberately NOT
// get_match_type_key: that spelling is the ktp_match_side_map forward's ABI,
// while ktp_ac_match_index already holds 851 rows in this one (backfilled from
// KTPHLTVRecorder's MATCH_WINDOW_OPEN, which demo filenames also use). Two
// spellings for one concept would make the column unjoinable.
stock get_ac_match_type_key(MatchType:matchType, out[], maxlen) {
    switch (matchType) {
        case MATCH_TYPE_COMPETITIVE: copy(out, maxlen, "ktp");
        case MATCH_TYPE_SCRIM:       copy(out, maxlen, "scrim");
        case MATCH_TYPE_12MAN:       copy(out, maxlen, "12man");
        case MATCH_TYPE_DRAFT:       copy(out, maxlen, "draft");
        case MATCH_TYPE_KTP_OT:      copy(out, maxlen, "ktpot");
        case MATCH_TYPE_DRAFT_OT:    copy(out, maxlen, "draftot");
        default:                     copy(out, maxlen, "match");
    }
}

// Announce a match start to the KTPAntiCheat API.
// Idempotent on the API side (upsert on match_id + server_endpoint).
// Safe to call multiple times per match — only updates the row, doesn't duplicate.
stock send_ac_match_announce(const matchId[]) {
#if defined KTP_TEST_MODE
    if (g_testMatchActive) {
        log_ktp("event=TESTMATCH_OUTBOUND_SUPPRESSED sink=ac_announce match_id=%s", matchId);
        return;
    }
#endif
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0] || !matchId[0] || !g_acServerEndpoint[0]) return;

    // Omit startedAt — API defaults to UtcNow when field is missing/default.
    // matchType is what fills ktp_ac_match_index.match_type; the API stores it
    // under COALESCE, so re-announcing a half never erases an established type.
    new acMatchType[AC_MATCH_TYPE_SIZE];
    get_ac_match_type_key(g_matchType, acMatchType, charsmax(acMatchType));

    formatex(g_acAnnouncePayload, charsmax(g_acAnnouncePayload),
        "{^"matchId^":^"%s^",^"serverEndpoint^":^"%s^",^"matchType^":^"%s^"}",
        matchId, g_acServerEndpoint, acMatchType);

    // A new match id restarts the budget; a half-2/OT re-announce of the same id
    // keeps it, so a match that has already burned its retries cannot get a second
    // full allowance by changing period.
    if (!equal(g_acAnnounceMatchId, matchId)) {
        copy(g_acAnnounceMatchId, charsmax(g_acAnnounceMatchId), matchId);
        g_acAnnounceAttempts = 0;
    }
    g_acAnnounceConfirmed = false;
    g_acAnnounceAttempts++;

    new url[256];
    formatex(url, charsmax(url), "%s/api/match/announce", g_acApiBaseUrl);

    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=AC_ANNOUNCE_FAILED reason='curl_init_failed' match_id=%s endpoint=%s attempt=%d",
            matchId, g_acServerEndpoint, g_acAnnounceAttempts);
        return;
    }

    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_acCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_acAnnouncePayload);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 3);

    log_ktp("event=AC_MATCH_ANNOUNCE_SEND match_id=%s endpoint=%s attempt=%d",
        matchId, g_acServerEndpoint, g_acAnnounceAttempts);
    new performRc = curl_easy_perform(curl, "ac_announce_callback");
    if (performRc != 0) ktp_curl_not_started(curl, "ac_announce_callback", performRc);
}

// Re-announce carrier. Rides task_flush_weapon_timeline instead of owning a timer:
// the cadence that matters here is "is the API reachable yet", and the flush task
// already answers that every 30s for the whole life of a match, with an arm/disarm
// lifecycle that has been correct since 0.5.0. A private backoff would have to
// re-derive both and would still expire before a multi-minute outage ends.
stock ac_announce_reannounce_if_unconfirmed() {
    if (!g_acAnnounceMatchId[0] || g_acAnnounceConfirmed) return;
    if (!g_matchId[0] || !equal(g_matchId, g_acAnnounceMatchId)) return;   // match moved on

    if (g_acAnnounceAttempts >= AC_ANNOUNCE_MAX_ATTEMPTS) {
        log_ktp("event=AC_ANNOUNCE_GIVEUP match_id=%s endpoint=%s attempts=%d",
            g_acAnnounceMatchId, g_acServerEndpoint, g_acAnnounceAttempts);
        g_acAnnounceMatchId[0] = EOS;   // stop re-arming; the GIVEUP line is the record
        return;
    }

    log_ktp("event=AC_ANNOUNCE_RETRY match_id=%s endpoint=%s attempt=%d",
        g_acAnnounceMatchId, g_acServerEndpoint, g_acAnnounceAttempts + 1);
    send_ac_match_announce(g_acAnnounceMatchId);
}

// Drop the announce budget/latch. Called wherever match identity is cleared, so a
// stale pending id can never make the next match's flush task re-POST a dead one.
stock ac_announce_state_reset() {
    g_acAnnounceMatchId[0] = EOS;
    g_acAnnounceAttempts = 0;
    g_acAnnounceConfirmed = false;
    // Tidies the pending roster id with the rest of match identity. It is NOT what
    // stops an in-flight read printing into the next match — the send overwrites
    // this unconditionally and the callback compares it to g_matchId. Do not drop
    // that compare on the strength of this line: reset_match_state_after_finalize
    // never reaches here.
    g_acRosterMatchId[0] = EOS;
    // The ids asked about go with it, so a reply that outlives its match cannot be
    // matched against the previous roster's players.
    g_acLiveNum = 0;
    g_acLiveUnsendable = 0;
    // The arm episode is match-scoped too; every exit that clears identity ends it.
    ac_arm_state_reset();
}

// ================= AC live-session roster at go-live =================
// Who has a LIVE anti-cheat session on this server, read once when the match goes
// live: the live list goes to everyone, the not-live list to ADMIN_RCON holders only. A REPORT, not a gate: every path below returns
// without touching match state, and nothing here can refuse a go-live.
//
// Public chat names only who IS live. Naming who is not is accusation-adjacent, so
// that list stays with admins, and the per-player log records every state.
//
// It asks BY PLAYER ID. The endpoint-scoped read it replaced asked which clients
// claimed to be on this address, off a field the client asserts and nothing
// verifies — so a client that could not tell which server it was on adopted the
// newest open match fleet-wide, and a full server was told nobody was running the
// anti-cheat while everyone on it was live. An id-scoped question cannot be wrong
// about an endpoint it never consults, so nothing below reads one.
//
// Rows come back echoing the exact bytes this server sent, and that is what they
// are matched on. Do NOT fold the universe digit here: GoldSrc renders STEAM_0
// while a client can report STEAM_1 for the same account, and a fold on this side
// is a second identity path that can disagree with the API's own.

// Index of the brace that closes the session object starting at `from`, or the
// terminator. String-aware, because clientVersion is client-supplied and JSON does
// not escape a brace inside a string — only a quote. Depth-aware so a nested
// object closes its own brace instead of ending the window early, which would put
// every field after it outside the window and silence the captureBlind control too.
stock ac_roster_object_end(from) {
    new bool:inStr = false;
    new depth = 0;
    for (new i = from; ; i++) {
        new c = g_acRosterBody[i];
        if (!c) return i;
        if (inStr) {
            if (c == '\') {
                if (!g_acRosterBody[i + 1]) return i + 1;
                i++;
            }
            else if (c == '"') inStr = false;
        }
        else if (c == '"') inStr = true;
        else if (c == '{') depth++;
        else if (c == '}') {
            if (!depth) return i;
            depth--;
        }
    }
    return from;
}

// ttlSeconds from the roster body, or -1 when it is absent or unparseable. With the
// row echo, one of the checks that say this route produced this body.
stock ac_roster_parse_ttl() {
    // strlen, not a literal width: a hand-counted offset here lands on the SECOND
    // digit and reads 90 as 0, which fails the marker check and silently retires
    // the whole report.
    new tag[] = AC_ROSTER_TTL_TAG;
    new at = contain(g_acRosterBody, tag);
    if (at == -1) return -1;
    at += strlen(tag);
    if (!isdigit(g_acRosterBody[at])) return -1;
    new digits[12], n = 0;
    while (isdigit(g_acRosterBody[at + n]) && n < charsmax(digits)) {
        digits[n] = g_acRosterBody[at + n];
        n++;
    }
    digits[n] = EOS;
    return str_to_num(digits);
}

// True while the match that asked for this roster is still the live one. Why it is
// false matters to the log, so the three causes are told apart rather than all
// reported as a changed match.
stock bool:ac_roster_not_current_reason(out[], maxlen) {
    if (!g_matchLive)          { copy(out, maxlen, "match_not_live"); return true; }
    if (!g_matchId[0])         { copy(out, maxlen, "no_match_id");    return true; }
    if (!g_acRosterMatchId[0]) { copy(out, maxlen, "no_pending_id");  return true; }
    if (!equal(g_matchId, g_acRosterMatchId)) { copy(out, maxlen, "match_changed"); return true; }
    out[0] = EOS;
    return false;
}


// Said out loud so an absent announcement is never read as "nobody is live" — and
// a suppressed notice is logged, or a teardown-time failure leaves no record that
// the chat line was withheld rather than lost.
stock ac_roster_announce_unavailable() {
    new reason[24];
    if (ac_roster_not_current_reason(reason, charsmax(reason))) {
        log_ktp("event=AC_ROSTER_NOTICE_SUPPRESSED reason=%s requested='%s' current='%s'",
            reason, g_acRosterMatchId, g_matchId);
        return;
    }
    announce_all("Anti-cheat check at go-live: no reading taken (roster unavailable). The match is unaffected.");
}

// Chat lines this report may spend on ONE list, not on the whole report. client_print(0, ...) is not a
// broadcast — it is a reliable per-client usermsg — and a reliable overflow drops
// the player with "Reliable channel overflowed". A report that kicked somebody at
// go-live would be worse than any failure this feature is allowed to have, so the
// lists are capped and the remainder is counted. Two lines carry a full team; only
// a 24-plus-player scrim ever sees the "+N more".
#define AC_ROSTER_MAX_LINES 2
#define AC_ROSTER_WRAP 132
// The 190 chat width less "[KTP] ", the space after the label, the newline and " (+99 more)".
#define AC_ROSTER_LABEL_AND_NAMES 171

// What the reply said about one submitted id, and what its slot held when it landed.
#define AC_ROW_NO_SESSION 0
#define AC_ROW_LIVE 1
#define AC_ROW_BLIND 2
#define AC_SEEN_UNKNOWN 0
#define AC_SEEN_YES 1
#define AC_SEEN_NO 2
#define AC_SLOT_PRESENT 0
#define AC_SLOT_LEFT 1
#define AC_SLOT_CHANGED 2

// One labelled list, wrapped and capped, to everybody (target 0) or to one client.
// The binding width is 190 — UTIL_ClientPrint truncates DoD chat there with no strlen
// check — against which the "[KTP] " prefix, the label and the newline come off first.
stock ac_roster_announce_names(target, const label[], const ids[], count) {
    new line[160], name[32];
    new idx = 0, lines = 0;
    // A long label takes its extra width out of the names; a short one leaves the wrap alone.
    new wrap = min(AC_ROSTER_WRAP, AC_ROSTER_LABEL_AND_NAMES - strlen(label));
    for (new i = 0; i < count; i++) {
        get_user_name(ids[i], name, charsmax(name));
        if (idx > 0 && idx + strlen(name) + 2 > wrap) {
            if (lines + 1 >= AC_ROSTER_MAX_LINES) {
                formatex(line[idx], charsmax(line) - idx, " (+%d more)", count - i);
                break;
            }
            ac_roster_print_line(target, label, line);
            lines++;
            idx = 0;
            line[0] = EOS;
        }
        if (idx > 0) idx += formatex(line[idx], charsmax(line) - idx, ", ");
        idx += formatex(line[idx], charsmax(line) - idx, "%s", name);
    }
    if (line[0]) ac_roster_print_line(target, label, line);
}

stock ac_roster_print_line(target, const label[], const line[]) {
    if (target) client_print(target, print_chat, "[KTP] %s %s", label, line);
    else announce_all("%s %s", label, line);
}

// Per admin and never to client 0: naming who is not running the client, or whose game
// it has not seen, is accusation-adjacent in open chat, so only ADMIN_RCON holders see it.
stock ac_roster_tell_admins(const label[], const ids[], count) {
    new players[MAX_PLAYERS], num;
    get_players(players, num, "ch");
    for (new i = 0; i < num; i++) {
        if (get_user_flags(players[i]) & ADMIN_RCON)
            ac_roster_announce_names(players[i], label, ids, count);
    }
}

// Parse the reply, match every row back to the id this server sent, and print.
stock ac_roster_render(httpCode, bytes) {
    new bool:truncated = (bytes >= AC_ROSTER_BODY_SIZE - 1);

    // Non-vacuity control. An empty reading and a broken call are indistinguishable
    // from a count alone, so the reading is believed only when the body carries a
    // usable TTL and a sessions array, and then only when it holds one row per id
    // this server asked about, each echoing the bytes sent. The row echo replaces
    // the endpoint echo this gate used to run on: it is bound to THIS request,
    // where the endpoint was a field the client asserted and nothing verified.
    new bool:sessionsOk = (contain(g_acRosterBody, AC_ROSTER_SESSIONS_TAG) != -1);
    new ttl = ac_roster_parse_ttl();

    if (!sessionsOk || ttl <= 0) {
        log_ktp("event=AC_ROSTER_UNPARSED match_id=%s http=%d bytes=%d truncated=%s sessions_marker=%s ttl=%d on_teams=%d",
            g_acRosterMatchId, httpCode, bytes,
            truncated ? "yes" : "no", sessionsOk ? "present" : "absent", ttl, g_acLiveNum);
        ac_roster_announce_unavailable();
        return;
    }

    new bool:listed[AC_LIVE_MAX_IDS];
    new rowState[AC_LIVE_MAX_IDS], rowSlot[AC_LIVE_MAX_IDS], rowSeen[AC_LIVE_MAX_IDS];
    for (new i = 0; i < g_acLiveNum; i++) {
        listed[i] = false;
        rowState[i] = AC_ROW_NO_SESSION;
        rowSlot[i] = AC_SLOT_PRESENT;
        rowSeen[i] = AC_SEEN_UNKNOWN;
    }

    new liveIds[AC_LIVE_MAX_IDS], liveNum = 0;
    new blindIds[AC_LIVE_MAX_IDS], blindNum = 0;
    new noneIds[AC_LIVE_MAX_IDS], noneNum = 0;
    new unseenIds[AC_LIVE_MAX_IDS], unseenNum = 0;
    new rows = 0, objects = 0, echoed = 0;
    new ordinalOff = 0, notConnected = 0, authidChanged = 0;
    new blindUnparsed = 0, activeMissing = 0;
    new sidTag[] = AC_ROSTER_SID_TAG;

    // Walk the array one OBJECT at a time, not one key at a time. Anchoring a flag
    // window on the NEXT steamId made attribution depend on the API emitting that
    // flag after it, which JSON does not promise — and moving the field would have
    // named one player capture blind because his neighbour was.
    new arrTag[] = AC_ROSTER_SESSIONS_TAG;
    new p = contain(g_acRosterBody, arrTag);
    // The marker gate above already returned on a missing array. Falling back to a
    // scan from zero would find the ROOT brace and read one session's worth of the
    // wrong window — a fallback that is wrong is worse than none.
    if (p == -1) {
        ac_roster_announce_unavailable();
        return;
    }
    p += strlen(arrTag);

    while (g_acRosterBody[p] && g_acRosterBody[p] != ']') {
        if (g_acRosterBody[p] != '{') {
            p++;
            continue;
        }
        objects++;
        new objStart = p + 1;
        new objEnd = ac_roster_object_end(objStart);

        // Terminate at the object's own brace and restore after. Copying the object
        // out cannot bound it, because clientVersion is unbounded.
        new saved = g_acRosterBody[objEnd];
        g_acRosterBody[objEnd] = EOS;

        new sid[AC_LIVE_ID_SIZE];
        sid[0] = EOS;
        new rel = contain(g_acRosterBody[objStart], sidTag);
        if (rel != -1) {
            new at = objStart + rel + strlen(sidTag);
            new n = 0;
            while (g_acRosterBody[at + n] && g_acRosterBody[at + n] != '"' && n < charsmax(sid)) {
                sid[n] = g_acRosterBody[at + n];
                n++;
            }
            sid[n] = EOS;
        }

        // Both flags get the treatment the counts already have: a zero has to be a
        // measurement. Key present but no literal matching means the wire spelling
        // moved, which would otherwise read as nobody live and nobody blind.
        //
        // null is a THIRD legitimate spelling for the blind flag and not a moved key.
        // This route answers about every id submitted, so a row for a player with no
        // session carries null here — counting that as unparsed would fire the control
        // on an ordinary reading and report a wire change that did not happen.
        new bool:blindTrue  = (contain(g_acRosterBody[objStart], "^"captureBlind^":true")  != -1);
        new bool:blindFalse = (contain(g_acRosterBody[objStart], "^"captureBlind^":false") != -1);
        new bool:blindNull  = (contain(g_acRosterBody[objStart], "^"captureBlind^":null")  != -1);
        if (!blindTrue && !blindFalse && !blindNull
            && contain(g_acRosterBody[objStart], "^"captureBlind^"") != -1) blindUnparsed++;

        // No null branch here, deliberately: liveness is not nullable on this route, so
        // a null would BE the contract change this control exists to catch.
        //
        // And NO tag-presence precondition either, unlike the blind flag above. This
        // route promises active on EVERY row, so a key renamed out from under us would
        // leave that counter at zero while every row read not-live — a false "nobody is
        // running the client" with no control firing at all, which is the exact failure
        // the move off the endpoint was made to remove.
        new bool:activeTrue  = (contain(g_acRosterBody[objStart], "^"active^":true")  != -1);
        new bool:activeFalse = (contain(g_acRosterBody[objStart], "^"active^":false") != -1);
        if (!activeTrue && !activeFalse) activeMissing++;

        // Optional on the wire, so an absent key is not a fault. Only a literal false is a
        // "no"; null, absent and any other spelling are unknown.
        new seen = AC_SEEN_UNKNOWN;
        if (contain(g_acRosterBody[objStart], "^"gameSeen^":true") != -1) seen = AC_SEEN_YES;
        else if (contain(g_acRosterBody[objStart], "^"gameSeen^":false") != -1) seen = AC_SEEN_NO;

        g_acRosterBody[objEnd] = saved;
        p = (g_acRosterBody[objEnd] == '}') ? objEnd + 1 : objEnd;

        if (!sid[0]) continue;
        new row = rows;
        rows++;

        // Matched on the bytes this server sent, which is what the echo is for.
        new hit = -1;
        for (new i = 0; i < g_acLiveNum; i++) {
            if (listed[i]) continue;
            if (equal(g_acLiveIds[i], sid)) { hit = i; break; }
        }
        if (hit == -1) continue;
        echoed++;
        listed[hit] = true;
        rowSeen[hit] = seen;
        // Submission order is promised and matching by string does not need it, so a
        // disagreement is logged rather than acted on.
        if (hit != row) ordinalOff++;

        // A slot is not an identity: it can hold a different person by the time this
        // reply lands, so the authid is re-read and compared before anyone is named.
        // Every row, not only the live: the admin list names the not-live too.
        if (!is_user_connected(g_acLiveSlots[hit])) {
            rowSlot[hit] = AC_SLOT_LEFT;
        } else {
            new nowSid[AC_LIVE_ID_SIZE];
            get_user_authid(g_acLiveSlots[hit], nowSid, charsmax(nowSid));
            if (!equal(nowSid, g_acLiveIds[hit])) rowSlot[hit] = AC_SLOT_CHANGED;
        }

        if (!activeTrue) {
            if (rowSlot[hit] == AC_SLOT_PRESENT) noneIds[noneNum++] = g_acLiveSlots[hit];
            continue;
        }
        rowState[hit] = blindTrue ? AC_ROW_BLIND : AC_ROW_LIVE;

        // Told apart, because they mean different things to a captain reading a low
        // count: one left, the other is a different person in the same slot.
        if (rowSlot[hit] == AC_SLOT_LEFT) {
            notConnected++;
            continue;
        }
        if (rowSlot[hit] == AC_SLOT_CHANGED) {
            authidChanged++;
            continue;
        }

        if (blindTrue) blindIds[blindNum++] = g_acLiveSlots[hit];
        else liveIds[liveNum++] = g_acLiveSlots[hit];
        if (seen == AC_SEEN_NO) unseenIds[unseenNum++] = g_acLiveSlots[hit];
    }

    new matched = liveNum + blindNum;

    // The control line. A real zero reads one row per id sent, every row echoed, a
    // usable ttl and both unparsed counts at zero; a call that failed or was refused
    // never reaches this line at all. Each count carries its own control: objects
    // against rows for the id key, echoed against rows for the echo contract, and
    // the unparsed counts for the flags they qualify.
    log_ktp("event=AC_ROSTER_PARSE match_id=%s http=%d bytes=%d truncated=%s sessions_marker=present ttl=%d objects=%d rows=%d echoed=%d on_teams=%d matched=%d blind=%d blind_unparsed=%d active_missing=%d",
        g_acRosterMatchId, httpCode, bytes,
        truncated ? "yes" : "no", ttl, objects, rows, echoed, g_acLiveNum,
        matched, blindNum, blindUnparsed, activeMissing);
    log_ktp("event=AC_ROSTER_SLOTS match_id=%s ordinal_off=%d slots_not_connected=%d slots_authid_changed=%d unsendable_ids=%d",
        g_acRosterMatchId, ordinalOff, notConnected, authidChanged, g_acLiveUnsendable);

    // Objects walked but not one id read. The id key moving on the wire lands here,
    // and nothing else does — the flag controls miss it, because a flag parses fine
    // in an object whose id does not.
    if (objects > 0 && rows == 0) {
        log_ktp("event=AC_ROSTER_NO_IDS match_id=%s objects=%d blind_unparsed=%d active_missing=%d",
            g_acRosterMatchId, objects, blindUnparsed, activeMissing);
    }

    if (blindUnparsed > 0) {
        log_ktp("event=AC_ROSTER_BLIND_UNPARSED match_id=%s rows=%d blind_unparsed=%d",
            g_acRosterMatchId, rows, blindUnparsed);
    }

    // The liveness field moving is the one that fails reassuringly: every row would
    // read not-live, which is a plausible answer rather than an obvious fault. So it
    // gates the reading below rather than only logging — a reply this already judged
    // unreadable must not print a count.
    if (activeMissing > 0) {
        log_ktp("event=AC_ROSTER_ACTIVE_MISSING match_id=%s rows=%d active_missing=%d",
            g_acRosterMatchId, rows, activeMissing);
    }

    // Currency FIRST, because a match that ended inside the request window is not a
    // broken reply: checked after the gate it logs a contract break against the API
    // on an ordinary cancel, with an empty match_id, and nothing says which happened.
    new staleReason[24];
    if (ac_roster_not_current_reason(staleReason, charsmax(staleReason))) {
        log_ktp("event=AC_ROSTER_DISCARDED reason=%s requested='%s' current='%s'",
            staleReason, g_acRosterMatchId, g_matchId);
        return;
    }

    // The reply does not answer THIS request. A row per submitted id, each echoing
    // the bytes sent and carrying a liveness this can read, is the route's contract,
    // and a reading printed off a reply that broke it is the failure this change
    // exists to remove. A truncated body lands here too, which is why the short-list
    // caveat is no longer the whole remedy for one.
    //
    // No "rows present but none matched" condition here, deliberately. Under id
    // scoping every submitted id answers, so matched=0 behind this gate IS the
    // reading — nobody on teams is running the client — and flagging it would make
    // a correct answer look like a broken call. This gate is what tells a broken
    // call apart, which is why a missing liveness field has to be part of it.
    if (rows != g_acLiveNum || echoed != rows || activeMissing > 0) {
        log_ktp("event=AC_ROSTER_ECHO_MISMATCH match_id=%s objects=%d rows=%d echoed=%d on_teams=%d active_missing=%d truncated=%s",
            g_acRosterMatchId, objects, rows, echoed, g_acLiveNum, activeMissing,
            truncated ? "yes" : "no");
        ac_roster_announce_unavailable();
        return;
    }

    // Behind the gate, so a broken reply never yields a claim about anyone. state is
    // the reply's answer for the id; slot says whether chat could still name him; game_seen
    // is last so a reader keyed on the older fields still matches.
    for (new i = 0; i < g_acLiveNum; i++) {
        log_ktp("event=AC_ROSTER_PLAYER match_id=%s steamid=%s state=%s slot=%s game_seen=%s",
            g_acRosterMatchId, g_acLiveIds[i],
            rowState[i] == AC_ROW_LIVE ? "live" : (rowState[i] == AC_ROW_BLIND ? "capture_blind" : "no_session"),
            rowSlot[i] == AC_SLOT_PRESENT ? "present" : (rowSlot[i] == AC_SLOT_LEFT ? "left" : "changed"),
            rowSeen[i] == AC_SEEN_YES ? "yes" : (rowSeen[i] == AC_SEEN_NO ? "no" : "unknown"));
    }

    announce_all("Anti-cheat check at go-live: %d of %d players on teams have a live AC session.",
        matched, g_acLiveNum);
    if (liveNum > 0) ac_roster_announce_names(0, "AC live:", liveIds, liveNum);
    if (blindNum > 0) ac_roster_announce_names(0, "AC live, capture blind:", blindIds, blindNum);
    if (truncated) announce_all("The roster reply was longer than this list can hold, so the list above may be short.");
    announce_all("Not being listed is not proof: the roster refreshes every 30s, so a client started in the last minute can read as absent.");
    if (noneNum > 0) ac_roster_tell_admins("No live AC session (admins only):", noneIds, noneNum);
    if (unseenNum > 0) ac_roster_tell_admins("AC live, game not seen yet (admins only):", unseenIds, unseenNum);
}

public ac_roster_callback(CURL:curl, CURLcode:code) {
    if (code != CURLE_OK) {
        new error[128];
        curl_easy_strerror(code, error, charsmax(error));
        log_ktp("event=AC_ROSTER_FAILED reason=curl curl_code=%d error='%s' match_id=%s on_teams=%d",
            _:code, error, g_acRosterMatchId, g_acLiveNum);
        curl_easy_cleanup(curl);
        ac_roster_announce_unavailable();
        return;
    }

    new httpCode;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, httpCode);
    // A 4xx is a DEFINITE answer and must not read as an unreachable API: the request
    // itself was refused. Which refusal it was is in http= and nowhere else — an
    // expired server secret, a build without this route and a rate limit all land
    // here, so this line must not claim a cause it cannot establish. What the bounds
    // above DO rule out is an over-long or empty list of ids. Players get the same
    // fail-open notice either way.
    if (httpCode >= 400 && httpCode < 500) {
        log_ktp("event=AC_ROSTER_REFUSED http=%d match_id=%s on_teams=%d body_max=%d",
            httpCode, g_acRosterMatchId, g_acLiveNum, AC_LIVE_BODY_MAX);
        curl_easy_cleanup(curl);
        ac_roster_announce_unavailable();
        return;
    }
    if (httpCode < 200 || httpCode >= 300) {
        log_ktp("event=AC_ROSTER_FAILED reason=http http=%d match_id=%s on_teams=%d",
            httpCode, g_acRosterMatchId, g_acLiveNum);
        curl_easy_cleanup(curl);
        ac_roster_announce_unavailable();
        return;
    }

    g_acRosterBody[0] = EOS;
    new bytes = curl_get_response_body(curl, g_acRosterBody, charsmax(g_acRosterBody));
    curl_easy_cleanup(curl);
    // Every scan below walks to an EOS rather than to a length, so the terminator
    // is forced here instead of trusted to a native filling the buffer exactly.
    g_acRosterBody[AC_ROSTER_BODY_SIZE - 1] = EOS;
    ac_roster_render(httpCode, bytes);
    // g_acCurlHeaders is persistent — never free here (async-safety, same principle as g_curlHeaders).
}

// Ask which of THESE players have a live anti-cheat session, by id. No budget, no
// retry and no latch: the answer is only interesting at the moment the match goes
// live, and a retry would print a second reading minutes into the first round.
stock send_ac_roster_report(const matchId[]) {
#if defined KTP_TEST_MODE
    if (g_testMatchActive) {
        log_ktp("event=TESTMATCH_OUTBOUND_SUPPRESSED sink=ac_roster match_id=%s", matchId);
        return;
    }
#endif
    // No endpoint in this guard. The reading no longer depends on one, so a server
    // that could not resolve its own address is now asked about rather than skipped.
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0] || !matchId[0]) {
        log_ktp("event=AC_ROSTER_SKIP reason='not_configured' api_url_set=%s secret_set=%s match_id='%s'",
            g_acApiBaseUrl[0] ? "yes" : "no", g_acServerSecret[0] ? "yes" : "no", matchId);
        return;
    }

    // Set before any exit below, so a path that cannot send still passes the
    // currency check in ac_roster_announce_unavailable and says so out loud.
    copy(g_acRosterMatchId, charsmax(g_acRosterMatchId), matchId);

    // The ids come from the players this gate is about to report on, never from
    // anything the API said.
    g_acLiveNum = 0;
    g_acLiveUnsendable = 0;
    new participants[MAX_PLAYERS], pnum;
    get_match_participants(participants, pnum);
    for (new i = 0; i < pnum && g_acLiveNum < AC_LIVE_MAX_IDS; i++) {
        new side = get_user_team(participants[i]);
        if (side != 1 && side != 2) continue;
        new sid[AC_LIVE_ID_SIZE];
        get_user_authid(participants[i], sid, charsmax(sid));
        // Sendability, not canonicalisation — a bot and a pending id carry no account
        // part. Whatever passes goes on the wire byte for byte.
        if (contain(sid, ":") == -1) {
            g_acLiveUnsendable++;
            continue;
        }
        copy(g_acLiveIds[g_acLiveNum], charsmax(g_acLiveIds[]), sid);
        g_acLiveSlots[g_acLiveNum] = participants[i];
        g_acLiveNum++;
    }

    // The API refuses an empty list, so an empty roster is decided and named here
    // rather than spent on a request that cannot succeed and then read as an
    // unreachable API.
    if (!g_acLiveNum) {
        log_ktp("event=AC_ROSTER_NO_ROSTER match_id=%s participants=%d unsendable_ids=%d",
            matchId, pnum, g_acLiveUnsendable);
        ac_roster_announce_unavailable();
        return;
    }

    // The buffer is derived from the worst case above, so a full roster cannot
    // truncate it. The headroom is still checked, because a size changed later must
    // fail loudly rather than quietly ship a request asking about fewer players
    // than this reading claims to cover.
    new at = 0;
    at += formatex(g_acLiveBody[at], charsmax(g_acLiveBody) - at, "{^"steamIds^":[");
    for (new i = 0; i < g_acLiveNum; i++) {
        if (charsmax(g_acLiveBody) - at < AC_LIVE_ROW_MAX + 2) {
            log_ktp("event=AC_ROSTER_FAILED reason='body_headroom' match_id=%s on_teams=%d written=%d body_max=%d",
                matchId, g_acLiveNum, i, AC_LIVE_BODY_MAX);
            g_acLiveNum = 0;
            ac_roster_announce_unavailable();
            return;
        }
        if (i) at += formatex(g_acLiveBody[at], charsmax(g_acLiveBody) - at, ",");
        at += formatex(g_acLiveBody[at], charsmax(g_acLiveBody) - at, "^"%s^"", g_acLiveIds[i]);
    }
    at += formatex(g_acLiveBody[at], charsmax(g_acLiveBody) - at, "]}");

    new url[256];
    formatex(url, charsmax(url), "%s/api/ac/live-sessions", g_acApiBaseUrl);

    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=AC_ROSTER_FAILED reason='curl_init_failed' match_id=%s on_teams=%d",
            matchId, g_acLiveNum);
        return;
    }

    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_acCurlHeaders);
    // COPYPOSTFIELDS, not POSTFIELDS: curl must own the body across the async
    // boundary, or the next build of this buffer rewrites a request still in flight.
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_acLiveBody);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 3);

    // body_bytes against body_max is the live check on the arithmetic above.
    log_ktp("event=AC_ROSTER_SEND match_id=%s on_teams=%d unsendable_ids=%d body_bytes=%d body_max=%d",
        matchId, g_acLiveNum, g_acLiveUnsendable, at, AC_LIVE_BODY_MAX);
    new performRc = curl_easy_perform(curl, "ac_roster_callback");
    if (performRc != 0) ktp_curl_not_started(curl, "ac_roster_callback", performRc);
}

// ================= AC auto-start arm (official matches) =================
// Tells the AC API which players are on teams for an official match that is about to
// go live, so a signed-in client can start its own session first. It arms at the .ktp
// password accept, not at go-live: go-live is instant on the last .ready, which leaves
// a client no time to start. REPORT-ONLY, like the roster read: nothing here touches
// match state, waits on a reply or acts on one, and a failure is logged and retried on
// the next beat.
//
// .ktp and .ktpOT only. The other types take no password, so arming on them would let
// anyone start recording on every signed-in client on the server.
//
// The nonce names one episode to the client, which will not auto-start again for a
// nonce it was stopped under by hand. The pre-start a .ktp opens and the 1st-half
// pending it leads into share one, so a manual stop in pre-start holds through
// ready-up; every other pending phase (2nd half, each OT round) gets a fresh one.

stock ac_arm_state_reset() {
    g_acArmActive = false;
    g_acArmNonce[0] = EOS;
    g_acArmPhase[0] = EOS;
    g_acArmLastSent = 0;
    g_acArmSig = 0;
    g_acArmSigNum = -1;
    g_acArmNum = 0;
    g_acArmUnsendable = 0;
    g_acNudgedNum = 0;
    g_acNudgeAskNum = 0;
    g_acNudgeAskNonce[0] = EOS;
    g_acArmSeenNum = 0;
}

// Opaque to the API and the client: it only has to differ between episodes.
// A new episode starts every id's arm clock again.
stock ac_arm_mint_nonce() {
    formatex(g_acArmNonce, charsmax(g_acArmNonce), "%08x%04x%04x",
        get_systime(), random_num(0, 0xFFFF), random_num(0, 0xFFFF));
    g_acArmSeenNum = 0;
}

// Seconds since this id first went out in an arm this episode, or -1 if it has not.
stock ac_arm_seen_for(const sid[], now) {
    for (new i = 0; i < g_acArmSeenNum; i++) {
        if (equal(g_acArmSeenIds[i], sid)) return now - g_acArmSeenAt[i];
    }
    return -1;
}

stock ac_arm_mark_seen(now) {
    for (new i = 0; i < g_acArmNum; i++) {
        if (g_acArmSeenNum >= AC_NUDGE_MEMO_MAX) return;
        if (ac_arm_seen_for(g_acArmIds[i], now) >= 0) continue;
        copy(g_acArmSeenIds[g_acArmSeenNum], charsmax(g_acArmSeenIds[]), g_acArmIds[i]);
        g_acArmSeenAt[g_acArmSeenNum] = now;
        g_acArmSeenNum++;
    }
}

// The on-team players, read from this server's own slots. Returns an order-free
// fingerprint of the set, so a slot shuffle is not a roster change and a join, a leave
// or a move to spectator is. Side is left out: the API is not told it.
stock ac_arm_collect() {
    g_acArmNum = 0;
    g_acArmUnsendable = 0;
    new players[MAX_PLAYERS], pnum;
    get_match_participants(players, pnum);
    new sig = 0;
    for (new i = 0; i < pnum && g_acArmNum < AC_ARM_MAX_IDS; i++) {
        new side = get_user_team(players[i]);
        if (side != 1 && side != 2) continue;
        new sid[AC_LIVE_ID_SIZE];
        get_user_authid(players[i], sid, charsmax(sid));
        // Same sendability test as the roster read; whatever passes goes out byte for byte.
        if (contain(sid, ":") == -1) {
            g_acArmUnsendable++;
            continue;
        }
        copy(g_acArmIds[g_acArmNum], charsmax(g_acArmIds[]), sid);
        g_acArmSlots[g_acArmNum] = players[i];
        g_acArmNum++;
        new h = 5381;
        for (new c = 0; sid[c]; c++) h = h * 33 + sid[c];
        sig += h;
    }
    return sig;
}

stock bool:ac_arm_current_phase(out[], maxlen) {
    if (g_preStartPending) { copy(out, maxlen, "prestart"); return true; }
    if (g_matchPending)    { copy(out, maxlen, "pending");  return true; }
    out[0] = EOS;
    return false;
}

// .ktp / .ktpOT password accepted. Any other start closes a stale episode instead.
stock ac_arm_on_prestart() {
    ac_arm_state_reset();
    if (!is_official_match_type(g_matchType)) return;
    g_acArmActive = true;
    ac_arm_mint_nonce();
    copy(g_acArmPhase, charsmax(g_acArmPhase), "prestart");
    ac_arm_send("prestart", "ktp_accept");
}

// Every way into a pending phase lands here: the confirm that ends a pre-start, and the
// 2nd-half and OT restores. Only the pending a .ktp pre-start leads into keeps its nonce.
stock ac_arm_on_pending() {
    if (!is_official_match_type(g_matchType)) {
        ac_arm_state_reset();
        return;
    }
    if (!g_acArmActive || !equal(g_acArmPhase, "prestart")) ac_arm_mint_nonce();
    g_acArmActive = true;
    copy(g_acArmPhase, charsmax(g_acArmPhase), "pending");
    g_acNudgedNum = 0;   // once per player per pending phase
    ac_arm_send("pending", "pending_entry");
    ac_nudge_read();
}

// One last send as the period goes live; the beat stops with pending, so the arm then
// lapses on the API's TTL.
stock ac_arm_on_live() {
    if (!g_acArmActive || !is_official_match_type(g_matchType)) return;
    copy(g_acArmPhase, charsmax(g_acArmPhase), "live");
    ac_arm_send("live", "go_live");
}

// Driven from the pre-start and pending HUD ticks, which already run once a second
// through exactly the window this covers. AMXX tasks stop during a pause, so a paused
// ready-up stops re-arming and resumes within a second of the unpause.
stock ac_arm_tick() {
    if (!g_acArmActive || !is_official_match_type(g_matchType)) return;
    new phase[AC_ARM_PHASE_SIZE];
    if (!ac_arm_current_phase(phase, charsmax(phase))) return;

    new since = get_systime() - g_acArmLastSent;
    // A negative gap is a clock that moved, so it is due rather than "not yet".
    if (g_acArmLastSent && since >= 0 && since < AC_ARM_INTERVAL) {
        if (since < AC_ARM_ROSTER_DEBOUNCE) return;
        new sig = ac_arm_collect();
        if (sig == g_acArmSig && g_acArmNum == g_acArmSigNum) return;
        // No nudge read here: a joiner was armed this instant and could not have
        // started yet, and a reconnect wave would spend the API's per-host budget.
        ac_arm_send(phase, "roster_change");
        return;
    }
    ac_arm_send(phase, "interval");
    if (g_matchPending) ac_nudge_read();
}

stock ac_arm_send(const phase[], const reason[]) {
    // Collected and stamped before every early return, so the beat stays at its own
    // cadence on a server that cannot send, and the nudge read below always works from
    // a fresh roster.
    new sig = ac_arm_collect();
    g_acArmLastSent = get_systime();
    g_acArmSig = sig;
    g_acArmSigNum = g_acArmNum;

#if defined KTP_TEST_MODE
    if (g_testMatchActive) {
        log_ktp("event=TESTMATCH_OUTBOUND_SUPPRESSED sink=ac_arm phase=%s", phase);
        return;
    }
#endif
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0] || !g_acServerEndpoint[0]) return;

    // Nobody to arm yet: a 2nd-half restore runs before anyone has reconnected. The
    // join that follows is a roster change and sends then.
    if (!g_acArmNum) {
        log_ktp("event=AC_ARM_SKIP reason=no_roster phase=%s unsendable_ids=%d nonce=%s",
            phase, g_acArmUnsendable, g_acArmNonce);
        return;
    }

    new acMatchType[AC_MATCH_TYPE_SIZE];
    get_ac_match_type_key(g_matchType, acMatchType, charsmax(acMatchType));

    new at = formatex(g_acArmBody, charsmax(g_acArmBody),
        "{^"serverEndpoint^":^"%s^",^"matchType^":^"%s^",^"phase^":^"%s^",^"nonce^":^"%s^",^"steamIds^":[",
        g_acServerEndpoint, acMatchType, phase, g_acArmNonce);
    for (new i = 0; i < g_acArmNum; i++) {
        // Derived from the worst case, so this never fires; checked anyway so a size
        // changed later fails loudly rather than arming fewer players than it says.
        if (charsmax(g_acArmBody) - at < AC_LIVE_ROW_MAX + 2) {
            log_ktp("event=AC_ARM_FAILED reason='body_headroom' phase=%s on_teams=%d written=%d body_max=%d",
                phase, g_acArmNum, i, AC_ARM_BODY_MAX);
            return;
        }
        if (i) at += formatex(g_acArmBody[at], charsmax(g_acArmBody) - at, ",");
        at += formatex(g_acArmBody[at], charsmax(g_acArmBody) - at, "^"%s^"", g_acArmIds[i]);
    }
    at += formatex(g_acArmBody[at], charsmax(g_acArmBody) - at, "]}");

    new url[256];
    formatex(url, charsmax(url), "%s/api/ac/arm", g_acApiBaseUrl);

    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=AC_ARM_FAILED reason='curl_init_failed' phase=%s on_teams=%d", phase, g_acArmNum);
        return;
    }

    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_acCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_acArmBody);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 3);

    log_ktp("event=AC_ARM_SEND phase=%s reason=%s match_type=%s nonce=%s on_teams=%d unsendable_ids=%d body_bytes=%d body_max=%d",
        phase, reason, acMatchType, g_acArmNonce, g_acArmNum, g_acArmUnsendable, at, AC_ARM_BODY_MAX);
    // The nonce rides with the request, so the reply is logged against the episode it
    // armed rather than whichever one is current when it lands.
    new performRc = curl_easy_perform(curl, "ac_arm_callback", g_acArmNonce, sizeof(g_acArmNonce));
    if (performRc != 0) ktp_curl_not_started(curl, "ac_arm_callback", performRc);
    else ac_arm_mark_seen(g_acArmLastSent);
}

// Logs and lets go. The reply decides nothing on this side.
public ac_arm_callback(CURL:curl, CURLcode:code, const data[]) {
    new nonce[AC_ARM_NONCE_SIZE];
    copy(nonce, charsmax(nonce), data);
    if (code != CURLE_OK) {
        new error[128];
        curl_easy_strerror(code, error, charsmax(error));
        log_ktp("event=AC_ARM_FAILED reason=curl curl_code=%d error='%s' nonce=%s", _:code, error, nonce);
    } else {
        new httpCode;
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, httpCode);
        if (httpCode >= 200 && httpCode < 300) {
            log_ktp("event=AC_ARM_OK http=%d nonce=%s", httpCode, nonce);
        } else if (httpCode >= 400 && httpCode < 500) {
            // A definite refusal: an API without the route, the switch off, or a bad secret.
            log_ktp("event=AC_ARM_REFUSED http=%d nonce=%s", httpCode, nonce);
        } else {
            log_ktp("event=AC_ARM_FAILED reason=http http=%d nonce=%s", httpCode, nonce);
        }
    }
    curl_easy_cleanup(curl);
    // g_acCurlHeaders is persistent — never free here (async-safety, same principle as g_curlHeaders).
}

// ================= Ready-up nudge (official matches) =================
// One private chat line, at ready-up, to each on-team player the live-sessions read
// says has no AC session: the fallback for a client that cannot auto-start. It goes to
// that player only, never to chat at large, because naming who is not running the
// client in open chat is accusation-adjacent. Once per player per pending phase.

stock bool:ac_nudge_already(const sid[]) {
    for (new i = 0; i < g_acNudgedNum; i++) {
        if (equal(g_acNudged[i], sid)) return true;
    }
    return false;
}

// Asks about the players ac_arm_send just collected, minus those already told and
// those armed too recently to have started: reading a client as absent before it
// could have answered the arm would spend its one nudge on a false reading.
stock ac_nudge_read() {
    if (!g_matchPending || !g_acArmActive || !is_official_match_type(g_matchType)) return;
#if defined KTP_TEST_MODE
    if (g_testMatchActive) {
        log_ktp("event=TESTMATCH_OUTBOUND_SUPPRESSED sink=ac_nudge nonce=%s", g_acArmNonce);
        return;
    }
#endif
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0]) return;

    g_acNudgeAskNum = 0;
    new now = get_systime();
    new young = 0;
    for (new i = 0; i < g_acArmNum; i++) {
        if (ac_nudge_already(g_acArmIds[i])) continue;
        new armedFor = ac_arm_seen_for(g_acArmIds[i], now);
        if (armedFor < AC_NUDGE_ARM_GRACE) {
            young++;
            continue;
        }
        copy(g_acNudgeAskIds[g_acNudgeAskNum], charsmax(g_acNudgeAskIds[]), g_acArmIds[i]);
        g_acNudgeAskSlots[g_acNudgeAskNum] = g_acArmSlots[i];
        g_acNudgeAskNum++;
    }
    if (!g_acNudgeAskNum) return;
    copy(g_acNudgeAskNonce, charsmax(g_acNudgeAskNonce), g_acArmNonce);
    g_acNudgeSeq++;

    new at = formatex(g_acNudgeBody, charsmax(g_acNudgeBody), "{^"steamIds^":[");
    for (new i = 0; i < g_acNudgeAskNum; i++) {
        if (charsmax(g_acNudgeBody) - at < AC_LIVE_ROW_MAX + 2) {
            log_ktp("event=AC_NUDGE_FAILED reason='body_headroom' asked=%d written=%d body_max=%d",
                g_acNudgeAskNum, i, AC_LIVE_BODY_MAX);
            g_acNudgeAskNum = 0;
            return;
        }
        if (i) at += formatex(g_acNudgeBody[at], charsmax(g_acNudgeBody) - at, ",");
        at += formatex(g_acNudgeBody[at], charsmax(g_acNudgeBody) - at, "^"%s^"", g_acNudgeAskIds[i]);
    }
    at += formatex(g_acNudgeBody[at], charsmax(g_acNudgeBody) - at, "]}");

    new url[256];
    formatex(url, charsmax(url), "%s/api/ac/live-sessions", g_acApiBaseUrl);

    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=AC_NUDGE_FAILED reason='curl_init_failed' asked=%d", g_acNudgeAskNum);
        return;
    }

    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_acCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_acNudgeBody);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 3);

    log_ktp("event=AC_NUDGE_SEND nonce=%s asked=%d already_told=%d armed_too_recently=%d body_bytes=%d body_max=%d",
        g_acNudgeAskNonce, g_acNudgeAskNum, g_acNudgedNum, young, at, AC_LIVE_BODY_MAX);
    // The ask list lives in globals the next read overwrites, so the reply carries the
    // read's sequence number and a reply to an older read is discarded.
    new seq[1];
    seq[0] = g_acNudgeSeq;
    new performRc = curl_easy_perform(curl, "ac_nudge_callback", seq, sizeof(seq));
    if (performRc != 0) ktp_curl_not_started(curl, "ac_nudge_callback", performRc);
}

public ac_nudge_callback(CURL:curl, CURLcode:code, const data[]) {
    if (data[0] != g_acNudgeSeq) {
        log_ktp("event=AC_NUDGE_DISCARDED reason=superseded seq=%d current=%d", data[0], g_acNudgeSeq);
        curl_easy_cleanup(curl);
        return;
    }
    if (code != CURLE_OK) {
        new error[128];
        curl_easy_strerror(code, error, charsmax(error));
        log_ktp("event=AC_NUDGE_FAILED reason=curl curl_code=%d error='%s' nonce=%s asked=%d",
            _:code, error, g_acNudgeAskNonce, g_acNudgeAskNum);
        curl_easy_cleanup(curl);
        return;
    }
    new httpCode;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, httpCode);
    if (httpCode < 200 || httpCode >= 300) {
        log_ktp("event=AC_NUDGE_FAILED reason=http http=%d nonce=%s asked=%d",
            httpCode, g_acNudgeAskNonce, g_acNudgeAskNum);
        curl_easy_cleanup(curl);
        return;
    }
    // Shares the roster reply buffer. Safe because each callback fills and parses it
    // in one synchronous call, so the two readings never interleave in it.
    g_acRosterBody[0] = EOS;
    new bytes = curl_get_response_body(curl, g_acRosterBody, charsmax(g_acRosterBody));
    curl_easy_cleanup(curl);
    g_acRosterBody[AC_ROSTER_BODY_SIZE - 1] = EOS;
    ac_nudge_render(bytes);
    // g_acCurlHeaders is persistent — never free here (async-safety, same principle as g_curlHeaders).
}

// Same contract gate as the go-live reading: one row per id asked, each echoing the
// bytes sent, liveness readable on every row. A reply that breaks it nudges nobody,
// because telling a player who IS running the client to start it is the wrong
// direction to fail in.
stock ac_nudge_render(bytes) {
    if (!g_matchPending || !g_acArmActive || !g_acNudgeAskNonce[0] || !equal(g_acNudgeAskNonce, g_acArmNonce)) {
        log_ktp("event=AC_NUDGE_DISCARDED reason=phase_moved requested=%s current=%s pending=%d",
            g_acNudgeAskNonce, g_acArmNonce, g_matchPending ? 1 : 0);
        return;
    }

    // A reply that filled the buffer may have lost rows; the go-live render refuses it too.
    if (bytes >= AC_ROSTER_BODY_SIZE - 1) {
        log_ktp("event=AC_NUDGE_UNREADABLE reason=truncated bytes=%d asked=%d", bytes, g_acNudgeAskNum);
        return;
    }
    new arrTag[] = AC_ROSTER_SESSIONS_TAG;
    new p = contain(g_acRosterBody, arrTag);
    new ttl = ac_roster_parse_ttl();
    if (p == -1 || ttl <= 0) {
        log_ktp("event=AC_NUDGE_UNREADABLE reason=unparsed bytes=%d sessions_marker=%s ttl=%d asked=%d",
            bytes, p == -1 ? "absent" : "present", ttl, g_acNudgeAskNum);
        return;
    }
    p += strlen(arrTag);

    new bool:listed[AC_ARM_MAX_IDS], bool:live[AC_ARM_MAX_IDS];
    for (new i = 0; i < g_acNudgeAskNum; i++) {
        listed[i] = false;
        live[i] = false;
    }
    new rows = 0, echoed = 0, activeMissing = 0;
    new sidTag[] = AC_ROSTER_SID_TAG;

    while (g_acRosterBody[p] && g_acRosterBody[p] != ']') {
        if (g_acRosterBody[p] != '{') {
            p++;
            continue;
        }
        new objStart = p + 1;
        new objEnd = ac_roster_object_end(objStart);
        new saved = g_acRosterBody[objEnd];
        g_acRosterBody[objEnd] = EOS;

        new sid[AC_LIVE_ID_SIZE];
        sid[0] = EOS;
        new rel = contain(g_acRosterBody[objStart], sidTag);
        if (rel != -1) {
            new at = objStart + rel + strlen(sidTag);
            new n = 0;
            while (g_acRosterBody[at + n] && g_acRosterBody[at + n] != '"' && n < charsmax(sid)) {
                sid[n] = g_acRosterBody[at + n];
                n++;
            }
            sid[n] = EOS;
        }
        new bool:activeTrue  = (contain(g_acRosterBody[objStart], "^"active^":true")  != -1);
        new bool:activeFalse = (contain(g_acRosterBody[objStart], "^"active^":false") != -1);
        if (!activeTrue && !activeFalse) activeMissing++;

        g_acRosterBody[objEnd] = saved;
        p = (g_acRosterBody[objEnd] == '}') ? objEnd + 1 : objEnd;

        if (!sid[0]) continue;
        rows++;
        for (new i = 0; i < g_acNudgeAskNum; i++) {
            if (listed[i] || !equal(g_acNudgeAskIds[i], sid)) continue;
            listed[i] = true;
            live[i] = activeTrue;
            echoed++;
            break;
        }
    }

    if (rows != g_acNudgeAskNum || echoed != rows || activeMissing > 0) {
        log_ktp("event=AC_NUDGE_UNREADABLE reason=contract rows=%d echoed=%d asked=%d active_missing=%d",
            rows, echoed, g_acNudgeAskNum, activeMissing);
        return;
    }

    new liveNum = 0, nudged = 0, gone = 0, offTeam = 0, memoFull = 0;
    for (new i = 0; i < g_acNudgeAskNum; i++) {
        if (live[i]) {
            liveNum++;
            continue;
        }
        // A slot is not an identity: re-read the authid before telling anyone anything.
        new slot = g_acNudgeAskSlots[i];
        if (!is_user_connected(slot)) {
            gone++;
            continue;
        }
        new nowSid[AC_LIVE_ID_SIZE];
        get_user_authid(slot, nowSid, charsmax(nowSid));
        if (!equal(nowSid, g_acNudgeAskIds[i])) {
            gone++;
            continue;
        }
        new side = get_user_team(slot);
        if (side != 1 && side != 2) {
            offTeam++;
            continue;
        }
        if (ac_nudge_already(nowSid)) continue;
        // Without a memo slot the once-per-phase limit cannot hold, so say nothing.
        if (g_acNudgedNum >= AC_NUDGE_MEMO_MAX) {
            memoFull++;
            continue;
        }
        copy(g_acNudged[g_acNudgedNum], charsmax(g_acNudged[]), nowSid);
        g_acNudgedNum++;
        client_print(slot, print_chat, "[KTP] Start your KTP AC client - this official match is about to go live.");
        log_ktp("event=AC_NUDGE_PLAYER nonce=%s steamid=%s", g_acNudgeAskNonce, nowSid);
        nudged++;
    }

    log_ktp("event=AC_NUDGE_DONE nonce=%s asked=%d live=%d nudged=%d gone=%d off_team=%d memo_full=%d already_told=%d",
        g_acNudgeAskNonce, g_acNudgeAskNum, liveNum, nudged, gone, offTeam, memoFull, g_acNudgedNum);
}

// Mark a match ended on the KTPAntiCheat API. Idempotent — only updates rows with ended_at IS NULL.
// Full no-outbound boundary for a contained .testmatch. Counts make the backing
// arrays unreadable, so clearing the counters/heads/caches is both sufficient
// and far cheaper than zeroing hundreds of retained rows in the RCON frame.
// Keep this separate from the production drains: their loss counters must live
// until the SEND log/payload reports them, while test data must never cross into
// the next match.
#if defined KTP_TEST_MODE
stock ktp_reset_test_ac_state() {
    new sw = g_swCount;
    new swDropped = g_swDropped;
    new hit = g_hitCount;
    new hitDropped = g_hitDropped;
    new fire = g_fireCount;
    new fireDropped = g_fireDropped;

    timeline_buffers_drain();
    g_swDropped = 0;
    g_hitDropped = 0;

    fire_batch_reset();
    g_aimFlushCursor = 1;
    g_fireFlushCursor = 1;
    g_baselineMatchId[0] = EOS;

    // Payloads are scratch, but clearing their first cell makes the test
    // boundary explicit and prevents a readback/debug path from exposing an
    // earlier match after all authoritative counts have gone to zero.
    g_acAnnouncePayload[0] = EOS;
    g_acEndPayload[0] = EOS;
    g_acEndMatchId[0] = EOS;
    g_acEndAttempts = 0;
    g_acLiveBody[0] = EOS;
    ac_announce_state_reset();
    g_weaponTimelineJsonBuf[0] = EOS;
    g_aimGeometryJsonBuf[0] = EOS;
    g_fireJsonBuf[0] = EOS;

    new aimReset = 0;
    #if defined HAS_DODX
    for (new i = 1; i <= MAX_PLAYERS; i++) {
        if (is_user_connected(i) && dodx_reset_aim_stats(i)) aimReset++;
    }
    #endif

    log_ktp("event=TESTMATCH_AC_STATE_RESET sw=%d sw_dropped=%d hit=%d hit_dropped=%d fire=%d fire_dropped=%d aim_players=%d",
        sw, swDropped, hit, hitDropped, fire, fireDropped, aimReset);
}
#endif

stock send_ac_match_end(const matchId[]) {
#if defined KTP_TEST_MODE
    if (g_testMatchActive) {
        ktp_reset_test_ac_state();
        log_ktp("event=TESTMATCH_OUTBOUND_SUPPRESSED sink=ac_end match_id=%s", matchId);
        return;
    }
#endif
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0] || !matchId[0] || !g_acServerEndpoint[0]) return;

    // 0.5.0 — drain any pending weapon-timeline events BEFORE marking the
    // match ended. Otherwise the next 30s periodic flush would either
    // (a) see an empty match_id and drop the events on the floor, or
    // (b) attribute the events to a different match if a new one started.
    // Order matters: drain → mark ended. All three streams, the aim windows
    // included: each one discards its buffer once the id is gone.
    send_ac_batches();

    // Carried for symmetry and forward-compatibility only: today's
    // MatchEndRequest has no matchType and /api/match/end never writes the
    // column, so this field is inert until the API adopts it. The announce
    // path is what establishes the type. Unknown JSON members are ignored.
    new acMatchType[AC_MATCH_TYPE_SIZE];
    get_ac_match_type_key(g_matchType, acMatchType, charsmax(acMatchType));

    formatex(g_acEndPayload, charsmax(g_acEndPayload),
        "{^"matchId^":^"%s^",^"serverEndpoint^":^"%s^",^"matchType^":^"%s^"}",
        matchId, g_acServerEndpoint, acMatchType);

    copy(g_acEndMatchId, charsmax(g_acEndMatchId), matchId);
    g_acEndAttempts = 0;
    ac_end_post();
}

// Posts g_acEndPayload for g_acEndMatchId. The id rides the request so a late
// callback for an earlier match can neither confirm nor clear the current one.
stock ac_end_post() {
    g_acEndAttempts++;

    new url[256];
    formatex(url, charsmax(url), "%s/api/match/end", g_acApiBaseUrl);

    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=AC_MATCH_END_FAILED reason=curl_init_failed match_id=%s attempt=%d",
            g_acEndMatchId, g_acEndAttempts);
        return;
    }

    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_acCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_acEndPayload);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 3);

    log_ktp("event=AC_MATCH_END_SEND match_id=%s endpoint=%s attempt=%d",
        g_acEndMatchId, g_acServerEndpoint, g_acEndAttempts);
    new performRc = curl_easy_perform(curl, "ac_end_callback", g_acEndMatchId, sizeof(g_acEndMatchId));
    if (performRc != 0) ktp_curl_not_started(curl, "ac_end_callback", performRc);
}

public ac_end_callback(CURL:curl, CURLcode:code, const data[]) {
    new matchId[64];
    copy(matchId, charsmax(matchId), data);
    new httpCode = 0;

    if (code != CURLE_OK) {
        new error[128];
        curl_easy_strerror(code, error, charsmax(error));
        log_ktp("event=AC_MATCH_END_FAILED reason=curl curl_code=%d error='%s' match_id=%s endpoint=%s",
            _:code, error, matchId, g_acServerEndpoint);
    } else {
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, httpCode);
        if (httpCode >= 200 && httpCode < 300) {
            log_ktp("event=AC_MATCH_END_OK http=%d match_id=%s endpoint=%s", httpCode, matchId, g_acServerEndpoint);
        } else if (httpCode >= 400 && httpCode < 500) {
            // A definite refusal; sending the same body again cannot change it.
            log_ktp("event=AC_MATCH_END_REFUSED http=%d match_id=%s endpoint=%s", httpCode, matchId, g_acServerEndpoint);
        } else {
            log_ktp("event=AC_MATCH_END_FAILED reason=http http=%d match_id=%s endpoint=%s",
                httpCode, matchId, g_acServerEndpoint);
        }
    }

    if (httpCode >= 200 && httpCode < 500 && equal(matchId, g_acEndMatchId)) {
        g_acEndMatchId[0] = EOS;
    }

    curl_easy_cleanup(curl);
    // g_acCurlHeaders is persistent — never free here (async-safety, same principle as g_curlHeaders).
}

// Armed from plugin_cfg: an end sent just before a map load can time out while the
// load holds the game thread, and the API then keeps re-serving the match as current.
public task_ac_end_retry() {
    if (!g_acEndMatchId[0]) return;
    if (g_acEndAttempts >= AC_END_MAX_ATTEMPTS) {
        log_ktp("event=AC_MATCH_END_GIVEUP match_id=%s endpoint=%s attempts=%d",
            g_acEndMatchId, g_acServerEndpoint, g_acEndAttempts);
        g_acEndMatchId[0] = EOS;
        return;
    }
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0] || !g_acServerEndpoint[0]) return;
    log_ktp("event=AC_MATCH_END_RETRY match_id=%s endpoint=%s attempt=%d",
        g_acEndMatchId, g_acServerEndpoint, g_acEndAttempts + 1);
    ac_end_post();
}

// ================ 0.5.0 Weapon Timeline Batch Flush ================
// Builds the JSON payload from the ring buffers and POSTs to
// /api/match/weapon-timeline-batch. Called from the periodic flush task +
// at match end. Clears the buffers on send regardless of HTTP outcome —
// retries on transient API outage would risk infinite buffer growth, and
// the 30d retention on the API side means brief gaps are acceptable.
stock send_ac_weapon_timeline_batch() {
#if defined KTP_TEST_MODE
    if (g_testMatchActive) {
        g_swCount = 0;
        g_hitCount = 0;
        return;
    }
#endif
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0] || !g_acServerEndpoint[0]) return;
    if (g_swCount == 0 && g_hitCount == 0) return;

    new matchId[64];
    dodx_get_match_id(matchId, charsmax(matchId));
    if (!matchId[0]) {
        // No active match. If baseline-mode is on, fall back to a synthetic
        // match_id so spray-baseline captures still upload; otherwise drain
        // the buffers silently (warmup/pre-match events shouldn't be
        // associated with whatever future match-id eventually gets assigned).
        if (get_pcvar_num(g_cvarAcBaselineMode) > 0) {
            if (!g_baselineMatchId[0]) {
                formatex(g_baselineMatchId, charsmax(g_baselineMatchId),
                    "baseline-%s-%d", g_serverHostname, get_systime());
                log_ktp("event=AC_BASELINE_MATCH_ID_SYNTH match_id=%s", g_baselineMatchId);
            }
            copy(matchId, charsmax(matchId), g_baselineMatchId);
        } else {
            g_baselineMatchId[0] = EOS;     // session boundary — next enable gets fresh id
            timeline_buffers_drain();
            return;
        }
    }

    // Build JSON. formatex returns the bytes written; we accumulate the cursor
    // manually so we can chain efficiently. Both the buffer and the reserve come
    // from the TL_* arithmetic beside the ring declarations — never re-derive
    // either here, or the two drift and the tail gets cut mid-token.
    new pos = 0;
    new buflen = sizeof(g_weaponTimelineJsonBuf) - 1;
    new headroom = buflen - TL_END_RESERVE;

    pos += formatex(g_weaponTimelineJsonBuf[pos], buflen - pos,
        "{^"matchId^":^"%s^",^"switches^":[", matchId);

    // Oldest-first, i.e. insertion order. That is real-time order, but NOT tsMs
    // order across a changelevel: get_gametime() restarts on the new map while the
    // ring is not drained at a map change, so a batch spanning the halftime seam
    // carries tsMs running backwards mid-payload with no marker. firedAtUtc is
    // monotonic through it — resolve on that, never on tsMs alone.
    // The headroom guard would cut the NEWEST switches here, the opposite of the
    // ring's own policy, which is tolerable only because TL_JSON_BUF_SIZE is
    // derived to hold a full ring and the cut is unreachable. Break that
    // derivation and truncation silently starts discarding newest again.
    new emitted = 0;
    for (new n = 0; n < g_swCount && pos < headroom; n++) {
        new i = (g_swHead + n) % WEAPON_SW_BUFFER_SIZE;
        new ts_ms = floatround(g_swTimestamp[i] * 1000.0);
        pos += formatex(g_weaponTimelineJsonBuf[pos], buflen - pos,
            "%s{^"steamId^":^"%s^",^"weaponId^":%d,^"tsMs^":%d,^"firedAtUtc^":%d}",
            (emitted > 0 ? "," : ""),
            g_swSteamId[i], g_swWeaponId[i], ts_ms, g_swFiredAt[i]);
        emitted++;
    }
    new swEmitted = emitted;

    pos += formatex(g_weaponTimelineJsonBuf[pos], buflen - pos, "],^"hits^":[");

    emitted = 0;
    for (new i = 0; i < g_hitCount && pos < headroom; i++) {
        new ts_ms = floatround(g_hitTimestamp[i] * 1000.0);
        pos += formatex(g_weaponTimelineJsonBuf[pos], buflen - pos,
            "%s{^"attSteamId^":^"%s^",^"vicSteamId^":^"%s^",^"weaponId^":%d,^"tsMs^":%d,^"damage^":%d,^"hitplace^":%d,^"teamAttack^":%d,^"firedAtUtc^":%d}",
            (emitted > 0 ? "," : ""),
            g_hitAttSteamId[i], g_hitVicSteamId[i], g_hitWeaponId[i],
            ts_ms, g_hitDamage[i], g_hitHitplace[i], g_hitTeamAttack[i], g_hitFiredAt[i]);
        emitted++;
    }
    new hitEmitted = emitted;

    // Both losses ride with the batch, as the weapon-fire batch already does.
    // Switch loss previously existed only in the game-server log line, so a
    // consumer reading the stored rows could not tell a complete interval from a
    // half-empty one — absence of switches looked exactly like nobody switching.
    // Unknown members are ignored by the ingest, so this is safe to ship ahead of
    // the column that stores it; TL_TAIL_BYTES is what keeps it from being cut.
    pos += formatex(g_weaponTimelineJsonBuf[pos], buflen - pos,
        "],^"droppedSwitches^":%d,^"truncatedSwitches^":%d,^"droppedHits^":%d,^"truncatedHits^":%d}",
        g_swDropped, g_swCount - swEmitted, g_hitDropped, g_hitCount - hitEmitted);

    new url[256];
    formatex(url, charsmax(url), "%s/api/match/weapon-timeline-batch", g_acApiBaseUrl);

    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=AC_ERROR reason='curl_init_failed' endpoint=weapon-timeline-batch");
        // Still clear buffers — retry would just keep failing and balloon memory.
        timeline_buffers_drain();
        return;
    }

    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_acCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_weaponTimelineJsonBuf);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 3);

    // sw/hit = emitted into the payload; *_buf = what was buffered; trunc_* =
    // buffered-but-not-emitted (JSON headroom guard); dropped_* = never
    // buffered (ring overflow). trunc/dropped sustained >0 during matches is
    // the signal to resize (W7 sizing gate).
    log_ktp("event=AC_WEAPON_TIMELINE_SEND match_id=%s sw=%d hit=%d sw_buf=%d hit_buf=%d trunc_sw=%d trunc_hit=%d dropped_sw=%d dropped_hit=%d bytes=%d",
        matchId, swEmitted, hitEmitted, g_swCount, g_hitCount,
        g_swCount - swEmitted, g_hitCount - hitEmitted, g_swDropped, g_hitDropped, pos);

    new request[AcBatchRequest];
    request[AC_BATCH_KIND] = AC_BATCH_TIMELINE;
    request[AC_BATCH_BYTES] = pos;
    new performRc = curl_easy_perform(curl, "ac_callback", request, sizeof(request));
    if (performRc != 0) ktp_curl_not_started(curl, "ac_callback", performRc);

    timeline_buffers_drain();
    // Counters may be zeroed only here — the SEND line above just reported them.
    g_swDropped = 0;
    g_hitDropped = 0;
}

// =============== Aim-geometry batch (blind audit 2.4 / 2.6) ===============
// DODX samples sustained-fire aim geometry and ground contact once per usercmd
// and holds it in fixed per-player storage. This drains that to the API on the
// same cadence as the weapon timeline.
//
// SHAPE ONLY, NO JUDGEMENT — here or in DODX. Both layers are public, so a
// threshold in either is a published threshold and a reader can sit just
// outside it. What the numbers mean is decided server-side.
//
// Reset regardless of HTTP outcome, matching the sibling batch above: DODX's
// buffer is fixed-size and evicts by smallest residual, so a retry would not
// recover anything and WOULD re-send windows the API already stored.
stock send_ac_aim_geometry_batch() {
#if defined KTP_TEST_MODE
    if (g_testMatchActive) return;
#endif
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0] || !g_acServerEndpoint[0]) return;

    new matchId[64];
    dodx_get_match_id(matchId, charsmax(matchId));
    // No synthetic-id fallback here, unlike the weapon timeline: baseline mode
    // exists to capture spray patterns on demand, and aim geometry outside a
    // match is warmup noise that would dilute the very distribution this feeds.
    if (!matchId[0]) {
        for (new i = 1; i <= MAX_PLAYERS; i++)
            if (is_user_connected(i)) dodx_reset_aim_stats(i);
        return;
    }

    new pos = 0;
    new buflen = sizeof(g_aimGeometryJsonBuf) - 1;
    pos += formatex(g_aimGeometryJsonBuf[pos], buflen - pos,
        "{^"matchId^":^"%s^",^"server^":^"%s^",^"players^":[", matchId, g_acServerEndpoint);

    new stats[4], win[4], authid[40];
    new emitted = 0, windowsEmitted = 0, truncated = 0;

    // Start where the last flush stopped, so a full payload sheds a different player
    // each interval instead of the same one forever.
    //
    // The cursor's correctness rests on truncation being MONOTONE: once the headroom
    // test trips it can never untrip, because the shed path does not advance `pos`.
    // That is what makes "one past the last emitted" the same slot as "the first one
    // shed". If anything ever makes a shed player consume buffer -- emitting a stub
    // row, say -- the cursor silently stops pointing at the first shed player and the
    // rotation stops being fair.
    //
    // Walk from a start slot taken once; the cursor moves inside the loop, and
    // reading it per step skips and revisits slots (see the weapon-fire flush).
    new startId = g_aimFlushCursor;
    for (new step = 0; step < MAX_PLAYERS; step++) {
        new id = 1 + ((startId - 1 + step) % MAX_PLAYERS);
        if (!is_user_connected(id) || is_user_bot(id)) continue;
        if (!dodx_get_aim_stats(id, stats)) continue;

        // Nothing observed is not the same as nothing to say -- but it is not
        // worth a row either, and an empty row per player per interval would be
        // most of the payload on a quiet server.
        if (stats[0] == 0 && stats[2] == 0) { dodx_reset_aim_stats(id); continue; }

        get_user_authid(id, authid, charsmax(authid));

        // Headroom for this player's windows plus the closing braces. Count the
        // shed players rather than breaking silently -- a bounded table that drops
        // rows without saying so reads as "nothing to report".
        if (pos > buflen - AIM_ROW_MAX) {
            truncated++;
            continue;
        }

        if (emitted > 0) pos += formatex(g_aimGeometryJsonBuf[pos], buflen - pos, ",");
        pos += formatex(g_aimGeometryJsonBuf[pos], buflen - pos,
            "{^"steamId^":^"%s^",^"windows^":%d,^"groundTouches^":%d,^"shortestGroundMs^":%d,^"w^":[",
            authid, stats[0], stats[2], stats[3]);

        // stats[1] is DODX's keptCount, bounded by ITS KEEP_WINDOWS. If the module
        // ever retains more than this plugin budgeted for, the row exceeds AIM_ROW_MAX
        // and the payload malforms silently with truncated=0 -- so say it out loud
        // rather than rely on the two constants being kept in step by hand.
        if (stats[1] > AIM_KEEP_WINDOWS && !g_aimKeepMismatchLogged) {
            g_aimKeepMismatchLogged = true;
            log_ktp("event=AC_AIM_KEEP_MISMATCH module_kept=%d plugin_budget=%d",
                    stats[1], AIM_KEEP_WINDOWS);
        }

        new wEmitted = 0;
        for (new slot = 0; slot < stats[1] && wEmitted < AIM_KEEP_WINDOWS; slot++) {
            if (!dodx_get_aim_window(id, slot, win)) continue;
            if (wEmitted > 0) pos += formatex(g_aimGeometryJsonBuf[pos], buflen - pos, ",");
            // dur ms, slope milli-deg/s, residual micro-deg, samples. Integers
            // end to end: a float round-trip through Pawn and JSON is where a
            // comparison silently shifts.
            pos += formatex(g_aimGeometryJsonBuf[pos], buflen - pos,
                "[%d,%d,%d,%d]", win[0], win[1], win[2], win[3]);
            wEmitted++;
            windowsEmitted++;
        }

        pos += formatex(g_aimGeometryJsonBuf[pos], buflen - pos, "]}");
        emitted++;
        dodx_reset_aim_stats(id);
        g_aimFlushCursor = 1 + (id % MAX_PLAYERS);
    }

    pos += formatex(g_aimGeometryJsonBuf[pos], buflen - pos, "]}");

    if (emitted == 0) return;

    new url[256];
    formatex(url, charsmax(url), "%s/api/match/aim-geometry-batch", g_acApiBaseUrl);

    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=AC_ERROR reason='curl_init_failed' endpoint=aim-geometry-batch");
        return;
    }

    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_acCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_aimGeometryJsonBuf);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 3);

    // truncated>0 sustained is the signal to resize, the same way the weapon
    // timeline's trunc_/dropped_ counters are.
    log_ktp("event=AC_AIM_GEOMETRY_SEND match_id=%s players=%d windows=%d truncated=%d bytes=%d",
        matchId, emitted, windowsEmitted, truncated, pos);
    if (truncated > 0) {
        log_ktp("event=AC_AIM_GEOMETRY_TRUNCATED players_shed=%d bytes=%d cap=%d",
            truncated, pos, buflen);
    }

    new request[AcBatchRequest];
    request[AC_BATCH_KIND] = AC_BATCH_AIM;
    request[AC_BATCH_BYTES] = pos;
    new performRc = curl_easy_perform(curl, "ac_callback", request, sizeof(request));
    if (performRc != 0) ktp_curl_not_started(curl, "ac_callback", performRc);
}

// =============== Weapon-fire batch flush (miss denominator) ===============
// Drains the shot ring to the API on the shared cadence. Reset regardless of
// HTTP outcome, matching the siblings. No synthetic-id fallback — same
// reasoning as the aim geometry: a shot outside a match must not borrow or
// invent a match id, because a wrong denominator deflates that match's
// accuracy for real players. Discard, and clear the counters.
//
// The loss counters ride IN the payload, unlike the siblings' log-only
// counters: an undercounted denominator with a fully-recorded hit stream
// inflates accuracy — the accusing direction — so the API must be able to see
// that an interval was lossy without reading game-server logs.
stock send_ac_weapon_fire_batch() {
    if (!g_acApiBaseUrl[0] || !g_acServerSecret[0] || !g_acServerEndpoint[0]) return;
    if (g_fireCount == 0) {
        if (g_fireRosterCount || g_fireDropped) fire_batch_reset();
        return;
    }

    new matchId[64];
    dodx_get_match_id(matchId, charsmax(matchId));
    if (!matchId[0]) {
        fire_batch_reset();
        return;
    }

    new pos = 0;
    new buflen = sizeof(g_fireJsonBuf) - 1;
    pos += formatex(g_fireJsonBuf[pos], buflen - pos,
        "{^"matchId^":^"%s^",^"server^":^"%s^",^"players^":[", matchId, g_acServerEndpoint);

    new emitted = 0, shotsEmitted = 0, geomEmitted = 0, truncPlayers = 0, truncShots = 0;

    // Rotate the start slot so a full payload sheds a different player each
    // interval. Rows group by the roster entry's capture slot; an entry whose
    // player already disconnected still emits — its identity was captured at
    // fire time, which is exactly why the roster exists.
    //
    // The walk reads a start slot taken ONCE, never the live cursor. The cursor is
    // advanced inside the loop, and deriving `slot` from it made each step jump past
    // the slot after every emitted row: slots were visited twice (a player's whole
    // shot list sent twice) or never (shots silently gone, counted nowhere).
    new startSlot = g_fireFlushCursor;
    for (new step = 0; step < MAX_PLAYERS; step++) {
        new slot = 1 + ((startSlot - 1 + step) % MAX_PLAYERS);
        for (new r = 0; r < g_fireRosterCount; r++) {
            if (g_fireRosterSlot[r] != slot) continue;
            if (g_fireRosterShots[r] == 0) continue;

            // Exact headroom for THIS row plus the closing literal. Count what
            // is shed rather than breaking silently; the shed path must not
            // advance pos, or the cursor stops pointing at the first shed slot.
            new need = FIRE_ROW_BYTES + g_fireRosterShots[r] * FIRE_SHOT_BYTES
                     + g_fireRosterGeomShots[r] * FIRE_GEOM_EXTRA_BYTES + FIRE_TAIL_BYTES;
            if (pos > buflen - need) {
                truncPlayers++;
                truncShots += g_fireRosterShots[r];
                continue;
            }

            if (emitted > 0) pos += formatex(g_fireJsonBuf[pos], buflen - pos, ",");
            pos += formatex(g_fireJsonBuf[pos], buflen - pos,
                "{^"steamId^":^"%s^",^"shots^":[", g_fireRosterAuthid[r]);

            new sEmitted = 0;
            for (new i = 0; i < g_fireCount; i++) {
                if (g_fireRosterIdx[i] != r) continue;
                if (sEmitted > 0) pos += formatex(g_fireJsonBuf[pos], buflen - pos, ",");
                // 3-wide or 9-wide; the API accepts exactly those two shapes and
                // asserts the 9-wide order on ingest. A shot whose read returned 0
                // ships 3-wide — NULL geometry — and nothing may widen it later.
                if (g_fireHasGeom[i]) {
                    // [weaponId, tsMs, firedAtUtc, err_udeg, range_units,
                    //  tgt_angvel_mdps, sight_gap_ms, hitgroup, trace_start_units]
                    pos += formatex(g_fireJsonBuf[pos], buflen - pos, "[%d,%d,%d,%d,%d,%d,%d,%d,%d]",
                        g_fireWeaponId[i], floatround(g_fireTimestamp[i] * 1000.0), g_fireFiredAt[i],
                        g_fireGeom[i][0], g_fireGeom[i][1], g_fireGeom[i][2],
                        g_fireGeom[i][3], g_fireGeom[i][4], g_fireGeom[i][5]);
                    geomEmitted++;
                } else {
                    // weapon id, gametime ms, wall-clock seconds. Integers end to
                    // end, like the aim windows.
                    pos += formatex(g_fireJsonBuf[pos], buflen - pos, "[%d,%d,%d]",
                        g_fireWeaponId[i], floatround(g_fireTimestamp[i] * 1000.0), g_fireFiredAt[i]);
                }
                sEmitted++;
            }

            pos += formatex(g_fireJsonBuf[pos], buflen - pos, "]}");
            emitted++;
            shotsEmitted += sEmitted;
            g_fireFlushCursor = 1 + (slot % MAX_PLAYERS);
        }
    }

    // Counters close the object rather than open it — they are only known
    // after the rows are built, and JSON keys are unordered.
    pos += formatex(g_fireJsonBuf[pos], buflen - pos,
        "],^"dropped^":%d,^"truncatedShots^":%d}", g_fireDropped, truncShots);

    new url[256];
    formatex(url, charsmax(url), "%s/api/match/weapon-fire-batch", g_acApiBaseUrl);

    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=AC_ERROR reason='curl_init_failed' endpoint=weapon-fire-batch");
        fire_batch_reset();
        return;
    }

    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_acCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_fireJsonBuf);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 3);

    // trunc_/dropped_ sustained >0 during matches is the resize signal, same
    // as the sibling batches. geom_rejected>0 means the module returned a sample
    // that contradicted its own contract — a module bug worth noticing, never a
    // reason to ship the sample.
    log_ktp("event=AC_WEAPON_FIRE_SEND match_id=%s players=%d shots=%d shots_geom=%d shots_buf=%d trunc_players=%d trunc_shots=%d dropped=%d geom_rejected=%d bytes=%d",
        matchId, emitted, shotsEmitted, geomEmitted, g_fireCount, truncPlayers, truncShots, g_fireDropped, g_fireGeomRejected, pos);
    // Every buffered shot is emitted once or counted as truncated. A rotation bug once
    // broke this on nearly every flush while the SEND line showed it, unread -- so name
    // the break instead of leaving it to arithmetic nobody does.
    if (shotsEmitted + truncShots != g_fireCount) {
        log_ktp("event=AC_WEAPON_FIRE_ACCOUNTING_MISMATCH match_id=%s shots=%d trunc_shots=%d shots_buf=%d",
            matchId, shotsEmitted, truncShots, g_fireCount);
    }

    new request[AcBatchRequest];
    request[AC_BATCH_KIND] = AC_BATCH_FIRE;
    request[AC_BATCH_BYTES] = pos;
    new performRc = curl_easy_perform(curl, "ac_callback", request, sizeof(request));
    if (performRc != 0) ktp_curl_not_started(curl, "ac_callback", performRc);

    fire_batch_reset();
}

#endif  // HAS_CURL

// ================ 0.5.0 Weapon Timeline Forward Handlers ================
// Append-to-ring-buffer handlers for dod_client_weaponswitch + client_damage.
// Gated on: AC config loaded + active match + player alive + non-spectator.
// Overflow policy differs per stream, deliberately — see each handler. Both bump
// a dropped-counter, and both counters ride out with the batch.

// 0.10.135: shared append-time gate. Accepts "real match active" OR
// "baseline mode on". The previous gate (0.10.133/.134) probed
// dodx_get_match_id() only, which dropped every event before it could
// reach the ring buffer during a solo baseline session — the flush-side
// baseline branch then had empty buffers and emitted nothing.
//
// 0.10.141: the match-context half is a cached bool maintained by
// ktp_set_match_context() — this gate runs on every damage event and was
// paying a dodx_get_match_id() native call each time. The baseline-mode
// pcvar stays a live read (it can flip via rcon mid-session).
new bool:g_acTimelineMatchActive = false;

// INVARIANT: every dodx_set_match_id write in this plugin must go through
// this wrapper, or the cached bool desyncs from the real DODX match context.
stock ktp_set_match_context(const matchId[]) {
    dodx_set_match_id(matchId);
    g_acTimelineMatchActive = (matchId[0] != 0);
}

// "Official" = password-gated, results-bearing. COMPETITIVE (.ktp) and KTP_OT
// (.ktpOT) both require a password and are treated as official for pause gating
// and the ktp_match_competitive cvar. Spelling that set out per-site is how
// .ktpOT ended up cancellable by any player while .ktp was protected — check
// this predicate instead of comparing to MATCH_TYPE_COMPETITIVE by hand.
// DRAFT_OT is deliberately NOT official: it takes no password.
stock bool: is_official_match_type(MatchType: t) {
    return (t == MATCH_TYPE_COMPETITIVE || t == MATCH_TYPE_KTP_OT);
}

// INVARIANT: every match-teardown exit must close the match through here.
// Two consumers have to learn a match ended — HLStatsX (the KTP_MATCH_END log
// line) and the AC API (send_ac_match_end) — and they are independent sinks.
// Telling one but not the other is not hypothetical; both directions shipped:
//   - OT-decisive and OT-round-limit ends told the AC API but never logged
//     KTP_MATCH_END, so hlstats.pl's match context never cleared and every
//     post-match kill was attributed to the finished match.
//   - .cancel / .forcereset / the abandoned-match path logged KTP_MATCH_END but
//     never told the AC API, leaving ktp_ac_match_index.ended_at NULL forever.
//     /api/match/current then re-serves that orphan once a later match ends
//     properly, so clients stamp a dead match_id and their weapon timeline
//     comes back empty.
// Route new exits through this stock rather than hand-rolling the block again.
//
// Deliberately NOT idempotent: /api/match/end already dedups server-side
// (UPDATE ... WHERE ended_at IS NULL, enqueue gated on affected>0), and a
// client-side latch would suppress a legitimate re-close.
//
// Each of the three steps keeps the gating it NEEDS, which the old hand-rolled
// copies disagreed about:
//   - flush + context-clear call dodx natives, so they stay dodx-gated.
//   - the KTP_MATCH_END log is unconditional. finalize_abandoned_match already
//     logged it outside the dodx guard while the regulation exit logged it
//     inside — an inconsistency, and the unconditional form is the correct one:
//     HLStatsX's match closure must not depend on the stats module being loaded.
//     (No observable delta on the fleet, where g_hasDodxStatsNatives is always
//     true; it only differs on a dodx-less server, in the safer direction.)
//   - the AC announce needs only curl, never dodx.
//
// statusKey is "status" or "reason" (the abandoned path uses "reason"); pass ""
// for the bare form. hlstats.pl's getProperties() reads only matchid+map, so the
// key is human-facing — but it's preserved per-site rather than unified, to keep
// this refactor non-behavioral for log readers and greps.
// Turn the stats plugin's shot-registration diagnostics on or off for THIS
// match. The stats plugin owns ktp_stats_shot_detail and defaults it to 0;
// only this plugin knows the match type, so the policy lives here.
//
// Match-scoped state, so it obeys the teardown-exit invariant: enabled when the
// match context is set, and forced back to 0 through ktp_match_teardown_notify()
// rather than at each exit. Failing closed matters because a 12-man and a scrim
// can share a server -- a flag left on would quietly widen collection to a match
// type nobody opted in.
//
// Resolved through get_cvar_pointer rather than server_cmd: if the stats plugin
// is not loaded the cvar does not exist, and this stays silent instead of
// spraying unknown-command noise into every match's console.
stock ktp_apply_shot_detail(bool: live) {
    new p = get_cvar_pointer("ktp_stats_shot_detail");
    if (!p) return;  // stats plugin absent -- nothing to gate

    new want = 0;
    if (live && g_cvarShotDetailTypes) {
        new mask = get_pcvar_num(g_cvarShotDetailTypes);
        new bit  = 1 << _:g_matchType;
        want = (mask & bit) ? 1 : 0;
    }

    if (get_pcvar_num(p) == want) return;
    set_pcvar_num(p, want);
    log_ktp("event=SHOT_DETAIL_SET value=%d match_type=%d live=%d",
            want, _:g_matchType, live ? 1 : 0);
}

stock ktp_match_teardown_notify(const matchId[], const map[], const flushType[],
                                const statusKey[] = "", const statusValue[] = "") {
    // Before the id check: a freeze pause must not outlive the match even when
    // there is no id to close.
    ktp_clear_round_freeze();
    if (!matchId[0]) return;

    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        new flushed = dodx_flush_all_stats();
        new cleared = ktp_reset_all_wstats();
        log_ktp("event=STATS_FLUSH type=%s players=%d cleared=%d match_id=%s", flushType, flushed, cleared, matchId);
    }
    #endif

    if (statusKey[0])
        log_message("KTP_MATCH_END (matchid ^"%s^") (map ^"%s^") (%s ^"%s^")",
                    matchId, map, statusKey, statusValue);
    else
        log_message("KTP_MATCH_END (matchid ^"%s^") (map ^"%s^")", matchId, map);

    // ORDER IS LOAD-BEARING: the AC announce must run BEFORE the context clear.
    // send_ac_match_end() first drains the pending weapon-timeline batch, and
    // that drain reads dodx_get_match_id() — on an empty id with baseline mode
    // off it zeroes the ring buffers and returns. Clearing first therefore
    // silently discards up to WEAPON_FLUSH_INTERVAL (30s) of tail events, i.e.
    // the end of the deciding round, for every match.
    #if defined HAS_CURL
    send_ac_match_end(matchId);
    #endif

    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) ktp_set_match_context("");
    #endif

    // Match-scoped: every teardown exit routes through here, so this is the one
    // place it has to be dropped. Safe after the context clear -- it touches no
    // match id.
    ktp_apply_shot_detail(false);
}

// Lets window-keeping consumers (the HLTV recorder) close a match that ends without ktp_match_end.
stock fire_match_aborted(const matchId[], const map[], const reason[], matchType = -1) {
    if (!matchId[0]) return;
    if (matchType < 0) matchType = _:g_matchType;
    new ret;
    ExecuteForward(g_fwdMatchAborted, ret, matchId, map, matchType, reason);
}

stock bool: ac_timeline_should_record() {
    if (g_acTimelineMatchActive) return true;                 // real match active
    if (get_pcvar_num(g_cvarAcBaselineMode) > 0) return true; // solo baseline session
    return false;
}

public dod_client_weaponswitch(id, wpnew, wpnold) {
    if (!g_acApiBaseUrl[0]) return;             // AC integration disabled
    if (!is_user_alive(id)) return;             // dead or spectator
    if (get_user_team(id) == 0) return;         // explicit spectator filter
    if (!ac_timeline_should_record()) return;   // no match AND no baseline mode

    // wpnew is the DODW_* weapon ID being switched TO. wpnold is what they
    // had before. We only care about the destination weapon — the consumer
    // wants "what was equipped at time T", so wpnew gives us the answer.
    if (wpnew <= 0) return;

    // On overflow the OLDEST switch is discarded, not this one. A switch is a
    // state transition, so a gap corrupts forward in time: dropping the newest
    // left the consumer resolving the equipped weapon to a stale switch for the
    // rest of the interval and on into the next, while dropping the oldest keeps
    // the most recent transitions — the ones that decide what is equipped now.
    new idx;
    if (g_swCount < WEAPON_SW_BUFFER_SIZE) {
        idx = (g_swHead + g_swCount) % WEAPON_SW_BUFFER_SIZE;
        g_swCount++;
    } else {
        idx = g_swHead;
        g_swHead = (g_swHead + 1) % WEAPON_SW_BUFFER_SIZE;
        g_swDropped++;
    }

    new steam_id[32];
    get_user_authid(id, steam_id, charsmax(steam_id));
    copy(g_swSteamId[idx], charsmax(g_swSteamId[]), steam_id);
    g_swWeaponId[idx] = wpnew;
    g_swTimestamp[idx] = get_gametime();
    g_swFiredAt[idx] = get_systime();   // v2 firedAtUtc — wall-clock at record time
}

#if defined _dodx_included
// The ids dodx_get_shot_geom may be queried for, per its contract: hitscan
// firearms only. Grenades/rockets trace from the projectile, melee's geometry
// rides the damage path, and custom weapon ids (above the stock enum) are
// unknown types — none of those may be queried.
stock bool:is_hitscan_firearm(weapon) {
    switch (weapon) {
        case DODW_COLT, DODW_LUGER, DODW_GARAND, DODW_SCOPED_KAR, DODW_THOMPSON,
             DODW_STG44, DODW_SPRINGFIELD, DODW_KAR, DODW_BAR, DODW_MP40,
             DODW_MG42, DODW_30_CAL, DODW_M1_CARBINE, DODW_MG34, DODW_GREASEGUN,
             DODW_FG42, DODW_K43, DODW_ENFIELD, DODW_STEN, DODW_BREN, DODW_WEBLEY,
             DODW_SCOPED_FG42, DODW_FOLDING_CARBINE, DODW_SCOPED_ENFIELD:
            return true;
    }
    return false;
}
#endif

// Every weapon actuation, hit or miss. Gated on the real match context only —
// no baseline-mode arm, because the flush refuses a synthetic match id
// (aim-geometry reasoning) and shots buffered under baseline would only be
// discarded there.
public dod_client_weapon_fire(id, weapon, Float:gametime) {
    if (!g_acApiBaseUrl[0]) return;
    if (!g_acTimelineMatchActive) return;
    if (weapon <= 0) return;
    if (!is_user_alive(id)) return;
    if (get_user_team(id) == 0) return;

    // Read the shot's geometry FIRST — this handler performs no traces, and the
    // read must precede any it ever grows. The read is destructive and belongs
    // to THIS dispatch, so it also precedes the capacity checks: if the shot is
    // then dropped, its sample is consumed and lost (counted via dropped), which
    // is the safe direction — the alternative leaves a stash a later dispatch
    // could mispair with. hasGeom starts false and ONLY a 1-return, passing the
    // contract's own consistency rules, may set it; a 0 stays NULL forever and
    // no prior sample can stand in.
    new bool:hasGeom = false;
#if defined _dodx_included
    new geom[6];
    if (is_hitscan_firearm(weapon)) {
        hasGeom = (dodx_get_shot_geom(id, weapon, geom) == 1);
        // Contract self-consistency: [2] and [3] are -1 together or not at all,
        // the four magnitudes cannot be negative, and each bounded field must fit
        // the digit width the byte budget reserves for it. A sample violating any
        // of that is a module bug — demote to NULL, never repair or ship it.
        if (hasGeom && ((geom[2] == -1) != (geom[3] == -1)
                || geom[0] < 0 || geom[0] > FIRE_MAX_ERR
                || geom[1] < 0 || geom[1] > FIRE_MAX_RANGE
                || geom[2] < -1 || geom[3] < -1
                || geom[4] < 0 || geom[4] > FIRE_MAX_HITGROUP
                || geom[5] < 0 || geom[5] > FIRE_MAX_STARTOFF)) {
            hasGeom = false;
            g_fireGeomRejected++;
        }
    }
#endif

    if (g_fireCount >= FIRE_BUFFER_SIZE) {
        g_fireDropped++;
        return;
    }

    new authid[32];
    get_user_authid(id, authid, charsmax(authid));

    // Resolve the slot to a roster entry, verifying the identity rather than
    // trusting the cache: the compare catches a recycled slot the reset hooks
    // somehow missed AND an authid that resolved after the first shot.
    new r = g_fireSlotCache[id];
    if (r < 0 || r >= g_fireRosterCount || !equal(g_fireRosterAuthid[r], authid)) {
        if (g_fireRosterCount >= FIRE_ROSTER_SIZE) {
            g_fireDropped++;
            return;
        }
        r = g_fireRosterCount++;
        copy(g_fireRosterAuthid[r], charsmax(g_fireRosterAuthid[]), authid);
        g_fireRosterSlot[r] = id;
        g_fireRosterShots[r] = 0;
        g_fireRosterGeomShots[r] = 0;
        g_fireSlotCache[id] = r;
    }

    g_fireRosterIdx[g_fireCount] = r;
    g_fireWeaponId[g_fireCount] = weapon;
    g_fireTimestamp[g_fireCount] = gametime;   // capture-time clock, not handler-time
    g_fireFiredAt[g_fireCount] = get_systime();
    // Assigned unconditionally: this slot's flag must come from this shot's read,
    // not from whatever a previous interval left in the ring.
    g_fireHasGeom[g_fireCount] = hasGeom;
#if defined _dodx_included
    if (hasGeom) {
        for (new c = 0; c < 6; c++) g_fireGeom[g_fireCount][c] = geom[c];
        g_fireRosterGeomShots[r]++;
    }
#endif
    g_fireCount++;
    g_fireRosterShots[r]++;
}

public client_damage(att, vic, dmg, wpn, hitplace, TA) {
    if (!g_acApiBaseUrl[0]) return;
    if (!is_user_alive(att) || !is_user_alive(vic)) return;
    if (get_user_team(att) == 0 || get_user_team(vic) == 0) return;
    if (!ac_timeline_should_record()) return;
    if (wpn <= 0) return;

    // Discards the incoming hit, deliberately unlike the switch ring above. A hit
    // is a self-contained event, so losing one costs exactly itself and no policy
    // recovers it; a switch is a state transition whose loss propagates forward.
    // Do not "fix" this asymmetry — it is the difference between the two streams.
    if (g_hitCount >= WEAPON_HIT_BUFFER_SIZE) {
        g_hitDropped++;
        return;
    }

    new att_id[32], vic_id[32];
    get_user_authid(att, att_id, charsmax(att_id));
    get_user_authid(vic, vic_id, charsmax(vic_id));
    copy(g_hitAttSteamId[g_hitCount], charsmax(g_hitAttSteamId[]), att_id);
    copy(g_hitVicSteamId[g_hitCount], charsmax(g_hitVicSteamId[]), vic_id);
    g_hitWeaponId[g_hitCount] = wpn;
    g_hitTimestamp[g_hitCount] = get_gametime();
    g_hitFiredAt[g_hitCount] = get_systime();   // v2 firedAtUtc — wall-clock at record time
    g_hitDamage[g_hitCount] = dmg;
    g_hitHitplace[g_hitCount] = hitplace;
    g_hitTeamAttack[g_hitCount] = TA;
    g_hitCount++;
}

public task_flush_weapon_timeline() {
#if defined HAS_CURL
    // First: an unconfirmed announce means every batch below lands under a match_id
    // the AC cannot resolve, so re-announcing is the precondition for the rest.
    ac_announce_reannounce_if_unconfirmed();

    send_ac_batches();
#endif
}

#if defined HAS_CURL
// Every batch reads dodx_get_match_id() and discards its buffer when it is empty,
// so any exit that clears the match context must call this first.
stock send_ac_batches() {
    send_ac_weapon_timeline_batch();
    // Same cadence, same task: a second timer would drift against this one and
    // make two payloads describing the same interval disagree about its bounds.
    send_ac_aim_geometry_batch();
    send_ac_weapon_fire_batch();
}
#endif

// ================= INI map→cfg =================
stock load_map_mappings() {
    for (new i = 0; i < MAX_MAP_ROWS; i++) { g_mapKeys[i][0] = EOS; g_mapCfgs[i][0] = EOS; }
    g_mapRows = 0;

    new path[192];
    get_pcvar_string(g_cvarMapsFile, path, charsmax(path));

    new fp = fopen(path, "rt");
    if (!fp) {
        log_ktp("event=MAPS_LOAD status=error reason='file_not_found' path='%s'", path);
        return;
    }

    new line[256], key[96], val[128], added = 0;
    new currentSection[64];
    currentSection[0] = EOS;

    while (!feof(fp) && added < MAX_MAP_ROWS) {
        fgets(fp, line, charsmax(line));
        trim(line);

        // Skip empty lines and comments
        if (!line[0] || line[0] == ';' || line[0] == '#') continue;

        // Check for INI section header [mapname]
        if (line[0] == '[') {
            new closeBracket = contain(line, "]");
            if (closeBracket > 1) {
                copy(currentSection, min(closeBracket - 1, charsmax(currentSection)), line[1]);
                trim(currentSection);
                strip_bsp_suffix(currentSection);
                strtolower_inplace(currentSection);
            }
            continue;
        }

        // Parse key=value pairs within sections
        new eq = contain(line, "=");
        if (eq <= 0) continue;

        copy(key, min(eq, charsmax(key)), line);
        trim(key);
        copy(val, charsmax(val), line[eq + 1]);
        trim(val);

        if (!key[0] || !val[0]) continue;

        // Only process "config" key and only if we have a current section
        if (equal(key, "config") && currentSection[0]) {
            copy(g_mapKeys[added], charsmax(g_mapKeys[]), currentSection);
            copy(g_mapCfgs[added], charsmax(g_mapCfgs[]), val);
            added++;
            currentSection[0] = EOS; // Reset to prevent duplicate entries
        }
    }
    fclose(fp);

    g_mapRows = added;

    // Sort by key length descending so longer (more specific) keys match first
    // This prevents "dod_railroad" from matching before "dod_railroad2_s9a"
    if (g_mapRows < 2) return;  // Nothing to sort
    for (new i = 0; i < g_mapRows - 1; i++) {
        for (new j = i + 1; j < g_mapRows; j++) {
            if (strlen(g_mapKeys[j]) > strlen(g_mapKeys[i])) {
                // Swap keys
                new tmpKey[96];
                copy(tmpKey, charsmax(tmpKey), g_mapKeys[i]);
                copy(g_mapKeys[i], charsmax(g_mapKeys[]), g_mapKeys[j]);
                copy(g_mapKeys[j], charsmax(g_mapKeys[]), tmpKey);
                // Swap configs
                new tmpCfg[128];
                copy(tmpCfg, charsmax(tmpCfg), g_mapCfgs[i]);
                copy(g_mapCfgs[i], charsmax(g_mapCfgs[]), g_mapCfgs[j]);
                copy(g_mapCfgs[j], charsmax(g_mapCfgs[]), tmpCfg);
            }
        }
    }

    log_ktp("event=MAPS_LOAD status=ok count=%d path='%s'", g_mapRows, path);
}

stock lookup_cfg_for_map(const map[], outCfg[], outLen) {
    outCfg[0] = EOS;
    new lower[64];
    copy(lower, charsmax(lower), map);
    strip_bsp_suffix(lower);
    strtolower_inplace(lower);

    for (new i = 0; i < g_mapRows; i++) {
        if (!g_mapKeys[i][0]) continue;
        if (containi(lower, g_mapKeys[i]) == 0) { copy(outCfg, outLen, g_mapCfgs[i]); return 1; }
    }
    return 0;
}

stock exec_map_config() {
    // OPTIMIZED: Use cached map name instead of get_mapname()

    new base[96]; get_pcvar_string(g_cvarCfgBase, base, charsmax(base));
    if (!base[0]) copy(base, charsmax(base), "configs/");

    // Ensure base path has trailing slash
    new len = strlen(base);
    if (len > 0 && base[len-1] != '/' && base[len-1] != 0x5C) {  // 0x5C = backslash
        strcat(base, "/", charsmax(base));
    }

    new cfg[128];
    if (!lookup_cfg_for_map(g_currentMap, cfg, charsmax(cfg))) {
        log_ktp("event=MAPCFG status=miss map=%s", g_currentMap);
        return 0;
    }

    // Try to find match-type-specific config first (e.g., dod_kalt_12man.cfg or dod_kalt_scrim.cfg)
    new cfg_specific[128];
    new bool: use_specific = false;

    if (g_matchType == MATCH_TYPE_12MAN) {
        // Try 12man-specific config
        new cfg_base[120];
        copy(cfg_base, charsmax(cfg_base), cfg);
        // Remove .cfg extension if present
        new pos = contain(cfg_base, ".cfg");
        if (pos > 0) {
            cfg_base[pos] = 0;
        }
        formatex(cfg_specific, charsmax(cfg_specific), "%s_12man.cfg", cfg_base);
        // Check if file exists - avoid double-prepending base
        new fullpath_specific[192];
        if (containi(cfg_specific, base) == 0) {
            copy(fullpath_specific, charsmax(fullpath_specific), cfg_specific);
        } else {
            formatex(fullpath_specific, charsmax(fullpath_specific), "%s%s", base, cfg_specific);
        }
        if (file_exists(fullpath_specific)) {
            use_specific = true;
            copy(cfg, charsmax(cfg), cfg_specific);
        }
    }
    else if (g_matchType == MATCH_TYPE_SCRIM) {
        // Try scrim-specific config
        new cfg_base[120];
        copy(cfg_base, charsmax(cfg_base), cfg);
        // Remove .cfg extension if present
        new pos = contain(cfg_base, ".cfg");
        if (pos > 0) {
            cfg_base[pos] = 0;
        }
        formatex(cfg_specific, charsmax(cfg_specific), "%s_scrim.cfg", cfg_base);
        // Check if file exists - avoid double-prepending base
        new fullpath_specific[192];
        if (containi(cfg_specific, base) == 0) {
            copy(fullpath_specific, charsmax(fullpath_specific), cfg_specific);
        } else {
            formatex(fullpath_specific, charsmax(fullpath_specific), "%s%s", base, cfg_specific);
        }
        if (file_exists(fullpath_specific)) {
            use_specific = true;
            copy(cfg, charsmax(cfg), cfg_specific);
        }
    }

    // Build full path - avoid double-prepending if cfg already includes base path
    new fullpath[192];
    if (containi(cfg, base) == 0) {
        // cfg already starts with base path (e.g., "configs/ktp_anzio.cfg")
        copy(fullpath, charsmax(fullpath), cfg);
    } else {
        formatex(fullpath, charsmax(fullpath), "%s%s", base, cfg);
    }

    new match_type_str[16];
    switch (g_matchType) {
        case MATCH_TYPE_12MAN: copy(match_type_str, charsmax(match_type_str), "12man");
        case MATCH_TYPE_SCRIM: copy(match_type_str, charsmax(match_type_str), "scrim");
        case MATCH_TYPE_DRAFT: copy(match_type_str, charsmax(match_type_str), "draft");
        case MATCH_TYPE_KTP_OT: copy(match_type_str, charsmax(match_type_str), "ktpOT");
        case MATCH_TYPE_DRAFT_OT: copy(match_type_str, charsmax(match_type_str), "draftOT");
        default: copy(match_type_str, charsmax(match_type_str), "competitive");
    }

    log_ktp("event=MAPCFG status=exec map=%s cfg=%s path='%s' match_type=%s specific=%d",
            g_currentMap, cfg, fullpath, match_type_str, use_specific);
    announce_all("Applying %s config: %s", match_type_str, cfg);

    server_cmd("exec %s", fullpath);
    server_exec();

    // NOTE: mp_clan_restartround 1 is now called by the caller (cmd_ready)
    // to ensure it always runs even if no map config is found

    return 1;
}

// Get human-readable match type label for HUD display
stock get_match_type_label(output[], maxlen) {
    switch (g_matchType) {
        case MATCH_TYPE_SCRIM: copy(output, maxlen, "Scrim");
        case MATCH_TYPE_12MAN: copy(output, maxlen, "12man");
        case MATCH_TYPE_DRAFT: copy(output, maxlen, "Draft");
        case MATCH_TYPE_KTP_OT: copy(output, maxlen, "KTP OT");
        case MATCH_TYPE_DRAFT_OT: copy(output, maxlen, "Draft OT");
        default: copy(output, maxlen, "Match");
    }
}

stock ktp_unpause_now(const reason[]) {
    log_ktp("event=UNPAUSE_ATTEMPT reason=%s paused=%d", reason, g_isPaused);

    if (g_isPaused) {
        rh_set_server_pause(false);
        g_isPaused = false;

        // KTP: Disable silent pause mode (ready for next pause)
        set_cvar_num("ktp_silent_pause", 0);

        log_ktp("event=UNPAUSE_TOGGLE reason='%s'", reason);
        client_print(0, print_chat, "[KTP] Game unpaused (reason: %s)", reason);
        update_server_hostname();  // Update hostname to show LIVE
    }
}

// ================= Pre-Pause Countdown =================
// isPreMatch: true = use ktp_prematch_pause_seconds, false = use ktp_prepause_seconds
// initiatorId: player ID for dynamic name lookup (0 for server/auto events)
stock trigger_pause_countdown(const who[], const reason[], bool:isPreMatch = false, initiatorId = 0) {
    if (g_isPaused) {
        announce_all("Game is already paused.");
        return;
    }

    if (g_prePauseCountdown) {
        announce_all("Pause countdown already in progress.");
        return;
    }

    copy(g_prePauseInitiator, charsmax(g_prePauseInitiator), who);
    copy(g_prePauseReason, charsmax(g_prePauseReason), reason);
    g_prePauseInitiatorId = initiatorId;

    // Use appropriate countdown based on match state
    // OPTIMIZED: Use cached CVAR values instead of get_pcvar_num() (Phase 5)
    if (isPreMatch) {
        g_prePauseLeft = g_preMatchPauseSeconds;
        if (g_prePauseLeft <= 0) g_prePauseLeft = 5;  // minimum 5 seconds
    } else {
        g_prePauseLeft = g_prePauseSeconds;
        if (g_prePauseLeft <= 0) g_prePauseLeft = 5;  // minimum 5 seconds
    }

    g_prePauseCountdown = true;

    // Ensure no duplicate pre-pause countdown tasks
    remove_task(g_taskPrePauseId);
    set_task(1.0, "prepause_countdown_tick", g_taskPrePauseId, _, _, "b");

    announce_all("%s initiated pause. Pausing in %d seconds...", who, g_prePauseLeft);
    log_ktp("event=PREPAUSE_START initiator='%s' reason='%s' countdown=%d prematch=%d", who, reason, g_prePauseLeft, isPreMatch ? 1 : 0);
    log_amx("KTP: Pre-pause countdown started by %s (%s) - %d seconds (prematch: %d)", who, reason, g_prePauseLeft, isPreMatch ? 1 : 0);
}

public prepause_countdown_tick() {
    if (!g_prePauseCountdown) {
        remove_task(g_taskPrePauseId);
        return;
    }

    // A .tech typed seconds before timelimit expiry lands its countdown inside
    // the changelevel window; pausing there freezes the map load itself. Route
    // the abort through the session clear rather than just dropping the
    // countdown: cmd_tech_pause arms g_isTechPause and the budget clock BEFORE
    // this countdown, so the three inline lines would leave a tech pause armed
    // with nothing behind it.
    if (is_in_intermission()) {
        log_ktp("event=PREPAUSE_ABORTED reason=intermission initiator='%s'", g_prePauseInitiator);
        clear_pause_session_state();
        announce_all("Pause cancelled - map is changing.");
        return;
    }

    if (g_prePauseLeft <= 0) {
        // Actually pause now
        remove_task(g_taskPrePauseId);
        g_prePauseCountdown = false;

        announce_all("=== PAUSING NOW ===");
        execute_pause(g_prePauseInitiator, g_prePauseReason);
        return;
    }

    // Countdown message
    announce_all("Pausing in %d...", g_prePauseLeft);

    g_prePauseLeft--;
}

stock execute_pause(const who[], const reason[]) {
    if (g_isPaused) return;

    // Freezing physics inside the changelevel window stalls the map load. Both
    // countdowns that reach here (.tech pre-pause, auto-DC) can be armed before
    // timelimit expiry and tick into it, so the refusal belongs here.
    if (is_in_intermission()) {
        log_ktp("event=PAUSE_REFUSED reason=intermission initiator='%s' pause_reason='%s'", who, reason);
        return;
    }

    // Store pause info (name and ID for dynamic lookup)
    copy(g_lastPauseBy, charsmax(g_lastPauseBy), who);
    g_lastPauseById = g_prePauseInitiatorId;
    g_pauseStartTime = get_systime();
    g_pauseSequence++;  // Unique counter to invalidate static caches
    g_pauseExtensions = 0;

    // KTP: Enable silent pause mode (skips svc_setpause to clients)
    // This prevents the blocky "PAUSED" overlay while our custom HUD still works
    set_cvar_num("ktp_silent_pause", 1);

    // Pause using ReAPI native
    rh_set_server_pause(true);
    g_isPaused = true;

    // Update hostname to show PAUSED state
    update_server_hostname();

    // Also tell clients to hide pause overlay (belt and suspenders)
    client_cmd(0, "showpause 0");

    // Set pause duration: tech pauses set g_pauseDurationSec before calling execute_pause;
    // for tactical pauses, restore from CVAR cache to prevent tech budget contamination
    if (!g_isTechPause) {
        new cachedDur = 300;
        if (g_cvarPauseDuration) {
            cachedDur = get_pcvar_num(g_cvarPauseDuration);
            if (cachedDur <= 0) cachedDur = 300;
        }
        g_pauseDurationSec = cachedDur;
    }
    if (g_pauseDurationSec <= 0) {
        // Callers gate tech pauses on budget > 0, so this firing for a tech
        // pause means a gate broke upstream and we just granted a free 300s —
        // make that visible instead of silent.
        log_ktp("event=PAUSE_DURATION_FALLBACK tech=%d initiator='%s' reason='%s' - zero/negative duration reached execute_pause",
                g_isTechPause ? 1 : 0, who, reason);
        g_pauseDurationSec = 300;
    }

    new totalDuration = get_total_pause_duration();
    new buf[16];
    fmt_seconds(totalDuration, buf, charsmax(buf));
    announce_all(g_pauseMaxExtensions > 0 ?
        "Game paused by %s. Duration: %s. Type .ext for more time." :
        "Game paused by %s. Duration: %s.",
                 who, buf);
    log_ktp("event=PAUSE_EXECUTED initiator='%s' reason='%s' duration=%d", who, reason, g_pauseDurationSec);
    log_amx("KTP: Game PAUSED by %s (%s) - Duration: %d seconds", who, reason, g_pauseDurationSec);
}

// NOTE: pause_timer_tick() removed - replaced by check_pause_timer_realtime()
// which is called from OnPausedHUDUpdate() ReAPI hook and uses real-world time

// ================= Countdown & Pause HUD =================
public start_unpause_countdown(const who[]) {
    if (!g_isPaused) return;
    if (g_countdownActive) { announce_all("Unpause countdown already running (%d sec left).", g_countdownLeft); return; }

    copy(g_lastUnpauseBy, charsmax(g_lastUnpauseBy), who);

    g_countdownLeft = max(1, g_countdownSeconds);
    g_countdownActive = true;

    // NOTE: No need to remove pause timer task - using ReAPI hook instead

    // OPTIMIZED: Use cached map name instead of get_mapname()
    log_ktp("event=COUNTDOWN begin=%d requested_by='%s' map=%s", g_countdownLeft, who, g_currentMap);
    log_amx("KTP: Unpause countdown started - %d seconds (by %s)", g_countdownLeft, who);

    announce_all("Unpausing in %d seconds...", g_countdownLeft);
    // Ensure no duplicate countdown tasks
    remove_task(g_taskCountdownId);
    set_task(1.0, "countdown_tick", g_taskCountdownId, _, _, "b");
}

public countdown_tick() {
    if (!g_countdownActive) { remove_task(g_taskCountdownId); return; }
    g_countdownLeft--;

    if (g_countdownLeft > 0) {
        // Chat countdown
        announce_all("Unpausing in %d...", g_countdownLeft);
        return;
    }

    // UNPAUSE NOW
    remove_task(g_taskCountdownId);
    g_countdownActive = false;

    // NOTE: Tech budget deduction is handled in OnPausedHUDUpdate() which runs during pause.
    // This task-based path is only a fallback (tasks don't fire while paused, so this code
    // only runs if the countdown somehow completes outside of a pause state).

    announce_all("=== LIVE! === (Unpaused by %s)", g_lastUnpauseBy[0] ? g_lastUnpauseBy : "unknown");

    // OPTIMIZED: Use cached map name instead of get_mapname()
    log_ktp("event=LIVE map=%s requested_by='%s'", g_currentMap, g_lastUnpauseBy[0] ? g_lastUnpauseBy : "unknown");
    log_amx("KTP: Game LIVE - Unpaused by %s", g_lastUnpauseBy[0] ? g_lastUnpauseBy : "unknown");

    ktp_unpause_now("countdown");

    // Clear pause-session state
    g_pauseOwnerTeam = 0;
    g_unpauseRequested = false;
    g_unpauseConfirmedOther = false;
    g_isTechPause = false;
    g_techPauseStartTime = 0;
    g_techPauseFrozenTime = 0;
    g_disconnectedPlayerName[0] = EOS;
    g_disconnectedPlayerTeam = 0;
    g_disconnectedPlayerSteamId[0] = EOS;
    g_disconnectCountdown = 0;
    g_autoConfirmLeft = 0;

    remove_task(g_taskAutoConfirmId);
}

// Tech budget is tracked by pause start/end times, not real-time countdown
// (Real-time countdown doesn't work during actual pause - host_frame frozen)

public disconnect_countdown_tick() {
    // Stop if match ended or already paused
    if (!g_matchLive || g_isPaused) {
        remove_task(g_taskDisconnectCountdownId);
        g_disconnectCountdown = 0;
        return;
    }

    // The arming site checks intermission, but the grace window is 30s long and
    // timelimit can expire inside it. execute_pause() refuses during a
    // changelevel, so finishing the countdown would log AUTO_TECH_PAUSE, arm the
    // tech-pause fields and post the Discord embed for a pause that never
    // happens — a live man-advantage window carrying a paused record. The
    // session clear takes the disconnect state with it; it deliberately leaves
    // g_techBudget and g_pauseCountTeam alone, so nothing is charged or refunded.
    if (is_in_intermission()) {
        log_ktp("event=AUTO_TECH_PAUSE_ABORTED reason=intermission player='%s' team=%d",
                g_disconnectedPlayerName, g_disconnectedPlayerTeam);
        clear_pause_session_state();
        return;
    }

    g_disconnectCountdown--;

    new teamName[16];
    team_name_from_id(g_disconnectedPlayerTeam, teamName, charsmax(teamName));

    if (g_disconnectCountdown > 0) {
        // Only announce at key intervals to reduce spam:
        // - Every 5 seconds when > 10 (30, 25, 20, 15)
        // - Every second for last 10 (10, 9, 8, 7, 6, 5, 4, 3, 2, 1)
        if (g_disconnectCountdown <= 10 || g_disconnectCountdown % 5 == 0) {
            announce_all("Auto tech-pause in %d... (%s can type .nodc)", g_disconnectCountdown, teamName);
        }
    } else {
        // Countdown finished - trigger tech pause
        remove_task(g_taskDisconnectCountdownId);

        log_ktp("event=AUTO_TECH_PAUSE player='%s' team=%s reason='disconnect'",
                g_disconnectedPlayerName, teamName);

        // Set up tech pause
        g_pauseOwnerTeam = g_disconnectedPlayerTeam;
        g_unpauseRequested = false;
        g_unpauseConfirmedOther = false;
        g_isTechPause = true;

        // Record tech pause start time AFTER the 30s grace window has finished.
        //
        // INTENTIONAL: auto-DC is "punishment-free" — the disconnected team's
        // budget clock only starts when the pause actually freezes the server,
        // NOT when their player dropped 30 seconds ago. The grace window is a
        // courtesy, not a cost.
        //
        // Compare with cmd_tech_pause: manual `.tech` sets
        // g_techPauseStartTime BEFORE its 5-second pre-pause countdown, so
        // those 5 seconds DO count against the team's budget. That asymmetry
        // is by design — see DISCONNECT_COUNTDOWN_SECS const declaration for
        // the rationale.
        g_techPauseStartTime = get_systime();

        // Format who caused the pause
        new pausedBy[80];
        formatex(pausedBy, charsmax(pausedBy), "AUTO (%s DC)", g_disconnectedPlayerName);

        // Set pause duration to remaining tech budget (same as manual .tech)
        g_pauseDurationSec = g_techBudget[g_disconnectedPlayerTeam];
        if (is_lan_mode() && g_pauseDurationSec <= 0) {
            // Same rationale as cmd_tech_pause: keep the broken-gate tripwire quiet
            g_pauseDurationSec = 300;
        }

        // Clear pre-pause initiator ID so execute_pause doesn't use a stale player ID
        // (disconnect auto-pause bypasses trigger_pause_countdown which normally sets this)
        g_prePauseInitiatorId = 0;

        // Actually pause using new pause system
        execute_pause(pausedBy, "auto_tech_disconnect");

        // NOTE: HUD updates happen automatically via OnPausedHUDUpdate() ReAPI hook

        // Discord notification - DISCONNECT AUTO-PAUSE (as embed with match ID footer)
        #if defined HAS_CURL
        send_discord_disconnect_embed(g_disconnectedPlayerName, g_disconnectedPlayerSteamId, g_disconnectedPlayerTeam);
        #endif
    }
}

// Real-time unpause reminder check (called from OnPausedHUDUpdate hook during pause)
stock check_unpause_reminder_realtime() {
    if (!g_isPaused || g_countdownActive) return;

    // Both confirmed - countdown should have started, stop reminding
    if (g_unpauseRequested && g_unpauseConfirmedOther) return;

    // Only remind if one team has acted but not both
    if (!g_unpauseRequested && !g_unpauseConfirmedOther) return;

    static lastReminderTime = 0;
    static lastPauseSeq = -1;
    new currentTime = get_systime();
    new reminderInterval = floatround(g_unpauseReminderSecs);
    if (reminderInterval < 5) reminderInterval = 15;

    // Reset reminder timer for new pause sessions
    if (lastPauseSeq != g_pauseSequence) {
        lastPauseSeq = g_pauseSequence;
        lastReminderTime = 0;
    }

    // Check if enough time has passed since last reminder
    if (currentTime - lastReminderTime < reminderInterval) return;
    lastReminderTime = currentTime;

    new ownerTeamName[32], otherTeamName[32];
    team_name_from_id(g_pauseOwnerTeam, ownerTeamName, charsmax(ownerTeamName));
    new otherTeam = (g_pauseOwnerTeam == 1) ? 2 : 1;
    team_name_from_id(otherTeam, otherTeamName, charsmax(otherTeamName));

    // Remind the team that hasn't acted yet
    if (g_unpauseRequested && !g_unpauseConfirmedOther) {
        // Owner requested, waiting for other team to .go
        announce_all("Waiting for %s to .go", otherTeamName);
    } else if (!g_unpauseRequested && g_unpauseConfirmedOther) {
        // Other team confirmed, waiting for owner to .resume
        announce_all("Waiting for %s to .resume", ownerTeamName);
    }
}

// Real-time pause timer check (uses get_systime instead of game time)
stock check_pause_timer_realtime() {
    if (!g_isPaused) return;

    // If tech pause budget is frozen (owner did /resume), skip timer checks
    // The auto-confirmunpause timer handles resuming in this case
    if (g_isTechPause && g_techPauseFrozenTime > 0) {
        return;
    }

    // LAN mode: tech pauses never expire — no warnings, no auto-unpause.
    // Read live, so flipping ktp_lan_mode off mid-pause re-arms expiry.
    if (g_isTechPause && is_lan_mode()) {
        return;
    }

    static lastWarning30 = 0;
    static lastWarning10 = 0;

    // Cache extension seconds (static so it persists, only lookup once per pause)
    static cachedExtSec = 0, lastPauseSeq = -1;
    if (lastPauseSeq != g_pauseSequence) {
        cachedExtSec = g_pauseExtensionSec;
        if (cachedExtSec <= 0) cachedExtSec = 120;
        lastPauseSeq = g_pauseSequence;
    }

    new currentTime = get_systime();
    new elapsed = currentTime - g_pauseStartTime;
    new totalDuration = g_pauseDurationSec + (g_pauseExtensions * cachedExtSec);
    new remaining = totalDuration - elapsed;

    // Warning at 30 seconds remaining (only once per pause)
    if (remaining <= 30 && remaining > 10 && lastWarning30 != g_pauseStartTime) {
        lastWarning30 = g_pauseStartTime;
        announce_all(g_pauseMaxExtensions > 0 ?
            "Pause ending in 30 seconds. Type .ext for more time." :
            "Pause ending in 30 seconds.");
        log_amx("KTP: Pause warning - 30 seconds remaining");
    }

    // Warning at 10 seconds remaining (only once per pause)
    if (remaining <= 10 && remaining > 0 && lastWarning10 != g_pauseStartTime) {
        lastWarning10 = g_pauseStartTime;
        announce_all("Pause ending in 10 seconds...");
        log_amx("KTP: Pause warning - 10 seconds remaining");
    }

    // Auto-unpause when time expires
    if (remaining <= 0) {
        announce_all("Pause duration expired. Auto-unpausing...");
        log_ktp("event=PAUSE_TIMEOUT elapsed=%d duration=%d", elapsed, totalDuration);
        log_amx("KTP: Pause timeout - Auto-unpausing after %d seconds", elapsed);

        // Trigger unpause countdown
        start_unpause_countdown("auto-timeout");

        // Reset warning flags for next pause
        lastWarning30 = 0;
        lastWarning10 = 0;
    }
}

// ================= ReAPI Pause HUD Hook (KTP-ReHLDS) =================
// This hook enables automatic real-time updates during pause
// Requires: KTP-ReHLDS fork (provides RH_SV_UpdatePausedHUD hook) + ReAPI module
public OnPausedHUDUpdate() {
    // Called every frame while paused (via KTP-ReHLDS modification)
    // Throttle to 1 update per second to avoid network overflow
    static lastUpdate = 0;
    new currentTime = get_systime();

    if (currentTime == lastUpdate) return HC_CONTINUE;  // Already updated this second
    lastUpdate = currentTime;

    if (!g_isPaused) return HC_CONTINUE;

    // Handle unpause countdown during pause (tasks don't run during pause!)
    if (g_countdownActive && g_countdownLeft > 0) {
        g_countdownLeft--;
        if (g_countdownLeft > 0) {
            announce_all("Unpausing in %d...", g_countdownLeft);
        } else {
            // Countdown finished - trigger unpause
            g_countdownActive = false;

            // If this was a tech pause, calculate elapsed time and deduct from budget
            // (Must be done BEFORE clearing g_isTechPause and g_techPauseStartTime)
            // Skip if budget was already frozen on /resume (g_techPauseFrozenTime != 0)
            if (g_isTechPause && g_techPauseStartTime > 0 && g_techPauseFrozenTime == 0) {
                new teamId = g_pauseOwnerTeam;
                if (teamId == 1 || teamId == 2) {
                    new techPauseElapsed = 0;

                    // Validate time values to prevent underflow
                    if (currentTime >= g_techPauseStartTime) {
                        techPauseElapsed = currentTime - g_techPauseStartTime;
                        // Sanity check: cap at reasonable maximum (1 hour)
                        if (techPauseElapsed > 3600) {
                            techPauseElapsed = 3600;
                            log_ktp("event=TECH_PAUSE_ELAPSED_WARNING elapsed=%d capped=3600 reason='exceeds_maximum'",
                                    currentTime - g_techPauseStartTime);
                        }
                    } else {
                        // System clock adjusted backwards - use 0 to avoid corruption
                        log_ktp("event=TECH_PAUSE_TIME_ERROR current=%d start=%d reason='clock_skew'",
                                currentTime, g_techPauseStartTime);
                    }

                    new teamName[16];
                    team_name_from_id(teamId, teamName, charsmax(teamName));

                    if (is_lan_mode()) {
                        // LAN mode: pause time is not charged to the team budget
                        log_ktp("event=TECH_BUDGET_DEDUCT_SKIPPED reason=lan_mode team=%d elapsed=%d budget=%d",
                                teamId, techPauseElapsed, g_techBudget[teamId]);
                        new buf1[16];
                        fmt_seconds(techPauseElapsed, buf1, charsmax(buf1));
                        announce_all("Tech pause lasted %s. LAN mode - no budget charged.", buf1);
                    } else if (!g_matchLive) {
                        // Non-live tech pauses are never charged: the other
                        // non-live exits (go-live, non-live .resume) don't
                        // deduct, and charging only the expiry exit would be
                        // incoherent.
                        log_ktp("event=TECH_BUDGET_DEDUCT_SKIPPED reason=non_live team=%d elapsed=%d budget=%d",
                                teamId, techPauseElapsed, g_techBudget[teamId]);
                    } else {
                        // Deduct from budget
                        new budgetBefore = g_techBudget[teamId];
                        g_techBudget[teamId] -= techPauseElapsed;
                        if (g_techBudget[teamId] < 0) g_techBudget[teamId] = 0;

                        log_ktp("event=TECH_BUDGET_DEDUCT team=%d elapsed=%d budget_before=%d budget_after=%d",
                                teamId, techPauseElapsed, budgetBefore, g_techBudget[teamId]);

                        // Sync OT tech budget so it persists across OT rounds
                        if (g_inOvertime) {
                            g_otTechBudget[teamId] = g_techBudget[teamId];
                        }

                        // Persist unconditionally: a crash between .resume and the
                        // unpause-end used to hand spent tech budget back to the team,
                        // which matters most in OT where budgets are tight.
                        save_state_to_localinfo();

                        // Announce tech pause duration and remaining budget
                        new buf1[16], buf2[16];
                        fmt_seconds(techPauseElapsed, buf1, charsmax(buf1));
                        fmt_seconds(g_techBudget[teamId], buf2, charsmax(buf2));
                        announce_all("Tech pause lasted %s. %s budget remaining: %s",
                            buf1, teamName, buf2);

                        // Warn if budget is low or exhausted
                        if (g_techBudget[teamId] == 0) {
                            announce_all("WARNING: %s tech budget EXHAUSTED!", teamName);
                        } else if (g_techBudget[teamId] <= 60) {
                            new buf[16];
                            fmt_seconds(g_techBudget[teamId], buf, charsmax(buf));
                            announce_all("WARNING: %s has only %s of tech budget remaining!", teamName, buf);
                        }
                    }
                }
            }

            announce_all("=== LIVE! ===");
            log_ktp("event=LIVE map=%s requested_by='%s'", g_currentMap, g_lastUnpauseBy[0] ? g_lastUnpauseBy : "unknown");
            ktp_unpause_now("countdown");
            // Clear pause state
            g_pauseOwnerTeam = 0;
            g_unpauseRequested = false;
            g_unpauseConfirmedOther = false;
            g_isTechPause = false;
            g_techPauseStartTime = 0;
            g_techPauseFrozenTime = 0;
            g_disconnectedPlayerName[0] = EOS;
            g_disconnectedPlayerTeam = 0;
            g_disconnectedPlayerSteamId[0] = EOS;
            g_disconnectCountdown = 0;
            g_autoConfirmLeft = 0;
            remove_task(g_taskCountdownId);
            remove_task(g_taskAutoConfirmId);
            return HC_CONTINUE;
        }
    }

    // Handle auto-confirmunpause countdown during pause (tasks don't run during pause!)
    if (g_autoConfirmLeft > 0 && !g_countdownActive) {
        g_autoConfirmLeft--;

        // Warnings at 30s, 10s, 5s
        if (g_autoConfirmLeft == 30) {
            new otherTeam = (g_pauseOwnerTeam == 1) ? 2 : 1;
            new otherTeamName[32];
            team_name_from_id(otherTeam, otherTeamName, charsmax(otherTeamName));
            announce_all("%s: 30 seconds to .go!", otherTeamName);
        } else if (g_autoConfirmLeft == 10) {
            announce_all("10 seconds to auto-resume!");
        } else if (g_autoConfirmLeft == 5) {
            announce_all("5 seconds to auto-resume!");
        }

        // Time's up - auto confirm
        if (g_autoConfirmLeft <= 0) {
            g_autoConfirmLeft = 0;
            remove_task(g_taskAutoConfirmId);

            announce_all("Auto-confirming unpause (%d second timeout).", AUTO_CONFIRM_SECS);
            log_ktp("event=AUTO_CONFIRMUNPAUSE reason='%ds_timeout'", AUTO_CONFIRM_SECS);

            // Set confirmed and start countdown
            g_unpauseConfirmedOther = true;
            start_unpause_countdown("auto-confirm");
        }
    }

    // If in pending phase, show pending HUD instead of pause HUD
    if (g_matchPending) {
        show_pending_hud_during_pause();
        // Still check pause timer for warnings/timeout
        check_pause_timer_realtime();
        // Check unpause reminders using real-time
        check_unpause_reminder_realtime();
        return HC_CONTINUE;
    }

    // Display pause HUD based on type (for tactical/tech pauses during live match)
    show_pause_hud_message(g_isTechPause ? "TECHNICAL" : "TACTICAL");

    // Check pause timer for warnings/timeout using real-world time
    check_pause_timer_realtime();

    // Check unpause reminders using real-time
    check_unpause_reminder_realtime();

    return HC_CONTINUE;
}

// ================= Pre-Start HUD =================

// Recipients for the pre-match HUDs. The HLTV proxy is an ordinary client, so a
// ShowSyncHudMsg to 0 records the lobby text into every demo the proxy takes.
stock hud_human_targets(targets[MAX_PLAYERS]) {
    new num;
    get_players(targets, num, "ch");   // connected humans; skips the proxy and bots
    return num;
}

public pending_hud_tick() {
    if (!g_matchPending) { remove_task(g_taskPendingHudId); return; }
#if defined HAS_CURL
    ac_arm_tick();
#endif

    new alliesPlayers, axisPlayers, alliesReady, axisReady;
    get_ready_counts(alliesPlayers, axisPlayers, alliesReady, axisReady);
    new need = get_required_ready_count();

    // Calculate pause status message
    new pauseInfo[64] = "";
    if (g_prePauseCountdown) {
        // Show pre-pause countdown
        formatex(pauseInfo, charsmax(pauseInfo), "^nPausing in %d seconds...", g_prePauseLeft);
    } else if (g_isPaused && g_pauseStartTime > 0) {
        if (g_isTechPause && is_lan_mode()) {
            formatex(pauseInfo, charsmax(pauseInfo), "^nPause Time: no limit (LAN mode)");
        } else {
            // Show actual pause time remaining
            new elapsed = get_systime() - g_pauseStartTime;
            new duration = get_total_pause_duration();
            new remaining = duration - elapsed;
            if (remaining < 0) remaining = 0;
            new buf[16];
            fmt_seconds(remaining, buf, charsmax(buf));
            formatex(pauseInfo, charsmax(pauseInfo), "^nPause Time: %s remaining", buf);
        }
    }

    // 2nd Half or OT pending: Show prominent score context HUD
    if (g_secondHalfPending || g_inOvertime) {
        show_continuation_pending_hud(alliesReady, alliesPlayers, axisReady, axisPlayers, need, pauseInfo);
        return;
    }

    // Standard 1st half pending HUD
    new matchLabel[16];
    get_match_type_label(matchLabel, charsmax(matchLabel));
    new techA = g_techBudget[1];
    new techX = g_techBudget[2];

    new waitingLine[192];
    format_waiting_line(waitingLine, charsmax(waitingLine));

    set_hudmessage(0, 255, 140, 0.01, 0.12, 0, 0.0, 1.2, 0.0, 0.0, -1);
    new humans[MAX_PLAYERS];
    new numHumans = hud_human_targets(humans);
    for (new i = 0; i < numHumans; i++) {
        ClearSyncHud(humans[i], g_hudSync);
        ShowSyncHudMsg(humans[i], g_hudSync,
            "KTP %s Pending%s^nAllies: %d/%d ready (tech:%ds)^nAxis: %d/%d ready (tech:%ds)^nNeed %d/team - Type .rdy when ready.%s",
            matchLabel, pauseInfo, alliesReady, alliesPlayers, techA, axisReady, axisPlayers, techX, need, waitingLine);
    }
}

// Show pending HUD during pause (called from OnPausedHUDUpdate hook)
// Driven by that hook and real time because AMXX tasks do not run during a pause.
stock show_pending_hud_during_pause() {
    new alliesPlayers, axisPlayers, alliesReady, axisReady;
    get_ready_counts(alliesPlayers, axisPlayers, alliesReady, axisReady);
    new need = get_required_ready_count();

    // Calculate pause time remaining using real-time clock
    new pauseInfo[64] = "";
    if (g_pauseStartTime > 0) {
        if (g_isTechPause && is_lan_mode()) {
            formatex(pauseInfo, charsmax(pauseInfo), "^nPause Time: no limit (LAN mode)");
        } else {
            new elapsed = get_systime() - g_pauseStartTime;
            new duration = get_total_pause_duration();
            new remaining = duration - elapsed;
            if (remaining < 0) remaining = 0;
            new buf[16];
            fmt_seconds(remaining, buf, charsmax(buf));
            formatex(pauseInfo, charsmax(pauseInfo), "^nPause Time: %s remaining", buf);
        }
    }

    // 2nd Half or OT pending: Show prominent score context HUD
    if (g_secondHalfPending || g_inOvertime) {
        show_continuation_pending_hud_fast(alliesReady, alliesPlayers, axisReady, axisPlayers, need, pauseInfo);
        return;
    }

    // Standard 1st half pending HUD
    new matchLabel[16];
    get_match_type_label(matchLabel, charsmax(matchLabel));
    new techA = g_techBudget[1];
    new techX = g_techBudget[2];

    new waitingLine[192];
    format_waiting_line(waitingLine, charsmax(waitingLine));

    set_hudmessage(0, 255, 140, 0.01, 0.12, 0, 0.0, 0.1, 0.0, 0.0, -1);
    // Broadcast, unlike the other pending HUDs: the caster's overlay feed carries no
    // pause countdown or pause-type label, and OnPausedHUDUpdate bounds this to 1/s.
    ClearSyncHud(0, g_hudSync);
    ShowSyncHudMsg(0, g_hudSync,
        "KTP %s Pending%s^nAllies: %d/%d ready (tech:%ds)^nAxis: %d/%d ready (tech:%ds)^nNeed %d/team - Type .rdy when ready.%s",
        matchLabel, pauseInfo, alliesReady, alliesPlayers, techA, axisReady, axisPlayers, techX, need, waitingLine);
}

// Show continuation HUD for 2nd half or OT pending (1.2s hold time for task tick)
stock show_continuation_pending_hud(alliesReady, alliesPlayers, axisReady, axisPlayers, need, const pauseInfo[]) {
    show_continuation_pending_hud_internal(alliesReady, alliesPlayers, axisReady, axisPlayers, need, pauseInfo, 1.2, false);
}

// Show continuation HUD for 2nd half or OT pending (0.1s hold time for pause hook)
// Keeps the proxy for the same reason show_pending_hud_during_pause does.
stock show_continuation_pending_hud_fast(alliesReady, alliesPlayers, axisReady, axisPlayers, need, const pauseInfo[]) {
    show_continuation_pending_hud_internal(alliesReady, alliesPlayers, axisReady, axisPlayers, need, pauseInfo, 0.1, true);
}

// Internal: Build and show the continuation pending HUD
stock show_continuation_pending_hud_internal(alliesReady, alliesPlayers, axisReady, axisPlayers, need, const pauseInfo[], Float:holdTime, bool:includeProxy) {
    new header[64], scoreLine[96], readyLine[96];

    if (g_inOvertime) {
        // OT pending: Show OT round and grand totals
        // Calculate OT totals from previous rounds
        new team1OtTotal = 0, team2OtTotal = 0;
        for (new r = 1; r < g_otRound; r++) {
            team1OtTotal += g_otScores[r][1];
            team2OtTotal += g_otScores[r][2];
        }
        new team1Grand = g_regulationScore[1] + team1OtTotal;
        new team2Grand = g_regulationScore[2] + team2OtTotal;
        formatex(header, charsmax(header), "=== OVERTIME RD %d - Type .ready ===", g_otRound);
        formatex(scoreLine, charsmax(scoreLine), "%s %d - %d %s (Grand Total)",
                g_team1Name, team1Grand, team2Grand, g_team2Name);
    } else {
        // 2nd half pending: Show 1st half scores
        formatex(header, charsmax(header), "=== 2ND HALF - Type .ready ===");
        formatex(scoreLine, charsmax(scoreLine), "%s %d - %d %s (1st half)",
                g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
    }

    // Ready status line (use side names Allies/Axis, not team identity names)
    formatex(readyLine, charsmax(readyLine), "Allies: %d/%d | Axis: %d/%d (need %d)",
            alliesReady, alliesPlayers, axisReady, axisPlayers, need);

    // Live "who still needs to .ready" line (current each tick; same list as the
    // 30s chat reminder).
    new waitingLine[192];
    format_waiting_line(waitingLine, charsmax(waitingLine));

    // Yellow color for continuation pending, centered
    set_hudmessage(255, 255, 0, -1.0, 0.15, 0, 0.0, holdTime, 0.0, 0.0, -1);
    // pauseInfo before waitingLine: if a long roster overflows the HUD cap, the
    // waiting list truncates rather than the pause timer.
    if (includeProxy) {
        ClearSyncHud(0, g_hudSync);
        ShowSyncHudMsg(0, g_hudSync, "%s^n%s^n^n%s%s%s", header, scoreLine, readyLine, pauseInfo, waitingLine);
        return;
    }

    new humans[MAX_PLAYERS];
    new numHumans = hud_human_targets(humans);
    for (new i = 0; i < numHumans; i++) {
        ClearSyncHud(humans[i], g_hudSync);
        ShowSyncHudMsg(humans[i], g_hudSync, "%s^n%s^n^n%s%s%s", header, scoreLine, readyLine, pauseInfo, waitingLine);
    }
}

public prestart_hud_tick() {
    if (!g_preStartPending) { remove_task(g_taskPrestartHudId); return; }
#if defined HAS_CURL
    ac_arm_tick();
#endif

    new matchLabel[16];
    get_match_type_label(matchLabel, charsmax(matchLabel));

    set_hudmessage(255, 210, 0, 0.01, 0.12, 0, 0.0, 1.2, 0.0, 0.0, -1);
    // Render confirmer names live so a mid-confirm rename isn't shown stale.
    new alliesWho[80], axisWho[80];
    resolve_who_live(g_confirmAlliesBy, alliesWho, charsmax(alliesWho));
    resolve_who_live(g_confirmAxisBy, axisWho, charsmax(axisWho));
    new humans[MAX_PLAYERS];
    new numHumans = hud_human_targets(humans);
    for (new i = 0; i < numHumans; i++) {
        ClearSyncHud(humans[i], g_hudSync);
        ShowSyncHudMsg(humans[i], g_hudSync,
            "KTP Pre-Start (%s): Waiting for .confirm^n%s: %s^n%s: %s^nCommands: .confirm, .prestatus, .cancel",
            matchLabel,
            g_teamName[1], g_preConfirmAllies ? alliesWho : "—",
            g_teamName[2], g_preConfirmAxis   ? axisWho   : "—"
        );
    }
}

// Deferred 2nd-half/OT announce: fires the full restoration banner block at
// +3s after `restore_match_context_from_localinfo`. Synchronous in plugin_cfg
// would broadcast before clients have reconnected to the new map (HL1 chat
// is not replayed for late arrivals). At +3s the median client is connected
// and rendering chat. Players in DoD's role-select VGUI menu still see chat
// since chat overlays the menu; the pending HUD does not.
public task_continuation_announce() {
    if (!g_matchPending) return;  // Match started before deferred fire — skip

    if (g_inOvertime) {
        new team1OtTotal = 0, team2OtTotal = 0;
        for (new r = 1; r < g_otRound; r++) {
            team1OtTotal += g_otScores[r][1];
            team2OtTotal += g_otScores[r][2];
        }
        announce_all("========================================");
        announce_all("  OVERTIME ROUND %d - Match ID: %s", g_otRound, g_matchId);
        announce_all("========================================");
        announce_all("Regulation: %s %d - %d %s",
                g_team1Name, g_regulationScore[1], g_regulationScore[2], g_team2Name);
        if (team1OtTotal + team2OtTotal > 0) {
            announce_all("OT Total: %s %d - %d %s",
                    g_team1Name, team1OtTotal, team2OtTotal, g_team2Name);
        }
        announce_all("%s = %s | %s = %s",
                g_otTeam1StartsAs == 1 ? "Allies" : "Axis", g_team1Name,
                g_otTeam1StartsAs == 1 ? "Axis" : "Allies", g_team2Name);
        announce_all(">>> Type .ready to start OT round %d <<<", g_otRound);
        announce_all("[HLTV] Verify HLTV is still connected before resuming.");
    } else if (g_secondHalfPending) {
        announce_all("=== 2nd HALF - Match ID: %s ===", g_matchId);
        announce_all("1st Half: %s %d - %d %s",
                g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
        announce_all("Tactical pauses used: %s %d/1, %s %d/1",
                g_teamName[1], g_pauseCountTeam[1],
                g_teamName[2], g_pauseCountTeam[2]);
        announce_all(">>> Type .ready to start 2nd half <<<");
        announce_all("[HLTV] Verify HLTV is still connected before resuming.");
    }
}

// Early ".ready" chat reminder for 2nd-half/OT pending phase. Fires twice
// (~13s and ~23s after restoration) before the standard 30s
// `unready_reminder_tick` cadence kicks in. Catches players still working
// through DoD's role-select VGUI menu, where the pending HUD is obscured
// but chat is visible.
public task_continuation_reminder() {
    if (!g_matchPending) return;
    if (g_inOvertime) {
        announce_all(">>> Type .ready to start OT round %d <<<", g_otRound);
    } else if (g_secondHalfPending) {
        announce_all(">>> Type .ready to start 2nd half <<<");
    }
}

stock prestart_reset() {
    g_preStartPending = false;
    g_preConfirmAllies = false;
    g_preConfirmAxis   = false;
    g_confirmAlliesBy[0] = EOS;
    g_confirmAxisBy[0]   = EOS;
    remove_task(g_taskPrestartHudId);

    // Reset pause limits only for NEW matches (1st half), not 2nd half continuation
    // Pause counts persist across halves (per-match limit, not per-half)
    if (!g_secondHalfPending) {
        g_pauseCountTeam[1] = 0;
        g_pauseCountTeam[2] = 0;
    }
    g_matchLive = false; // will flip to true at first LIVE of this half
}

// Announce plugin banner to server + all clients, and log it.
stock ktp_banner_enabled() {
    server_print("[KTP] %s v%s by %s enabled", PLUGIN_NAME, PLUGIN_VERSION, PLUGIN_AUTHOR);
    // Version announcement moved to per-player delayed task in fn_version_display()
    log_ktp("event=PLUGIN_ENABLED name='%s' version=%s author='%s'", PLUGIN_NAME, PLUGIN_VERSION, PLUGIN_AUTHOR);
}


// ================= AMXX lifecycle =================

// Register natives for external plugins
public plugin_natives() {
    register_native("ktp_is_match_active", "_native_is_match_active");
    set_native_filter("native_filter_optional");
}

// Lets this plugin load without KTPCvarChecker 7.41+; any other missing native
// still fails the load. trap=1 is handled too, so a stray call returns 0.
public native_filter_optional(const name[], index, trap) {
    return equal(name, "ktp_cvar_get_blocked") ? PLUGIN_HANDLED : PLUGIN_CONTINUE;
}

// Native: ktp_is_match_active() - Returns 1 if match is in progress (live, pending, or prestart)
public _native_is_match_active(plugin, params) {
    // Block changemap during any match phase
    if (g_matchLive || g_matchPending || g_preStartPending) {
        return 1;
    }
    // A moved 2nd half is about to change to its map.
    if (handoff_loading()) return 1;
    return 0;
}

public plugin_init() {
    register_plugin(PLUGIN_NAME, PLUGIN_VERSION, PLUGIN_AUTHOR);
    KTP_RegisterVersion(PLUGIN_NAME, PLUGIN_VERSION);

    // Cancel changelevel watchdogs from previous map — if we reached plugin_init,
    // the map change succeeded and these are no longer needed.
    remove_task(g_taskHalftimeWatchdogId);
    remove_task(g_taskGeneralWatchdogId);
    g_generalWatchdogArmed = false;

    // Explicitly reset changelevel guard — defense in depth rather than relying
    // on implicit AMXX global reinit
    g_changeLevelHandled = false;
    g_changeLevelHandledTime = 0.0;
    g_pfnChangeLevelProcessed = false;  // per-intermission debounce; extension-mode globals persist, so clear it per map here
    g_scoreRestoreAfterConfig = false;  // its consumer task did not survive the map change
#if defined HAS_CURL
    ac_arm_state_reset();   // a restore in plugin_cfg opens the next episode itself
#endif

    // Same reason: the shot-diagnostics flag is match-scoped, and a server that
    // came up mid-anything must not inherit an on-state from before. Fails
    // closed here as well as at teardown.
    ktp_apply_shot_detail(false);
    g_inIntermission = false;  // "changelevel in flight on THIS map" — inherently per-map; H1-end sets it
                               // and no pre-0.10.148 path cleared it before the next go-live

    // Admin confirm windows — extension-mode globals persist across maps, and
    // gametime resets per map, so a latch armed on map A satisfies its 10s
    // window on map B and executes with no second command typed.
    g_setStatePending = 0;
    g_setStatePendingSid[0] = EOS;
    g_setStateTime = 0.0;
    g_forceResetPending = 0;
    g_forceResetTime = 0.0;
    g_restartHalfPending = 0;
    g_restartHalfTime = 0.0;

    // Pause latches. The engine unpauses across a changelevel while these Pawn
    // flags do not, so a stale g_isPaused makes .tech refuse "already paused"
    // and a stale countdown flag refuses "already in progress" — on a server
    // that is neither. The tasks themselves are cleared by KTPAMXX per map.
    g_isPaused = false;
    g_prePauseCountdown = false;
    g_prePauseLeft = 0;
    // cmd_tech_pause arms these BEFORE its pre-pause countdown, so an aborted
    // countdown leaves them set with no pause behind them. Per-pause session
    // fields only — g_techBudget is match state and the continuation restore in
    // plugin_cfg owns it.
    g_isTechPause = false;
    g_pauseOwnerTeam = 0;
    g_pauseStartTime = 0;
    g_techPauseStartTime = 0;
    g_techPauseFrozenTime = 0;

    // OT per-round score base — same reason: a stale base would under-report the
    // first OT round of the next match on this process.
    g_otScoreBase[1] = 0;
    g_otScoreBase[2] = 0;
    clear_reg_score_base();

    // Same rule, and now load-bearing: g_otRound gates the map-config budget
    // reseed and g_inOvertime gates the H1 seed/score-reset/roster-clear. Safe to
    // zero here because restore runs later, in plugin_cfg, and re-derives both
    // from _ktp_mode.
    g_inOvertime = false;
    g_otRound = 0;

    // A changelevel keeps both g_bStatsPaused (C++) and every Pawn global, g_roundLive
    // included, so a pause from the last map would still hold. The next go-live resets both.
    #if defined HAS_DODX
    dodx_set_stats_paused(0);
    #endif

    // Slots reshuffle across a map change while extension-mode globals persist,
    // so the fire-batch slot cache must start every map unmapped. Deliberately
    // NOT fire_batch_reset(): a buffered shot keeps its captured identity, and the
    // next flush decides whether it is sent. Half ends drain before the changelevel.
    for (new i = 0; i <= MAX_PLAYERS; i++) g_fireSlotCache[i] = -1;

    // Register forwards for external plugins (KTPHLTVRecorder, etc.)
    // ktp_match_start(matchId[], map[], matchType, half) - half: 1=1st, 2=2nd, 101+=OT round
    g_fwdMatchStart = CreateMultiForward("ktp_match_start", ET_IGNORE, FP_STRING, FP_STRING, FP_CELL, FP_CELL);
    // Companion side-to-team map for score observers. This is intentionally a
    // new forward rather than an ABI change to ktp_match_start: existing consumers
    // keep their four-argument contract while new consumers receive a stable,
    // name-free match-team identity before the matching lifecycle signal.
    g_fwdMatchSideMap = CreateMultiForward("ktp_match_side_map", ET_IGNORE,
        FP_STRING, FP_STRING, FP_STRING, FP_CELL, FP_CELL, FP_CELL);
    g_fwdMatchEnd = CreateMultiForward("ktp_match_end", ET_IGNORE, FP_STRING, FP_STRING, FP_CELL, FP_CELL, FP_CELL);
    // A separate forward, not ktp_match_end: stats consumers treat that one as a finished match.
    g_fwdMatchAborted = CreateMultiForward("ktp_match_aborted", ET_IGNORE, FP_STRING, FP_STRING, FP_CELL, FP_STRING);
    // ktp_half_end: the 1st half and every still-tied OT round, before the changelevel. The
    // KTP_HALF_END log line does not reach AMXX plugin_log in extension mode, so this is the only signal.
    g_fwdHalfEnd = CreateMultiForward("ktp_half_end", ET_IGNORE, FP_STRING, FP_STRING, FP_CELL, FP_CELL, FP_CELL, FP_CELL);

    new tmpCnt[8];
    new tmpPre[8];
    new tmpTech[8];
    new tmpOtLimit[8];

    num_to_str(g_countdownSeconds, tmpCnt,  charsmax(tmpCnt));
    num_to_str(g_prePauseSeconds, tmpPre,    charsmax(tmpPre));
    num_to_str(g_techBudgetSecs,  tmpTech,   charsmax(tmpTech));
    num_to_str(OT_TIMELIMIT_DEFAULT, tmpOtLimit, charsmax(tmpOtLimit));

    // 1 << MATCH_TYPE_12MAN (2) = 4. Add bits to opt other types in.
    g_cvarShotDetailTypes = register_cvar("ktp_shot_detail_types", "4");
    g_cvarCountdown       = register_cvar("ktp_pause_countdown",  tmpCnt);
    g_cvarPrePauseSec     = register_cvar("ktp_prepause_seconds", tmpPre);
    g_cvarPreMatchPauseSec = register_cvar("ktp_prematch_pause_seconds", tmpPre); // same default as prepause
    g_cvarTechBudgetSec   = register_cvar("ktp_tech_budget_seconds", tmpTech);
    // ktp_match_logfile removed - now uses standard AMXX log with [KTP] prefix
    // ktp_force_pausable removed - ReAPI pause bypasses pausable cvar
    // ktp_pause_hud removed - HUD output removed from announce_all for proper message ordering
    g_cvarCfgBase        = register_cvar("ktp_cfg_basepath", "configs/");
    // Use get_configsdir() for dynamic config path resolution
    new configsDir[128];
    get_configsdir(configsDir, charsmax(configsDir));
    new mapsFilePath[192], discordIniPath[192];
    formatex(mapsFilePath, charsmax(mapsFilePath), "%s/ktp_maps.ini", configsDir);
    formatex(discordIniPath, charsmax(discordIniPath), "%s/discord.ini", configsDir);
    g_cvarMapsFile       = register_cvar("ktp_maps_file", mapsFilePath);
    g_cvarDiscordIniPath = register_cvar("ktp_discord_ini", discordIniPath);
    g_cvarPauseDuration  = register_cvar("ktp_pause_duration", "300");       // 5 minutes
    g_cvarPauseExtension = register_cvar("ktp_pause_extension", "120");      // 2 minutes per extension
    g_cvarMaxExtensions  = register_cvar("ktp_pause_max_extensions", "0");   // 0 = extensions disabled
    g_cvarUnreadyReminderSec = register_cvar("ktp_unready_reminder_secs", "30");  // unready reminder interval
    g_cvarUnpauseReminderSec = register_cvar("ktp_unpause_reminder_secs", "15");  // unpause reminder interval
    // LAN event mode: tech pauses don't expire and don't charge the team budget.
    // Deliberately a cvar (not ktp.ini) so it can be flipped over rcon mid-event.
    g_cvarLanMode        = register_cvar("ktp_lan_mode", "0");
    // Ruleset §1.10 OT half length. A cvar so a ruleset change is a config push
    // rather than a 24-instance wave; the literal it replaced cost exactly that.
    g_cvarOtTimelimit    = register_cvar("ktp_ot_timelimit", tmpOtLimit);

    // Match type indicator for other plugins (KTPCvarChecker uses this)
    // 1 = competitive (.ktp, .ktpOT), 0 = casual (12man, scrim, draft)
    register_cvar("ktp_match_competitive", "0");

    // Chat controls - Pause (tactical)
    register_clcmd("say /pause",        "cmd_chat_toggle");
    register_clcmd("say_team /pause",   "cmd_chat_toggle");
    register_clcmd("say pause",         "cmd_chat_toggle");
    register_clcmd("say_team pause",    "cmd_chat_toggle");
    register_clcmd("say .pause",        "cmd_chat_toggle");
    register_clcmd("say_team .pause",   "cmd_chat_toggle");
    register_clcmd("say /tactical",     "cmd_chat_toggle");
    register_clcmd("say_team /tactical","cmd_chat_toggle");
    register_clcmd("say .tactical",     "cmd_chat_toggle");
    register_clcmd("say_team .tactical","cmd_chat_toggle");
    register_clcmd("say /tac",          "cmd_chat_toggle");
    register_clcmd("say_team /tac",     "cmd_chat_toggle");
    register_clcmd("say .tac",          "cmd_chat_toggle");
    register_clcmd("say_team .tac",     "cmd_chat_toggle");
    register_clcmd("say /resume",       "cmd_chat_resume");
    register_clcmd("say_team /resume",  "cmd_chat_resume");
    // The bare word only unpauses: in conversation on a free server it must not claim a moved half.
    register_clcmd("say resume",        "cmd_chat_toggle");
    register_clcmd("say_team resume",   "cmd_chat_toggle");
    register_clcmd("say .resume",       "cmd_chat_resume");
    register_clcmd("say_team .resume",  "cmd_chat_resume");
    register_clcmd("say /go",       "cmd_confirm_unpause");
    register_clcmd("say_team /go",  "cmd_confirm_unpause");
    register_clcmd("say .go",       "cmd_confirm_unpause");
    register_clcmd("say_team .go",  "cmd_confirm_unpause");

    // Pause extension
    register_clcmd("say /extend",       "cmd_extend_pause");
    register_clcmd("say_team /extend",  "cmd_extend_pause");
    register_clcmd("say .extend",       "cmd_extend_pause");
    register_clcmd("say_team .extend",  "cmd_extend_pause");
    register_clcmd("say .ext",          "cmd_extend_pause");
    register_clcmd("say_team .ext",     "cmd_extend_pause");

    // Cancel disconnect auto-pause
    register_clcmd("say /nodc",         "cmd_cancel_disconnect_pause");
    register_clcmd("say_team /nodc",    "cmd_cancel_disconnect_pause");
    register_clcmd("say .nodc",         "cmd_cancel_disconnect_pause");
    register_clcmd("say_team .nodc",    "cmd_cancel_disconnect_pause");
    register_clcmd("say /stopdc",       "cmd_cancel_disconnect_pause");
    register_clcmd("say_team /stopdc",  "cmd_cancel_disconnect_pause");
    register_clcmd("say .stopdc",       "cmd_cancel_disconnect_pause");
    register_clcmd("say_team .stopdc",  "cmd_cancel_disconnect_pause");

    // Technical pause
    register_clcmd("say /tech",          "cmd_tech_pause");
    register_clcmd("say_team /tech",     "cmd_tech_pause");
    register_clcmd("say tech",           "cmd_tech_pause");
    register_clcmd("say_team tech",      "cmd_tech_pause");
    register_clcmd("say .tech",          "cmd_tech_pause");
    register_clcmd("say_team .tech",     "cmd_tech_pause");
    register_clcmd("say /technical",     "cmd_tech_pause");
    register_clcmd("say_team /technical","cmd_tech_pause");
    register_clcmd("say .technical",     "cmd_tech_pause");
    register_clcmd("say_team .technical","cmd_tech_pause");

    // Say hook for commands with arguments (register_clcmd only matches exact text)
    // Also handles pause chat relay (merged — KTPAMXX dedup prevents same plugin
    // from registering two handlers for the same command string)
    register_clcmd("say", "cmd_say_hook");
    register_clcmd("say_team", "cmd_say_team_hook");
    register_clcmd("say /draft",           "cmd_start_draft");
    register_clcmd("say_team /draft",      "cmd_start_draft");
    register_clcmd("say .draft",           "cmd_start_draft");
    register_clcmd("say_team .draft",      "cmd_start_draft");

    // Explicit Overtime (requires password; ktp_ot_timelimit per half)
    register_clcmd("say /ktpOT",           "cmd_start_ktp_ot");
    register_clcmd("say_team /ktpOT",      "cmd_start_ktp_ot");
    register_clcmd("say .ktpOT",           "cmd_start_ktp_ot");
    register_clcmd("say_team .ktpOT",      "cmd_start_ktp_ot");
    register_clcmd("say /ktpot",           "cmd_start_ktp_ot");
    register_clcmd("say_team /ktpot",      "cmd_start_ktp_ot");
    register_clcmd("say .ktpot",           "cmd_start_ktp_ot");
    register_clcmd("say_team .ktpot",      "cmd_start_ktp_ot");
    register_clcmd("say /draftOT",         "cmd_start_draft_ot");
    register_clcmd("say_team /draftOT",    "cmd_start_draft_ot");
    register_clcmd("say .draftOT",         "cmd_start_draft_ot");
    register_clcmd("say_team .draftOT",    "cmd_start_draft_ot");
    register_clcmd("say /draftot",         "cmd_start_draft_ot");
    register_clcmd("say_team /draftot",    "cmd_start_draft_ot");
    register_clcmd("say .draftot",         "cmd_start_draft_ot");
    register_clcmd("say_team .draftot",    "cmd_start_draft_ot");

    // Debug override for ready requirements (restricted to specific SteamID)
    register_clcmd("say .override_ready_limits", "cmd_override_ready_limits");
    register_clcmd("say_team .override_ready_limits", "cmd_override_ready_limits");

    // Scrim / 12-man (no Discord notifications)
    register_clcmd("say /scrim",           "cmd_start_scrim");
    register_clcmd("say_team /scrim",      "cmd_start_scrim");
    register_clcmd("say .scrim",           "cmd_start_scrim");
    register_clcmd("say_team .scrim",      "cmd_start_scrim");
    register_clcmd("say /12man",           "cmd_start_12man");
    register_clcmd("say_team /12man",      "cmd_start_12man");
    register_clcmd("say .12man",           "cmd_start_12man");
    register_clcmd("say_team .12man",      "cmd_start_12man");

    register_clcmd("say /confirm",        "cmd_pre_confirm");
    register_clcmd("say_team /confirm",   "cmd_pre_confirm");
    register_clcmd("say confirm",         "cmd_pre_confirm");
    register_clcmd("say_team confirm",    "cmd_pre_confirm");
    register_clcmd("say .confirm",        "cmd_pre_confirm");
    register_clcmd("say_team .confirm",   "cmd_pre_confirm");
    register_clcmd("say /notconfirm",     "cmd_pre_notconfirm");
    register_clcmd("say_team /notconfirm","cmd_pre_notconfirm");
    register_clcmd("say .notconfirm",     "cmd_pre_notconfirm");
    register_clcmd("say_team .notconfirm","cmd_pre_notconfirm");
    register_clcmd("say /prestatus",      "cmd_pre_status");
    register_clcmd("say_team /prestatus", "cmd_pre_status");
    register_clcmd("say .prestatus",      "cmd_pre_status");
    register_clcmd("say_team .prestatus", "cmd_pre_status");
    register_clcmd("say prestatus",       "cmd_pre_status");
    register_clcmd("say_team prestatus",  "cmd_pre_status");

    // Ready + notready
    register_clcmd("say /ready",         "cmd_ready");
    register_clcmd("say_team /ready",    "cmd_ready");
    register_clcmd("say .ready",         "cmd_ready");
    register_clcmd("say_team .ready",    "cmd_ready");
    register_clcmd("say .rdy",           "cmd_ready");
    register_clcmd("say_team .rdy",      "cmd_ready");
    register_clcmd("say /notready",      "cmd_notready");
    register_clcmd("say_team /notready", "cmd_notready");
    register_clcmd("say .notready",      "cmd_notready");
    register_clcmd("say_team .notready", "cmd_notready");

    // Match types where a client blocking cvar corrections cannot ready, as a
    // bitmask of (1 << MatchType). Default 61: all but scrim. 0 turns it off.
    g_cvarBlockedCvarTypes = register_cvar("ktp_blocked_cvar_match_types", "61");
    g_cvarGoliveHeld = false;

    // Status + cancel
    register_clcmd("say /status",         "cmd_status");
    register_clcmd("say_team /status",    "cmd_status");
    register_clcmd("say status",          "cmd_status");
    register_clcmd("say_team status",     "cmd_status");
    register_clcmd("say .status",         "cmd_status");
    register_clcmd("say_team .status",    "cmd_status");

    // No bare "cancel": a player typing the word in conversation cancelled a live
    // 12man, and the recovery was a reclassification across four tables.
    register_clcmd("say /cancel",       "cmd_cancel");
    register_clcmd("say_team /cancel",  "cmd_cancel");
    register_clcmd("say .cancel",       "cmd_cancel");
    register_clcmd("say_team .cancel",  "cmd_cancel");

    // Config display
    register_clcmd("say /cfg",       "cmd_ktpconfig");
    register_clcmd("say_team /cfg",  "cmd_ktpconfig");
    register_clcmd("say .cfg",       "cmd_ktpconfig");
    register_clcmd("say_team .cfg",  "cmd_ktpconfig");

    // Team name commands (handled by say hook for /setallies, /setaxis with args)
    register_clcmd("say /names",       "cmd_teamnames");
    register_clcmd("say_team /names",  "cmd_teamnames");
    register_clcmd("say .names",       "cmd_teamnames");
    register_clcmd("say_team .names",  "cmd_teamnames");
    register_clcmd("say /resetnames",       "cmd_resetteamnames");
    register_clcmd("say_team /resetnames",  "cmd_resetteamnames");
    register_clcmd("say .resetnames",       "cmd_resetteamnames");
    register_clcmd("say_team .resetnames",  "cmd_resetteamnames");

    // Score command
    register_clcmd("say /score", "cmd_score");
    register_clcmd("say_team /score", "cmd_score");
    register_clcmd("say .score", "cmd_score");
    register_clcmd("say_team .score", "cmd_score");

    // Commands help
    register_clcmd("say /commands", "cmd_commands");
    register_clcmd("say_team /commands", "cmd_commands");
    register_clcmd("say .commands", "cmd_commands");
    register_clcmd("say_team .commands", "cmd_commands");
    register_clcmd("say /cmds", "cmd_commands");
    register_clcmd("say_team /cmds", "cmd_commands");
    register_clcmd("say .cmds", "cmd_commands");
    register_clcmd("say_team .cmds", "cmd_commands");

    // Unready-player list (was in the .commands help text for years with no
    // handler behind it — registered for real in 0.10.141)
    register_clcmd("say /whoneedsready", "cmd_whoneedsready");
    register_clcmd("say_team /whoneedsready", "cmd_whoneedsready");
    register_clcmd("say .whoneedsready", "cmd_whoneedsready");
    register_clcmd("say_team .whoneedsready", "cmd_whoneedsready");

    // Overtime break commands
    register_clcmd("say /otbreak", "cmd_ot_break_unsupported");
    register_clcmd("say_team /otbreak", "cmd_ot_break_unsupported");
    register_clcmd("say .otbreak", "cmd_ot_break_unsupported");
    register_clcmd("say_team .otbreak", "cmd_ot_break_unsupported");
    register_clcmd("say /skip", "cmd_ot_break_unsupported");
    register_clcmd("say_team /skip", "cmd_ot_break_unsupported");
    register_clcmd("say .skip", "cmd_ot_break_unsupported");
    register_clcmd("say_team .skip", "cmd_ot_break_unsupported");
    // Note: .ext is already registered for pause extension, will check context in handler

    // NOTE: We do NOT register the console "pause" command because KTP-ReHLDS has it built-in
    // Attempting to override it causes: "Cmd_AddMallocCommand: pause already defined"
    // Instead, we rely on:
    //   - Chat commands: "say /pause" (registered above)
    //   - Server can use: ktp_pause command (registered below)
    // The engine's built-in pause still works, but without our custom countdown/tracking

    // Custom pause command for server/admin use (avoids conflict with built-in "pause")
    register_concmd("ktp_pause", "cmd_rcon_pause", ADMIN_RCON, "- Trigger KTP tactical pause");

    // Force reset command for abandoned server recovery (admin only, requires confirmation)
    register_concmd("ktp_forcereset", "cmd_forcereset", ADMIN_RCON, "- Force reset all match state (requires confirmation)");
    register_clcmd("say .forcereset", "cmd_forcereset");
    register_clcmd("say /forcereset", "cmd_forcereset");
    register_clcmd("say_team .forcereset", "cmd_forcereset");
    register_clcmd("say_team /forcereset", "cmd_forcereset");

    // Restart 2nd half command (admin only, requires confirmation)
    register_concmd("ktp_restarthalf", "cmd_restarthalf", ADMIN_RCON, "- Restart 2nd half to 0-0 (requires confirmation)");
    register_clcmd("say .restarthalf", "cmd_restarthalf");
    register_clcmd("say /restarthalf", "cmd_restarthalf");
    register_clcmd("say_team .restarthalf", "cmd_restarthalf");
    register_clcmd("say_team /restarthalf", "cmd_restarthalf");
    register_clcmd("say .h2restart", "cmd_restarthalf");
    register_clcmd("say /h2restart", "cmd_restarthalf");
    register_clcmd("say_team .h2restart", "cmd_restarthalf");
    register_clcmd("say_team /h2restart", "cmd_restarthalf");

    // register_event, not register_message: in extension mode only events are
    // dispatched (KTPAMXX MessageHook_Handler). register_event dedups per map.
    new roundStateEvent = register_event("RoundState", "evt_RoundState", "a");
    log_ktp("event=ROUNDSTATE_EVENT_REGISTERED handle=%d", roundStateEvent);

    // NOTE: Logevent-based game end detection has been REMOVED.
    // The changelevel hook (RH_Host_Changelevel_f) now handles all match state finalization.
    // See: OnChangeLevel(), process_second_half_end_changelevel(), etc.

    g_hudSync = CreateHudSyncObj();

    // Changelevel hooks first: they own match-state persistence, so they must
    // register before anything that could abort plugin_init (a runtime error
    // in a later RegisterHookChain skips the rest of this function). The
    // cosmetic pause-HUD hook therefore registers LAST.

    // Register ReAPI hook for game DLL pfnChangeLevel interception (KTP-ReHLDS)
    // This is the PRIMARY hook - fires when game DLL requests level change (timelimit, objectives)
    new HookChain:hookPfn = RegisterHookChain(RH_PF_changelevel_I, "OnPfnChangeLevel", .post = false);
    if (hookPfn) {
        log_amx("[KTP] Registered RH_PF_changelevel_I hook (KTP-ReHLDS mode)");
    } else {
        log_amx("[KTP] ERROR: RH_PF_changelevel_I hook registration FAILED - match-state persistence degraded");
        log_ktp("event=HOOK_REGISTER_FAILED hook=RH_PF_changelevel_I");
    }

    // Register ReAPI hook for console changelevel interception (KTP-ReHLDS)
    // SECONDARY hook - fires when changelevel console command executes (admin/RCON)
    // Skips processing if already handled by PF_changelevel_I above
    new HookChain:hookHost = RegisterHookChain(RH_Host_Changelevel_f, "OnChangeLevel", .post = false);
    if (hookHost) {
        log_amx("[KTP] Registered RH_Host_Changelevel_f hook (KTP-ReHLDS mode)");
    } else {
        log_amx("[KTP] ERROR: RH_Host_Changelevel_f hook registration FAILED - match-state persistence degraded");
        log_ktp("event=HOOK_REGISTER_FAILED hook=RH_Host_Changelevel_f");
    }
    log_ktp("event=CHANGELEVEL_HOOKS_REGISTERED pfn=%d host=%d", hookPfn ? 1 : 0, hookHost ? 1 : 0);

    // Register ReAPI hook for automatic pause HUD updates (KTP-ReHLDS) — cosmetic, so last
    new HookChain:hookHud = RegisterHookChain(RH_SV_UpdatePausedHUD, "OnPausedHUDUpdate", .post = false);
    if (hookHud) {
        log_amx("[KTP] Registered RH_SV_UpdatePausedHUD hook (KTP-ReHLDS mode)");
    } else {
        log_amx("[KTP] WARNING: RH_SV_UpdatePausedHUD hook registration failed - pause HUD updates disabled");
        log_ktp("event=HOOK_REGISTER_FAILED hook=RH_SV_UpdatePausedHUD");
    }

    g_lastUnpauseBy[0] = EOS;
    g_lastPauseBy[0] = EOS;

    // 0.5.0 — weapon timeline batch flush task. Fires every WEAPON_FLUSH_INTERVAL
    // seconds; if buffers are empty or AC integration is disabled, the call
    // is a cheap no-op. The 'b' flag makes it repeating.
    set_task(WEAPON_FLUSH_INTERVAL, "task_flush_weapon_timeline", g_taskWeaponFlushId, _, _, "b");

    // 0.10.134 — baseline recording mode (set to 1 for solo spray-baseline
    // captures; weapon-timeline batches upload under a synthetic match_id).
    g_cvarAcBaselineMode = register_cvar("ktp_ac_baseline_mode", "0");
    g_baselineMatchId[0] = EOS;

    // read CVARs to apply live values
    ktp_sync_config_from_cvars();

    // NOTE: Pause chat relay is merged into cmd_say_hook / cmd_say_team_hook above.
    // KTPAMXX dedup prevents registering two handlers for the same command from the same plugin.

    reset_captains();

    // Start idle command hint (repeating chat message when no match active)
    set_task(IDLE_HINT_INTERVAL, "task_idle_hint", g_taskIdleHintId, _, _, "b");

    resv_register();
    handoff_register();

#if defined KTP_TEST_MODE
    // ===== Test-mode RCON commands (KTP_TEST_MODE only — production no-op) =====
    // Drives the match-flow state machine directly (no fake clients, no
    // fakemeta dependency). See cmd_test_* handlers near bottom of this file.
    // Cvar registered here so get_required_ready_count() can read it via
    // get_pcvar_num().
    g_cvarTestSkipReadyCount = register_cvar("ktp_test_skip_ready_count", "0");
    g_cvarTestMatchEnabled = register_cvar("ktp_testmatch_enabled", "0");

    register_clcmd("say .testmatch",      "cmd_testmatch_chat", ADMIN_RCON);
    register_clcmd("say_team .testmatch", "cmd_testmatch_chat", ADMIN_RCON);
    register_concmd("amx_ktp_testmatch", "cmd_testmatch_rcon", ADMIN_RCON,
        "[TEST-MODE] - fill a 6v6 bot server and drive real .ktp/.confirm/.ready flow");
    register_concmd("amx_ktp_testmatch_status", "cmd_testmatch_status", ADMIN_RCON,
        "[TEST-MODE] - report asynchronous .testmatch progress or failure");

    register_concmd("amx_ktp_test_setup_match",   "cmd_test_setup_match",   ADMIN_RCON,
        "[TEST-MODE] <matchType> [<map>] — set up PRESTART with synthetic captains; matchType 0..5");
    register_concmd("amx_ktp_test_advance_pending", "cmd_test_advance_pending", ADMIN_RCON,
        "[TEST-MODE] PRESTART -> PENDING via enter_pending_phase()");
    register_concmd("amx_ktp_test_advance_live",  "cmd_test_advance_live",  ADMIN_RCON,
        "[TEST-MODE] <half> — PENDING -> LIVE; fires ktp_match_start forward");
    register_concmd("amx_ktp_test_end_match",     "cmd_test_end_match",     ADMIN_RCON,
        "[TEST-MODE] <s1> <s2> — fire ktp_match_end forward + KTP_MATCH_END log line");
    register_concmd("amx_ktp_test_end_first_half", "cmd_test_end_first_half", ADMIN_RCON,
        "[TEST-MODE] <s1> <s2> — call handle_first_half_end() with the supplied half-1 scores; emits 1st Half Complete embed update");
    register_concmd("amx_ktp_test_abandon_match", "cmd_test_abandon_match", ADMIN_RCON,
        "[TEST-MODE] [<mode> [<reg_s1> <reg_s2>]] — emit production-shape abandon embed update. No-arg / 'h2' = 2nd-half-abandon (current g_team1Name/g_team2Name/g_firstHalfScore). 'ot1'/'ot2' + optional regulation scores = OT-abandon shape (MATCH ENDED (OT%d) - Regulation: ...)");
    register_concmd("amx_ktp_test_tech_pause", "cmd_test_tech_pause", ADMIN_RCON,
        "[TEST-MODE] — call execute_pause() directly (skips 5s countdown). Asserts negative-path: pause does NOT emit Discord notifications");
    register_concmd("amx_ktp_test_tech_unpause", "cmd_test_tech_unpause", ADMIN_RCON,
        "[TEST-MODE] — call ktp_unpause_now() directly. Sibling to amx_ktp_test_tech_pause; asserts unpause also does NOT emit Discord notifications");
    register_concmd("amx_ktp_test_fire_match_start_log", "cmd_test_fire_match_start_log", ADMIN_RCON,
        "[TEST-MODE] — emit KTP_MATCH_START log_message + ROUNDLIVE_MATCH_START_LOG log_ktp event (mirrors task_roundlive_match_context)");
    register_concmd("amx_ktp_test_forcereset", "cmd_test_forcereset", ADMIN_RCON,
        "[TEST-MODE] — bypass .forcereset confirmation; call execute_force_reset() directly with synthetic admin metadata");
    register_concmd("amx_ktp_test_restarthalf", "cmd_test_restarthalf", ADMIN_RCON,
        "[TEST-MODE] — bypass .restarthalf confirmation; call execute_restart_half() directly with synthetic admin metadata (requires live h2)");
    register_concmd("amx_ktp_test_setstate", "cmd_test_setstate", ADMIN_RCON,
        "[TEST-MODE] <half> <allies> <axis> <h1team1> <h1team2> — bypass .setstate retype-confirm; runs the same gate + score validation, then execute_setstate()");
    register_concmd("amx_ktp_test_13_queue_id_input", "cmd_test_13_queue_id_input", ADMIN_RCON,
        "[TEST-MODE] <1|2> <input> — put the 1.3 Queue ID prompt in that input state and call handle_13_queue_id_input(); prints the resulting state");
    register_concmd("amx_ktp_test_reset",         "cmd_test_reset",         ADMIN_RCON,
        "[TEST-MODE] reset all match state to idle (test teardown helper)");
    register_concmd("amx_ktp_test_get_state",     "cmd_test_get_state",     ADMIN_RCON,
        "[TEST-MODE] print current match state as one-line JSON for test assertions");
    register_concmd("amx_ktp_test_get_localinfo", "cmd_test_get_localinfo", ADMIN_RCON,
        "[TEST-MODE] <key> — print get_localinfo(key) value (inspect _ktp_h1 etc.)");
    register_concmd("amx_ktp_test_reload_discord_config", "cmd_test_reload_discord_config", ADMIN_RCON,
        "[TEST-MODE] re-run load_discord_config() to pick up a swapped discord.ini");

    log_amx("[KTP-TEST-MODE] test-mode RCON commands registered (KTP_TEST_MODE build)");
#endif
}

public task_idle_hint() {
    // Don't show if a match is in any phase
    if (g_matchLive || g_matchPending || g_preStartPending)
        return;

    // Don't show if practice mode is active
    new prac[4];
    get_localinfo("_ktp_prac", prac, charsmax(prac));
    if (equal(prac, "1"))
        return;

    // Don't show to an empty server (HLTV only)
    new players[32], num;
    get_players(players, num, "ch");  // connected humans (excludes HLTV/bots)
    if (num == 0)
        return;

    if (!resv_idle_hint())
        client_print(0, print_chat, "[KTP] Match types: .ktp (official) | .12man (pickup) | .draft | .scrim | .practice");
    client_print(0, print_chat, "[KTP] Type .commands for full command list");
}

public plugin_cfg() {
    // Announce on load
    ktp_banner_enabled();
    get_mapname(g_currentMap, charsmax(g_currentMap));  // Cache map name
    ktp_sync_config_from_cvars();
    load_ktp_config();      // Load ktp.ini (season_active, etc.)
    load_map_mappings();
    load_discord_config();
    ktp_discord_load_config();  // Also populate shared Discord state for other plugins

    // Initialize persistent curl headers (NEVER free/recreate per-request — causes
    // use-after-free when async requests overlap. Same fix as KTPHLTVRecorder v1.5.1)
    #if defined HAS_CURL
    if (g_discordAuthSecret[0]) {
        g_curlHeaders = curl_slist_append(SList_Empty, "Content-Type: application/json");
        formatex(g_discordAuthHeader, charsmax(g_discordAuthHeader), "X-Relay-Auth: %s", g_discordAuthSecret);
        g_curlHeaders = curl_slist_append(g_curlHeaders, g_discordAuthHeader);
        log_ktp("event=CURL_HEADERS_INIT persistent=1");
    }
    #endif

    // Gap 2: KTPAntiCheat API integration
    load_ac_config();

    // Build this server's "ip:port" endpoint once. Used in every AC announce/end payload
    // and as the key AC clients query to resolve their connected match.
    {
        new acIp[32];
        get_cvar_string("ip", acIp, charsmax(acIp));
        if (!acIp[0]) copy(acIp, charsmax(acIp), "0.0.0.0");
        // Use "hostport" (the actual -port listen port), NOT "port": the "port"
        // cvar holds the default 27015 on every instance regardless of -port, so
        // the old code announced :27015 fleet-wide and AC clients on 27016-27019
        // never matched their /api/match/current lookup (2026-05-30). hostport
        // reflects -port (verified 27016 on chicago2). Fall back to port → 27015.
        new acPort = get_cvar_num("hostport");
        if (!acPort) acPort = get_cvar_num("port");
        if (!acPort) acPort = 27015;
        formatex(g_acServerEndpoint, charsmax(g_acServerEndpoint), "%s:%d", acIp, acPort);
        log_ktp("event=AC_SERVER_ENDPOINT endpoint=%s", g_acServerEndpoint);
    }

    // Persistent curl headers for AC calls — separate from Discord's because auth
    // scheme is different (X-Server-Secret vs X-Relay-Auth). Never freed.
    #if defined HAS_CURL
    if (g_acApiBaseUrl[0] && g_acServerSecret[0]) {
        g_acCurlHeaders = curl_slist_append(SList_Empty, "Content-Type: application/json");
        formatex(g_acServerSecretHeader, charsmax(g_acServerSecretHeader),
                 "X-Server-Secret: %s", g_acServerSecret);
        g_acCurlHeaders = curl_slist_append(g_acCurlHeaders, g_acServerSecretHeader);
        log_ktp("event=AC_CURL_HEADERS_INIT persistent=1");
    }
    if (g_acEndMatchId[0]) {
        remove_task(g_taskAcEndRetryId);
        set_task(AC_END_RETRY_DELAY, "task_ac_end_retry", g_taskAcEndRetryId);
    }
    #endif

    // Match server reservations: after the endpoint above, which the feed is keyed on.
    resv_plugin_cfg();

    // KTP: Runtime check for DODX HLStatsX natives
    // These natives may not exist in older DODX builds
    #if defined HAS_DODX
    // Check if DODX module is loaded - if so, assume new natives are available
    // The new DODX module (with HLStatsX natives) identifies as "dodx"
    if (module_exists("dodx")) {
        g_hasDodxStatsNatives = true;
        log_ktp("event=DODX_STATS_NATIVES status=available");
    } else {
        g_hasDodxStatsNatives = false;
        log_ktp("event=DODX_STATS_NATIVES status=unavailable msg=DODX module not loaded");
    }
    #endif

    // available=0 means .ready is never refused for blocked cvars on this map.
    log_ktp("event=CVAR_BLOCK_BRIDGE available=%d types=%d",
            cvar_bridge_available() ? 1 : 0, get_pcvar_num(g_cvarBlockedCvarTypes));

    // Check for persisted match context (2nd half continuation)
    restore_match_context_from_localinfo();

    // After the restore: a moved 2nd half is recognised from what it just restored.
    handoff_plugin_cfg();

    // Schedule delayed hostname refresh - server configs run AFTER plugin_cfg
    // so we need to wait for hostname cvar to be set by dodserver.cfg
    set_task(1.0, "task_refresh_hostname_after_config");
}

// Delayed hostname refresh after server configs have run
public task_refresh_hostname_after_config() {
    get_cvar_string("hostname", g_serverHostname, charsmax(g_serverHostname));
    extract_base_hostname(g_serverHostname, g_baseHostname, charsmax(g_baseHostname));
    log_ktp("event=HOSTNAME_CACHED_DELAYED full='%s' base='%s'", g_serverHostname, g_baseHostname);
}

// Restore match context from localinfo if we're continuing a match (2nd half or OT)
stock restore_match_context_from_localinfo() {
    new mode[8];
    get_localinfo(LOCALINFO_MODE, mode, charsmax(mode));

    // Debug: Always log what we found
    log_ktp("event=CONTEXT_CHECK mode='%s' current_map=%s", mode, g_currentMap);

    // Check if we have a pending mode
    if (!mode[0]) {
        // No pending continuation. Pawn globals outlive the map change, so
        // anything a lost match left set is read by the next go-live rather
        // than discarded -- same door as the h2_pending exit below.
        reset_match_state_after_finalize("no_pending_mode");
        reset_team_names();
        log_ktp("event=TEAM_NAMES_RESET reason=no_pending_mode");
        return;
    }

    // Determine mode type
    new bool:isSecondHalf = bool:(equal(mode, "h2"));
    new bool:isOvertime = (mode[0] == 'o' && mode[1] == 't');  // "ot1", "ot2", etc.

    if (!isSecondHalf && !isOvertime) {
        // Unknown mode
        log_ktp("event=UNKNOWN_MODE mode=%s", mode);
        clear_localinfo_match_context();
        reset_match_state_after_finalize("unknown_mode");
        reset_team_names();
        return;
    }

    // Restore match ID, map, and match type
    new savedMatchMap[32];
    get_localinfo(LOCALINFO_MATCH_ID, g_matchId, charsmax(g_matchId));
    get_localinfo(LOCALINFO_MATCH_MAP, savedMatchMap, charsmax(savedMatchMap));

    // Restore match type (must be before finalize calls which fire forwards)
    new matchTypeBuf[4];
    get_localinfo(LOCALINFO_MATCH_TYPE, matchTypeBuf, charsmax(matchTypeBuf));
    if (matchTypeBuf[0]) g_matchType = MatchType:str_to_num(matchTypeBuf);

    // Check if match was live (for abandoned match detection)
    new wasLive[4];
    get_localinfo(LOCALINFO_LIVE, wasLive, charsmax(wasLive));
    new bool:matchWasLive = bool:(wasLive[0] == '1');

    // Verify we're on the expected map
    if (!equali(savedMatchMap, g_currentMap)) {
        // Map mismatch - check if match was live (abandoned match)
        if (matchWasLive) {
            // Match was live and map changed - finalize the abandoned match
            log_ktp("event=ABANDONED_MATCH_DETECTED saved_map=%s current_map=%s match_id=%s mode=%s",
                    savedMatchMap, g_currentMap, g_matchId, mode);
            finalize_abandoned_match(mode, savedMatchMap);
        } else {
            // Not live at save time. For mode=h2 that does NOT mean "never
            // played": handle_first_half_end() clears LOCALINFO_LIVE at halftime,
            // so a fully-played 1st half followed by a map change to some other
            // map (admin/rcon changelevel while h2 is pending) lands here with
            // wasLive=false. That match was announced at h1 go-live, so both
            // sinks are still holding it open — close them before we drop the id,
            // or the AC row orphans (ended_at NULL forever, later re-served as
            // "current") and hlstats keeps tagging kills to the dead match.
            // mode=otN never reaches this branch: OT saves don't clear the live
            // flag, so an abandoned OT goes through finalize_abandoned_match.
            if (equal(mode, "h2") && g_matchId[0]) {
                ktp_match_teardown_notify(g_matchId, savedMatchMap, "h2_pending_abandoned",
                                          "status", "abandoned_pending");
                fire_match_aborted(g_matchId, savedMatchMap, "abandoned_pending");
            }
            log_ktp("event=MATCH_CONTEXT_ABANDONED saved_map=%s current_map=%s match_id=%s reason=not_live",
                    savedMatchMap, g_currentMap, g_matchId);
            // Keeps the accurate reason in the log; the shared reset's own
            // disarm below is a no-op once this has run.
            disarm_ready_override("context_abandoned");
        }
        clear_localinfo_match_context();
        reset_team_names();
        g_matchId[0] = EOS;
        // The localinfo side is symmetric -- clear_localinfo_match_context() drops
        // LOCALINFO_H1_SCORES with the rest. What survives a changelevel is the
        // IN-MEMORY half state, which is what the shared reset owns.
        reset_match_state_after_finalize("h2_pending_abandoned");
        return;
    }

    // Map matches - but check if match was live (completed, not pending)
    // If _ktp_live="1" and map matches, could be:
    //   a) 1st half ended, loading for 2nd half (no _ktp_h2 scores yet)
    //   b) 2nd half ended, map cycled back (has _ktp_h2 scores from periodic save)
    if (matchWasLive && isSecondHalf) {
        // Check if 2nd half actually ran by looking for h2 scores
        new h2ScoresBuf[16];
        get_localinfo(LOCALINFO_H2_SCORES, h2ScoresBuf, charsmax(h2ScoresBuf));

        if (h2ScoresBuf[0] == EOS || equal(h2ScoresBuf, "0,0")) {
            // No 2nd half scores - 1st half just ended, need to restore for 2nd half pending
            log_ktp("event=FIRST_HALF_ENDED_DETECTED match_id=%s map=%s reason=no_h2_scores", g_matchId, savedMatchMap);
            // Clear live flag - 1st half ended, 2nd half not yet live
            set_localinfo(LOCALINFO_LIVE, "");
            // Fall through to restore pending state for 2nd half
        } else {
            // Has 2nd half scores - 2nd half actually ran and ended
            log_ktp("event=SECOND_HALF_ENDED_DETECTED match_id=%s map=%s h2_scores=%s", g_matchId, savedMatchMap, h2ScoresBuf);
            finalize_completed_second_half();

            // The state flags, the competitive cvar and the ready override are
            // reset inside finalize_completed_second_half. An OT continuation
            // returned above, so the override still correctly persists into OT.
            clear_localinfo_match_context();
            reset_team_names();
            g_matchId[0] = EOS;
            return;
        }
    }

    // Restore basic match state
    copy(g_matchMap, charsmax(g_matchMap), savedMatchMap);

    // Restore consolidated state: pauseA,pauseX,techA,techX
    new stateBuf[32];
    new savedPauseAllies = 0, savedPauseAxis = 0;
    new savedTechAllies = 0, savedTechAxis = 0;
    get_localinfo(LOCALINFO_STATE, stateBuf, charsmax(stateBuf));
    parse_state(stateBuf, savedPauseAllies, savedPauseAxis, savedTechAllies, savedTechAxis);

    // Restore first half scores
    new scoresBuf[16];
    get_localinfo(LOCALINFO_H1_SCORES, scoresBuf, charsmax(scoresBuf));
    parse_scores(scoresBuf, g_firstHalfScore[1], g_firstHalfScore[2]);

    // Restore team identity names
    new teamName1[32], teamName2[32];
    get_localinfo(LOCALINFO_TEAMNAME1, teamName1, charsmax(teamName1));
    get_localinfo(LOCALINFO_TEAMNAME2, teamName2, charsmax(teamName2));
    if (teamName1[0]) copy(g_team1Name, charsmax(g_team1Name), teamName1);
    if (teamName2[0]) copy(g_team2Name, charsmax(g_team2Name), teamName2);

    // Restore Discord message ID for embed editing
    get_localinfo(LOCALINFO_DISCORD_MSG, g_discordMatchMsgId, charsmax(g_discordMatchMsgId));
    get_localinfo(LOCALINFO_DISCORD_CHAN, g_discordMatchChannelId, charsmax(g_discordMatchChannelId));
    if (g_discordMatchMsgId[0]) {
        log_ktp("event=DISCORD_MSG_ID_RESTORED id=%s channel=%s", g_discordMatchMsgId, g_discordMatchChannelId);
    }

    // Restore original captains (for Discord/match record)
    new captainsBuf[256];
    get_localinfo(LOCALINFO_CAPTAINS, captainsBuf, charsmax(captainsBuf));
    if (captainsBuf[0]) {
        // Parse "name1|sid1|name2|sid2"
        new parts[4][64];
        new count = explode_string(captainsBuf, "|", parts, 4, 63);
        if (count >= 1) copy(g_captain1_name, charsmax(g_captain1_name), parts[0]);
        if (count >= 2) copy(g_captain1_sid, charsmax(g_captain1_sid), parts[1]);
        if (count >= 3) copy(g_captain2_name, charsmax(g_captain2_name), parts[2]);
        if (count >= 4) copy(g_captain2_sid, charsmax(g_captain2_sid), parts[3]);
        log_ktp("event=CAPTAINS_RESTORED captain1='%s' sid1=%s captain2='%s' sid2=%s",
                g_captain1_name, g_captain1_sid, g_captain2_name, g_captain2_sid);
    }

    // Clear half captains - they will be set by first .ready player per team
    g_halfCaptain1_name[0] = g_halfCaptain1_sid[0] = EOS;
    g_halfCaptain2_name[0] = g_halfCaptain2_sid[0] = EOS;

    if (isSecondHalf) {
        // ========== 2nd Half Restoration ==========
        g_secondHalfPending = true;
        g_currentHalf = 1;  // Will become 2 when match goes live
        g_matchLive = false;  // Ensure match is not marked as live yet
        g_matchPending = true;  // Allow players to .ready for 2nd half

        // Swap pause/tech for 2nd half: Teams swap sides
        // 1st half Allies budget -> 2nd half Axis, and vice versa
        g_pauseCountTeam[1] = savedPauseAxis;   // Current Allies = was Axis in 1st half
        g_pauseCountTeam[2] = savedPauseAllies; // Current Axis = was Allies in 1st half
        g_techBudget[1] = savedTechAxis;        // Current Allies = was Axis in 1st half
        g_techBudget[2] = savedTechAllies;      // Current Axis = was Allies in 1st half

        // Teams swap sides in 2nd half
        copy(g_teamName[1], charsmax(g_teamName[]), g_team2Name);  // Current Allies = Team 2
        copy(g_teamName[2], charsmax(g_teamName[]), g_team1Name);  // Current Axis = Team 1

        // Restore persistent roster from localinfo
        restore_roster_from_localinfo();

        log_ktp("event=MATCH_CONTEXT_RESTORED mode=h2 match_id=%s map=%s state=%s h1=%d,%d team1=%s team2=%s matchPending=1 roster1=%d roster2=%d",
                g_matchId, g_matchMap, stateBuf, g_firstHalfScore[1], g_firstHalfScore[2], g_team1Name, g_team2Name,
                g_matchRosterTeam1Count, g_matchRosterTeam2Count);

        // Defer the announce + reminders — see task_continuation_announce header
        // comment for why synchronous `announce_all` here would reach nobody.
        // The "=== 2nd HALF DETECTED ===" set_hudmessage stays synchronous
        // (8s holdtime survives through to most players spawning).
        remove_task(g_taskContinuationAnnounceId);
        remove_task(g_taskContinuationReminderId);
        remove_task(g_taskContinuationReminderId + 1);
        set_task(3.0,  "task_continuation_announce", g_taskContinuationAnnounceId);
        set_task(13.0, "task_continuation_reminder", g_taskContinuationReminderId);
        set_task(23.0, "task_continuation_reminder", g_taskContinuationReminderId + 1);

        // HUD alert for 2nd half detection with team swap info
        set_hudmessage(255, 255, 0, -1.0, 0.25, 0, 0.0, 8.0, 0.5, 0.5, -1);
        show_hudmessage(0, "=== 2nd HALF DETECTED ===^n^nTeams swapped sides^n%s now Allies | %s now Axis^n^nPause budgets carried over",
                g_team2Name, g_team1Name);

        // Start the pending HUD task (shows "=== 2ND HALF - Type .ready ===" with scores)
        remove_task(g_taskPendingHudId);
        set_task(1.0, "pending_hud_tick", g_taskPendingHudId, _, _, "b");

        // Start periodic unready player reminder
        remove_task(g_taskUnreadyReminderId);
        set_task(g_unreadyReminderSecs, "unready_reminder_tick", g_taskUnreadyReminderId, _, _, "b");

#if defined HAS_CURL
        ac_arm_on_pending();
#endif
    }
    else if (isOvertime) {
        // ========== Overtime Restoration ==========

        // Parse OT round from mode (e.g., "ot3" -> 3)
        g_otRound = str_to_num(mode[2]);
        if (g_otRound < 1) g_otRound = 1;
        if (g_otRound > MAX_OT_ROUNDS) g_otRound = MAX_OT_ROUNDS;

        g_inOvertime = true;
        g_matchLive = false;  // Will become true when OT round goes live
        g_matchPending = true;  // Allow players to .ready for OT round

        // Restore regulation scores
        new regBuf[16];
        get_localinfo(LOCALINFO_REG_SCORES, regBuf, charsmax(regBuf));
        parse_scores(regBuf, g_regulationScore[1], g_regulationScore[2]);

        // Restore OT scores from previous rounds
        new otScoresBuf[128];
        get_localinfo(LOCALINFO_OT_SCORES, otScoresBuf, charsmax(otScoresBuf));
        new numPrevRounds = parse_ot_scores(otScoresBuf, g_otScores, MAX_OT_ROUNDS);

        // Restore OT state: techA,techX,side
        new otStateBuf[32];
        get_localinfo(LOCALINFO_OT_STATE, otStateBuf, charsmax(otStateBuf));
        new otStateFields = parse_ot_state(otStateBuf, g_otTechBudget[1], g_otTechBudget[2], g_otTeam1StartsAs);

        // Defence in depth: a zero budget here would deny .tech for the whole OT.
        // Gated on the FIELD COUNT, not on the parsed values -- "" and a corrupt
        // "abc" come back short, while "0,0,<side>" is a complete record of both
        // teams having spent everything, and must not be refilled.
        if (otStateFields < 3) {
            g_otTechBudget[1] = g_techBudgetSecs;
            g_otTechBudget[2] = g_techBudgetSecs;
            log_ktp("event=OT_BUDGET_SEED round=%d secs=%d fields=%d reason=unparseable_ot_state",
                    g_otRound, g_techBudgetSecs, otStateFields);
        }

        // Set tech budgets for this OT round
        g_techBudget[1] = g_otTechBudget[1];
        g_techBudget[2] = g_otTechBudget[2];

        // Set team names based on which side team1 starts on this OT round
        if (g_otTeam1StartsAs == 1) {
            // Team 1 is Allies, Team 2 is Axis
            copy(g_teamName[1], charsmax(g_teamName[]), g_team1Name);
            copy(g_teamName[2], charsmax(g_teamName[]), g_team2Name);
        } else {
            // Team 1 is Axis, Team 2 is Allies
            copy(g_teamName[1], charsmax(g_teamName[]), g_team2Name);
            copy(g_teamName[2], charsmax(g_teamName[]), g_team1Name);
        }

        // Calculate running OT totals for display
        new team1OtTotal = 0, team2OtTotal = 0;
        for (new r = 1; r <= numPrevRounds; r++) {
            team1OtTotal += g_otScores[r][1];
            team2OtTotal += g_otScores[r][2];
        }

        log_ktp("event=OT_CONTEXT_RESTORED match_id=%s round=%d reg=%d-%d ot_total=%d-%d side=%d team1=%s team2=%s",
                g_matchId, g_otRound, g_regulationScore[1], g_regulationScore[2],
                team1OtTotal, team2OtTotal, g_otTeam1StartsAs, g_team1Name, g_team2Name);

        // Defer announce + reminders — clients still reconnecting at this point
        // would miss synchronous broadcasts. Mirror the 2nd-half restoration
        // pattern; task_continuation_announce branches on g_inOvertime to print
        // the OT-flavored block.
        remove_task(g_taskContinuationAnnounceId);
        remove_task(g_taskContinuationReminderId);
        remove_task(g_taskContinuationReminderId + 1);
        set_task(3.0,  "task_continuation_announce", g_taskContinuationAnnounceId);
        set_task(13.0, "task_continuation_reminder", g_taskContinuationReminderId);
        set_task(23.0, "task_continuation_reminder", g_taskContinuationReminderId + 1);

        // Set flag indicating OT round is pending (similar to g_secondHalfPending)
        g_secondHalfPending = true;  // Reuse this flag for OT pending
        g_currentHalf = 0;  // Will be set when OT goes live

        // Start the pending HUD task (shows "=== OVERTIME RD X - Type .ready ===" with scores)
        remove_task(g_taskPendingHudId);
        set_task(1.0, "pending_hud_tick", g_taskPendingHudId, _, _, "b");

        // Start periodic unready player reminder
        remove_task(g_taskUnreadyReminderId);
        set_task(g_unreadyReminderSecs, "unready_reminder_tick", g_taskUnreadyReminderId, _, _, "b");

#if defined HAS_CURL
        ac_arm_on_pending();
#endif
    }

    // NOTE: Don't clear mode here - keep it until match actually ends
    // Mode will be cleared in end_match_cleanup() when match completes
    // This allows detecting abandoned matches if plugin_end doesn't run
}

public plugin_end() {
    // Debug: Log that plugin_end was called
    log_ktp("event=PLUGIN_END_START half=%d matchLive=%d matchId=%s changeLevelHandled=%d",
            g_currentHalf, g_matchLive ? 1 : 0, g_matchId, g_changeLevelHandled ? 1 : 0);

    remove_task(g_taskCountdownId);
    remove_task(g_taskPendingHudId);
    remove_task(g_taskPrestartHudId);
    remove_task(g_taskDisconnectCountdownId);

    remove_task(g_taskPrePauseId);
    remove_task(g_taskUnreadyReminderId);
    remove_task(g_taskScoreSaveId);
    remove_task(g_taskHalftimeWatchdogId);
    remove_task(g_taskGeneralWatchdogId);
    remove_task(g_taskContinuationAnnounceId);
    remove_task(g_taskContinuationReminderId);
    remove_task(g_taskContinuationReminderId + 1);

    // Note: Match state finalization is now handled by OnChangeLevel() hook
    // which fires BEFORE plugin_end on KTP-ReHLDS servers.
    // The changelevel hook supersedes map changes to allow announcements
    // before manually triggering the changelevel with countdown.

    log_ktp("event=PLUGIN_END_COMPLETE");
}

// NOTE: handle_map_change() has been replaced by the changelevel hook system.
// Match state finalization is now handled in:
// - handle_first_half_end() for 1st half
// - process_second_half_end_changelevel() for 2nd half
// - process_ot_round_end_changelevel() for OT rounds
// These are called from OnChangeLevel() which intercepts all map changes.

// Clean up match state after match ends (regulation or OT)
stock end_match_cleanup() {
    g_currentHalf = 0;
    g_secondHalfPending = false;
    g_matchMap[0] = 0;
    g_matchLive = false;
    g_matchEnded = true;  // Disable auto-DC technicals until new match starts
    clear_match_id();

    // .setstate confirm latch + its deferred embed must not outlive the match
    g_setStatePending = 0;
    g_setStatePendingSid[0] = EOS;
    remove_task(g_taskSetStateDiscordId);

    // Clear persistent roster (match is over)
    clear_match_roster();

    // Clear saved score state (match is over; no more rejoins to restore for)
    clear_saved_scores();

    // Reset match type and Discord flag for next match
    g_matchType = MATCH_TYPE_COMPETITIVE;
    g_disableDiscord = false;
#if defined KTP_TEST_MODE
    g_testMatchActive = false;
#endif
    // CvarChecker keys enforcement off this cvar; without the reset it kept
    // enforcing competitive rules on pub play after every match (only the
    // .forcereset path cleared it).
    clear_competitive_match_flags("end_match_cleanup");

    // Disarm the ready-limit/solo override — same only-.forcereset-cleared
    // class of leak as ktp_match_competitive above: an override armed for a
    // validation match must never survive into the next real match (one
    // .confirm + one .ready could take it live unnoticed).
    disarm_ready_override("match_end");

    // Reset OT state
    g_inOvertime = false;
    g_otRound = 0;
    g_regulationScore[1] = 0;
    g_regulationScore[2] = 0;

    // Reset team names to defaults after match ends
    reset_team_names();

    // Clear persisted match context (match is over)
    clear_localinfo_match_context();

    // The localinfo keys go above, but these are Pawn globals and outlive the
    // map change — a later match would edit this match's embed, and the OT save
    // would then persist the dead id under the new match's context.
    clear_discord_match_identity();

    // Reset hostname to base (no match suffix)
    update_server_hostname();

    // Restart idle command hints
    remove_task(g_taskIdleHintId);
    set_task(IDLE_HINT_INTERVAL, "task_idle_hint", g_taskIdleHintId, _, _, "b");
}

// The single clear for flags that outlive a match. Every teardown exit routes here.
// ktp_match_competitive is an ENGINE cvar: it survives changelevel, so an exit that
// resets the state flags but not this leaves KTPCvarChecker enforcing competitive
// rules on pub play until the next go-live or a manual .forcereset.
stock clear_competitive_match_flags(const reason[]) {
    // OT per-round score base is match-scoped.
    g_otScoreBase[1] = 0;
    g_otScoreBase[2] = 0;
    clear_reg_score_base();
    if (get_cvar_num("ktp_match_competitive")) {
        log_ktp("event=COMPETITIVE_FLAG_CLEARED reason=%s", reason);
    }
    set_cvar_num("ktp_match_competitive", 0);
    // g_matchType is deliberately NOT reset — there is no NONE sentinel (the enum
    // starts at COMPETITIVE = 0) and the next match start sets it. The engine cvar
    // is the part that outlives the match.
}

// The one post-finalize reset for the map-load restore family — the exits that
// close a match WITHOUT running end_match_cleanup. Plugin globals live for the
// whole server process, so anything left set here is read by the next go-live on
// the next map, not discarded. Philly 2026-08-02 ran a real 2nd half that way:
// the exit cleared g_matchId but left g_secondHalfPending/g_matchMap, so the
// go-live re-entered the 2nd-half branch and every log line carried an empty
// match_id — which hlstats' getProperties then read past, inventing a phantom id
// that spread across 13 tables.
stock reset_match_state_after_finalize(const reason[]) {
    g_matchLive = false;
    g_matchPending = false;
    g_preStartPending = false;
    g_secondHalfPending = false;
    g_inOvertime = false;
    g_otRound = 0;
    g_currentHalf = 0;
    g_firstHalfScore[1] = 0;
    g_firstHalfScore[2] = 0;
    g_regulationScore[1] = 0;
    g_regulationScore[2] = 0;
    g_matchMap[0] = EOS;
    clear_competitive_match_flags(reason);
    disarm_ready_override(reason);
    handoff_reset();
}

// Close a match abandoned without plugin_end -- detected on the next map load,
// when the saved mode is set but the map does not match and the match was live.
stock finalize_abandoned_match(const mode[], const savedMap[]) {
    // Restore saved match context for logging
    new team1Name[32], team2Name[32];
    get_localinfo(LOCALINFO_TEAMNAME1, team1Name, charsmax(team1Name));
    get_localinfo(LOCALINFO_TEAMNAME2, team2Name, charsmax(team2Name));

    // Restore first half scores
    new scoresBuf[16];
    new firstHalf1 = 0, firstHalf2 = 0;
    get_localinfo(LOCALINFO_H1_SCORES, scoresBuf, charsmax(scoresBuf));
    parse_scores(scoresBuf, firstHalf1, firstHalf2);

    // Restore Discord message ID for final update
    new discordMsgId[32], discordChannelId[64];
    get_localinfo(LOCALINFO_DISCORD_MSG, discordMsgId, charsmax(discordMsgId));
    get_localinfo(LOCALINFO_DISCORD_CHAN, discordChannelId, charsmax(discordChannelId));

    // Determine which half/round was abandoned
    new bool:isSecondHalf = bool:equal(mode, "h2");
    new bool:isOvertime = bool:(mode[0] == 'o' && mode[1] == 't');

    if (isSecondHalf) {
        // Mode "h2" is a live regulation match in either half. _ktp_h2 is written
        // only once the 2nd half's score moves, so the in-memory half settles the rest.
        new h2Buf[16];
        new h2Allies = 0, h2Axis = 0;
        get_localinfo(LOCALINFO_H2_SCORES, h2Buf, charsmax(h2Buf));
        parse_scores(h2Buf, h2Allies, h2Axis);
        new cutHalf = (h2Buf[0] != EOS || g_currentHalf == 2) ? 2 : 1;

        // Score so far: _ktp_h2 carries the 1st half only where the restore took,
        // so it is read against _ktp_h2b the same way the map-load finalize reads it.
        new soFar1 = firstHalf1, soFar2 = firstHalf2;
        new bool:soFarKnown = true;
        if (h2Buf[0] != EOS) {
            new baseBuf[16];
            get_localinfo(LOCALINFO_REG_BASE, baseBuf, charsmax(baseBuf));
            if (baseBuf[0] == EOS) {
                soFarKnown = false;
            } else {
                new baseAllies = 0, baseAxis = 0, second[2];
                parse_scores(baseBuf, baseAllies, baseAxis);
                reg_second_half_from_saved(firstHalf1, firstHalf2, h2Allies, h2Axis, baseAllies, baseAxis, second);
                soFar1 = firstHalf1 + second[0];
                soFar2 = firstHalf2 + second[1];
            }
        }

        if (soFarKnown) {
            log_ktp("event=MATCH_ABANDONED_DETECTED match_id=%s mode=%s map=%s half=%d half1=%d-%d score_so_far=%d-%d team1=%s team2=%s",
                    g_matchId, mode, savedMap, cutHalf, firstHalf1, firstHalf2, soFar1, soFar2, team1Name, team2Name);
        } else {
            log_ktp("event=MATCH_ABANDONED_DETECTED match_id=%s mode=%s map=%s half=%d half1=%d-%d score_so_far=unverified reason=reg_base_missing h2_dodx=%d-%d team1=%s team2=%s",
                    g_matchId, mode, savedMap, cutHalf, firstHalf1, firstHalf2, h2Allies, h2Axis, team1Name, team2Name);
        }

        new halfStatus[24];
        formatex(halfStatus, charsmax(halfStatus), "abandoned_%s_half", cutHalf == 2 ? "2nd" : "1st");
        ktp_match_teardown_notify(g_matchId, savedMap, halfStatus, "status", halfStatus);

        #if defined HAS_CURL
        if (discordMsgId[0]) {
            copy(g_discordMatchMsgId, charsmax(g_discordMatchMsgId), discordMsgId);
            copy(g_discordMatchChannelId, charsmax(g_discordMatchChannelId), discordChannelId);

            new abandonedStatus[192];
            if (soFarKnown) {
                formatex(abandonedStatus, charsmax(abandonedStatus),
                        "MATCH ABANDONED in the %s half - Score so far: %s %d - %d %s",
                        cutHalf == 2 ? "2nd" : "1st", team1Name, soFar1, soFar2, team2Name);
            } else {
                formatex(abandonedStatus, charsmax(abandonedStatus),
                        "MATCH ABANDONED in the %s half - score so far not verified (1st half: %s %d - %d %s)",
                        cutHalf == 2 ? "2nd" : "1st", team1Name, firstHalf1, firstHalf2, team2Name);
            }
            send_match_embed_update(abandonedStatus);
        }
        #endif

        // A regulation half cut off by a map change has no result, the same rule as OT.
        fire_match_aborted(g_matchId, savedMap, "abandoned_regulation");
    }
    else if (isOvertime) {
        // OT was abandoned - restore regulation scores
        new regBuf[16];
        new regScore1 = 0, regScore2 = 0;
        get_localinfo(LOCALINFO_REG_SCORES, regBuf, charsmax(regBuf));
        parse_scores(regBuf, regScore1, regScore2);

        new otRound = str_to_num(mode[2]);

        // Score so far: regulation plus the completed OT rounds. The interrupted
        // round's partial score is not persisted.
        new otBuf[128], otScores[MAX_OT_ROUNDS + 1][3];
        get_localinfo(LOCALINFO_OT_SCORES, otBuf, charsmax(otBuf));
        new otDone = parse_ot_scores(otBuf, otScores, MAX_OT_ROUNDS);
        new soFar1 = regScore1, soFar2 = regScore2;
        for (new r = 1; r <= otDone && r <= MAX_OT_ROUNDS; r++) {
            soFar1 += otScores[r][1];
            soFar2 += otScores[r][2];
        }

        log_ktp("event=MATCH_ABANDONED_DETECTED match_id=%s mode=%s map=%s reg=%d-%d ot_round=%d score_so_far=%d-%d team1=%s team2=%s",
                g_matchId, mode, savedMap, regScore1, regScore2, otRound, soFar1, soFar2, team1Name, team2Name);

        // Close both sinks. Status carries the OT round, so format it first.
        new otStatus[24];
        formatex(otStatus, charsmax(otStatus), "abandoned_ot%d", otRound);
        ktp_match_teardown_notify(g_matchId, savedMap, "abandoned_ot", "status", otStatus);

        #if defined HAS_CURL
        if (discordMsgId[0]) {
            copy(g_discordMatchMsgId, charsmax(g_discordMatchMsgId), discordMsgId);
            copy(g_discordMatchChannelId, charsmax(g_discordMatchChannelId), discordChannelId);

            new abandonedStatus[128];
            formatex(abandonedStatus, charsmax(abandonedStatus),
                    "MATCH ABANDONED in OT round %d - Score so far: %s %d - %d %s",
                    otRound, team1Name, soFar1, soFar2, team2Name);
            send_match_embed_update(abandonedStatus);
        }
        #endif

        // An OT cut off mid-round has no result, so it closes as aborted, not ended.
        fire_match_aborted(g_matchId, savedMap, "abandoned_ot");
    }

    // ktp_is_match_active() reads these flags, so a stale one keeps the finished
    // match "live" for every consumer of it.
    reset_match_state_after_finalize("abandoned");
}

// Each team's 2nd half from the saved scoreboard, team 1 on Axis. A side whose
// restore never took has base 0, so its scoreboard is the 2nd half alone.
stock reg_second_half_from_saved(h1Team1, h1Team2, h2Allies, h2Axis, baseAllies, baseAxis, out[]) {
    if (!baseAllies && !baseAxis && (h1Team1 || h1Team2)) {
        log_ktp("event=REG_SCORE_BASE_UNSET source=saved match_id=%s h1=%d-%d allies=%d axis=%d",
                g_matchId, h1Team1, h1Team2, h2Allies, h2Axis);
    }
    new team1SecondHalf = h2Axis - baseAxis;
    new team2SecondHalf = h2Allies - baseAllies;
    if (team1SecondHalf < 0 || team2SecondHalf < 0) {
        log_ktp("event=REG_SCORE_UNDERFLOW source=saved match_id=%s allies=%d axis=%d base=%d,%d",
                g_matchId, h2Allies, h2Axis, baseAllies, baseAxis);
    }
    if (team1SecondHalf < 0) team1SecondHalf = 0;
    if (team2SecondHalf < 0) team2SecondHalf = 0;
    out[0] = team1SecondHalf;
    out[1] = team2SecondHalf;
}

// Finalize a completed 2nd half (detected when map cycled back to same map with _ktp_live="1")
// This handles the case where plugin_end didn't run but we're on the correct map.
// It does NOT trigger overtime — a tie is announced and the match ends; OT is
// explicit (.ktpOT / .draftOT) and starts a new match. Believing otherwise is what
// put a !g_inOvertime guard on the flag clear below, which could then only fire on
// a stale flag and suppress the clear.
stock finalize_completed_second_half() {
    // Restore team names from localinfo
    new team1Name[32], team2Name[32];
    get_localinfo(LOCALINFO_TEAMNAME1, team1Name, charsmax(team1Name));
    get_localinfo(LOCALINFO_TEAMNAME2, team2Name, charsmax(team2Name));
    if (team1Name[0]) copy(g_team1Name, charsmax(g_team1Name), team1Name);
    if (team2Name[0]) copy(g_team2Name, charsmax(g_team2Name), team2Name);

    // Restore first half scores
    new h1Buf[16];
    new firstHalf1 = 0, firstHalf2 = 0;
    get_localinfo(LOCALINFO_H1_SCORES, h1Buf, charsmax(h1Buf));
    parse_scores(h1Buf, firstHalf1, firstHalf2);
    g_firstHalfScore[1] = firstHalf1;
    g_firstHalfScore[2] = firstHalf2;

    // Restore Discord message ID
    new discordMsgId[32], discordChannelId[64];
    get_localinfo(LOCALINFO_DISCORD_MSG, discordMsgId, charsmax(discordMsgId));
    get_localinfo(LOCALINFO_DISCORD_CHAN, discordChannelId, charsmax(discordChannelId));
    if (discordMsgId[0]) {
        copy(g_discordMatchMsgId, charsmax(g_discordMatchMsgId), discordMsgId);
        copy(g_discordMatchChannelId, charsmax(g_discordMatchChannelId), discordChannelId);
    }

    // _ktp_h2 is the scoreboard from the periodic save. It carries the 1st half
    // only where the restore took, and _ktp_h2b records how much that was.
    new h2Buf[16], baseBuf[16];
    new h2Allies = 0, h2Axis = 0, baseAllies = 0, baseAxis = 0;
    get_localinfo(LOCALINFO_H2_SCORES, h2Buf, charsmax(h2Buf));
    parse_scores(h2Buf, h2Allies, h2Axis);
    get_localinfo(LOCALINFO_REG_BASE, baseBuf, charsmax(baseBuf));

    if (baseBuf[0] == EOS) {
        // Without the base either reading of _ktp_h2 can be wrong, so no result is reported.
        log_ktp("event=SECOND_HALF_FINALIZE_REFUSED match_id=%s reason=reg_base_missing h1=%d-%d h2_dodx=%d-%d",
                g_matchId, firstHalf1, firstHalf2, h2Allies, h2Axis);
        ktp_match_teardown_notify(g_matchId, g_currentMap, "finalize_2nd_half", "status", "score_unverified");

        set_hudmessage(255, 200, 0, -1.0, 0.3, 0, 0.0, 10.0, 0.5, 0.5, -1);
        show_hudmessage(0, "=== MATCH OVER ===^n^nThe final score could not be verified.^nAn admin will confirm the result.");

        #if defined HAS_CURL
        if (discordMsgId[0]) {
            new unverifiedStatus[128];
            formatex(unverifiedStatus, charsmax(unverifiedStatus),
                    "MATCH OVER - final score not verified (1st half: %d-%d)", firstHalf1, firstHalf2);
            send_match_embed_update(unverifiedStatus);
        }
        #endif

        fire_match_aborted(g_matchId, g_currentMap, "score_unverified");
        reset_match_state_after_finalize("second_half_unverified");
        return;
    }
    parse_scores(baseBuf, baseAllies, baseAxis);

    new second[2];
    reg_second_half_from_saved(firstHalf1, firstHalf2, h2Allies, h2Axis, baseAllies, baseAxis, second);
    new team1SecondHalf = second[0];
    new team2SecondHalf = second[1];
    new team1Total = firstHalf1 + team1SecondHalf;
    new team2Total = firstHalf2 + team2SecondHalf;

    log_ktp("event=SECOND_HALF_FINALIZE match_id=%s h1=%d-%d h2_dodx=%d-%d base=%d,%d team1_2nd=%d team2_2nd=%d total=%d-%d",
            g_matchId, firstHalf1, firstHalf2, h2Allies, h2Axis, baseAllies, baseAxis,
            team1SecondHalf, team2SecondHalf, team1Total, team2Total);

    // Check for tie - announce but do NOT auto-trigger OT
    // (OT is now explicit via .ktpOT or .draftOT commands)
    if (team1Total == team2Total) {
        log_ktp("event=TIE_DETECTED triggering_ot=false score=%d-%d (use .ktpOT or .draftOT)", team1Total, team2Total);
        // Don't auto-trigger OT - fall through to normal match end with tie announcement
    }

    // Determine winner or tie
    new winner[64];
    if (team1Total > team2Total) {
        formatex(winner, charsmax(winner), "%s wins!", g_team1Name);
    } else if (team2Total > team1Total) {
        formatex(winner, charsmax(winner), "%s wins!", g_team2Name);
    } else {
        copy(winner, charsmax(winner), "Match tied!");
    }

    // Log match end
    log_ktp("event=MATCH_END match_id=%s final_score=%s_%d-%d_%s half1=%d-%d half2=%d-%d",
            g_matchId, g_team1Name, team1Total, team2Total, g_team2Name,
            firstHalf1, firstHalf2, team1SecondHalf, team2SecondHalf);

    ktp_match_teardown_notify(g_matchId, g_currentMap, "finalize_2nd_half");

    // HUD announcement
    set_hudmessage(0, 255, 0, -1.0, 0.3, 0, 0.0, 10.0, 0.5, 0.5, -1);
    show_hudmessage(0, "=== MATCH COMPLETE ===^n^n%s^n^n%s %d - %d %s^n^n(1st: %d-%d | 2nd: %d-%d)",
        winner, g_team1Name, team1Total, team2Total, g_team2Name,
        firstHalf1, firstHalf2, team1SecondHalf, team2SecondHalf);

    if (team1Total == team2Total) announce_tie_recovery_hint();

    // Update Discord embed
    #if defined HAS_CURL
    if (discordMsgId[0]) {
        new finalStatus[128];
        formatex(finalStatus, charsmax(finalStatus), "MATCH COMPLETE - Final: %d-%d - %s",
                team1Total, team2Total, winner);
        send_match_embed_update(finalStatus);
    }
    #endif

    // Fire ktp_match_end forward (match already closed for both sinks above)
    {
        new ret;
        ExecuteForward(g_fwdMatchEnd, ret, g_matchId, g_currentMap, _:g_matchType, team1Total, team2Total);
    }

    // Unguarded, deliberately. The old !g_inOvertime guard claimed this function
    // can trigger overtime; it cannot — g_inOvertime is set only at the localinfo
    // restore and in EXPLICIT_OT_INIT, neither reachable from here, and the sole
    // caller sits inside the isSecondHalf branch. So the guard could only ever
    // fire on a STALE flag, suppressing exactly the cvar-leak clear this exists
    // to perform.
    reset_match_state_after_finalize("second_half_complete");

    // Note: Caller will clear localinfo after this returns.
}

// Clear all persisted match context from localinfo
stock clear_localinfo_match_context() {
    // Core match state
    set_localinfo(LOCALINFO_MATCH_ID, "");
    set_localinfo(LOCALINFO_MATCH_MAP, "");
    set_localinfo(LOCALINFO_MODE, "");
    set_localinfo(LOCALINFO_LIVE, "");  // Clear live flag
    set_localinfo(LOCALINFO_STATE, "");
    set_localinfo(LOCALINFO_H1_SCORES, "");
    set_localinfo(LOCALINFO_H2_SCORES, "");  // Clear 2nd half scores
    set_localinfo(LOCALINFO_REG_BASE, "");
    set_localinfo(LOCALINFO_TEAMNAME1, "");
    set_localinfo(LOCALINFO_TEAMNAME2, "");
    set_localinfo(LOCALINFO_DISCORD_MSG, "");
    set_localinfo(LOCALINFO_DISCORD_CHAN, "");
    set_localinfo(LOCALINFO_MATCH_TYPE, "");

    // OT-specific keys
    set_localinfo(LOCALINFO_REG_SCORES, "");
    set_localinfo(LOCALINFO_OT_SCORES, "");
    set_localinfo(LOCALINFO_OT_STATE, "");

    // Roster + captains belong to the same match context. Inert while every
    // halftime save rewrites all 24 roster keys including the empties, but a
    // partial save would otherwise leave a dead match's players readable.
    clear_roster_localinfo();
    set_localinfo(LOCALINFO_CAPTAINS, "");

    // Relocation keys and state are match-scoped, and every exit reaches this function.
    set_localinfo(LOCALINFO_HANDOFF_IN, "");
    set_localinfo(LOCALINFO_HALF_MINUTES, "");
    handoff_reset();
}

// Save match context to localinfo for 2nd half restoration
// Called proactively when 1st half goes live, and again in handle_map_change
stock save_match_context_for_second_half() {
    new buf[32];

    // Core match identity
    set_localinfo(LOCALINFO_MATCH_ID, g_matchId);
    set_localinfo(LOCALINFO_MATCH_MAP, g_matchMap);
    set_localinfo(LOCALINFO_MODE, "h2");  // 2nd half pending

    // Consolidated state: pauseA,pauseX,techA,techX
    format_state(buf, charsmax(buf),
        g_pauseCountTeam[1], g_pauseCountTeam[2],
        g_techBudget[1], g_techBudget[2]);
    set_localinfo(LOCALINFO_STATE, buf);

    // Team names by identity (team1 = started as Allies in 1st half)
    set_localinfo(LOCALINFO_TEAMNAME1, g_team1Name);
    set_localinfo(LOCALINFO_TEAMNAME2, g_team2Name);

    // Discord message ID for embed editing in 2nd half
    set_localinfo(LOCALINFO_DISCORD_MSG, g_discordMatchMsgId);
    set_localinfo(LOCALINFO_DISCORD_CHAN, g_discordMatchChannelId);
    set_localinfo(LOCALINFO_MATCH_TYPE, fmt("%d", _:g_matchType));

    // Original captains (for Discord/match record)
    new captainsBuf[256], safeCap1[64], safeCap2[64];
    sanitize_name_for_localinfo(g_captain1_name, safeCap1, charsmax(safeCap1));
    sanitize_name_for_localinfo(g_captain2_name, safeCap2, charsmax(safeCap2));
    formatex(captainsBuf, charsmax(captainsBuf), "%s|%s|%s|%s",
        safeCap1, g_captain1_sid, safeCap2, g_captain2_sid);
    set_localinfo(LOCALINFO_CAPTAINS, captainsBuf);

    // Note: Scores are saved via save_first_half_scores() when half actually ends
}

// Persist a budget/pause change. In OT the budget a restore actually reads
// lives in _ktp_otst, not _ktp_state — writing only the latter is why a crash
// mid-OT handed back tech time the team had already spent.
stock save_state_to_localinfo() {
    if (g_inOvertime) {
        save_ot_state_to_localinfo();
        return;
    }

    new buf[32];
    format_state(buf, charsmax(buf),
        g_pauseCountTeam[1], g_pauseCountTeam[2],
        g_techBudget[1], g_techBudget[2]);
    set_localinfo(LOCALINFO_STATE, buf);
}

// Check if auto-DC pause is enabled for current match type
// Only enabled for competitive match types (.ktp, .ktpOT, .draft, .draftOT)
// Disabled for casual modes (.scrim, .12man) to avoid disrupting pickup games
stock bool:is_auto_dc_enabled() {
    switch (g_matchType) {
        case MATCH_TYPE_COMPETITIVE, MATCH_TYPE_KTP_OT, MATCH_TYPE_DRAFT, MATCH_TYPE_DRAFT_OT:
            return true;
    }
    return false;  // SCRIM and 12MAN don't get auto-DC
}

// Check if game is in intermission (timelimit expired, scoreboard showing)
// Used to prevent auto-DC pauses when players leave at end of match
stock bool:is_in_intermission() {
    // If explicitly set (by changelevel hook), use that
    if (g_inIntermission) return true;

    return false;
}

// ================= Score persistence (v1: frags + deaths) =================
// Captures pev->frags + pev->deaths at disconnect, restores at rejoin if the
// same Steam ID + team comes back. Designed for the common case where a
// player drops with intention to rejoin (flaky connection, brief crash).
//
// Mechanism:
//   1. on_client_left -> save_player_score(id) snapshots into g_savedScore* by sid
//   2. client_putinserver -> set_task(1.5, "task_restore_player_score", id)
//      (deferred so Steam validation + pev settle before we read/write)
//   3. task_restore_player_score: lookup by sid, gate on same team, then
//      set_entvar(var_frags) + dodx_set_user_deaths/_score +
//      dodx_broadcast_scoreboard (extension-mode-safe; no fakemeta/fun)
//
// What this does NOT restore (DoD-specific, requires DODX native expansion):
//   - DoD per-player Score column (the cap + kill + bonus aggregate)
//   - CP captures count column
// Both stored in DoD game DLL pdata; no read/write native today. Filed as v2.
//
// Cleared by: end_match_cleanup, execute_force_reset.

stock find_saved_score_slot(const sid[]) {
    for (new i = 0; i < g_savedScoreCount; i++) {
        if (equal(g_savedScoreSid[i], sid)) return i;
    }
    return -1;
}

stock find_or_alloc_score_slot(const sid[]) {
    new idx = find_saved_score_slot(sid);
    if (idx >= 0) return idx;
    // Reuse rows freed by a failed validation (SID zeroed) — without this,
    // every failed save burned a slot permanently and one mass-DC burst of
    // failures filled the 16-row table for the rest of the match.
    for (new i = 0; i < g_savedScoreCount; i++) {
        if (!g_savedScoreSid[i][0]) {
            copy(g_savedScoreSid[i], 43, sid);
            return i;
        }
    }
    if (g_savedScoreCount >= SAVED_SCORE_MAX) return -1;
    idx = g_savedScoreCount;
    // Explicit row size (44 - 1 = 43) — earlier `charsmax(g_savedScoreSid[])`
    // with empty index was ambiguous Pawn syntax and stored 0 bytes,
    // silently breaking find_saved_score_slot's equal() lookup.
    copy(g_savedScoreSid[idx], 43, sid);
    g_savedScoreCount++;
    return idx;
}

stock clear_saved_scores() {
    if (g_savedScoreCount == 0) return;
    log_ktp("event=SCORE_PERSIST_CLEAR count=%d", g_savedScoreCount);
    for (new i = 0; i < g_savedScoreCount; i++) {
        g_savedScoreSid[i][0] = EOS;
        g_savedScoreTeam[i] = 0;
        g_savedScoreFrags[i] = 0;
        g_savedScoreDeaths[i] = 0;
        g_savedScoreScore[i] = 0;
        g_savedScoreValidated[i] = false;
    }
    g_savedScoreCount = 0;
}

stock bool:save_player_score(id) {
    if (!g_matchLive || g_matchEnded) return false;
    // Half-end changelevel mass-disconnects the whole roster while the match
    // is still flagged live; those saves are boundary noise, not rejoin
    // candidates, and they filled the table (same gate as auto-DC above).
    if (is_in_intermission()) return false;
    if (is_user_bot(id) || is_user_hltv(id)) return false;
    new tid = get_user_team_id(id);
    if (tid != 1 && tid != 2) return false;

    new sid[44]; get_user_authid(id, sid, charsmax(sid));
    if (!sid[0] || equal(sid, "STEAM_ID_PENDING") || equal(sid, "BOT")) return false;

    new idx = find_or_alloc_score_slot(sid);
    if (idx < 0) {
        log_ktp("event=SCORE_PERSIST_SAVE_OVERFLOW sid=%s count=%d", sid, g_savedScoreCount);
        return false;
    }

    // VALIDATION GATE: cross-check pdata deaths (offset) vs the DODX DeathMsg
    // counter (observed). These are two independent mechanisms, not one value,
    // so a persistent +1 is a benign single-event divergence — one real death
    // the DLL counts one way but not the other (a DLL death class that emits
    // DeathMsg without bumping m_iDeaths, or the module's Damage-path death
    // inference). It is NOT a baseline race (the DLL bumps pdata + emits
    // DeathMsg in one synchronous call; the between-frames baseline task can't
    // interleave). The gate's real job is catching a WRONG score_deaths_offset
    // after an OS/dod-binary struct shift — gross garbage, e.g. the 5/21
    // incident's offset=0/observed=2. So tolerate only observed==offset+1 and
    // trust pdata (scoreboard truth); refuse a +2, any negative drift (protects
    // the baseline-failure path that leaves warmup deaths in pdata), and out-of-
    // range reads. Both natives return 0 for no-event players — passes trivially.
    new offsetDeaths   = dodx_get_user_deaths(id);
    new observedDeaths = dodx_get_observed_deaths(id);
    new drift = observedDeaths - offsetDeaths;
    if (offsetDeaths < 0 || offsetDeaths >= 200 || drift < 0 || drift > 1) {
        log_ktp("event=SCORE_DEATHS_OFFSET_MISMATCH sid=%s offset=%d observed=%d - NOT persisting",
                sid, offsetDeaths, observedDeaths);
        // Mark the row unvalidated so RESTORE refuses to write back, and
        // zero the SID so a fresh save_player_score call won't pick this
        // stale row up via find_saved_score_slot.
        g_savedScoreValidated[idx] = false;
        g_savedScoreSid[idx][0] = EOS;
        return false;
    }
    if (drift == 1) {
        // Tolerated benign divergence — still logged so the fleet keeps
        // measuring the rate; a shift or a +2 appearing is the signal to chase.
        log_ktp("event=SCORE_DEATHS_DRIFT_TOLERATED sid=%s offset=%d observed=%d",
                sid, offsetDeaths, observedDeaths);
    }

    // AMXX core for frags (pev->frags float, extension-mode safe). DoD per-player
    // Score column read via DODX dodx_get_user_score (pdata access; m_iScore at
    // STEAM_PDOFFSET_SCORE — validated for this player above through the deaths
    // adjacency invariant). Note: get_user_deaths AMXX builtin is unreliable on
    // DoD (its ScoreInfo hook doesn't track DoD's death broadcasts), so we use
    // the offset-based dodx_get_user_deaths value (pdata = scoreboard truth,
    // observed or observed-1 post-gate).
    new frags  = get_user_frags(id);
    new score  = dodx_get_user_score(id);

    g_savedScoreTeam[idx]      = tid;
    g_savedScoreFrags[idx]     = frags;
    g_savedScoreDeaths[idx]    = offsetDeaths;  // pdata = scoreboard truth (observed or observed-1)
    g_savedScoreScore[idx]     = score;
    g_savedScoreValidated[idx] = true;
    log_ktp("event=SCORE_PERSIST_SAVE sid=%s team=%d frags=%d deaths=%d score=%d validated=1",
            sid, tid, frags, offsetDeaths, score);
    return true;
}

// (score_refresh_broadcast was deleted here: dead since the restore path
// moved to dodx_broadcast_scoreboard, and it carried the exact AMX
// message_begin pattern that segfaulted ATL:27019 — see the comment inside
// task_restore_player_score.)

public task_restore_player_score(id) {
    if (!is_user_connected(id)) return;
    if (!g_matchLive || g_matchEnded) return;
    if (is_user_bot(id) || is_user_hltv(id)) return;

    new sid[44]; get_user_authid(id, sid, charsmax(sid));
    if (!sid[0] || equal(sid, "STEAM_ID_PENDING") || equal(sid, "BOT")) return;

    new idx = find_saved_score_slot(sid);
    if (idx < 0) return;

    // VALIDATION GATE: refuse RESTORE on rows where SAVE failed the offset
    // check. Without this, an unvalidated row would write garbage to pdata
    // via dodx_set_user_deaths / dodx_set_user_score (the same set natives
    // that READ wrong on un-validated builds). Frags side via set_entvar
    // is independent of the offset issue and would technically be safe,
    // but the full triple-field restore is the atomic intent — partial
    // restore (frags only, no deaths/score) wouldn't match what the
    // player sees on their scoreboard and is more confusing than no
    // restore at all.
    if (!g_savedScoreValidated[idx]) {
        log_ktp("event=SCORE_PERSIST_RESTORE_UNVALIDATED sid=%s - skipping (SAVE failed validation)", sid);
        return;
    }

    new tid = get_user_team_id(id);
    if (tid != g_savedScoreTeam[idx]) {
        log_ktp("event=SCORE_PERSIST_RESTORE_TEAM_MISMATCH sid=%s saved_team=%d cur_team=%d",
                sid, g_savedScoreTeam[idx], tid);
        return;
    }

    // v1.3 scope: full triple-field restore.
    //   - Frags via ReAPI set_entvar(var_frags) — engine-level entvar.
    //   - Deaths + Score via DODX dodx_set_user_deaths / dodx_set_user_score
    //     (writes to DoD game-DLL pdata at STEAM_PDOFFSET_DEATHS/_SCORE).
    //     v1.1's attempt at set_member(m_iDeaths) was blocked by ReGameDll
    //     being Counter-Strike-only; the new DODX natives provide the
    //     DoD-compatible path.
    //
    // The score_refresh_broadcast() helper that previously lived in this
    // file used AMX message_begin / write_byte / message_end (Pawn natives)
    // which crashed ATL:27019 on 5/21 RESTORE (vtable lookup in AMXX's
    // message_begin implementation segfaulted at ktpamx_i386.so+0x561c3).
    // CLAUDE.md documented this exact failure mode since v0.10.20.
    //
    // dodx_broadcast_scoreboard (new in this KTPAMXX rev) uses the same
    // direct engine-func MESSAGE_BEGIN pattern as dodx_broadcast_team_score
    // (proven safe). Format matches DoD's native ScoreShort broadcast site
    // in CDoDTeamPlay::PlayerKilled (BYTE id + SHORT score + SHORT frags +
    // SHORT deaths + BYTE 1), so the message looks indistinguishable from
    // what the engine itself sends on every death — clients render it the
    // same way and the scoreboard refreshes immediately.
    set_entvar(id, var_frags, float(g_savedScoreFrags[idx]));
    dodx_set_user_deaths(id, g_savedScoreDeaths[idx]);
    dodx_set_user_score(id,  g_savedScoreScore[idx]);
    dodx_broadcast_scoreboard(id);
    log_ktp("event=SCORE_PERSIST_RESTORE sid=%s team=%d frags=%d deaths=%d score=%d",
            sid, tid, g_savedScoreFrags[idx], g_savedScoreDeaths[idx], g_savedScoreScore[idx]);

    // One-shot row: a later team re-pick must not restore this same stale
    // snapshot over the player's newer scoreboard. Freed slot is reusable
    // by the next save.
    g_savedScoreSid[idx][0] = EOS;
    g_savedScoreValidated[idx] = false;
}

// Shared handler
// Steam's drop reasons are multi-line and log_ktp writes one line per event.
stock flatten_for_log(const src[], dest[], maxlen) {
    new j = 0;
    for (new i = 0; src[i] && j < maxlen; i++) {
        new c = src[i];
        if (c == '^n' || c == '^r' || c == '^t') {
            if (j > 0 && dest[j - 1] != ' ') dest[j++] = ' ';
            continue;
        }
        if (c == '^'') continue;
        dest[j++] = c;
    }
    while (j > 0 && dest[j - 1] == ' ') j--;
    dest[j] = EOS;
}

// Classify a disconnect from the engine's own SV_DropClient reason. drop=false
// means the client left without one, which is not evidence either way. Runs on
// the raw reason: flatten_for_log strips the quotes "sent 'drop'" matches on.
// Ban is tested before kick so "Kicked and banned" reports the stronger fact.
stock classify_disconnect(bool:dropped, const reason[], dest[], maxlen) {
    if (!dropped || !reason[0]) {
        copy(dest, maxlen, "unknown");
    } else if (containi(reason, "banned") != -1 || containi(reason, "ban list") != -1) {
        copy(dest, maxlen, "banned");
    } else if (containi(reason, "Kicked") != -1) {
        copy(dest, maxlen, "kicked");
    } else if (containi(reason, "sent 'drop'") != -1) {
        copy(dest, maxlen, "quit");
    } else if (containi(reason, "timed out") != -1) {
        copy(dest, maxlen, "timeout");
    } else {
        copy(dest, maxlen, "dropped");
    }
}

stock on_client_left(id, bool:dropped, const reason[]) {
    if (id >= 1 && id <= MAX_PLAYERS) {
        g_ready[id] = false;
        resv_on_client_left(id);
        handoff_on_client_left(id);

        // Unmap the fire-batch slot so the next occupant resolves a fresh
        // roster entry instead of inheriting this player's shot attribution.
        g_fireSlotCache[id] = -1;

        // Clear pending admin confirmations if the requesting admin disconnects
        if (id == g_forceResetPending) g_forceResetPending = 0;
        if (id == g_restartHalfPending) g_restartHalfPending = 0;
        if (id == g_setStatePending) {
            g_setStatePending = 0;
            g_setStatePendingSid[0] = EOS;
        }

        // Disarm the ready-limit override if the arming player leaves — closes
        // the arm-then-idle window (no match teardown would otherwise fire).
        if (g_readyOverride && g_readyOverrideArmerSid[0]) {
            new osid[44];
            get_user_authid(id, osid, charsmax(osid));
            if (equal(osid, g_readyOverrideArmerSid)) disarm_ready_override("armer_disconnect");
        }

        // Clear 1.3 Community Queue ID input if the captain disconnects mid-input
        if (id == g_13CaptainId && g_13InputState > 0) {
            log_ktp("event=13COMMUNITY_CAPTAIN_DC captain_id=%d input_state=%d", id, g_13InputState);
            g_13InputState = 0;
            g_13CaptainId = 0;
            g_13QueueIdFirst[0] = EOS;
            remove_task(g_task13InputTimeoutId);
        }

        // Auto tech-pause on disconnect during live match
        // Skip if match has ended (players leaving after final score)
        // Skip if in intermission (timelimit expired, scoreboard showing)
        // Skip if match type doesn't support auto-DC (scrims, 12mans)
        if (g_matchLive && !g_isPaused && !g_matchEnded && !is_in_intermission() && is_auto_dc_enabled()) {
            new tid = get_user_team_id(id);
            // Only trigger for players on actual teams (not spectators)
            if (tid >= 1 && tid <= 2) {
                // Check if team has tech budget (LAN mode: budget never gates)
                if (g_techBudget[tid] > 0 || is_lan_mode()) {
                    new dcKind[12], dcReason[64];
                    classify_disconnect(dropped, reason, dcKind, charsmax(dcKind));
                    // Only the SV_DropClient path hands us a terminated array;
                    // every drop=false site forwards a zero-length one with no
                    // terminator, so scanning it reads uninitialized AMX heap.
                    if (dropped) flatten_for_log(reason, dcReason, charsmax(dcReason));
                    else dcReason[0] = EOS;

                    // A kick or a ban is the server removing the player, so the
                    // team did not lose them by abandoning. Every other kind still
                    // arms, an ordinary quit included -- only these two are exempt.
                    if (equal(dcKind, "kicked") || equal(dcKind, "banned")) {
                        new exName[32], exTeam[16], exSid[44];
                        get_user_name(id, exName, charsmax(exName));
                        get_user_authid(id, exSid, charsmax(exSid));
                        team_name_from_id(tid, exTeam, charsmax(exTeam));
                        // Skips are logged as loudly as arms: an exemption nobody
                        // can see is indistinguishable from the pause failing.
                        log_ktp("event=AUTO_TECH_PAUSE_SKIPPED player='%s' steamid=%s team=%s kind=%s reason='%s'",
                                exName, safe_sid(exSid), exTeam, dcKind, dcReason);
                        // Say it in-game too. The team is live and a man down with
                        // no countdown coming, and silence here reads to them as
                        // the auto tech-pause being broken.
                        announce_all("PLAYER REMOVED: %s (%s) | No auto tech-pause (%s) - use .tech if you need to sub", exName, exTeam, dcKind);
                    }
                    // If already counting down for another disconnect, just announce
                    else if (g_disconnectCountdown > 0) {
                        new name[32], teamName[16], sid[44];
                        get_user_name(id, name, charsmax(name));
                        get_user_authid(id, sid, charsmax(sid));
                        team_name_from_id(tid, teamName, charsmax(teamName));
                        // reason last: log_ktp truncates at its buffer size, and a lost tail
                        // must cost the reason rather than a fixed marker.
                        log_ktp("event=ADDITIONAL_DISCONNECT player='%s' steamid=%s team=%s countdown_active=true kind=%s reason='%s'",
                                name, safe_sid(sid), teamName, dcKind, dcReason);
                        announce_all("Additional disconnect: %s (%s) - countdown already active", name, teamName);
                        // Falls through to save_player_score() below instead of
                        // returning early — a second disconnector still needs a
                        // rejoin snapshot.
                    }
                    else {
                        // Store disconnected player info
                        get_user_name(id, g_disconnectedPlayerName, charsmax(g_disconnectedPlayerName));
                        g_disconnectedPlayerTeam = tid;
                        get_user_authid(id, g_disconnectedPlayerSteamId, charsmax(g_disconnectedPlayerSteamId));

                        // Start disconnect countdown
                        g_disconnectCountdown = DISCONNECT_COUNTDOWN_SECS;

                        new teamName[16];
                        team_name_from_id(tid, teamName, charsmax(teamName));

                        log_ktp("event=DISCONNECT_DETECTED player='%s' steamid=%s team=%s kind=%s reason='%s'",
                                g_disconnectedPlayerName, safe_sid(g_disconnectedPlayerSteamId), teamName, dcKind, dcReason);

                        announce_all("PLAYER DISCONNECTED: %s (%s) | Auto tech-pause in %d... (type .nodc to cancel)", g_disconnectedPlayerName, teamName, DISCONNECT_COUNTDOWN_SECS);

                        // Start countdown task
                        remove_task(g_taskDisconnectCountdownId);
                        set_task(1.0, "disconnect_countdown_tick", g_taskDisconnectCountdownId, _, _, "b");
                    }
                }
            }
        }
    }

    // Snapshot frags + deaths for potential mid-match rejoin. No-op outside
    // live match / for bots / for spectators (gated inside save_player_score).
    save_player_score(id);
}

// Use the newer forward when available; fall back for older AMXX
#if defined AMXX_VERSION_NUM && AMXX_VERSION_NUM >= 190
public client_disconnected(id, bool:drop, message[], maxlen) {
    #pragma unused maxlen
    on_client_left(id, drop, message);
}
#else
// The deprecated forward carries no reason, so every leave reads as unattributed.
public client_disconnect(id) { on_client_left(id, false, ""); }
#endif

public client_putinserver(id) {
    // Any new occupant invalidates the fire-batch slot mapping — before the
    // bot/HLTV skip, because the invalidation is about the slot, not the player.
    if (id >= 1 && id <= MAX_PLAYERS) g_fireSlotCache[id] = -1;

    // Skip bots and HLTV
    if (is_user_bot(id) || is_user_hltv(id))
        return;

    // Delayed version and status announcement (5 seconds)
    set_task(5.0, "fn_version_display", id);
    resv_on_putinserver(id);
    handoff_on_putinserver(id);

    // Score restore is NOT triggered here anymore — at client_putinserver time
    // the player is still on team 0 (team picker menu), so the same-team gate
    // in task_restore_player_score would always fail. Restore now fires from
    // dod_client_changeteam below, which is the right semantic moment (player
    // has actually picked Allies/Axis and is rejoining the match for real).
}

// Restore frags + deaths when a rejoining player picks a team that matches
// what they had at disconnect. dod_client_changeteam fires on F1/F2 team-pick
// after rejoin (oldteam=0 -> team=1 or 2) AND on subsequent team switches;
// the same-team gate inside task_restore_player_score keeps both cases safe
// (mismatch -> log + no-op, match -> restore).
//
// Validated v1.0 on ATL:27019 2026-05-11: client_putinserver defer fired
// 1.5s after rejoin with cur_team=0, hit RESTORE_TEAM_MISMATCH; moving the
// trigger to dod_client_changeteam closes that gap.
public dod_client_changeteam(id, team, oldteam) {
    if (!g_matchLive || g_matchEnded) return;
    if (team != 1 && team != 2) return;        // skip spectator/unassigned picks
    if (is_user_bot(id) || is_user_hltv(id)) return;
    task_restore_player_score(id);

    #if defined HAS_DODX
    // Re-align the observed counter with pdata after the restore attempt.
    // A successful restore re-baselines via dodx_set_user_deaths; a rejected
    // or absent save leaves mid-session skew in place (e.g. a connected player
    // re-picking teams), so realign here — pdata is the scoreboard truth, it
    // wins. (The dodx Disconnect reset IS reachable in extension mode post-2.7.20
    // via DODX_OnSV_DropClient, so cross-rejoin skew no longer compounds.)
    if (g_hasDodxStatsNatives) {
        new offsetDeaths = dodx_get_user_deaths(id);
        new observedDeaths = dodx_get_observed_deaths(id);
        // Plausibility clamp: a struct-shifted pdata read is garbage-valued;
        // refusing to sync it keeps the offset-validation gate able to
        // detect a wrong offset after an OS/dod-binary bump.
        if (observedDeaths != offsetDeaths && offsetDeaths >= 0 && offsetDeaths < 200) {
            dodx_set_user_deaths(id, offsetDeaths);
            new sid[44]; get_user_authid(id, sid, charsmax(sid));
            log_ktp("event=SCORE_PERSIST_OBSERVED_RESYNC sid=%s offset=%d observed=%d",
                    safe_sid(sid), offsetDeaths, observedDeaths);
        }
    }
    #endif
}

public fn_version_display(id) {
    // Safety check - player may have disconnected during delay
    if (!is_user_connected(id))
        return;

    // Version announcement
    client_print(id, print_chat, "%s version %s by %s", PLUGIN_NAME, PLUGIN_VERSION, PLUGIN_AUTHOR);
}

// ================= Counts & commands =================

// Which SIDE (1=Allies, 2=Axis) roster team 1 occupies right now — the single
// source of truth for roster<->side mapping. 1st half: Allies. 2nd half
// (incl. pending): Axis. OT: g_otTeam1StartsAs (swaps each round). Every
// attribution site (ready counts, half captains, roster writes) must key on
// this, not a hardcoded swap.
stock team1_current_side() {
    if (g_inOvertime) return g_otTeam1StartsAs;
    if (g_secondHalfPending || g_currentHalf == 2) return 2;
    return 1;
}

// Stable wire value for the side-map companion forward. Keep this independent
// from display labels ("KTP OT", etc.): telemetry consumers need a small,
// canonical key which cannot change when operator-facing wording does.
stock get_match_type_key(MatchType:matchType, out[], maxlen) {
    switch (matchType) {
        case MATCH_TYPE_COMPETITIVE: copy(out, maxlen, "competitive");
        case MATCH_TYPE_SCRIM:       copy(out, maxlen, "scrim");
        case MATCH_TYPE_12MAN:       copy(out, maxlen, "12man");
        case MATCH_TYPE_DRAFT:       copy(out, maxlen, "draft");
        case MATCH_TYPE_KTP_OT:      copy(out, maxlen, "ktpOT");
        case MATCH_TYPE_DRAFT_OT:    copy(out, maxlen, "draftOT");
        default:                     copy(out, maxlen, "unknown");
    }
}

// Publish the current engine-side -> stable match-team mapping. Slots are
// deliberately opaque: 1 is the team which began the match on Allies and 2 is
// the team which began on Axis. No player, captain, or mutable team-name data
// crosses this boundary. team1_current_side() is the shared source of truth:
// regulation H2 swaps it, while OT reads the side actually persisted for this
// round in g_otTeam1StartsAs rather than guessing from the half number.
stock emit_match_side_map(half) {
    new team1Side = team1_current_side();
    if (team1Side != 1 && team1Side != 2) {
        log_ktp("event=FWD_MATCH_SIDE_MAP_REFUSED match_id=%s map=%s half=%d reason=invalid_team1_side side=%d",
            g_matchId, g_currentMap, half, team1Side);
        return;
    }

    new alliesTeamSlot = (team1Side == 1) ? 1 : 2;
    new axisTeamSlot = (team1Side == 2) ? 1 : 2;
    new matchType[16];
    get_match_type_key(g_matchType, matchType, charsmax(matchType));

    new ret;
    ExecuteForward(g_fwdMatchSideMap, ret, g_matchId, g_currentMap, matchType,
        half, alliesTeamSlot, axisTeamSlot);
    log_ktp("event=FWD_MATCH_SIDE_MAP match_id=%s map=%s type=%s half=%d allies_slot=%d axis_slot=%d",
        g_matchId, g_currentMap, matchType, half, alliesTeamSlot, axisTeamSlot);
}

// The current period for admin-facing output — a bare "%d" prints an OT round
// as its raw code, right before an admin confirms a destructive command.
// `prefix` keeps the log token greppable ("live_h1" / "live_ot2").
stock format_current_half(out[], maxlen, const prefix[]) {
    if (g_currentHalf > OT_HALF_BASE) {
        return formatex(out, maxlen, "%sot%d", prefix, g_currentHalf - OT_HALF_BASE);
    }
    return formatex(out, maxlen, "%sh%d", prefix, g_currentHalf);
}

// Production matches deliberately ignore bots. A TEST-MODE .testmatch uses the
// same match state machine but treats its disposable-server bots as players.
stock get_match_participants(players[32], &num) {
#if defined KTP_TEST_MODE
    if (g_testMatchActive) {
        get_players(players, num, "h"); // connected humans + bots; exclude HLTV
        return;
    }
#endif
    get_players(players, num, "ch");   // production: connected humans only
}

stock get_ready_counts(&alliesPlayers, &axisPlayers, &alliesReady, &axisReady) {
    alliesPlayers = 0; axisPlayers = 0; alliesReady = 0; axisReady = 0;
    new ids[32], num; get_match_participants(ids, num);

    // During 2nd half pending, use roster-based team identity to handle players
    // who haven't switched to correct game team yet after map change
    // In 2nd half: Team 1 roster → Axis side, Team 2 roster → Allies side
    new bool:use2ndHalfRoster = g_secondHalfPending && (g_matchRosterTeam1Count > 0 || g_matchRosterTeam2Count > 0);

    for (new i = 0; i < num; i++) {
        new id = ids[i];
        new tid;

        if (use2ndHalfRoster) {
            // Map roster team identity to the current side via the shared helper
            // (g_secondHalfPending is true here, so it returns the swapped side).
            new rosterTeam = get_player_roster_team(id);
            new team1Side = team1_current_side();
            if (rosterTeam > 0 && !on_match_team(id)) {
                // Rostered but now spectating: on neither side.
                tid = 0;
            } else if (rosterTeam == 1) {
                tid = team1Side;
            } else if (rosterTeam == 2) {
                tid = (team1Side == 1) ? 2 : 1;
            } else {
                // Not in roster - use current game team (new player joining)
                tid = get_user_team_id(id);
            }
        } else {
            tid = get_user_team_id(id);
        }

        switch (tid) {
            case 1: {
                alliesPlayers++;
                if (g_ready[id]) alliesReady++;
            }
            case 2: {
                axisPlayers++;
                if (g_ready[id]) axisReady++;
            }
        }
    }
}

// Build the current unready-name lists into g_unreadyAllies/g_unreadyAxis with
// LIVE names (so a mid-pending rename shows correctly), returning per-side counts.
// Shared by the 30s unready chat reminder and the pending HUD's "Waiting on" line
// so the two always agree. Raw game team (get_user_team_id), matching the reminder.
stock build_unready_names(&alliesCount, &axisCount) {
    g_unreadyAllies[0] = EOS;
    g_unreadyAxis[0] = EOS;
    new alliesIdx = 0, axisIdx = 0;
    alliesCount = 0; axisCount = 0;

    new ids[32], num;
    get_match_participants(ids, num);
    for (new i = 0; i < num; i++) {
        new player = ids[i];
        new tid = get_user_team_id(player);
        if ((tid == 1 || tid == 2) && !g_ready[player]) {
            new name[32];
            get_user_name(player, name, charsmax(name));
            if (tid == 1) {
                if (alliesIdx > 0) alliesIdx += formatex(g_unreadyAllies[alliesIdx], charsmax(g_unreadyAllies) - alliesIdx, ", ");
                alliesIdx += formatex(g_unreadyAllies[alliesIdx], charsmax(g_unreadyAllies) - alliesIdx, "%s", name);
                alliesCount++;
            } else {
                if (axisIdx > 0) axisIdx += formatex(g_unreadyAxis[axisIdx], charsmax(g_unreadyAxis) - axisIdx, ", ");
                axisIdx += formatex(g_unreadyAxis[axisIdx], charsmax(g_unreadyAxis) - axisIdx, "%s", name);
                axisCount++;
            }
        }
    }
}

// Compose the pending-HUD "Waiting on" line (with a leading ^n) from the current
// unready lists, or empty when everyone is ready. Shares build_unready_names so it
// always matches the 30s chat reminder.
stock format_waiting_line(out[], maxlen) {
    out[0] = EOS;
    new uAllies, uAxis;
    build_unready_names(uAllies, uAxis);
    if (uAllies && uAxis)
        formatex(out, maxlen, "^nWaiting on: Allies %s | Axis %s", g_unreadyAllies, g_unreadyAxis);
    else if (uAllies)
        formatex(out, maxlen, "^nWaiting on Allies: %s", g_unreadyAllies);
    else if (uAxis)
        formatex(out, maxlen, "^nWaiting on Axis: %s", g_unreadyAxis);
}

// Returns the number of players required per team to start match
// - Override mode: 1 player (debug)
// - KTP/KTP OT: 6 players
// - All others (scrim, 12man, draft, draft OT): 5 players
//   12man at 5/team is DELIBERATE (operator-confirmed 2026-07): it shares the
//   scrim bucket by design so a 12man can go live one short per side. Do not
//   "fix" to 6 without an operator decision.
stock get_required_ready_count() {
    if (g_readyOverride)
        return 1;

#if defined KTP_TEST_MODE
    // Test-mode: cvar-bypass so a single fake client per team can drive
    // match-start without spawning 12 bots. Cvar default is 0 (no bypass);
    // integration tests set ktp_test_skip_ready_count 1 before driving the
    // .ready chat injection.
    if (get_pcvar_num(g_cvarTestSkipReadyCount))
        return 1;
#endif

    switch (g_matchType) {
        case MATCH_TYPE_COMPETITIVE, MATCH_TYPE_KTP_OT:
            return 6;
    }
    return 5;  // Default for scrim, 12man, draft, draft OT
}

// ========== MAINTENANCE COMMANDS ==========

// ===== Toggle helpers =====
stock handle_countdown_cancel(id) {
    new tid = get_user_team_id(id);
    if (tid != g_pauseOwnerTeam) {
        client_print(id, print_chat, "[KTP] Only the pause-owning team can cancel the unpause countdown.");
        return PLUGIN_HANDLED;
    }
    remove_task(g_taskCountdownId);
    g_countdownActive = false;

    new name[32], sid[44], ip[32], team[16], map[32];
    get_full_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team), map, charsmax(map));
    log_ktp("event=UNPAUSE_CANCEL player='%s' steamid=%s ip=%s team=%s map=%s", name, safe_sid(sid), ip[0]?ip:"NA", team, map);
    announce_all("Unpause countdown cancelled by %s. Staying paused.", name);

    // Reset the request flags; the pause HUD keeps running
    g_unpauseRequested = false;
    g_unpauseConfirmedOther = false;
    g_autoConfirmLeft = 0;
    remove_task(g_taskAutoConfirmId);

    return PLUGIN_HANDLED;
}

stock handle_pause_request(id, const name[], const sid[], const ip[], const team[], const map[], teamId) {
    // Tactical pauses are currently disabled - only tech pauses (.tech) allowed
    // To re-enable tactical pauses, restore the logic from git history
    #pragma unused ip, team, map, teamId
    client_print(id, print_chat, "[KTP] Tactical pauses are disabled. Use .tech for technical issues.");
    log_ktp("event=TACTICAL_PAUSE_DENIED player='%s' steamid=%s reason=disabled", name, safe_sid(sid));
    return PLUGIN_HANDLED;
}

stock handle_resume_request(id, const name[], const sid[], const team[], teamId) {
    // Spectators cannot request unpause — except an RCON admin during a NON-live
    // pause. LAN admins commonly sit in spec, and the non-live branch below is the
    // only player-accessible exit from a LAN-mode pause (expiry is off there).
    // Admins are deliberately still barred from the LIVE path: it assigns
    // g_pauseOwnerTeam = teamId and then indexes g_techBudget[] by it, so a
    // spectator's 0 would set a bogus owner and deduct against slot 0.
    new bool:nonLivePause = (g_matchPending || g_preStartPending);
    if (teamId != 1 && teamId != 2
        && !(nonLivePause && (get_user_flags(id) & ADMIN_RCON))) {
        client_print(id, print_chat, "[KTP] You must be on a team to request unpause.");
        return PLUGIN_HANDLED;
    }

    // Non-live pause (pending / pre-start): unpause directly. There is no live
    // match to protect with the two-team ceremony, and in LAN mode expiry is
    // off — without this a pre-start pause would have no player-accessible
    // exit (.go is also refused pre-start). Non-live tech time is never
    // charged, so no deduction here.
    if (nonLivePause) {
        if (g_isPaused) {
            // Owner-locked (operator decision): only the pause-owning team may
            // end it — otherwise either team could cut the other's tech fix
            // short. No-owner pauses (admin ktp_pause) and RCON admins pass.
            // teamId != 0 keeps "is the owner" from matching a spectator's 0.
            if ((teamId == g_pauseOwnerTeam && teamId != 0) || g_pauseOwnerTeam == 0 || (get_user_flags(id) & ADMIN_RCON)) {
                log_ktp("event=NONLIVE_RESUME by='%s' steamid=%s team=%d owner=%d prestart=%d pending=%d",
                        name, safe_sid(sid), teamId, g_pauseOwnerTeam, g_preStartPending ? 1 : 0, g_matchPending ? 1 : 0);
                announce_all("%s resumed the game.", name);
                ktp_unpause_now("non_live_resume");
                clear_pause_session_state();
                return PLUGIN_HANDLED;
            }
            new ownerTeamName[32];
            team_name_from_id(g_pauseOwnerTeam, ownerTeamName, charsmax(ownerTeamName));
            client_print(id, print_chat, "[KTP] Only the pause-owning team (%s) may .resume this pause.", ownerTeamName);
            log_ktp("event=NONLIVE_RESUME_DENIED by='%s' steamid=%s team=%d owner=%d",
                    name, safe_sid(sid), teamId, g_pauseOwnerTeam);
            return PLUGIN_HANDLED;
        }
        client_print(id, print_chat, "[KTP] Match is pending. Use .rdy; server will resume automatically.");
        return PLUGIN_HANDLED;
    }

    if (g_pauseOwnerTeam == 0 && g_matchLive) {
        // Edge: somehow no owner recorded; recover by assigning on first /resume attempt
        g_pauseOwnerTeam = teamId;
    }

    if (g_matchLive) {
        if (teamId != g_pauseOwnerTeam) {
            client_print(id, print_chat, "[KTP] Only the pause-owning team may .resume. Other team should .go.");
            return PLUGIN_HANDLED;
        }
    }

    // Owner requests unpause (store both name and ID for dynamic lookup)
    g_unpauseRequested = true;
    copy(g_lastUnpauseBy, charsmax(g_lastUnpauseBy), name);

    // If this is a tech pause, freeze the budget now (stop deducting time)
    // The frozen timestamp is still set in LAN mode — it stops the HUD clock and
    // keeps the countdown-finish path from running its own deduction later.
    if (g_isTechPause && g_techPauseStartTime > 0 && g_techPauseFrozenTime == 0) {
        g_techPauseFrozenTime = get_systime();
        new elapsed = g_techPauseFrozenTime - g_techPauseStartTime;
        if (is_lan_mode()) {
            log_ktp("event=TECH_BUDGET_FREEZE_SKIPPED reason=lan_mode team=%d elapsed=%d budget=%d",
                    g_pauseOwnerTeam, elapsed, g_techBudget[g_pauseOwnerTeam]);
        } else if (elapsed > 0 && elapsed < 3600) {  // sanity check
            new budgetBefore = g_techBudget[g_pauseOwnerTeam];
            g_techBudget[g_pauseOwnerTeam] -= elapsed;
            if (g_techBudget[g_pauseOwnerTeam] < 0) g_techBudget[g_pauseOwnerTeam] = 0;
            log_ktp("event=TECH_BUDGET_FROZEN team=%d elapsed=%d budget_before=%d budget_after=%d",
                    g_pauseOwnerTeam, elapsed, budgetBefore, g_techBudget[g_pauseOwnerTeam]);

            // Sync OT tech budget so it persists across OT rounds
            if (g_inOvertime) {
                g_otTechBudget[g_pauseOwnerTeam] = g_techBudget[g_pauseOwnerTeam];
            }

            // Persist unconditionally — see countdown-finished branch above for rationale.
            save_state_to_localinfo();

            new buf[16];
            fmt_seconds(g_techBudget[g_pauseOwnerTeam], buf, charsmax(buf));
            announce_all("Tech pause time used: %d seconds. %s has %s remaining.", elapsed, team, buf);
        }
    }

    log_ktp("event=UNPAUSE_REQUEST_OWNER team=%d by='%s' steamid=%s", g_pauseOwnerTeam, name, safe_sid(sid));

    // Get other team name for announcement
    new otherTeam = (g_pauseOwnerTeam == 1) ? 2 : 1;
    new otherTeamName[32];
    team_name_from_id(otherTeam, otherTeamName, charsmax(otherTeamName));

    announce_all("%s requested unpause.", team);
    announce_all("%s has 60 seconds to .go or game will auto-resume.", otherTeamName);

    // If the other team has pre-confirmed (rare), start the countdown now
    if (g_unpauseConfirmedOther) {
        remove_task(g_taskAutoConfirmId);
        start_unpause_countdown(g_lastUnpauseBy);
    } else {
        // Reminder for other team handled by OnPausedHUDUpdate real-time check

        // Start auto-confirmunpause timer
        // Note: set_task doesn't run during pause, so OnPausedHUDUpdate handles the countdown
        g_autoConfirmLeft = AUTO_CONFIRM_SECS;
    }

    return PLUGIN_HANDLED;
}

// ========== PAUSE CHAT RELAY ==========
// During pause, normal chat broadcast is blocked by the engine.
// This relays chat via client_print which bypasses the block (same mechanism as HUD).
// Called from cmd_say_hook / cmd_say_team_hook — not registered standalone.

stock relay_pause_chat(id, bool:teamOnly) {
    // Only relay during pause
    if (!g_isPaused)
        return PLUGIN_CONTINUE;

    // Get the message
    new msg[192];
    read_args(msg, charsmax(msg));
    remove_quotes(msg);

    // Skip empty messages
    if (!msg[0])
        return PLUGIN_CONTINUE;

    // Skip commands (let specific handlers process them)
    if (msg[0] == '.' || msg[0] == '/')
        return PLUGIN_CONTINUE;

    // Get player info
    new name[32];
    get_user_name(id, name, charsmax(name));
    new playerTeam = get_user_team(id);

    // Relay to appropriate players
    if (teamOnly) {
        // Team chat - only to same team
        new players[32], num;
        get_players(players, num, "ch");  // connected, not HLTV
        for (new i = 0; i < num; i++) {
            new target = players[i];
            if (get_user_team(target) == playerTeam) {
                client_print(target, print_chat, "(TEAM) %s: %s", name, msg);
            }
        }
    } else {
        // All chat - to everyone
        client_print(0, print_chat, "%s: %s", name, msg);
    }

    // Block original say (which would fail anyway during pause)
    return PLUGIN_HANDLED;
}

// ========== PAUSE/RESUME COMMANDS ==========

// ===== Chat pause/resume with ownership & confirm =====
public cmd_chat_toggle(id) {
    // If a countdown is active, cancel it
    if (g_countdownActive) {
        return handle_countdown_cancel(id);
    }

    // Get player identity and team info
    new name[32], sid[44], ip[32], team[16], map[32];
    get_full_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team), map, charsmax(map));
    new tid = get_user_team_id(id);

    // Route to appropriate handler based on pause state
    if (!g_isPaused) {
        return handle_pause_request(id, name, sid, ip, team, map, tid);
    } else {
        return handle_resume_request(id, name, sid, team, tid);
    }
}

public cmd_chat_resume(id) {
    // Nothing here to unpause: .resume then claims a 2nd half moved from another server.
    if (!g_isPaused && !g_countdownActive && !g_prePauseCountdown && handoff_takes_resume())
        return cmd_handoff_resume(id);

    // Shorthand for owner to request unpause (same checks as above branch)
    return cmd_chat_toggle(id);
}

// Other team confirmation to unpause
public cmd_confirm_unpause(id) {
    if (!g_isPaused || g_matchPending || g_preStartPending) {
        client_print(id, print_chat, "[KTP] No paused live match requiring confirmation.");
        return PLUGIN_HANDLED;
    }
    if (!g_matchLive) {
        client_print(id, print_chat, "[KTP] Not live yet — no confirmation needed.");
        return PLUGIN_HANDLED;
    }

    new tid = get_user_team_id(id);
    if (tid != 1 && tid != 2) { client_print(id, print_chat, "[KTP] Spectators can't confirm unpause."); return PLUGIN_HANDLED; }

    if (g_pauseOwnerTeam == 0) { client_print(id, print_chat, "[KTP] No pause owner registered."); return PLUGIN_HANDLED; }
    if (tid == g_pauseOwnerTeam) { client_print(id, print_chat, "[KTP] Your team owns this pause; use .resume."); return PLUGIN_HANDLED; }

    new name[32], sid[44], ip[32], team[16];
    get_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team));

    g_unpauseConfirmedOther = true;
    log_ktp("event=UNPAUSE_CONFIRM_OTHER team=%d by='%s' steamid=%s", tid, name, safe_sid(sid));
    announce_all("%s confirmed unpause.", team);

    // Cancel auto-confirmunpause timer (they confirmed manually)
    remove_task(g_taskAutoConfirmId);
    g_autoConfirmLeft = 0;

    // If the owner already requested, we can start the countdown
    if (g_unpauseRequested) {
        start_unpause_countdown(g_lastUnpauseBy[0] ? g_lastUnpauseBy : team);
    } else {
        client_print(id, print_chat, "[KTP] Waiting for the pause-owning team to .resume.");
        // Reminder for owner team handled by OnPausedHUDUpdate real-time check
    }
    return PLUGIN_HANDLED;
}

// ===== Pause Extension Command =====
public cmd_extend_pause(id) {
    if (!is_user_connected(id)) {
        return PLUGIN_HANDLED;
    }

    if (!g_isPaused) {
        client_print(id, print_chat, "[KTP] No active pause to extend.");
        return PLUGIN_HANDLED;
    }

    // Only the pause-owning team can extend
    new tid = get_user_team_id(id);
    if (g_pauseOwnerTeam != 0 && tid != g_pauseOwnerTeam) {
        new teamName[16];
        team_name_from_id(g_pauseOwnerTeam, teamName, charsmax(teamName));
        client_print(id, print_chat, "[KTP] Only %s (pause owner) can extend this pause.", teamName);
        return PLUGIN_HANDLED;
    }

    new maxExt = g_pauseMaxExtensions;

    if (g_pauseExtensions >= maxExt) {
        client_print(id, print_chat, "[KTP] Maximum extensions (%d) already used.", maxExt);
        return PLUGIN_HANDLED;
    }

    new name[32];
    get_user_name(id, name, charsmax(name));

    new extSec = g_pauseExtensionSec;
    if (extSec <= 0) extSec = 120;
    g_pauseExtensions++;

    new buf[16];
    fmt_seconds(extSec, buf, charsmax(buf));
    announce_all("%s extended the pause by %s (%d/%d extensions used).",
        name, buf, g_pauseExtensions, maxExt);
    log_ktp("event=PAUSE_EXTENDED player='%s' extension=%d/%d seconds=%d",
        name, g_pauseExtensions, maxExt, extSec);
    log_amx("KTP: Pause extended by %s - Added %d seconds (%d/%d extensions)", name, extSec, g_pauseExtensions, maxExt);

    return PLUGIN_HANDLED;
}

// ========== OVERTIME BREAK COMMANDS ==========

// The break subsystem never had a start path: votes were collected and a break
// announced, but nothing ever armed it. Both commands stay registered so the
// text does not leak into public chat as a say.
public cmd_ot_break_unsupported(id) {
    if (!is_user_connected(id)) return PLUGIN_HANDLED;

    client_print(id, print_chat, "[KTP] OT breaks are not supported. Ready up when both teams are set.");

    return PLUGIN_HANDLED;
}

// ===== Cancel Disconnect Auto-Pause Command =====
public cmd_cancel_disconnect_pause(id) {
    if (!is_user_connected(id)) {
        return PLUGIN_HANDLED;
    }

    // Check if disconnect countdown is active
    if (g_disconnectCountdown <= 0) {
        client_print(id, print_chat, "[KTP] No disconnect auto-pause countdown active.");
        return PLUGIN_HANDLED;
    }

    new tid = get_user_team_id(id);
    if (tid != 1 && tid != 2) {
        client_print(id, print_chat, "[KTP] Spectators cannot cancel auto-pause.");
        return PLUGIN_HANDLED;
    }

    // Only the team that had the disconnect can cancel
    new teamName[16];
    team_name_from_id(g_disconnectedPlayerTeam, teamName, charsmax(teamName));

    if (tid != g_disconnectedPlayerTeam) {
        client_print(id, print_chat, "[KTP] Only %s can cancel this auto-pause.", teamName);
        return PLUGIN_HANDLED;
    }

    // Cancel the countdown
    remove_task(g_taskDisconnectCountdownId);
    g_disconnectCountdown = 0;
    g_disconnectedPlayerName[0] = EOS;
    g_disconnectedPlayerTeam = 0;
    g_disconnectedPlayerSteamId[0] = EOS;

    new name[32];
    get_user_name(id, name, charsmax(name));

    announce_all("Disconnect auto-pause cancelled by %s (%s)", name, teamName);
    log_ktp("event=DISCONNECT_PAUSE_CANCELLED player='%s' team=%s", name, teamName);
    log_amx("KTP: Disconnect auto-pause cancelled by %s (%s)", name, teamName);

    return PLUGIN_HANDLED;
}

// ===== Technical Pause Command =====
public cmd_tech_pause(id) {
    // Live match OR a non-live match window (pre-start confirm, ready-up pending —
    // which includes the post-map-change halftime gap and OT pending, since the
    // restore path re-enters g_matchPending). With no match context at all,
    // keep refusing.
    if (!g_matchLive && !g_matchPending && !g_preStartPending) {
        client_print(id, print_chat, "[KTP] Technical pauses require an active match (live or waiting for players).");
        return PLUGIN_HANDLED;
    }

    // A failed ReHLDS handshake leaves ReAPI loaded with its pause native stubbed,
    // so a .tech would count down and then not freeze anything.
    if (!is_rehlds()) {
        log_ktp("event=TECH_PAUSE_REFUSED reason=rehlds_api_unavailable map=%s", g_currentMap);
        client_print(id, print_chat, "[KTP] Tech pause unavailable on this server, contact an admin.");
        return PLUGIN_HANDLED;
    }

    // Half-end intermission: g_matchLive is still true there (the H1-end path
    // never clears it), so the gate above does NOT cover it. Pausing would
    // fight the queued changelevel and the halftime watchdog — refuse. The
    // g_matchLive term keeps this correct even if the intermission flag ever
    // goes stale again: the window needing protection is the live one.
    if (g_matchLive && is_in_intermission()) {
        client_print(id, print_chat, "[KTP] Half/map change in progress - pause after the next map loads.");
        return PLUGIN_HANDLED;
    }

    if (g_isPaused) {
        client_print(id, print_chat, "[KTP] Match is already paused. Use .resume to unpause.");
        return PLUGIN_HANDLED;
    }

    // A second .tech during the pre-pause countdown would overwrite
    // g_pauseOwnerTeam/duration/start-time before trigger_pause_countdown's
    // own re-entry check runs — flipping the pause's ownership and budget
    // charge to the second caller's team.
    if (g_prePauseCountdown) {
        client_print(id, print_chat, "[KTP] A pause countdown is already in progress.");
        return PLUGIN_HANDLED;
    }

    new tid = get_user_team_id(id);
    if (tid != 1 && tid != 2) {
        client_print(id, print_chat, "[KTP] Spectators cannot call technical pauses.");
        return PLUGIN_HANDLED;
    }

    // Pre-match window: budgets aren't seeded until H1 go-live, so a .tech during
    // pre-start/1st-half pending would always hit the budget gate. Seed both teams
    // here; H1 go-live re-seeds to full, so pre-match tech time is deliberately free.
    // !g_secondHalfPending excludes the h2/OT continuation windows — OT pending
    // also has g_currentHalf == 0, and re-seeding there would refill a genuinely
    // consumed OT budget (a consumed budget must never be refilled).
    if (!g_matchLive && !g_secondHalfPending && g_currentHalf == 0
        && g_techBudget[1] == 0 && g_techBudget[2] == 0) {
        g_techBudget[1] = g_techBudgetSecs;
        g_techBudget[2] = g_techBudgetSecs;
        log_ktp("event=TECH_BUDGET_PREMATCH_SEED secs=%d", g_techBudgetSecs);
    }

    // Check if team has tech budget remaining (LAN mode: budget never gates)
    if (g_techBudget[tid] <= 0 && !is_lan_mode()) {
        client_print(id, print_chat, "[KTP] Your team has no technical pause budget remaining.");
        log_ktp("event=TECH_PAUSE_DENY_BUDGET team=%d budget=%d", tid, g_techBudget[tid]);
        return PLUGIN_HANDLED;
    }

    // Cancel any active auto-DC countdown (manual .tech supersedes auto-pause)
    if (g_disconnectCountdown > 0) {
        remove_task(g_taskDisconnectCountdownId);
        log_ktp("event=AUTO_DC_CANCELLED_BY_TECH prev_countdown=%d dc_player='%s'",
                g_disconnectCountdown, g_disconnectedPlayerName);
        g_disconnectCountdown = 0;
        g_disconnectedPlayerName[0] = EOS;
        g_disconnectedPlayerTeam = 0;
        g_disconnectedPlayerSteamId[0] = EOS;
        announce_all("Auto-DC countdown cancelled - manual .tech pause triggered.");
    }

    new name[32], sid[44], ip[32], team[16], map[32];
    get_full_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team), map, charsmax(map));

    // Set up tech pause state
    g_pauseOwnerTeam = tid;
    g_unpauseRequested = false;
    g_unpauseConfirmedOther = false;
    g_isTechPause = true;

    // Set pause duration to remaining tech budget (not fixed 5 minutes)
    g_pauseDurationSec = g_techBudget[tid];
    if (is_lan_mode() && g_pauseDurationSec <= 0) {
        // LAN mode ignores expiry, so duration is display/fallback-only here —
        // but a zero would trip the execute_pause broken-gate tripwire.
        g_pauseDurationSec = 300;
    }

    // Record pause start time (wall clock) for budget tracking.
    //
    // INTENTIONAL: clock starts NOW, BEFORE the 5-second pre-pause countdown
    // (ktp_prepause_seconds, default 5) actually freezes the server. This means
    // those 5 seconds are charged to the team's tech budget — the pre-pause is
    // part of the "cost" of choosing to pause.
    //
    // Compare with disconnect_countdown_tick: auto-DC pauses set
    // g_techPauseStartTime AFTER the 30s grace window, so the disconnected
    // team's budget is NOT charged for the grace period. That asymmetry is by
    // design — `.tech` is a deliberate team-initiated action, auto-DC is
    // punishment-free since the team didn't choose to pause.
    g_techPauseStartTime = get_systime();
    g_techPauseFrozenTime = 0;  // stale frozen stamp from a leaked prior session must not survive

    log_ktp("event=TECH_PAUSE player='%s' steamid=%s ip=%s team=%s map=%s budget_remaining=%d",
            name, safe_sid(sid), ip[0]?ip:"NA", team, map, g_techBudget[tid]);

    // Trigger pre-pause countdown with new system (non-live windows use the
    // pre-match countdown cvar, same auto-detect as cmd_rcon_pause)
    trigger_pause_countdown(name, "tech_pause", !g_matchLive, id);

    return PLUGIN_HANDLED;
}

// ========== TEAM NAME COMMANDS ==========

public cmd_setteamallies(id) {
    return cmd_setteam(id, 1, "Allies", ".setallies");
}

public cmd_setteamaxis(id) {
    return cmd_setteam(id, 2, "Axis", ".setaxis");
}

stock cmd_setteam(id, teamId, const teamLabel[], const usage[]) {
    // Only allow custom team names for /ktp and /draft matches (during pre-start or pending phase)
    if ((!g_matchPending && !g_preStartPending) || (g_matchType != MATCH_TYPE_COMPETITIVE && g_matchType != MATCH_TYPE_DRAFT)) {
        client_print(id, print_chat, "[KTP] Custom team names only available for .ktp and .draft matches.");
        return PLUGIN_HANDLED;
    }

    if (g_matchLive) {
        client_print(id, print_chat, "[KTP] Cannot change team names during live match.");
        return PLUGIN_HANDLED;
    }

    // After halftime the sides no longer match team identity, so the names are fixed.
    if (g_secondHalfPending || g_inOvertime) {
        client_print(id, print_chat, "[KTP] Team names can only be changed before the 1st half.");
        return PLUGIN_HANDLED;
    }

    if (get_user_team_id(id) != teamId && !(get_user_flags(id) & ADMIN_RCON)) {
        client_print(id, print_chat, "[KTP] Only a player on %s or an admin can rename that team.", teamLabel);
        return PLUGIN_HANDLED;
    }

    new args[64], teamname[64];
    read_args(args, charsmax(args));
    remove_quotes(args);
    trim(args);

    // Parse out team name - skip the command prefix
    if (args[0] == '/' || args[0] == '.') {
        new pos = contain(args, " ");
        if (pos != -1) {
            copy(teamname, charsmax(teamname), args[pos + 1]);
            trim(teamname);
        } else {
            teamname[0] = EOS;
        }
    } else {
        copy(teamname, charsmax(teamname), args);
    }

    if (strlen(teamname) < 1) {
        client_print(id, print_chat, "[KTP] Usage: %s <team name>", usage);
        return PLUGIN_HANDLED;
    }

    // Validate length (max 24 chars to fit in displays)
    if (strlen(teamname) > 24) {
        client_print(id, print_chat, "[KTP] Team name too long (max 24 characters).");
        return PLUGIN_HANDLED;
    }

    new name[32];
    get_user_name(id, name, charsmax(name));

    if (!set_team_name(teamId, teamname)) {
        client_print(id, print_chat, "[KTP] That team name has no usable characters. Try another.");
        return PLUGIN_HANDLED;
    }

    // Report what was STORED, not what was typed. Sanitizing strips characters
    // the localinfo write rejects, so echoing the raw input would recreate the
    // same announced-vs-actual divergence the sanitize exists to prevent.
    log_ktp("event=TEAM_NAME_SET team=%d name='%s' by='%s'", teamId, g_teamName[teamId], name);
    announce_all("%s set %s team name to: %s", name, teamLabel, g_teamName[teamId]);

    return PLUGIN_HANDLED;
}

public cmd_teamnames(id) {
    client_print(id, print_chat, "[KTP] Team Names - Allies: %s | Axis: %s", g_teamName[1], g_teamName[2]);
    return PLUGIN_HANDLED;
}

public cmd_resetteamnames(id) {
    if (g_matchLive) {
        client_print(id, print_chat, "[KTP] Cannot reset team names during live match.");
        return PLUGIN_HANDLED;
    }

    // Same gates as a rename: after halftime the names are fixed to team identity.
    if (g_secondHalfPending || g_inOvertime) {
        client_print(id, print_chat, "[KTP] Team names can only be changed before the 1st half.");
        return PLUGIN_HANDLED;
    }

    new team = get_user_team_id(id);
    if (team != 1 && team != 2 && !(get_user_flags(id) & ADMIN_RCON)) {
        client_print(id, print_chat, "[KTP] Only a player on a team or an admin can reset the team names.");
        return PLUGIN_HANDLED;
    }

    new name[32];
    get_user_name(id, name, charsmax(name));

    reset_team_names();
    log_ktp("event=TEAM_NAME_RESET by='%s'", name);
    announce_all("%s reset team names to defaults (Allies/Axis).", name);

    return PLUGIN_HANDLED;
}

// ========== SCORE COMMAND ==========

// Go-live restores grand totals to the scoreboard and records them as the base,
// so the live round is the delta from that base, mapped from side to team.
stock ot_live_round_score(team) {
    new side = (team == 1) ? g_otTeam1StartsAs : ((g_otTeam1StartsAs == 1) ? 2 : 1);
    new score = g_matchScore[side] - g_otScoreBase[side];
    return (score < 0) ? 0 : score;
}

stock ot_prior_rounds_score(team) {
    new total = 0;
    for (new r = 1; r < g_otRound && r <= MAX_OT_ROUNDS; r++) {
        total += g_otScores[r][team];
    }
    return total;
}

public cmd_score(id) {
    if (!g_matchLive) {
        client_print(id, print_chat, "[KTP] No live match. Score tracking starts when match goes LIVE.");
        return PLUGIN_HANDLED;
    }

    // Get fresh scores from dodx
    update_match_scores_from_dodx();

    if (g_inOvertime) {
        new team1Score = ot_live_round_score(1);
        new team2Score = ot_live_round_score(2);
        new team1Grand = g_regulationScore[1] + ot_prior_rounds_score(1) + team1Score;
        new team2Grand = g_regulationScore[2] + ot_prior_rounds_score(2) + team2Score;
        announce_all("Match Score: %s %d - %d %s (Reg: %d-%d | OT Rd %d: %d-%d)",
            g_team1Name, team1Grand, team2Grand, g_team2Name,
            g_regulationScore[1], g_regulationScore[2],
            g_otRound, team1Score, team2Score);
    } else if (g_currentHalf == 1) {
        // 1st half: scores are directly by current side (no swap yet)
        announce_all("Match Score (1st half): %s %d - %d %s",
            g_team1Name, g_matchScore[1], g_matchScore[2], g_team2Name);
    } else if (g_currentHalf == 2) {
        // 2nd half: teams have swapped sides
        // DODX now includes restored 1st half scores (we broadcast them at 2nd half start)
        // Team 1 was Allies (1st half), now Axis (2nd half)
        // Team 2 was Axis (1st half), now Allies (2nd half)
        // We restored: Allies = g_firstHalfScore[2], Axis = g_firstHalfScore[1]
        // So: Team1's 2nd half = current Axis - restored Axis = g_matchScore[2] - g_firstHalfScore[1]
        //     Team2's 2nd half = current Allies - restored Allies = g_matchScore[1] - g_firstHalfScore[2]
        new team1SecondHalf = g_matchScore[2] - g_firstHalfScore[1];
        new team2SecondHalf = g_matchScore[1] - g_firstHalfScore[2];

        // Total = current DODX scores (already cumulative after restoration)
        // Team1 is now Axis, Team2 is now Allies
        new team1Total = g_matchScore[2];
        new team2Total = g_matchScore[1];

        announce_all("Match Score: %s %d - %d %s (1st: %d-%d | 2nd: %d-%d)",
            g_team1Name, team1Total, team2Total, g_team2Name,
            g_firstHalfScore[1], g_firstHalfScore[2],
            team1SecondHalf, team2SecondHalf);
    } else {
        announce_all("Match Score: %s %d - %d %s",
            g_team1Name, g_matchScore[1], g_matchScore[2], g_team2Name);
    }
    return PLUGIN_HANDLED;
}

// ========== COMMANDS HELP ==========
public cmd_commands(id) {
    client_print(id, print_chat, "[KTP] Command list printed to console.");

    client_print(id, print_console, "");
    client_print(id, print_console, "========================================");
    client_print(id, print_console, "       KTP Match Handler Commands");
    client_print(id, print_console, "========================================");

    // Match Setup (Captain commands)
    client_print(id, print_console, "");
    client_print(id, print_console, "--- Match Setup (Captains) ---");
    client_print(id, print_console, "  .ktp <password>  - Start competitive match (requires password)");
    client_print(id, print_console, "  .ktpOT <pass>    - Start KTP overtime round (requires password)");
    client_print(id, print_console, "  .draft           - Start draft/pickup match");
    client_print(id, print_console, "  .draftOT         - Start draft overtime round");
    client_print(id, print_console, "  .scrim           - Start scrim match");
    client_print(id, print_console, "  .12man           - Start 12-man match");
    client_print(id, print_console, "  .confirm         - Confirm match start (pre-start phase)");
    client_print(id, print_console, "  .notconfirm      - Revoke confirmation");
    client_print(id, print_console, "  .cancel          - Cancel pending match");

    // Ready System
    client_print(id, print_console, "");
    client_print(id, print_console, "--- Ready System ---");
    client_print(id, print_console, "  .ready / .rdy    - Mark yourself as ready");
    client_print(id, print_console, "  .notready        - Mark yourself as not ready");

    // Pause System
    client_print(id, print_console, "");
    client_print(id, print_console, "--- Pause System ---");
    client_print(id, print_console, "  .pause / .tac    - Request tactical pause (DISABLED)");
    client_print(id, print_console, "  .tech            - Request technical pause");
    client_print(id, print_console, "  .resume          - Request unpause (pause owner)");
    client_print(id, print_console, "  .go              - Confirm unpause (other team)");
    client_print(id, print_console, "  .extend / .ext   - Extend current pause");
    client_print(id, print_console, "  .nodc / .stopdc  - Cancel disconnect auto-pause");

    // Team Names
    client_print(id, print_console, "");
    client_print(id, print_console, "--- Team Names ---");
    client_print(id, print_console, "  .setallies <name> - Set Allies team name");
    client_print(id, print_console, "  .setaxis <name>   - Set Axis team name");
    client_print(id, print_console, "  .names            - Display current team names");
    client_print(id, print_console, "  .resetnames       - Reset team names to default");

    // Status & Info
    client_print(id, print_console, "");
    client_print(id, print_console, "--- Status & Info ---");
    client_print(id, print_console, "  .status          - Show match status");
    client_print(id, print_console, "  .prestatus       - Show pre-start status");
    client_print(id, print_console, "  .whoneedsready   - Show unready players");
    client_print(id, print_console, "  .score           - Show current match score");
    client_print(id, print_console, "  .cfg             - Show match configuration");
    client_print(id, print_console, "  .commands / .cmds - Show this command list");

    // Admin Commands (RCON flag)
    client_print(id, print_console, "");
    client_print(id, print_console, "--- Admin Commands (RCON flag) ---");
    client_print(id, print_console, "  .forcereset      - Force reset all match state (requires confirmation)");
    client_print(id, print_console, "  .restarthalf / .h2restart - Restart 2nd half to 0-0 (requires confirmation)");
    client_print(id, print_console, "  .setstate <half> <allies> <axis> <h1t1> <h1t2> - Set match state directly (requires confirmation)");
    client_print(id, print_console, "  .changemap       - Map selection menu, no match active (KTPAdminAudit)");
    client_print(id, print_console, "  .hltvrestart     - Restart paired HLTV instance");

    // Other KTP Plugin Commands
    client_print(id, print_console, "");
    client_print(id, print_console, "--- Other KTP Plugin Commands ---");
    client_print(id, print_console, "  .practice / .prac      - Enter practice mode (KTPPracticeMode)");
    client_print(id, print_console, "  .endpractice / .endprac - Exit practice mode");
    client_print(id, print_console, "  .noclip / .nc          - Toggle noclip (practice mode only)");
    client_print(id, print_console, "  .grenade / .nade       - Spawn a grenade (practice mode only)");
    client_print(id, print_console, "  .kick            - Admin kick menu (KTPAdminAudit)");
    client_print(id, print_console, "  .ban             - Admin ban menu (KTPAdminAudit)");
    client_print(id, print_console, "  .restart         - Server restart (KTPAdminAudit)");
    client_print(id, print_console, "  .quit            - Server shutdown (KTPAdminAudit)");

    client_print(id, print_console, "");
    client_print(id, print_console, "========================================");
    client_print(id, print_console, "");

    return PLUGIN_HANDLED;
}


// ========== MATCH START (PRE-START) COMMANDS ==========

// Hook for say commands with arguments (register_clcmd("say /cmd") only matches exact "/cmd", not "/cmd arg")
// Also handles pause chat relay — must be in same handler because KTPAMXX dedup
// prevents the same plugin from registering two handlers for the same command string.
//
// say and say_team share ONE body: they differed only in the relay's teamOnly
// flag, and keeping two copies is what dropped lowercase `.ktpot` on CHI2 —
// the prefix check was added to one and not the other, so the TIE_DETECTED
// recovery path was unreachable from team chat.
public cmd_say_hook(id) {
    return handle_say_command(id, false);
}

public cmd_say_team_hook(id) {
    return handle_say_command(id, true);
}

stock handle_say_command(id, bool:teamOnly) {
    // Fast path: check if this could be a KTP command or 1.3 input before doing string work.
    // All KTP commands start with '.' or '/', and read_args returns `"text"` (with leading quote).
    // Skip string processing for ordinary chat (~99% of say messages).
    if (g_13InputState == 0 || id != g_13CaptainId) {
        new raw[4];
        read_args(raw, charsmax(raw));
        // raw[0] is the leading quote from engine; raw[1] is the first real char
        if (raw[1] != '.' && raw[1] != '/') {
            // Not a command — relay chat during pause, otherwise pass through
            if (g_isPaused)
                return relay_pause_chat(id, teamOnly);
            return PLUGIN_CONTINUE;
        }
    }

    new args[128];
    read_args(args, charsmax(args));
    remove_quotes(args);
    trim(args);

    // Intercept 1.3 Community Queue ID input
    if (g_13InputState > 0 && id == g_13CaptainId && args[0]) {
        return handle_13_queue_id_input(id, args);
    }

    // ---- KTP overtime: .ktpOT / .ktpot / /ktpOT / /ktpot (case-insensitive) ----
    // Routed through here (not the register_clcmd handlers above) because chat
    // commands send the engine `say "<full content>"` as a single quoted token,
    // so AMXX's CMD_ARGV(1) is the WHOLE chat string ("/.ktpOT seasonNein") —
    // register_clcmd's stricmp(argument, arg) cannot match a fixed prefix
    // against the variable-length full chat. Confirmed via 2026-04-26 CHI2
    // incident where lowercase ".ktpot seasonNein" was silently dropped while
    // the case-correct ".ktpOT seasonNein" only worked because it accidentally
    // routed through this hook via the .ktp 4-char prefix check below — and
    // even that didn't actually match (args[4]='O', not space). The TIE_DETECTED
    // recovery path was completely broken for both cases. Check OT prefixes
    // BEFORE the .ktp check so the longer match wins.
    if (equali(args, "/ktpot", 6) || equali(args, ".ktpot", 6)) {
        if (strlen(args) == 6 || args[6] == ' ') {
            if (!g_matchLive && !g_preStartPending && !g_matchPending) {
                g_matchType = MATCH_TYPE_KTP_OT;
                g_disableDiscord = false;
            }
            return cmd_match_start(id);
        }
    }

    // ---- Draft overtime: .draftOT / .draftot (case-insensitive, no password) ----
    if (equali(args, "/draftot", 8) || equali(args, ".draftot", 8)) {
        if (strlen(args) == 8 || args[8] == ' ') {
            if (!g_matchLive && !g_preStartPending && !g_matchPending) {
                g_matchType = MATCH_TYPE_DRAFT_OT;
                g_disableDiscord = false;
            }
            return cmd_match_start(id);
        }
    }

    // Check for /ktp or .ktp commands (with potential password argument)
    if (equali(args, "/ktp", 4) || equali(args, ".ktp", 4)) {
        // Must be exactly /ktp or have a space after for password
        if (strlen(args) == 4 || args[4] == ' ') {
            // Only set competitive match type if no other match is in progress
            // Bug fix: previously this overwrote g_matchType unconditionally, corrupting
            // 12man/scrim/draft matches if someone typed .ktp during their pending phase
            if (!g_matchLive && !g_preStartPending && !g_matchPending) {
                g_matchType = MATCH_TYPE_COMPETITIVE;
                g_disableDiscord = false;
            }
            return cmd_match_start(id);
        }
    }

    // Check for /setallies or .setallies commands
    if (equali(args, "/setallies", 10) || equali(args, ".setallies", 10)) {
        if (strlen(args) == 10 || args[10] == ' ') {
            return cmd_setteamallies(id);
        }
    }

    // Check for /setaxis or .setaxis commands
    if (equali(args, "/setaxis", 8) || equali(args, ".setaxis", 8)) {
        if (strlen(args) == 8 || args[8] == ' ') {
            return cmd_setteamaxis(id);
        }
    }

    // .setstate takes arguments, so it must route through here (see .ktpOT comment)
    if (equali(args, "/setstate", 9) || equali(args, ".setstate", 9)) {
        if (strlen(args) == 9 || args[9] == ' ') {
            return cmd_setstate(id);
        }
    }

    return PLUGIN_CONTINUE;
}

// ===== Match password guessing limit =====
// Keyed on SteamID, not slot, so a reconnect does not reset the count. Globals
// outlive a map change, so a cooldown does too.
#define PW_FAIL_LIMIT 3
#define PW_COOLDOWN_SECS 60
// Longer than the cooldown, so a guesser pacing past the cooldown still adds up.
#define PW_DECAY_SECS 600
#define PW_TRACK_SLOTS 32
new g_pwFailSid[PW_TRACK_SLOTS][44];
new g_pwFailCount[PW_TRACK_SLOTS];
new g_pwFailUntil[PW_TRACK_SLOTS];
new g_pwFailLast[PW_TRACK_SLOTS];
new bool:g_pwFailNotified[PW_TRACK_SLOTS];

// An unused slot has a zero last-seen time, so it is the first one reused.
stock pw_fail_slot(const sid[], bool:create) {
    new oldest = 0;
    for (new i = 0; i < PW_TRACK_SLOTS; i++) {
        if (g_pwFailSid[i][0] && equal(g_pwFailSid[i], sid)) return i;
        if (g_pwFailLast[i] < g_pwFailLast[oldest]) oldest = i;
    }
    if (!create) return -1;
    copy(g_pwFailSid[oldest], charsmax(g_pwFailSid[]), sid);
    g_pwFailCount[oldest] = 0;
    g_pwFailUntil[oldest] = 0;
    g_pwFailLast[oldest] = 0;
    g_pwFailNotified[oldest] = false;
    return oldest;
}

stock pw_cooldown_left(const sid[]) {
    new slot = pw_fail_slot(sid, false);
    if (slot < 0) return 0;
    new left = g_pwFailUntil[slot] - get_systime();
    return (left > 0) ? left : 0;
}

// Returns true when this failure starts a cooldown.
stock bool:pw_record_failure(const sid[]) {
    new slot = pw_fail_slot(sid, true);
    new now = get_systime();
    // A typo weeks ago should not count toward tonight's limit.
    if (now - g_pwFailLast[slot] > PW_DECAY_SECS) g_pwFailCount[slot] = 0;
    g_pwFailLast[slot] = now;
    new count = g_pwFailCount[slot] + 1;
    g_pwFailCount[slot] = count;
    if (count < PW_FAIL_LIMIT) return false;
    g_pwFailCount[slot] = 0;
    g_pwFailUntil[slot] = now + PW_COOLDOWN_SECS;
    return true;
}

// The admin notice is sent once per SteamID, not once per cooldown.
stock bool:pw_claim_notice(const sid[]) {
    new slot = pw_fail_slot(sid, false);
    if (slot < 0 || g_pwFailNotified[slot]) return false;
    g_pwFailNotified[slot] = true;
    return true;
}

stock pw_clear_failures(const sid[]) {
    new slot = pw_fail_slot(sid, false);
    if (slot < 0) return;
    g_pwFailCount[slot] = 0;
    g_pwFailUntil[slot] = 0;
}

// ===== Start / Pre-Start =====
// Keep every entry point on one production state-machine implementation.  The
// public command wrapper owns AMXX argument collection; test mode supplies the
// same parsed command text directly because fake-client engclient_cmd("say")
// does not traverse the registered chat handler in the Lane B topology.
public cmd_match_start(id) {
    new args[64];
    read_args(args, charsmax(args));
    remove_quotes(args);
    trim(args);
    return match_start_with_args(id, args);
}

stock match_start_with_args(id, const suppliedArgs[]) {
    // Block starting a new match if one is already in progress
    // Note: 2nd half and OT are allowed because g_matchLive=false between halves
    if (g_matchLive) {
        client_print(id, print_chat, "[KTP] A match is already live. Admins can use .forcereset if needed.");
        return PLUGIN_HANDLED;
    }
    if (g_preStartPending) {
        client_print(id, print_chat, "[KTP] Pre-start already active. Waiting for .confirm from both teams.");
        return PLUGIN_HANDLED;
    }
    if (g_matchPending) {
        client_print(id, print_chat, "[KTP] Match pending. Waiting for players to .ready up.");
        return PLUGIN_HANDLED;
    }

    // Ensure Discord is enabled for competitive matches
    // (scrim/12man/draft set g_matchType and g_disableDiscord before calling this)
    if (g_matchType == MATCH_TYPE_COMPETITIVE) {
#if defined KTP_TEST_MODE
        if (!g_testMatchActive)
#endif
            g_disableDiscord = false;  // Enable Discord for real competitive matches
    }

    // Season check - only applies to competitive matches (/start, /ktp)
    // Draft, scrim, and 12man modes bypass this check via their own handlers
    if (!g_ktpSeasonActive && g_matchType == MATCH_TYPE_COMPETITIVE) {
        client_print(id, print_chat, "[KTP] Competitive matches are disabled outside KTP season.");
        client_print(id, print_chat, "[KTP] Use .draft, .12man, or .scrim instead.");
        return PLUGIN_HANDLED;
    }

    // Password check - applies to official types only (.ktp / .ktpOT).
    // Draft, draftOT, scrim, and 12man modes bypass this check via their own handlers.
    // This site IS the password boundary that defines "official" — keep it and the
    // predicate in lockstep.
    if (is_official_match_type(g_matchType)) {
        new args[64], password[64];
        copy(args, charsmax(args), suppliedArgs);

        // Parse out password - skip the command prefix (/ktp or .ktp)
        // read_args returns full text: "/ktp password"
        if (args[0] == '/' || args[0] == '.') {
            // Skip command prefix, get second word
            new pos = contain(args, " ");
            if (pos != -1) {
                copy(password, charsmax(password), args[pos + 1]);
                trim(password);
            } else {
                password[0] = EOS;
            }
        } else {
            // Console command or unexpected format - use as-is
            copy(password, charsmax(password), args);
        }

        if (!password[0]) {
            if (g_matchType == MATCH_TYPE_KTP_OT) {
                client_print(id, print_chat, "[KTP] Usage: .ktpOT <password>");
            } else {
                client_print(id, print_chat, "[KTP] Usage: .ktp <password>");
            }
            client_print(id, print_chat, "[KTP] Contact a KTP admin for the match password.");
            return PLUGIN_HANDLED;
        }

        new pwSid[44];
        get_user_authid(id, pwSid, charsmax(pwSid));

        // Checked before the compare, or the right password would still get through.
        new cooldown = pw_cooldown_left(pwSid);
        if (cooldown > 0) {
            client_print(id, print_chat, "[KTP] Too many wrong match passwords. Try again in %d seconds.", cooldown);
            return PLUGIN_HANDLED;
        }

        // Case-insensitive password comparison (v0.10.117). Match-day passwords
        // are typed under tournament pressure; capitalization mistakes shouldn't
        // gate the entire OT flow. ktp.ini's `match_password` value is the
        // canonical form for documentation, but any case variant accepted.
        if (!equali(password, g_ktpMatchPassword)) {
            client_print(id, print_chat, "[KTP] Invalid match password.");

            // Log failed attempt
            new name[32], ip[32];
            get_user_name(id, name, charsmax(name));
            get_user_ip(id, ip, charsmax(ip), 1);
            log_ktp("event=MATCH_START_FAILED reason=invalid_password by='%s' steamid=%s ip=%s", name, safe_sid(pwSid), ip);

            if (pw_record_failure(pwSid)) {
                log_ktp("event=MATCH_PASSWORD_COOLDOWN by='%s' steamid=%s ip=%s secs=%d", name, safe_sid(pwSid), ip, PW_COOLDOWN_SECS);
                client_print(id, print_chat, "[KTP] Too many wrong match passwords. Try again in %d seconds.", PW_COOLDOWN_SECS);
                if (pw_claim_notice(pwSid) && g_discordRelayUrl[0]) {
                    new discordDesc[256];
                    formatex(discordDesc, charsmax(discordDesc),
                        "**%s** (%s) entered a wrong match password %d times on %s and is on a %d-second cooldown.",
                        name, pwSid, PW_FAIL_LIMIT, g_currentMap, PW_COOLDOWN_SECS);
                    send_discord_admin_embed("<:KTP:1002382703020212245> Match Password Attempts", discordDesc, DISCORD_COLOR_ORANGE);
                }
            }
            return PLUGIN_HANDLED;
        }
        pw_clear_failures(pwSid);
    }

    // Reset captains for new match
    reset_captains();

    // Gather identity first
    new name[32], sid[44], ip[32], team[16], map[32];
    get_full_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team), map, charsmax(map));

    // Set Captain 1 (first start initiator)
    if (!g_captain1_team) {
        g_captain1_team = get_user_team(id);
        copy(g_captain1_name, charsmax(g_captain1_name), name);
        copy(g_captain1_sid,  charsmax(g_captain1_sid),  sid);
    }

    // Stop idle hints during match
    remove_task(g_taskIdleHintId);

    // Set flags
    g_preStartPending = true;
    g_preConfirmAllies = false;
    g_preConfirmAxis = false;
    g_confirmAlliesBy[0] = EOS;
    g_confirmAxisBy[0] = EOS;

    // Update hostname to show PENDING state
    update_server_hostname();

    // Reset pause limits only for NEW matches (1st half), not 2nd half continuation
    // Pause counts persist across halves (per-match limit, not per-half)
    if (!g_secondHalfPending) {
        g_pauseCountTeam[1] = 0;
        g_pauseCountTeam[2] = 0;
    }
    g_pauseOwnerTeam = 0;
    g_unpauseRequested = false;
    g_unpauseConfirmedOther = false;
    g_matchLive = false;


    // Log event
    log_ktp("event=PRESTART_BEGIN by='%s' steamid=%s ip=%s team=%s map=%s second_half=%d", name, safe_sid(sid), ip[0]?ip:"NA", team, map, g_secondHalfPending ? 1 : 0);

    // Arm AC auto-start for .ktp/.ktpOT now; go-live is too late for a client to start.
#if defined HAS_CURL
    ac_arm_on_prestart();
#endif

    // Announce pre-start with match type
    new matchTypeStr[16];
    switch (g_matchType) {
        case MATCH_TYPE_SCRIM: copy(matchTypeStr, charsmax(matchTypeStr), "Scrim");
        case MATCH_TYPE_12MAN: copy(matchTypeStr, charsmax(matchTypeStr), "12man");
        case MATCH_TYPE_DRAFT: copy(matchTypeStr, charsmax(matchTypeStr), "Draft");
        case MATCH_TYPE_KTP_OT: copy(matchTypeStr, charsmax(matchTypeStr), "KTP OT");
        case MATCH_TYPE_DRAFT_OT: copy(matchTypeStr, charsmax(matchTypeStr), "Draft OT");
        default: copy(matchTypeStr, charsmax(matchTypeStr), "Match");
    }
    announce_all("Pre-Start (%s) by %s on %s", matchTypeStr, name, map);
    announce_all("Ensure demos/MOSS/screenshots ready, then .confirm");

    // HLTV reminder for 1st half matches (not 2nd half continuation)
    if (!g_secondHalfPending) {
        announce_all("[HLTV] Ensure HLTV is connected for auto-recording.");
    }

    // Show 2nd half detection HUD again for players who missed map load announcement
    // Shortened to 4s so it clears before match start HUD fires
    if (g_secondHalfPending) {
        set_hudmessage(255, 255, 0, -1.0, 0.25, 0, 0.0, 4.0, 0.5, 0.5, -1);
        show_hudmessage(0, "=== 2nd HALF DETECTED ===^n^nTeams swapped sides^n%s now Allies | %s now Axis^n^nPause budgets carried over",
                g_team2Name, g_team1Name);
    }

    set_task(1.0, "prestart_hud_tick", g_taskPrestartHudId, _, _, "b");
    return PLUGIN_HANDLED;
}

// Scrim mode - no Discord notifications, scrim-specific configs
public cmd_start_scrim(id) {
    // Block if match already in progress
    if (g_matchLive || g_preStartPending || g_matchPending) {
        client_print(id, print_chat, "[KTP] Cannot start - match already in progress or pending.");
        return PLUGIN_HANDLED;
    }
    if (!resv_gate(id, MATCH_TYPE_SCRIM, "command")) return PLUGIN_HANDLED;

    new menu = menu_create("Scrim Duration", "menu_scrim_duration_handler");
    menu_additem(menu, "20 minutes (standard)", "20");
    menu_additem(menu, "15 minutes", "15");
    menu_setprop(menu, MPROP_EXIT, MEXIT_ALL);
    menu_display(id, menu, 0);
    return PLUGIN_HANDLED;
}

public menu_scrim_duration_handler(id, menu, item) {
    if (menu < 0)
        return PLUGIN_HANDLED;

    if (item < 0) {
        menu_destroy(menu);
        return PLUGIN_HANDLED;
    }

    // Re-check at selection time: another match can start while this menu
    // sits open, and mutating g_matchType here would clobber it (the say-path
    // guard only ran at menu-open time).
    if (g_matchLive || g_preStartPending || g_matchPending) {
        menu_destroy(menu);
        client_print(id, print_chat, "[KTP] Cannot start - match already in progress or pending.");
        return PLUGIN_HANDLED;
    }
    // A reservation can begin, or the booked player leave a team, while the menu is open.
    if (!resv_gate(id, MATCH_TYPE_SCRIM, "menu")) {
        menu_destroy(menu);
        return PLUGIN_HANDLED;
    }

    new data[8], name[32], access, callback;
    menu_item_getinfo(menu, item, access, data, charsmax(data), name, charsmax(name), callback);

    g_scrimDuration = str_to_num(data);
    menu_destroy(menu);

    g_matchType = MATCH_TYPE_SCRIM;
    g_disableDiscord = true; // Legacy flag for compatibility

    new captainName[32];
    get_user_name(id, captainName, charsmax(captainName));
    announce_all("%s started a scrim (%d minutes)", captainName, g_scrimDuration);

    cmd_match_start(id);
    return PLUGIN_HANDLED;
}

// 12-man mode - no Discord notifications, 12man-specific configs
public cmd_start_12man(id) {
    // Block if match already in progress
    if (g_matchLive || g_preStartPending || g_matchPending) {
        client_print(id, print_chat, "[KTP] Cannot start - match already in progress or pending.");
        return PLUGIN_HANDLED;
    }
    if (!resv_gate(id, MATCH_TYPE_12MAN, "command")) return PLUGIN_HANDLED;

    // Reset 1.3 Community state
    g_is13CommunityMatch = false;
    g_13QueueId[0] = EOS;
    g_13QueueIdFirst[0] = EOS;
    g_13InputState = 0;
    g_13CaptainId = 0;

    // First ask if this is a 1.3 Community match
    new menu = menu_create("12man Match Type", "menu_12man_type_handler");
    menu_additem(menu, "Standard 12man", "standard");
    menu_additem(menu, "1.3 Community Discord 12man", "13community");
    menu_setprop(menu, MPROP_EXIT, MEXIT_ALL);
    menu_display(id, menu, 0);
    return PLUGIN_HANDLED;
}

// Handler for 12man type selection (standard vs 1.3 Community)
public menu_12man_type_handler(id, menu, item) {
    if (menu < 0)
        return PLUGIN_HANDLED;

    if (item < 0) {
        menu_destroy(menu);
        return PLUGIN_HANDLED;
    }

    new data[16], name[32], access, callback;
    menu_item_getinfo(menu, item, access, data, charsmax(data), name, charsmax(name), callback);
    menu_destroy(menu);

    // Selection-time re-check (see the duration handlers) — also stops a
    // queue-ID input flow from being opened over a match that just started.
    if (g_matchLive || g_preStartPending || g_matchPending) {
        client_print(id, print_chat, "[KTP] Cannot start - match already in progress or pending.");
        return PLUGIN_HANDLED;
    }
    if (!resv_gate(id, MATCH_TYPE_12MAN, "menu")) return PLUGIN_HANDLED;

    if (equal(data, "13community")) {
        // Start the queue ID input flow
        g_is13CommunityMatch = true;
        g_13CaptainId = id;
        g_13InputState = 1; // Waiting for first input

        client_print(id, print_chat, "[KTP] Type the Queue ID in chat now (type 'cancel' to abort):");
        client_print(id, print_console, "[KTP] Type the Queue ID in chat (say or say_team). Type 'cancel' to abort.");

        // Show HUD prompt
        set_hudmessage(255, 255, 0, -1.0, 0.3, 0, 0.0, 60.0, 0.0, 0.0, 1);
        show_hudmessage(0, "12man QUEUE ID: (waiting for input...)");

        // Auto-cancel after 60 seconds if no input received
        remove_task(g_task13InputTimeoutId);
        set_task(60.0, "task_13_input_timeout", g_task13InputTimeoutId);

        log_ktp("event=13COMMUNITY_QUEUE_ID_PROMPT captain_id=%d", id);
    } else {
        // Standard 12man - go directly to duration menu
        g_is13CommunityMatch = false;
        show_12man_duration_menu(id);
    }

    return PLUGIN_HANDLED;
}

// Auto-cancel Queue ID input after 60 seconds
public task_13_input_timeout() {
    if (g_13InputState == 0)
        return;

    g_13InputState = 0;
    g_13QueueIdFirst[0] = EOS;
    g_13QueueId[0] = EOS;
    g_is13CommunityMatch = false;

    set_hudmessage(255, 165, 0, -1.0, 0.3, 0, 0.0, 5.0, 0.0, 0.0, 1);
    show_hudmessage(0, "12man QUEUE ID: TIMED OUT");

    if (is_user_connected(g_13CaptainId)) {
        client_print(g_13CaptainId, print_chat, "[KTP] Queue ID entry timed out. Type .12man to start over.");
    }
    log_ktp("event=13COMMUNITY_QUEUE_ID_TIMEOUT captain_id=%d", g_13CaptainId);
    g_13CaptainId = 0;
}

// Show the duration selection menu (called after type selection)
stock show_12man_duration_menu(id) {
    new menu = menu_create("12man Match Duration", "menu_12man_duration_handler");
    menu_additem(menu, "20 minutes (standard)", "20");
    menu_additem(menu, "15 minutes", "15");
    menu_setprop(menu, MPROP_EXIT, MEXIT_ALL);
    menu_display(id, menu, 0);
}

// Handle 1.3 Community Queue ID input from chat
stock handle_13_queue_id_input(id, const input[]) {
    // Check for cancel command
    if (equali(input, "cancel") || equali(input, "abort") || equali(input, ".cancel")) {
        g_13InputState = 0;
        g_13QueueIdFirst[0] = EOS;
        g_13QueueId[0] = EOS;
        g_is13CommunityMatch = false;
        remove_task(g_task13InputTimeoutId);

        set_hudmessage(255, 165, 0, -1.0, 0.3, 0, 0.0, 5.0, 0.0, 0.0, 1);
        show_hudmessage(0, "12man QUEUE ID: CANCELLED");

        client_print(id, print_chat, "[KTP] Queue ID entry cancelled. Type .12man to start over.");
        log_ktp("event=13COMMUNITY_QUEUE_ID_CANCELLED captain_id=%d", id);

        return PLUGIN_HANDLED;
    }

    // A chat command is never a Queue ID. The captain is the only player whose chat
    // this flow captures, and the sanitizer below strips the '.', so ".confirm" typed
    // twice became the Queue ID "confirm" and the match ran as 1.3-confirm-NY1: no
    // fixture can carry that id, and the stats daemon refused every capture line of
    // the match ("found 0 event-time match intervals", 2026-10-24 ATL1). The confirm
    // prompt invited it ("Type it again to confirm"). Refuse and keep waiting.
    if (input[0] == '.' || input[0] == '/') {
        client_print(id, print_chat, "[KTP] '%s' is a command, not a Queue ID. Type the Queue ID from the queue bot (or 'cancel').", input);
        log_ktp("event=13COMMUNITY_QUEUE_ID_REJECTED_COMMAND kind=prefix input_state=%d captain_id=%d", g_13InputState, id);
        return PLUGIN_HANDLED;
    }

    // Sanitize input - only allow alphanumeric, dash, underscore
    new sanitized[32];
    new outPos = 0;
    for (new i = 0; input[i] && outPos < charsmax(sanitized); i++) {
        new ch = input[i];
        if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
            (ch >= '0' && ch <= '9') || ch == '-' || ch == '_') {
            sanitized[outPos++] = ch;
        }
    }
    sanitized[outPos] = EOS;

    if (!sanitized[0]) {
        client_print(id, print_chat, "[KTP] Invalid input. Use only letters, numbers, dash, underscore.");
        return PLUGIN_HANDLED;
    }

    // The bare word passes the prefix check above: "confirm" typed without the dot
    // still became the Queue ID, and a reused id inherits an old match's stats interval.
    for (new w = 0; w < sizeof(g_13ReservedWords); w++) {
        if (equali(sanitized, g_13ReservedWords[w])) {
            client_print(id, print_chat, "[KTP] '%s' is a command word, not a Queue ID. Type the Queue ID from the queue bot (or 'cancel').", sanitized);
            log_ktp("event=13COMMUNITY_QUEUE_ID_REJECTED_COMMAND kind=word word=%s input_state=%d captain_id=%d", g_13ReservedWords[w], g_13InputState, id);
            return PLUGIN_HANDLED;
        }
    }

    if (g_13InputState == 1) {
        // First input - store and ask for confirmation
        copy(g_13QueueIdFirst, charsmax(g_13QueueIdFirst), sanitized);

        // Calculate expected match ID length to validate
        // Format: 1.3-{queueId}-{shortHostname}
        // "1.3-" = 4 chars, separator = 1 char
        new shortHost[8];
        get_short_hostname_code(shortHost, charsmax(shortHost));
        new expectedLen = 4 + strlen(sanitized) + 1 + strlen(shortHost);

        if (expectedLen > 63) {
            client_print(id, print_chat, "[KTP] Queue ID too long! Max %d chars. You entered %d.", 63 - 4 - 1 - strlen(shortHost), strlen(sanitized));
            g_13QueueIdFirst[0] = EOS;
            return PLUGIN_HANDLED;
        }

        // Show HUD with entered value
        set_hudmessage(0, 255, 0, -1.0, 0.3, 0, 0.0, 30.0, 0.0, 0.0, 1);
        show_hudmessage(0, "12man QUEUE ID: %s^n^n(Awaiting confirmation...)", sanitized);

        client_print(id, print_chat, "[KTP] Queue ID received: %s", sanitized);
        client_print(id, print_chat, "[KTP] Now type that same Queue ID a second time:");

        g_13InputState = 2; // Move to confirmation state

        log_ktp("event=13COMMUNITY_QUEUE_ID_FIRST input=%s captain_id=%d", sanitized, id);

    } else if (g_13InputState == 2) {
        // Confirmation input - compare with first
        if (equal(sanitized, g_13QueueIdFirst)) {
            // Match! Store the queue ID and proceed
            copy(g_13QueueId, charsmax(g_13QueueId), sanitized);
            g_13InputState = 0;
            remove_task(g_task13InputTimeoutId);

            // Show confirmed HUD
            set_hudmessage(0, 255, 0, -1.0, 0.3, 0, 0.0, 10.0, 0.0, 0.0, 1);
            show_hudmessage(0, "12man QUEUE ID: %s^n^nCONFIRMED!", sanitized);

            client_print(id, print_chat, "[KTP] Queue ID confirmed: %s", sanitized);
            announce_all("1.3 Community 12man - Queue ID: %s", sanitized);

            log_ktp("event=13COMMUNITY_QUEUE_ID_CONFIRMED queue_id=%s captain_id=%d", sanitized, id);

            // Proceed to duration menu
            show_12man_duration_menu(id);

        } else {
            // Mismatch - reset to first input
            client_print(id, print_chat, "[KTP] Queue IDs don't match! '%s' vs '%s'", g_13QueueIdFirst, sanitized);
            client_print(id, print_chat, "[KTP] Enter the Queue ID again:");

            log_ktp("event=13COMMUNITY_QUEUE_ID_MISMATCH first=%s second=%s captain_id=%d",
                    g_13QueueIdFirst, sanitized, id);

            g_13QueueIdFirst[0] = EOS;
            g_13InputState = 1;

            // Reset timeout for the retry
            remove_task(g_task13InputTimeoutId);
            set_task(60.0, "task_13_input_timeout", g_task13InputTimeoutId);

            set_hudmessage(255, 0, 0, -1.0, 0.3, 0, 0.0, 5.0, 0.0, 0.0, 1);
            show_hudmessage(0, "12man QUEUE ID: MISMATCH - Try again");
        }
    }

    return PLUGIN_HANDLED; // Block the chat message from showing
}

public menu_12man_duration_handler(id, menu, item) {
    if (menu < 0)
        return PLUGIN_HANDLED;

    if (item < 0) {
        menu_destroy(menu);
        return PLUGIN_HANDLED;
    }

    // Same selection-time re-check as the scrim duration handler.
    if (g_matchLive || g_preStartPending || g_matchPending) {
        menu_destroy(menu);
        client_print(id, print_chat, "[KTP] Cannot start - match already in progress or pending.");
        return PLUGIN_HANDLED;
    }
    if (!resv_gate(id, MATCH_TYPE_12MAN, "menu")) {
        menu_destroy(menu);
        return PLUGIN_HANDLED;
    }

    new data[8], name[32], access, callback;
    menu_item_getinfo(menu, item, access, data, charsmax(data), name, charsmax(name), callback);

    g_12manDuration = str_to_num(data);
    menu_destroy(menu);

    // Now start the 12man match
    g_matchType = MATCH_TYPE_12MAN;
    g_disableDiscord = false; // Discord enabled if discord_channel_id_12man configured

    // Announce to everyone what duration was selected
    new captainName[32];
    get_user_name(id, captainName, charsmax(captainName));
    announce_all("%s started a 12man match (%d minutes)", captainName, g_12manDuration);

    cmd_match_start(id);
    return PLUGIN_HANDLED;
}

// Draft mode - Discord to draft channel if configured, uses competitive config, always allowed
public cmd_start_draft(id) {
    // Block if match already in progress
    if (g_matchLive || g_preStartPending || g_matchPending) {
        client_print(id, print_chat, "[KTP] Cannot start - match already in progress or pending.");
        return PLUGIN_HANDLED;
    }
    g_matchType = MATCH_TYPE_DRAFT;
    g_disableDiscord = false; // Discord enabled if discord_channel_id_draft configured
    cmd_match_start(id);
    return PLUGIN_HANDLED;
}

// KTP Overtime - explicit OT for competitive matches, requires password
public cmd_start_ktp_ot(id) {
    // Block if match already in progress
    if (g_matchLive || g_preStartPending || g_matchPending) {
        client_print(id, print_chat, "[KTP] Cannot start - match already in progress or pending.");
        return PLUGIN_HANDLED;
    }
    g_matchType = MATCH_TYPE_KTP_OT;
    g_disableDiscord = false; // Discord enabled
    cmd_match_start(id); // Password validated inside
    return PLUGIN_HANDLED;
}

// Draft Overtime - explicit OT for draft matches, requires password
public cmd_start_draft_ot(id) {
    // Block if match already in progress
    if (g_matchLive || g_preStartPending || g_matchPending) {
        client_print(id, print_chat, "[KTP] Cannot start - match already in progress or pending.");
        return PLUGIN_HANDLED;
    }
    g_matchType = MATCH_TYPE_DRAFT_OT;
    g_disableDiscord = false; // Discord enabled
    cmd_match_start(id); // No password required for draft OT
    return PLUGIN_HANDLED;
}

// SteamIDs allowed to toggle .override_ready_limits (testing/canary tooling only).
// Off by default; disarm_ready_override() fires from every match-teardown path
// (match end, .forcereset, abandon, both .cancel branches, timelimit
// pending-cancel) and when the arming player disconnects — so an armed override
// can never leak into the next match. Production-inert unless one of these IDs
// deliberately arms it. NOTE: while armed the loosened confirm/ready gates apply
// to everyone on a team (arming is loudly announced); safety rests on that
// disarm coverage.
new const OVERRIDE_ADMIN_SIDS[][] = {
    "STEAM_0:1:25292511",   // nein_
    "STEAM_0:0:65616"       // Jimmy (HUD Observer broadcast-clock validation)
#if defined KTP_TEST_MODE
    // Local docker runs sv_lan 1 where every client authid is STEAM_ID_LAN —
    // accept it in TEST-MODE builds only so the solo go-live path is drivable
    // on the local stack. Never present in production builds.
    ,"STEAM_ID_LAN"
#endif
};

stock bool:is_override_admin(const sid[]) {
    for (new i = 0; i < sizeof OVERRIDE_ADMIN_SIDS; i++) {
        if (equal(sid, OVERRIDE_ADMIN_SIDS[i]))
            return true;
    }
    return false;
}

// Central disarm for the ready-limit/solo override. Called from EVERY match
// teardown path (match end, force-reset, abandon, both cancels, timelimit
// pending-cancel) and when the arming player disconnects — an armed override
// must never survive into a later match (extension-mode globals persist across
// map changes). No-op when not armed, so teardown paths call it unconditionally.
stock disarm_ready_override(const reason[]) {
    if (!g_readyOverride) return;
    g_readyOverride = false;
    g_readyOverrideArmerSid[0] = EOS;
    log_ktp("event=READY_OVERRIDE_AUTO_DISARM reason=%s", reason);
}

// Debug override for ready limits - restricted to specific SteamIDs for testing.
// While armed it also permits a SOLO go-live (single-team confirm + one total
// ready) so one tester can drive the REAL production go-live path
// (exec_map_config + mp_clan_restartround + countdown + timer rebase) — used for
// HUD/broadcast-clock validation. See the confirm gate in cmd_pre_confirm and
// the all-ready gate in cmd_ready.
public cmd_override_ready_limits(id) {
    new sid[44];
    get_user_authid(id, sid, charsmax(sid));

    if (!is_override_admin(sid)) {
        client_print(id, print_chat, "[KTP] You are not authorized to use this command.");
        return PLUGIN_HANDLED;
    }

    // Toggle the override
    g_readyOverride = !g_readyOverride;

    new name[32];
    get_user_name(id, name, charsmax(name));

    if (g_readyOverride) {
        copy(g_readyOverrideArmerSid, charsmax(g_readyOverrideArmerSid), sid);
        announce_all("DEBUG: Ready limit override ENABLED by %s - 1 ready total required (solo go-live allowed)", name);
        log_ktp("event=READY_OVERRIDE_ENABLED admin=%s steamid=%s", name, sid);
    } else {
        g_readyOverrideArmerSid[0] = EOS;
        announce_all("DEBUG: Ready limit override DISABLED by %s - normal limits restored", name);
        log_ktp("event=READY_OVERRIDE_DISABLED admin=%s steamid=%s", name, sid);
    }

    return PLUGIN_HANDLED;
}

public cmd_pre_status(id) {
    if (!g_preStartPending) { client_print(id, print_chat, "[KTP] Not in pre-start."); return PLUGIN_HANDLED; }
    new alliesWho[80], axisWho[80];
    resolve_who_live(g_confirmAlliesBy, alliesWho, charsmax(alliesWho));
    resolve_who_live(g_confirmAxisBy, axisWho, charsmax(axisWho));
    client_print(id, print_chat, "[KTP] Pre-Start — %s: %s | %s: %s",
        g_teamName[1], g_preConfirmAllies ? alliesWho : "—",
        g_teamName[2], g_preConfirmAxis   ? axisWho   : "—");
    return PLUGIN_HANDLED;
}

public cmd_pre_confirm(id) {
    if (!g_preStartPending) {
        client_print(id, print_chat, "[KTP] Not in pre-start. Use .ktp, .draft, .12man, or .scrim to begin.");
        return PLUGIN_HANDLED;
    }
    if (!is_user_connected(id)) return PLUGIN_HANDLED;

    // identify the confirmer once
    new name[64], sid[44], ip[32], tname[16];  // OPTIMIZED: Removed unused map variable (Phase 5)
    get_user_name(id, name, charsmax(name));
    get_user_authid(id, sid, charsmax(sid));
    get_user_ip(id, ip, charsmax(ip), 1);
    new tid = get_user_team(id, tname, charsmax(tname)); // 1=Allies, 2=Axis (tname is the printable)

    // set Captain 2 only once and only if on the opposite team of Captain 1
    if (!g_captain2_team && g_captain1_team && (tid == 1 || tid == 2) && tid != g_captain1_team) {
        g_captain2_team = tid;
        copy(g_captain2_name, charsmax(g_captain2_name), name);
        copy(g_captain2_sid,  charsmax(g_captain2_sid),  sid);

        log_ktp("event=PRECONFIRM_CAPTAIN2 by='%s' steamid=%s ip=%s team=%d",
                name, safe_sid(sid), ip[0]?ip:"NA", tid);
        announce_all("%s confirmed. Proceeding when both teams are confirmed.", name);
    }

    // log the confirm itself
    log_ktp("event=PRECONFIRM team=%s player='%s' steamid=%s ip=%s", 
            (tid==1)?"Allies":(tid==2)?"Axis":"Spec", name, safe_sid(sid), ip[0]?ip:"NA");

    // pretty "who" string (name/steam/ip)
    new who[80]; 
    get_who_str(id, who, charsmax(who));

    // per-team confirmation gating (store both name and ID for dynamic lookup)
    if (tid == 1) {
        if (g_preConfirmAllies) {
            client_print(id, print_chat, "[KTP] %s already confirmed by %s.", g_teamName[1], g_confirmAlliesBy);
            return PLUGIN_HANDLED;
        }
        g_preConfirmAllies = true;
        copy(g_confirmAlliesBy, charsmax(g_confirmAlliesBy), who);
        announce_all("Pre-Start: %s confirmed by %s.", g_teamName[1], who);

        // Prompt BOTH teams to set their team names (if still default)
        prompt_team_to_set_name(1);  // Prompt Allies
        prompt_team_to_set_name(2);  // Prompt Axis
    } else if (tid == 2) {
        if (g_preConfirmAxis) {
            client_print(id, print_chat, "[KTP] %s already confirmed by %s.", g_teamName[2], g_confirmAxisBy);
            return PLUGIN_HANDLED;
        }
        g_preConfirmAxis = true;
        copy(g_confirmAxisBy, charsmax(g_confirmAxisBy), who);
        announce_all("Pre-Start: %s confirmed by %s.", g_teamName[2], who);

        // Prompt BOTH teams to set their team names (if still default)
        prompt_team_to_set_name(1);  // Prompt Allies
        prompt_team_to_set_name(2);  // Prompt Axis
    } else {
        client_print(id, print_chat, "[KTP] You must be on Allies or Axis to confirm.");
        return PLUGIN_HANDLED;
    }

    // both sides confirmed → proceed to Pending (no pause)
    // Solo exception: with the ready-limit override armed (steamid-gated,
    // cmd_override_ready_limits), a single team's confirm is enough — lets one
    // tester reach Pending alone and drive the REAL go-live path for validation.
    new bool:bothConfirmed = (g_preConfirmAllies && g_preConfirmAxis);
    if (bothConfirmed || (g_readyOverride && (g_preConfirmAllies || g_preConfirmAxis))) {
        if (bothConfirmed) {
            announce_all("Pre-Start complete. Both teams confirmed.");
            log_ktp("event=PRESTART_COMPLETE");
        } else {
            announce_all("Pre-Start complete. SOLO OVERRIDE - single-team confirm accepted.");
            log_ktp("event=PRESTART_COMPLETE_SOLO_OVERRIDE allies=%d axis=%d",
                    g_preConfirmAllies ? 1 : 0, g_preConfirmAxis ? 1 : 0);
        }

        // reset pre-start state
        prestart_reset();

        // Defer pending phase to next frame (+0.1s) to reduce confirm command stall
        // Logs + enter_pending_phase + announce_all broadcasts add ~15-20ms synchronously
        copy(g_pendingPhaseInitiator, charsmax(g_pendingPhaseInitiator),
             g_captain2_name[0] ? g_captain2_name : g_captain1_name);
        remove_task(g_taskPendingPhaseId);
        set_task(0.1, "task_enter_pending_phase", g_taskPendingPhaseId);
    }

    return PLUGIN_HANDLED;
}


public cmd_pre_notconfirm(id) {
    if (!g_preStartPending) return PLUGIN_HANDLED;
    if (!is_user_connected(id)) return PLUGIN_HANDLED;

    new who[80]; get_who_str(id, who, charsmax(who));
    new name[32], sid[44], ip[32], team[16]; get_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team));

    new tid = get_user_team_id(id);
    if (tid == 1) {
        if (!g_preConfirmAllies) { client_print(id, print_chat, "[KTP] Allies had not confirmed yet."); return PLUGIN_HANDLED; }
        g_preConfirmAllies = false; g_confirmAlliesBy[0] = EOS;
        log_ktp("event=PRENOTCONFIRM team=Allies player='%s' steamid=%s ip=%s", name, safe_sid(sid), ip[0]?ip:"NA");
        announce_all("Pre-Start: Allies not confirmed (reset by %s).", who);
    } else if (tid == 2) {
        if (!g_preConfirmAxis) { client_print(id, print_chat, "[KTP] Axis had not confirmed yet."); return PLUGIN_HANDLED; }
        g_preConfirmAxis = false; g_confirmAxisBy[0] = EOS;
        log_ktp("event=PRENOTCONFIRM team=Axis player='%s' steamid=%s ip=%s", name, safe_sid(sid), ip[0]?ip:"NA");
        announce_all("Pre-Start: Axis not confirmed (reset by %s).", who);
    } else {
        client_print(id, print_chat, "[KTP] You must be on Allies or Axis to un-confirm.");
    }
    return PLUGIN_HANDLED;
}

public cmd_cancel(id) {
    // Block cancellation during live match - requires admin forcereset
    if (g_matchLive) {
        client_print(id, print_chat, "[KTP] Can't cancel during live match. Admins can use .forcereset if needed.");
        return PLUGIN_HANDLED;
    }

    if (g_preStartPending) {
        new name[32], sid[44], ip[32], team[16], map[32];
        get_full_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team), map, charsmax(map));
        // A pre-start .tech pause must not survive the cancel — prestart_reset
        // doesn't unpause, and a paused empty server has no way out. The clear
        // runs unconditionally: a pre-pause countdown still mid-flight (not yet
        // paused) would otherwise fire execute_pause on the reset server.
        if (g_isPaused) {
            ktp_unpause_now("prestart_cancel");
        }
        clear_pause_session_state();
        prestart_reset();
#if defined HAS_CURL
        ac_arm_state_reset();   // no match id exists yet, so clear_match_id never runs here
#endif
        disarm_ready_override("prestart_cancel");
        log_ktp("event=PRESTART_CANCEL by='%s' steamid=%s ip=%s team=%s map=%s", name, safe_sid(sid), ip[0]?ip:"NA", team, map);
        announce_all("Pre-Start cancelled by %s.", name);
        g_matchType = MATCH_TYPE_COMPETITIVE; // Reset to competitive for next match
        g_disableDiscord = false; // Re-enable Discord for next match (legacy)
        update_server_hostname();  // Reset hostname to base
        // Restart idle command hints (stopped at match start)
        remove_task(g_taskIdleHintId);
        set_task(IDLE_HINT_INTERVAL, "task_idle_hint", g_taskIdleHintId, _, _, "b");
        return PLUGIN_HANDLED;
    }

    // Handle second half pending - this is cancelling the entire match after first half
    if (g_secondHalfPending) {
        // Block cancel for OFFICIAL matches during 2nd-half/OT pending. These
        // should only be ended via .forcereset (which is admin-gated).
        //
        // g_secondHalfPending is dual-purposed as the OT-pending flag, so this
        // branch is reachable mid-OT — and .ktpOT is password-gated and treated
        // as official everywhere else (pause gating, ktp_match_competitive).
        // It was missing here, which let ANY connected player wipe a live
        // official OT match's id, roster, scores and localinfo with no
        // confirmation step. .cancel stays open to players for the pre-start /
        // setup paths above by design; officialness is what gates it, not rank.
        if (is_official_match_type(g_matchType)) {
            client_print(id, print_chat, "[KTP] Cannot cancel an official match after 1st half has completed.");
            client_print(id, print_chat, "[KTP] To end the match, an admin must use .forcereset");
            return PLUGIN_HANDLED;
        }

        // Non-competitive matches (scrim, draft, 12man) can still be cancelled
        new name[32], sid[44], ip[32], team[16];
        get_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team));

        // Log before clearing state - Team 1 was Allies, Team 2 was Axis in first half
        new h1Team1Score = g_firstHalfScore[1];
        new h1Team2Score = g_firstHalfScore[2];
        new savedMatchId[64];
        copy(savedMatchId, charsmax(savedMatchId), g_matchId);

        log_ktp("event=SECONDHALF_CANCEL by='%s' steamid=%s ip=%s team=%s match_id=%s h1_score=%d-%d map=%s",
                name, safe_sid(sid), ip[0]?ip:"NA", team, savedMatchId, h1Team1Score, h1Team2Score, g_currentMap);

        // Close the match for both sinks before clearing state. The AC half was
        // missing here: a cancelled match left ktp_ac_match_index.ended_at NULL
        // forever, and that orphan gets re-served as "current" to clients.
        ktp_match_teardown_notify(savedMatchId, g_currentMap, "secondhalf_cancel", "status", "cancelled");
        fire_match_aborted(savedMatchId, g_currentMap, "secondhalf_cancel");

        // Defense in depth: with the official gate above, every type still
        // reaching this branch already had the indicator at 0 (go-live only sets
        // it for official types). Kept so a future change to either the gate or
        // the go-live set can't leave KTPCvarChecker enforcing competitive rules
        // into casual play.
        clear_competitive_match_flags("cancel_after_h1");

        if (g_discordRelayUrl[0]) {
            new discordDesc[256];
            formatex(discordDesc, charsmax(discordDesc),
                "**%s** cancelled the match after first half.^n^n**First Half Score:** %d - %d",
                name, h1Team1Score, h1Team2Score);
            send_discord_admin_embed("<:KTP:1002382703020212245> Match Cancelled", discordDesc, DISCORD_COLOR_RED);
        }

        h2_pending_state_clear("secondhalf_cancel");

        // Announce
        announce_all("*** MATCH CANCELLED by %s ***", name);
        announce_all("First half ended %d - %d. Match not completed.", h1Team1Score, h1Team2Score);

        return PLUGIN_HANDLED;
    }

    if (!g_matchPending) { client_print(id, print_chat, "[KTP] No pending match."); return PLUGIN_HANDLED; }

    new name2[32], sid2[44], ip2[32], team2[16];
    get_identity(id, name2, charsmax(name2), sid2, charsmax(sid2), ip2, charsmax(ip2), team2, charsmax(team2));

    if (g_discordRelayUrl[0]) {
        new discordDesc[256];
        formatex(discordDesc, charsmax(discordDesc),
            "**%s** cancelled match setup before it started.",
            name2);
        send_discord_admin_embed("<:KTP:1002382703020212245> Match Setup Cancelled", discordDesc, DISCORD_COLOR_ORANGE);
    }

    // OPTIMIZED: Use cached map name instead of get_mapname()
    log_ktp("event=PENDING_CANCEL by='%s' steamid=%s ip=%s team=%s map=%s", name2, safe_sid(sid2), ip2[0]?ip2:"NA", team2, g_currentMap);
    announce_all("Match pending cancelled by %s.", name2);

    pending_setup_teardown("pending_cancel");
    return PLUGIN_HANDLED;
}

// The state clear for every exit that closes a pending 2nd half without end_match_cleanup:
// .cancel and the relocation exits in ktp_matchhandler_handoff.inc. One body, so they cannot drift.
stock h2_pending_state_clear(const reason[]) {
    g_secondHalfPending = false;
    g_matchPending = false;
    g_currentHalf = 0;
    g_inOvertime = false;
    g_otRound = 0;
    arrayset(g_ready, 0, sizeof g_ready);
    disarm_ready_override(reason);
    remove_task(g_taskPendingHudId);
    remove_task(g_taskUnreadyReminderId);

    // Clear match identity (including 1.3 Community state)
    clear_match_id();
    g_matchMap[0] = EOS;

    // Clear scores
    reset_match_scores();
    g_regulationScore[1] = 0;
    g_regulationScore[2] = 0;

    // Clear team names (both g_teamName[] and g_team1Name/g_team2Name)
    reset_team_names();

    // Clear captain tracking
    g_halfCaptain1_name[0] = EOS;
    g_halfCaptain1_sid[0] = EOS;
    g_halfCaptain2_name[0] = EOS;
    g_halfCaptain2_sid[0] = EOS;

    // Clear pause/tech state
    g_pauseCountTeam[1] = 0;
    g_pauseCountTeam[2] = 0;
    g_techBudget[1] = 0;
    g_techBudget[2] = 0;
    g_techPauseStartTime = 0;
    g_techPauseFrozenTime = 0;

    // Clear roster
    clear_match_roster();

    // Clear periodic save task
    remove_task(g_taskScoreSaveId);

    // Clear all localinfo persistence
    clear_localinfo_match_context();

    // Reset match type
    g_matchType = MATCH_TYPE_COMPETITIVE;
    g_disableDiscord = false;

    // Unpause if paused, then clear the whole pause session — a pending
    // .tech (or its still-running pre-pause countdown) must not survive
    // the cancel
    if (g_isPaused) {
        ktp_unpause_now(reason);
    }
    clear_pause_session_state();

    update_server_hostname();
    // Restart idle command hints (stopped at match start)
    remove_task(g_taskIdleHintId);
    set_task(IDLE_HINT_INTERVAL, "task_idle_hint", g_taskIdleHintId, _, _, "b");
}

// Back out of a first-half pending phase that never went live. Shared by .cancel and
// the reservation go-live refusal so the two exits cannot drift.
stock pending_setup_teardown(const reason[]) {
    g_matchPending = false;
    g_matchType = MATCH_TYPE_COMPETITIVE; // Reset to competitive for next match
    g_disableDiscord = false; // Re-enable Discord for next match (legacy)
    arrayset(g_ready, 0, sizeof g_ready);
    disarm_ready_override(reason);
    reset_team_names();
    clear_match_id();  // Clear 1.3 Community state (g_is13CommunityMatch, g_13QueueId, etc.)
    g_matchMap[0] = EOS;
    remove_task(g_taskPendingHudId);
    remove_task(g_taskUnreadyReminderId);

    // Reset tech budgets and the whole pause session (owner/tech flags, pre-pause
    // countdown, session tasks) — the old inline list missed g_isTechPause and
    // the countdown tasks
    g_techBudget[1] = 0;
    g_techBudget[2] = 0;
    clear_pause_session_state();

    // Unpause if server happens to be paused (e.g., manual pause during pending)
    if (g_isPaused) {
        announce_all("Unpausing server...");
        ktp_unpause_now(reason);
    }

    update_server_hostname();  // Reset hostname to base
    // Restart idle command hints (stopped at match start)
    remove_task(g_taskIdleHintId);
    set_task(IDLE_HINT_INTERVAL, "task_idle_hint", g_taskIdleHintId, _, _, "b");
}

// ========== FORCE RESET COMMAND (Admin) ==========
// Forcibly resets ALL match state - for recovering abandoned servers
// Requires ADMIN_RCON flag and confirmation step

public cmd_forcereset(id) {
    // Check admin permission
    if (!(get_user_flags(id) & ADMIN_RCON)) {
        client_print(id, print_chat, "[KTP] Access denied. Requires RCON admin.");
        return PLUGIN_HANDLED;
    }

    new name[32], sid[44], ip[32];
    get_user_name(id, name, charsmax(name));
    get_user_authid(id, sid, charsmax(sid));
    get_user_ip(id, ip, charsmax(ip), 1);

    // Check if there's anything to reset
    if (!g_matchLive && !g_matchPending && !g_preStartPending && !g_secondHalfPending) {
        client_print(id, print_chat, "[KTP] No active match state to reset.");
        return PLUGIN_HANDLED;
    }

    // Check for confirmation (must be within 10 seconds and same player).
    // The `now >= g_forceResetTime` lower bound is what makes the window a
    // window: gametime restarts at ~1.0 each map, so without it a latch armed
    // late on the previous map satisfies the check on this one.
    new Float:now = get_gametime();
    if (g_forceResetPending == id && now >= g_forceResetTime && (now - g_forceResetTime) < 10.0) {
        // Confirmed - execute full reset
        execute_force_reset(id, name, sid, ip);
        g_forceResetPending = 0;
        g_forceResetTime = 0.0;
        return PLUGIN_HANDLED;
    }

    // First request - require confirmation
    g_forceResetPending = id;
    g_forceResetTime = now;

    new stateDesc[128];
    if (g_matchLive) {
        new halfDesc[16];
        format_current_half(halfDesc, charsmax(halfDesc), "");
        formatex(stateDesc, charsmax(stateDesc), "LIVE match (%s)", halfDesc);
    } else if (g_matchPending) {
        copy(stateDesc, charsmax(stateDesc), "PENDING match");
    } else if (g_preStartPending) {
        copy(stateDesc, charsmax(stateDesc), "PRE-START");
    } else if (g_secondHalfPending) {
        copy(stateDesc, charsmax(stateDesc), "2ND HALF pending");
    }

    announce_all("*** FORCE RESET requested by %s ***", name);
    announce_all("Current state: %s", stateDesc);
    announce_all("Type .forcereset again within 10 seconds to confirm.");
    client_print(id, print_chat, "[KTP] Type .forcereset again to confirm full state reset.");

    log_ktp("event=FORCERESET_REQUESTED by='%s' steamid=%s ip=%s state='%s'", name, safe_sid(sid), ip, stateDesc);
    return PLUGIN_HANDLED;
}

stock execute_force_reset(id, const name[], const sid[], const ip[]) {
    #pragma unused id
    new stateDesc[64];
    if (g_matchLive) format_current_half(stateDesc, charsmax(stateDesc), "live_");
    else if (g_matchPending) copy(stateDesc, charsmax(stateDesc), "pending");
    else if (g_preStartPending) copy(stateDesc, charsmax(stateDesc), "prestart");
    else if (g_secondHalfPending) copy(stateDesc, charsmax(stateDesc), "h2pending");

    // Log before reset
    log_ktp("event=FORCERESET_EXECUTED by='%s' steamid=%s ip=%s prev_state='%s' match_id='%s' map=%s",
            name, safe_sid(sid), ip, stateDesc, g_matchId, g_currentMap);

    // === FULL STATE RESET ===

    // Unpause first if paused
    if (g_isPaused) {
        ktp_unpause_now("forcereset");
    }

    // Cancel any pending disconnect countdown
    if (g_disconnectCountdown > 0) {
        remove_task(g_taskDisconnectCountdownId);
        g_disconnectCountdown = 0;
        g_disconnectedPlayerName[0] = EOS;
        g_disconnectedPlayerTeam = 0;
        g_disconnectedPlayerSteamId[0] = EOS;
    }

    // Clear any saved per-player score state from prior rejoins this match
    clear_saved_scores();

    // Clear pre-start state
    g_preStartPending = false;
    g_preConfirmAllies = false;
    g_preConfirmAxis = false;
    g_confirmAlliesBy[0] = EOS;
    g_confirmAxisBy[0] = EOS;
    remove_task(g_taskPrestartHudId);

    // Clear pending match state
    g_matchPending = false;
    arrayset(g_ready, 0, sizeof g_ready);
    remove_task(g_taskPendingHudId);
    remove_task(g_taskUnreadyReminderId);

    // Clear live match state
    g_matchLive = false;
    g_matchEnded = false;
    g_inIntermission = false;
    g_currentHalf = 0;
    g_secondHalfPending = false;
    g_roundLive = true;
    g_awaitingRoundLive = false;
    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        dodx_set_stats_paused(0);
    }
    #endif

    // Clear pause state
    g_isPaused = false;
    g_isTechPause = false;
    g_pauseOwnerTeam = 0;
    g_pauseStartTime = 0;
    g_pauseCountTeam[1] = 0;
    g_pauseCountTeam[2] = 0;
    g_pauseExtensions = 0;
    g_prePauseCountdown = false;
    g_prePauseLeft = 0;
    remove_task(g_taskPrePauseId);

    // Clear tech pause state
    g_techBudget[1] = 0;
    g_techBudget[2] = 0;
    g_techPauseStartTime = 0;
    g_techPauseFrozenTime = 0;

    // Clear unpause state
    g_unpauseRequested = false;
    g_countdownActive = false;
    g_countdownLeft = 0;
    g_autoConfirmLeft = 0;
    remove_task(g_taskAutoConfirmId);
    remove_task(g_taskCountdownId);

    // Close the match for both sinks before clearing state — the AC half was
    // missing here too (same orphan class as .cancel).
    ktp_match_teardown_notify(g_matchId, g_currentMap, "forcereset", "status", "forcereset");
    fire_match_aborted(g_matchId, g_currentMap, "forcereset");

    // Clear match identity (including 1.3 Community state)
    clear_match_id();
    g_matchMap[0] = EOS;

    // Reset match type
    g_matchType = MATCH_TYPE_COMPETITIVE;
    g_disableDiscord = false;
#if defined KTP_TEST_MODE
    g_testMatchActive = false;
#endif
    clear_competitive_match_flags("forcereset");

    // Clear team names
    reset_team_names();

    // Clear captain tracking
    g_halfCaptain1_name[0] = EOS;
    g_halfCaptain1_sid[0] = EOS;
    g_halfCaptain2_name[0] = EOS;
    g_halfCaptain2_sid[0] = EOS;

    // Clear scores
    reset_match_scores();
    g_inOvertime = false;
    g_otRound = 0;
    g_regulationScore[1] = 0;
    g_regulationScore[2] = 0;

    // Clear debug overrides
    disarm_ready_override("force_reset");

    // Clear roster
    clear_match_roster();

    // Clear periodic save task
    remove_task(g_taskScoreSaveId);

    // Clear remaining tasks that could fire after reset and interfere with new matches
    remove_task(g_taskScoreRestoreId);
    remove_task(g_taskMatchStartLogId);
    remove_task(g_taskSetMatchIdId);
    remove_task(g_taskMatchConfigApplyId);
    remove_task(g_taskDeferredStatsId);
    remove_task(g_taskDeferredDiscordFwdId);
    g_deferredDiscordFwdCount = 0;
    remove_task(g_taskRestartHalfStatsId);
    remove_task(g_taskRestartHalfDiscordId);
    remove_task(g_taskSetStateDiscordId);
    g_setStatePending = 0;
    g_setStatePendingSid[0] = EOS;
    remove_task(g_taskPendingPhaseId);
    remove_task(g_taskRoundLiveTimeoutId);
    remove_task(g_taskHalftimeWatchdogId);
    remove_task(g_taskGeneralWatchdogId);
    g_generalWatchdogArmed = false;

    // Clear pending score restoration state
    g_pendingScoreAllies = 0;
    g_pendingScoreAxis = 0;

    // Clear delayed match start log data
    g_delayedMatchId[0] = EOS;
    g_delayedMap[0] = EOS;
    g_delayedHalf[0] = EOS;
    g_deferredHalfText[0] = EOS;
    g_restartHalfByName[0] = EOS;
    g_pendingPhaseInitiator[0] = EOS;

    // Reset changelevel guard
    g_changeLevelHandled = false;

    // Clear all localinfo keys
    clear_localinfo_match_context();

    // Reset hostname
    update_server_hostname();

    // Restart idle command hints
    remove_task(g_taskIdleHintId);
    set_task(IDLE_HINT_INTERVAL, "task_idle_hint", g_taskIdleHintId, _, _, "b");

    // Announce completion
    announce_all("*** SERVER STATE RESET by %s ***", name);
    announce_all("All match state cleared. Server ready for new match.");

    // Send Discord embed notification
    if (g_discordRelayUrl[0]) {
        new discordDesc[256];
        formatex(discordDesc, charsmax(discordDesc),
            "**%s** executed a force reset.^n^nAll match state has been cleared.",
            name);
        send_discord_admin_embed("<:KTP:1002382703020212245> Server Force Reset", discordDesc, DISCORD_COLOR_ORANGE);
    }
}

// ========== RESTART 2ND HALF COMMAND (Admin) ==========
// Restarts 2nd half to 0-0, preserving 1st half scores
// Requires ADMIN_RCON flag and confirmation step
// Only works when: g_matchLive && g_currentHalf == 2 && !g_inOvertime

public cmd_restarthalf(id) {
    // Check admin permission
    if (!(get_user_flags(id) & ADMIN_RCON)) {
        client_print(id, print_chat, "[KTP] Access denied. Requires RCON admin.");
        return PLUGIN_HANDLED;
    }

    new name[32], sid[44], ip[32];
    get_user_name(id, name, charsmax(name));
    get_user_authid(id, sid, charsmax(sid));
    get_user_ip(id, ip, charsmax(ip), 1);

    // Validate state: Must be in live 2nd half, not OT
    if (!g_matchLive) {
        client_print(id, print_chat, "[KTP] No live match. Command only works during live play.");
        return PLUGIN_HANDLED;
    }

    // OT first: an OT round carries g_currentHalf = OT_HALF_BASE + round, so the
    // generic != 2 refusal would answer for it and this message never showed.
    if (g_inOvertime) {
        client_print(id, print_chat, "[KTP] Cannot restart half during overtime. Use .forcereset if needed.");
        return PLUGIN_HANDLED;
    }

    if (g_currentHalf != 2) {
        client_print(id, print_chat, "[KTP] This command only works during the 2nd half.");
        return PLUGIN_HANDLED;
    }

    // Same stale-window guard as .forcereset — gametime restarts each map.
    new Float:now = get_gametime();
    if (g_restartHalfPending == id && now >= g_restartHalfTime && (now - g_restartHalfTime) < 10.0) {
        // Confirmed - execute restart
        execute_restart_half(id, name, sid, ip);
        g_restartHalfPending = 0;
        g_restartHalfTime = 0.0;
        return PLUGIN_HANDLED;
    }

    // First request - require confirmation
    g_restartHalfPending = id;
    g_restartHalfTime = now;

    // Calculate current 2nd half scores for display
    update_match_scores_from_dodx();
    new team1SecondHalf = g_matchScore[2] - g_firstHalfScore[1];
    new team2SecondHalf = g_matchScore[1] - g_firstHalfScore[2];
    if (team1SecondHalf < 0) team1SecondHalf = 0;
    if (team2SecondHalf < 0) team2SecondHalf = 0;

    announce_all("*** 2ND HALF RESTART requested by %s ***", name);
    announce_all("Current 2nd half score: %s %d - %d %s", g_team1Name, team1SecondHalf, team2SecondHalf, g_team2Name);
    announce_all("1st half scores will be preserved: %s %d - %d %s", g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
    announce_all("Type .restarthalf again within 10 seconds to confirm.");
    client_print(id, print_chat, "[KTP] Type .restarthalf again to confirm 2nd half restart.");

    log_ktp("event=RESTARTHALF_REQUESTED by='%s' steamid=%s ip=%s h2_score=%d-%d h1_score=%d-%d",
            name, safe_sid(sid), ip, team1SecondHalf, team2SecondHalf,
            g_firstHalfScore[1], g_firstHalfScore[2]);

    return PLUGIN_HANDLED;
}

stock execute_restart_half(id, const name[], const sid[], const ip[]) {
    #pragma unused id

    // Capture pre-restart state for logging
    update_match_scores_from_dodx();
    new oldTeam1H2 = g_matchScore[2] - g_firstHalfScore[1];
    new oldTeam2H2 = g_matchScore[1] - g_firstHalfScore[2];
    if (oldTeam1H2 < 0) oldTeam1H2 = 0;
    if (oldTeam2H2 < 0) oldTeam2H2 = 0;

    log_ktp("event=RESTARTHALF_EXECUTED by='%s' steamid=%s ip=%s match_id='%s' map=%s prev_h2_score=%d-%d h1_preserved=%d-%d",
            name, safe_sid(sid), ip, g_matchId, g_currentMap,
            oldTeam1H2, oldTeam2H2, g_firstHalfScore[1], g_firstHalfScore[2]);

    // Unpause if currently paused
    if (g_isPaused) {
        ktp_unpause_now("restarthalf");
    }

    // Reset scoreboard to 1st half scores only (2nd half goes back to 0-0)
    // In 2nd half: Allies = Team 2, Axis = Team 1
    clear_reg_score_base();  // the round restart wipes the scoreboard; the restore re-sets it
    // _ktp_h2 still holds the pre-restart total; left against a 0 base, a map change
    // before the restore counts the 1st half twice.
    persist_h2_and_reg_base(0, 0, 0, 0);
    // So: Allies scoreboard = Team 2's 1st half score, Axis scoreboard = Team 1's 1st half score
    #if defined HAS_DODX
    if (dodx_has_gamerules()) {
        // Set scores back to just 1st half values
        dodx_set_team_score(1, g_firstHalfScore[2]);  // Allies = Team 2's 1st half
        dodx_set_team_score(2, g_firstHalfScore[1]);  // Axis = Team 1's 1st half

        // Sync g_matchScore
        g_matchScore[1] = g_firstHalfScore[2];  // Allies
        g_matchScore[2] = g_firstHalfScore[1];  // Axis

        // Set pending scores for delayed restoration after round restart
        g_pendingScoreAllies = g_firstHalfScore[2];
        g_pendingScoreAxis = g_firstHalfScore[1];

        log_ktp("event=RESTARTHALF_SCORES_RESET allies=%d axis=%d", g_pendingScoreAllies, g_pendingScoreAxis);
    }
    #endif

    // The restarted half goes live the way a half start does. HLStatsX still holds
    // this match open; task_restarthalf_stats freezes it once the flush is logged.
    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        ktp_await_initial_roundlive("2nd half");
    }
    #endif

    // Trigger round restart (synchronous — must happen immediately)
    server_cmd("mp_clan_restartround 1");
    server_exec();

    // Schedule delayed score restoration (same as 2nd half start)
    schedule_score_restoration();

    // Announce
    announce_all("========================================");
    announce_all("*** 2ND HALF RESTARTED by %s ***", name);
    announce_all("2nd half score reset to 0-0");
    announce_all("1st half preserved: %s %d - %d %s", g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
    announce_all("========================================");

    // Defer heavy work to avoid stalling the admin's command frame
    // Phase 1 (0.1s): stats flush/reset
    // Phase 2 (0.2s): Discord notification
    copy(g_restartHalfByName, charsmax(g_restartHalfByName), name);
    remove_task(g_taskRestartHalfStatsId);
    remove_task(g_taskRestartHalfDiscordId);
    set_task(0.1, "task_restarthalf_stats", g_taskRestartHalfStatsId);
    set_task(0.2, "task_restarthalf_discord", g_taskRestartHalfDiscordId);
}

// =============== Deferred restarthalf — Phase 1 (0.1s) ===============
public task_restarthalf_stats() {
    if (!g_matchLive) return;

    // Same boundary rule as task_deferred_stats: a half restart re-baselines
    // the scoreboard, so pre-restart saves must not restore into it.
    clear_saved_scores();

    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        new flushed = dodx_flush_all_stats();
        log_ktp("event=RESTARTHALF_STATS_FLUSHED players=%d", flushed);

        // Freeze only after the flush, so the abandoned segment's weaponstats stay tagged.
        log_message("KTP_ROUND_FREEZE (matchid ^"%s^")", g_matchId);

        new reset = dodx_reset_all_stats();
        log_ktp("event=RESTARTHALF_STATS_RESET players=%d", reset);
    }
    #endif
}

// =============== Deferred restarthalf — Phase 2 (0.2s) ===============
public task_restarthalf_discord() {
    if (!g_matchLive) return;

    if (g_discordRelayUrl[0] && !g_disableDiscord) {
        new discordDesc[256];
        formatex(discordDesc, charsmax(discordDesc),
            "**%s** restarted the 2nd half.^n^n**1st Half Score:** %s %d - %d %s^n**2nd Half:** Reset to 0-0",
            g_restartHalfByName, g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
        send_discord_admin_embed("<:KTP:1002382703020212245> 2nd Half Restarted", discordDesc, DISCORD_COLOR_ORANGE);
    }
}

// ========== SET MATCH STATE COMMAND (Admin) ==========
enum SetStateGate {
    SETSTATE_GATE_OK = 0,
    SETSTATE_GATE_NOT_LIVE,
    SETSTATE_GATE_OVERTIME,
    SETSTATE_GATE_INTERMISSION
};

enum SetStateScores {
    SETSTATE_SCORES_OK = 0,
    SETSTATE_SCORES_BAD_HALF,
    SETSTATE_SCORES_NEGATIVE_H2,
    SETSTATE_SCORES_H1_MISMATCH
};

// One .setstate score token: digits only, 1..3 chars, so 0..999 with no sign.
// The domain matters as much as the arithmetic — execute_setstate() hands these
// straight to dodx_set_team_score(), which bounds-checks the team index and
// writes the score verbatim. A negative would produce a match state no
// production input can reach.
stock bool:setstate_parse_token(const tok[], &out) {
    new len = strlen(tok);
    if (!len || len > 3) return false;
    for (new i = 0; i < len; i++) {
        if (!isdigit(tok[i])) return false;
    }
    out = str_to_num(tok);
    return true;
}

// Whether the state machine will accept a .setstate right now. Chat command and
// test-mode rcon share this so the gates cannot drift apart.
stock SetStateGate:setstate_gate_reason() {
    if (!g_matchLive) return SETSTATE_GATE_NOT_LIVE;
    if (g_inOvertime) return SETSTATE_GATE_OVERTIME;
    // Half-end intermission: g_matchLive stays true on the H1-end path, and a
    // confirm here would persist LIVE=1 + H2 scores that the next map load
    // finalizes as a completed match. g_matchLive term: same rationale as the
    // cmd_tech_pause gate — only the live intermission window needs refusing.
    if (g_matchLive && is_in_intermission()) return SETSTATE_GATE_INTERMISSION;
    return SETSTATE_GATE_OK;
}

// Do the four score numbers describe a reachable match state? Also derives the
// 2nd-half split (populated even on rejection — the caller prints it). Pure
// arithmetic, no state reads; shared with the test-mode rcon.
stock SetStateScores:setstate_validate_scores(half, allies, axis, h1t1, h1t2, &t1h2, &t2h2) {
    t1h2 = 0;
    t2h2 = 0;
    if (half != 1 && half != 2) return SETSTATE_SCORES_BAD_HALF;
    if (half == 2) {
        // 2nd half sides are swapped: Allies = Team 2, Axis = Team 1
        t1h2 = axis - h1t1;
        t2h2 = allies - h1t2;
        if (t1h2 < 0 || t2h2 < 0) return SETSTATE_SCORES_NEGATIVE_H2;
    } else if (allies != h1t1 || axis != h1t2) {
        // 1st half: cumulative totals ARE the 1st-half scores in progress
        // (team1 = Allies), so the pairs must agree.
        return SETSTATE_SCORES_H1_MISMATCH;
    }
    return SETSTATE_SCORES_OK;
}

// .setstate <half> <allies> <axis> <h1team1> <h1team2>
// Direct override of half/score state — recovery tool for a match whose state
// machine lost track of reality (e.g. halftime context lost, state re-grafted
// onto a fresh .ktp). allies/axis are the CURRENT cumulative scoreboard totals;
// h1team1/h1team2 are 1st-half scores BY TEAM IDENTITY (team1 started as
// Allies, team2 as Axis — in the 2nd half sides are swapped).
// ADMIN_RCON + retype-to-confirm within 10s, keyed on slot AND authid.

public cmd_setstate(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) {
        client_print(id, print_chat, "[KTP] Access denied. Requires RCON admin.");
        return PLUGIN_HANDLED;
    }

    new name[32], sid[44], ip[32];
    get_user_name(id, name, charsmax(name));
    get_user_authid(id, sid, charsmax(sid));
    get_user_ip(id, ip, charsmax(ip), 1);

    // State gates re-run on the confirm pass too — the match can end or flip to
    // OT inside the 10-second window.
    switch (setstate_gate_reason()) {
        case SETSTATE_GATE_NOT_LIVE: {
            client_print(id, print_chat, "[KTP] No live match. Start the match first, then .setstate to correct it.");
            return PLUGIN_HANDLED;
        }
        case SETSTATE_GATE_OVERTIME: {
            client_print(id, print_chat, "[KTP] .setstate does not support overtime. Use .forcereset if needed.");
            return PLUGIN_HANDLED;
        }
        case SETSTATE_GATE_INTERMISSION: {
            client_print(id, print_chat, "[KTP] Half/map change in progress - wait for the next map to load, then .setstate.");
            return PLUGIN_HANDLED;
        }
    }

    // Parse ".setstate <half> <allies> <axis> <h1team1> <h1team2>" from chat args
    new args[128];
    read_args(args, charsmax(args));
    remove_quotes(args);
    trim(args);

    new tok[7][12];
    new count = explode_string(args, " ", tok, 7, 11);
    new bool:parseOk = (count == 6);  // command word + exactly 5 values
    new vals[5];
    if (parseOk) {
        for (new i = 0; i < 5; i++) {
            if (!setstate_parse_token(tok[i + 1], vals[i])) { parseOk = false; break; }
        }
    }
    if (!parseOk) {
        client_print(id, print_chat, "[KTP] Usage: .setstate <half> <allies> <axis> <h1team1> <h1team2> (whole numbers)");
        client_print(id, print_chat, "[KTP] allies/axis = current scoreboard totals. h1 scores are by TEAM: team1 started as Allies.");
        return PLUGIN_HANDLED;
    }

    new half = vals[0], allies = vals[1], axis = vals[2], h1t1 = vals[3], h1t2 = vals[4];

    // Consistency: the four scores must describe a possible match state.
    new t1h2 = 0, t2h2 = 0;
    switch (setstate_validate_scores(half, allies, axis, h1t1, h1t2, t1h2, t2h2)) {
        case SETSTATE_SCORES_BAD_HALF: {
            client_print(id, print_chat, "[KTP] Invalid half %d - must be 1 or 2.", half);
            return PLUGIN_HANDLED;
        }
        case SETSTATE_SCORES_NEGATIVE_H2: {
            client_print(id, print_chat, "[KTP] Rejected: totals minus H1 give a negative 2nd-half score (team1 H2=%d, team2 H2=%d).", t1h2, t2h2);
            client_print(id, print_chat, "[KTP] Those numbers are inconsistent - re-check the H1 split against the scoreboard.");
            log_ktp("event=SETSTATE_REJECTED reason=negative_h2 by='%s' steamid=%s half=%d allies=%d axis=%d h1=%d,%d",
                    name, safe_sid(sid), half, allies, axis, h1t1, h1t2);
            return PLUGIN_HANDLED;
        }
        case SETSTATE_SCORES_H1_MISMATCH: {
            client_print(id, print_chat, "[KTP] Rejected: in half 1 the totals ARE the H1 scores - use .setstate 1 A X A X.");
            log_ktp("event=SETSTATE_REJECTED reason=h1_mismatch by='%s' steamid=%s allies=%d axis=%d h1=%d,%d",
                    name, safe_sid(sid), allies, axis, h1t1, h1t2);
            return PLUGIN_HANDLED;
        }
    }

    // Confirmation: same slot, same authid, same values, within 10 seconds.
    // The negative-delta guard covers a stale pending surviving into a new map's
    // reset gametime (plugin_init also clears the latch).
    new Float:now = get_gametime();
    if (g_setStatePending == id && now >= g_setStateTime && (now - g_setStateTime) < 10.0) {
        if (!equal(sid, g_setStatePendingSid)) {
            // Slot recycled to a different person inside the window — refuse and reset
            log_ktp("event=SETSTATE_IDENTITY_MISMATCH slot=%d expected_sid=%s got_sid=%s",
                    id, safe_sid(g_setStatePendingSid), safe_sid(sid));
            g_setStatePending = 0;
            g_setStatePendingSid[0] = EOS;
            client_print(id, print_chat, "[KTP] Pending confirmation belonged to a different player. Start over.");
            return PLUGIN_HANDLED;
        }
        if (half == g_setStateArgs[0] && allies == g_setStateArgs[1] && axis == g_setStateArgs[2]
            && h1t1 == g_setStateArgs[3] && h1t2 == g_setStateArgs[4]) {
            g_setStatePending = 0;
            g_setStatePendingSid[0] = EOS;
            g_setStateTime = 0.0;
            execute_setstate(id, name, sid, ip, half, allies, axis, h1t1, h1t2, t1h2, t2h2);
            return PLUGIN_HANDLED;
        }
        // Same admin, different values — fall through and re-arm with the new values
    }

    // First request (or changed values) - arm the window and echo the arithmetic
    g_setStatePending = id;
    copy(g_setStatePendingSid, charsmax(g_setStatePendingSid), sid);
    g_setStateTime = now;
    g_setStateArgs[0] = half;
    g_setStateArgs[1] = allies;
    g_setStateArgs[2] = axis;
    g_setStateArgs[3] = h1t1;
    g_setStateArgs[4] = h1t2;

    update_match_scores_from_dodx();
    announce_all("*** SETSTATE requested by %s ***", name);
    announce_all("Will set: half %d | Scoreboard: Allies %d - %d Axis", half, allies, axis);
    announce_all("1st half by team: %s %d - %d %s", g_team1Name, h1t1, h1t2, g_team2Name);
    if (half == 2) {
        announce_all("Derived 2nd half: %s %d - %d %s", g_team1Name, t1h2, t2h2, g_team2Name);
    }
    announce_all("Currently: half %d | Allies %d - %d Axis | H1 %d-%d",
        g_currentHalf, g_matchScore[1], g_matchScore[2], g_firstHalfScore[1], g_firstHalfScore[2]);
    announce_all("Type the exact same .setstate command again within 10 seconds to confirm.");

    log_ktp("event=SETSTATE_REQUESTED by='%s' steamid=%s ip=%s new_half=%d new_score=%d-%d new_h1=%d,%d derived_h2=%d,%d cur_half=%d cur_score=%d-%d cur_h1=%d,%d",
            name, safe_sid(sid), ip[0] ? ip : "NA", half, allies, axis, h1t1, h1t2, t1h2, t2h2,
            g_currentHalf, g_matchScore[1], g_matchScore[2], g_firstHalfScore[1], g_firstHalfScore[2]);

    return PLUGIN_HANDLED;
}

stock execute_setstate(id, const name[], const sid[], const ip[], half, allies, axis, h1t1, h1t2, t1h2, t2h2) {
    #pragma unused id

    // Capture pre-override state for the audit trail
    update_match_scores_from_dodx();
    log_ktp("event=SETSTATE_EXECUTED by='%s' steamid=%s ip=%s match_id='%s' map=%s old_half=%d old_score=%d-%d old_h1=%d,%d new_half=%d new_score=%d-%d new_h1=%d,%d derived_h2=%d,%d",
            name, safe_sid(sid), ip[0] ? ip : "NA", g_matchId, g_currentMap,
            g_currentHalf, g_matchScore[1], g_matchScore[2], g_firstHalfScore[1], g_firstHalfScore[2],
            half, allies, axis, h1t1, h1t2, t1h2, t2h2);

    new oldHalf = g_currentHalf;
    g_currentHalf = half;
    g_matchScore[1] = allies;
    g_matchScore[2] = axis;
    g_firstHalfScore[1] = h1t1;
    g_firstHalfScore[2] = h1t2;

    // Side identity must match the half or announcements/score displays invert
    // (same mapping the h2 restore path applies)
    if (half == 2) {
        copy(g_teamName[1], charsmax(g_teamName[]), g_team2Name);
        copy(g_teamName[2], charsmax(g_teamName[]), g_team1Name);
    } else {
        copy(g_teamName[1], charsmax(g_teamName[]), g_team1Name);
        copy(g_teamName[2], charsmax(g_teamName[]), g_team2Name);
    }

    // Scoreboard: immediate write when gamerules is valid; otherwise fall back
    // to the deferred pending-score path (never a bare dodx_set_team_score in a
    // changelevel window). Unlike execute_restart_half the deferred write is
    // NOT armed unconditionally — there is no round restart here, so a delayed
    // re-broadcast would revert any flag capped in the interim.
    #if defined HAS_DODX
    if (dodx_has_gamerules()) {
        dodx_set_team_score(1, allies);
        dodx_set_team_score(2, axis);
        // The written totals include the first half. A restore still queued from
        // go-live or .restarthalf would put the old first half back over them.
        remove_task(g_taskScoreRestoreId);
        if (half == 2) set_reg_score_base();
        else clear_reg_score_base();
    } else {
        clear_reg_score_base();
        g_pendingScoreAllies = allies;
        g_pendingScoreAxis = axis;
        schedule_score_restoration();
        log_ktp("event=SETSTATE_SCORE_DEFERRED reason=no_gamerules allies=%d axis=%d", allies, axis);
    }
    #endif

    // Persist so the corrected state survives a map change — same canonical key
    // set as the halftime save block. MODE stays "h2" for a live regulation
    // match in either half (the restore path disambiguates by H2 scores).
    new buf[32];
    set_localinfo(LOCALINFO_MATCH_ID, g_matchId);
    set_localinfo(LOCALINFO_MATCH_MAP, g_matchMap);
    set_localinfo(LOCALINFO_MODE, "h2");
    set_localinfo(LOCALINFO_LIVE, "1");
    format_state(buf, charsmax(buf),
        g_pauseCountTeam[1], g_pauseCountTeam[2],
        g_techBudget[1], g_techBudget[2]);
    set_localinfo(LOCALINFO_STATE, buf);
    format_scores(buf, charsmax(buf), g_firstHalfScore[1], g_firstHalfScore[2]);
    set_localinfo(LOCALINFO_H1_SCORES, buf);
    if (half == 2) {
        // The totals include the 1st half, so the saved base does too, even while a
        // deferred restore is queued: a map change wipes that task before it sets one.
        persist_h2_and_reg_base(allies, axis, h1t2, h1t1);
    } else {
        // A stale H2 row would make the restore path treat half 1 as a finished match
        set_localinfo(LOCALINFO_H2_SCORES, "");
        set_localinfo(LOCALINFO_REG_BASE, "");
    }
    set_localinfo(LOCALINFO_TEAMNAME1, g_team1Name);
    set_localinfo(LOCALINFO_TEAMNAME2, g_team2Name);
    set_localinfo(LOCALINFO_MATCH_TYPE, fmt("%d", _:g_matchType));

    log_ktp("event=SETSTATE_CONTEXT_SAVED match_id=%s mode=h2 live=1 h1=%d,%d team1=%s team2=%s",
            g_matchId, g_firstHalfScore[1], g_firstHalfScore[2], g_team1Name, g_team2Name);

    announce_all("========================================");
    announce_all("*** MATCH STATE SET by %s ***", name);
    announce_all("Half: %d | Scoreboard: Allies %d - %d Axis", half, allies, axis);
    announce_all("1st half: %s %d - %d %s", g_team1Name, h1t1, h1t2, g_team2Name);
    if (half == 2) {
        announce_all("2nd half so far: %s %d - %d %s", g_team1Name, t1h2, t2h2, g_team2Name);
    }
    announce_all("========================================");

    // Score observers cache the side map per half, so a half change must re-send it.
    if (oldHalf != half) {
        emit_match_side_map(half);
    }

    // Deferred Discord notification (phase pattern, unique task id)
    copy(g_setStateByName, charsmax(g_setStateByName), name);
    remove_task(g_taskSetStateDiscordId);
    set_task(0.2, "task_setstate_discord", g_taskSetStateDiscordId);
}

// =============== Deferred setstate Discord (0.2s) ===============
public task_setstate_discord() {
    if (!g_matchLive) return;

    if (g_discordRelayUrl[0] && !g_disableDiscord) {
        new discordDesc[256];
        formatex(discordDesc, charsmax(discordDesc),
            "**%s** manually set match state.^n^n**Half:** %d^n**Scoreboard:** Allies %d - %d Axis^n**1st Half:** %s %d - %d %s",
            g_setStateByName, g_currentHalf, g_matchScore[1], g_matchScore[2],
            g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
        // Match-type routing on purpose, unlike the other admin embeds: .setstate
        // corrects a LIVE match, so it belongs in that match's channel.
        send_discord_simple_embed("<:KTP:1002382703020212245> Match State Set", discordDesc, DISCORD_COLOR_ORANGE);
    }
}

// ========== BLOCKED-CVAR REFUSAL ==========

stock bool: cvar_block_applies() {
    if (!g_cvarBlockedCvarTypes) return false;
    return (get_pcvar_num(g_cvarBlockedCvarTypes) & (1 << _:g_matchType)) != 0;
}

// Team 0 counts only for a rostered player still loading after a map change;
// a spectator (team 3) is never on a match team, so spectating always releases a hold.
stock bool: on_match_team(id) {
    new tid = get_user_team_id(id);
    return tid == 1 || tid == 2 || (tid == 0 && g_secondHalfPending && get_player_roster_team(id) > 0);
}

// The library is not enough: a checker that failed after plugin_natives keeps its
// native bound, and AMXX pauses the CALLER on a call into a non-running plugin.
// A failed load's title is "unknown", so the title lookup only matches one that ran.
stock bool: cvar_bridge_available() {
    if (!LibraryExists(KTP_CVAR_LIBRARY, LibType_Library)) return false;
    new pid = is_plugin_loaded(KTP_CVAR_PLUGIN_TITLE);
    if (pid < 0) return false;
    new file[2], title[2], version[2], author[2], status[16];
    get_plugin(pid, file, 0, title, 0, version, 0, author, 0, status, charsmax(status));
    return equal(status, "running") || equal(status, "debug");
}

// Only call after cvar_bridge_available(). Returns the number of blocked cvars.
stock cvar_block_lookup(id, cvar[], cvarLen, required[], requiredLen) {
    cvar[0] = EOS;
    required[0] = EOS;
    return ktp_cvar_get_blocked(id, cvar, cvarLen, required, requiredLen);
}

stock tell_cvar_block_fix(id, const cvar[], const required[]) {
    client_print(id, print_chat, "[KTP] You cannot ready: your client is blocking cvar corrections (%s).", cvar);
    client_print(id, print_chat, "[KTP] In console type: cl_filterstuffcmd 0; %s %s -- wait a few seconds, then .ready again.", cvar, required);
}

// Un-readies and names every blocked player on a team. Returns how many.
stock hold_golive_for_cvar_blocks() {
    new ids[32], num, held = 0;
    get_match_participants(ids, num);
    for (new i = 0; i < num; i++) {
        new p = ids[i];
        if (!on_match_team(p)) continue;

        new bcvar[32], breq[16];
        if (cvar_block_lookup(p, bcvar, charsmax(bcvar), breq, charsmax(breq)) <= 0) continue;

        held++;
        new bool:wasReady = g_ready[p];
        g_ready[p] = false;
        new name[32], sid[44], ip[32], team[16];
        get_identity(p, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team));
        log_ktp("event=GOLIVE_BLOCKED_PLAYER player='%s' steamid=%s cvar=%s was_ready=%d",
                name, safe_sid(sid), bcvar, wasReady ? 1 : 0);
        announce_all("Match held: %s is blocking cvar corrections (%s). Once they fix it, spectate or leave, any ready player types .ready.", name, bcvar);
        tell_cvar_block_fix(p, bcvar, breq);
    }
    return held;
}

// ========== READY/LIVE COMMANDS ==========

// ----- Ready / NotReady / Status -----

// =============== cmd_ready (re-inlined in 0.10.119, see history below) ===============
// 0.10.114 (2026-04-23) split this into 5 public helpers (`_cmd_ready_prechecks`,
// `_cmd_ready_identity`, `_cmd_ready_track_captain`, `_cmd_ready_update_roster`,
// `_cmd_ready_broadcast`) for AMXX function-level profiler diagnosis of the
// recurring ~163ms `will_start=0` mid-count `.rdy` spikes (6 events on NY2/NY3
// clustered tightly at 163ms ± 0.5ms, suspected sync HTTPS / disk / peer-plugin
// hook).
//
// 0.10.119 (2026-04-28) re-inlined them. Verdict: JIT activation alone (fleet-
// wide `debug` flag strip 2026-04-23 → 03:00 ET 2026-04-24 restart) killed the
// spikes. 96h post-JIT grep including Sunday 2026-04-27 matchday: 0 events
// fleet-wide vs ~6 expected at pre-JIT baseline (~1.5/day). Helpers were
// vestigial — AMXX function profiler is debug-flag-gated and that's stripped
// fleet-wide; the engine-level [KTP_OPCODE] alert (which IS what generated the
// pre-JIT data) fires on the outer cmd_ready directly and remains functional
// if a regression ever reintroduces the spikes.
//
// Lesson: this whole episode was a JIT problem masquerading as a Pawn-logic
// problem. The 163ms cost was Pawn-compute-dominant (announce_all loop, log
// formatting, get_ready_counts 32-slot scan) running interpreted; JIT made
// each ~5-10× cheaper, dropping the path well below the alert threshold.
public cmd_ready(id) {
    // NOTE: ktp_sync_config_from_cvars() removed here for performance
    // CVARs are synced at plugin_cfg and when configs are executed

    // --- Pre-checks: pending / connected / already-ready gates ---
    if (!g_matchPending) {
        client_print(id, print_chat, "[KTP] No pending match. Use .ktp, .draft, .12man, or .scrim to begin.");
        return PLUGIN_HANDLED;
    }
    if (!is_user_connected(id)) return PLUGIN_HANDLED;
    if (!on_match_team(id)) {
        client_print(id, print_chat, "[KTP] Join Allies or Axis before you .ready.");
        return PLUGIN_HANDLED;
    }
    if (g_ready[id]) {
        // After a hold, a fixed or departed blocked player leaves nobody else able to start it.
        if (!g_cvarGoliveHeld) {
            client_print(id, print_chat, "[KTP] You are already READY.");
            return PLUGIN_HANDLED;
        }
        g_ready[id] = false;
    }
    if (on_match_team(id) && cvar_block_applies() && cvar_bridge_available()) {
        new bcvar[32], breq[16];
        if (cvar_block_lookup(id, bcvar, charsmax(bcvar), breq, charsmax(breq)) > 0) {
            new rname[32], rsid[44], rip[32], rteam[16];
            get_identity(id, rname, charsmax(rname), rsid, charsmax(rsid), rip, charsmax(rip), rteam, charsmax(rteam));
            log_ktp("event=READY_REFUSED_CVAR_BLOCKED player='%s' steamid=%s cvar=%s match_type=%d",
                    rname, safe_sid(rsid), bcvar, _:g_matchType);
            tell_cvar_block_fix(id, bcvar, breq);
            return PLUGIN_HANDLED;
        }
    }
    g_ready[id] = true;

    // --- Identity lookup + READY log ---
    new name[32], sid[44], ip[32], team[16];
    get_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team));
    log_ktp("event=READY player='%s' steamid=%s ip=%s team=%s map=%s", name, safe_sid(sid), ip[0]?ip:"NA", team, g_currentMap);

    // --- Half-captain tracking (first .ready per team identity this half) ---
    // 2nd-half / OT use roster-based team identity; 1st-half uses game team directly.
    new tid = get_user_team(id);
    new captainTeamId;
    if (g_secondHalfPending) {
        new rosterTeam = get_player_roster_team(id);
        if (rosterTeam > 0) {
            captainTeamId = rosterTeam;
        } else {
            // Not yet in the roster: map current side back to roster identity
            // the same way the roster write does (see team1_current_side —
            // this branch only runs while g_secondHalfPending, where the
            // helper returns the swapped/OT side).
            captainTeamId = g_inOvertime ? ((tid == team1_current_side()) ? 1 : 2) : ((tid == 1) ? 2 : 1);
        }
    } else {
        captainTeamId = tid;
    }
    if (captainTeamId == 1 && !g_halfCaptain1_name[0]) {
        copy(g_halfCaptain1_name, charsmax(g_halfCaptain1_name), name);
        copy(g_halfCaptain1_sid, charsmax(g_halfCaptain1_sid), sid);
        log_ktp("event=HALF_CAPTAIN_SET team=1 player='%s' steamid=%s", name, safe_sid(sid));
    } else if (captainTeamId == 2 && !g_halfCaptain2_name[0]) {
        copy(g_halfCaptain2_name, charsmax(g_halfCaptain2_name), name);
        copy(g_halfCaptain2_sid, charsmax(g_halfCaptain2_sid), sid);
        log_ktp("event=HALF_CAPTAIN_SET team=2 player='%s' steamid=%s", name, safe_sid(sid));
    }

    // --- Persistent match roster update (sides swapped in 2nd half / per OT round) ---
    new rosterTeamId;
    if (g_inOvertime) {
        // OT: team 1 is on side g_otTeam1StartsAs this round (sides swap each
        // round) — keyed on the shared team1_current_side() helper.
        rosterTeamId = (tid == team1_current_side()) ? 1 : 2;
    } else if (g_secondHalfPending || g_currentHalf == 2) {
        rosterTeamId = (tid == 1) ? 2 : 1;
    } else {
        rosterTeamId = tid;
    }
    if (rosterTeamId == 1 || rosterTeamId == 2) {
        if (add_to_match_roster(name, sid, rosterTeamId)) {
            log_ktp("event=ROSTER_PLAYER_ADDED player='%s' steamid=%s team=%d (2nd_half=%d)", name, safe_sid(sid), rosterTeamId, g_secondHalfPending ? 1 : 0);
        }
    }

    // --- Count readies, broadcast chat announcement, log READY_CHECK ---
    new alliesPlayers, axisPlayers, alliesReady, axisReady;
    get_ready_counts(alliesPlayers, axisPlayers, alliesReady, axisReady);
    new need = get_required_ready_count();
    announce_all("%s [%s] is READY. Allies %d/%d | Axis %d/%d (need %d each).", name, sid, alliesReady, alliesPlayers, axisReady, axisPlayers, need);
    // Solo exception (override armed, steamid-gated): total readies across both
    // teams >= need (need==1 under override) — lets ONE tester drive the full
    // production go-live (exec_map_config + mp_clan_restartround + countdown +
    // engine timer rebase) for HUD/broadcast validation. Production-inert:
    // g_readyOverride is off by default and reset on match reset.
    new bool:bothTeamsReady = (alliesReady >= need && axisReady >= need);
    new bool:willStart = bothTeamsReady
        || (g_readyOverride && alliesReady + axisReady >= need);
    log_ktp("event=READY_CHECK allies_ready=%d axis_ready=%d need=%d will_start=%d",
            alliesReady, axisReady, need, willStart ? 1 : 0);

    // Last check before go-live. A ready player can become blocked after readying,
    // and a player on a team who never readied still plays once the rest are
    // ready, so both hold the match. The blocked player clears it with .ready.
    if (willStart) {
        new held = (cvar_block_applies() && cvar_bridge_available()) ? hold_golive_for_cvar_blocks() : 0;
        g_cvarGoliveHeld = held > 0;
        if (held > 0) {
            log_ktp("event=GOLIVE_HELD_CVAR_BLOCKED blocked=%d allies_ready=%d axis_ready=%d need=%d",
                    held, alliesReady, axisReady, need);
            return PLUGIN_HANDLED;
        }
    }

    // A pickup that reached ready-up before a reservation began must not go live inside it.
    if (willStart && resv_golive_refused()) return PLUGIN_HANDLED;

    // A pickup's 2nd half never starts on a server whose block is active: it moves or ends.
    if (willStart && handoff_h2_refused()) return PLUGIN_HANDLED;
    // A 2nd half moved here needs enough of the first half's players on each team.
    if (willStart && handoff_roster_short()) return PLUGIN_HANDLED;

    // Start match when both teams have enough ready players (or solo override)
    if (willStart) {
        if (!bothTeamsReady) {
            log_ktp("event=SOLO_OVERRIDE_GOLIVE allies_ready=%d axis_ready=%d need=%d",
                    alliesReady, axisReady, need);
        }
        // Initialize OT state for explicit OT match types (.ktpOT, .draftOT).
        // Done SYNC because subsequent logic (halfText branch, OT scoreboard restore)
        // reads g_inOvertime / g_otRound in this same frame.
        // Guard on !g_inOvertime: restored OT rounds (2+) already carry their round
        // number, side, and running scores from localinfo — re-running this block
        // would reset g_otRound to 1, wipe the OT totals, cancel the side swap, and
        // mint a fresh match ID mid-match. Only the first .ktpOT/.draftOT round (no
        // OT state yet) should initialize here.
        if (!g_inOvertime && (g_matchType == MATCH_TYPE_KTP_OT || g_matchType == MATCH_TYPE_DRAFT_OT)) {
            g_inOvertime = true;
            g_otRound = 1;
            g_secondHalfPending = false;  // Fresh OT match, not awaiting 2nd half
            g_regulationScore[1] = 0;     // Independent OT - no regulation scores
            g_regulationScore[2] = 0;
            g_otTeam1StartsAs = 1;        // Team 1 starts as Allies
            g_otScoreBase[1] = 0;
            g_otScoreBase[2] = 0;
            // Seed both budgets here. The H1 seed block no longer runs for OT, and
            // without this an OT round-2 pending window opens at zero budget --
            // denying .tech exactly when someone who dropped on the map change
            // needs it. OT carries its own budget, separate from regulation.
            g_techBudget[1]   = g_techBudgetSecs;
            g_techBudget[2]   = g_techBudgetSecs;
            g_otTechBudget[1] = g_techBudgetSecs;
            g_otTechBudget[2] = g_techBudgetSecs;
            // EXPLICIT_OT_INIT sets g_inOvertime in this same frame, ~250 lines before
            // the 1st-half seed block -- so that block's !g_inOvertime gate skips these
            // two for round 1 as well. Do them here or a stale roster pins players to
            // the previous match's team identity (add_to_match_roster refuses a SteamID
            // already in either roster, and the Phase-2 snapshot cannot repair it), and
            // stale scores survive because update_match_scores_from_dodx keeps its
            // cached value when gamerules is unavailable.
            reset_match_scores();
            clear_match_roster();
            // Same reasoning for the embed identity — an abandoned match leaves
            // its Discord ids in localinfo and restore repopulates them.
            clear_discord_match_identity();
            // Clear any previous OT scores (2D array)
            for (new r = 0; r < sizeof g_otScores; r++) {
                g_otScores[r][0] = 0;
                g_otScores[r][1] = 0;
                g_otScores[r][2] = 0;
            }
            log_ktp("event=EXPLICIT_OT_INIT match_type=%d ot_round=1", _:g_matchType);
        }

        // KTP v0.10.113: Defer the expensive server_cmd + server_exec sequence
        // (exec_map_config parses a config file with dozens of cvar sets + restart
        // round broadcast) to +0.05s. Fleet telemetry on 2026-04-18 showed 140-
        // 162ms KTP_OPCODE spikes on `say .rdy` / `say .ready` — match-start .ready
        // handlers were synchronously running exec_map_config + restartround inside
        // the client's clc_stringcmd dispatch, blocking the player's packet frame.
        // Moving to a deferred task lets cmd_ready return cleanly and puts the
        // config/restart work on a profile-frame of its own (visible as [KTP_SPIKE]
        // with no corresponding KTP_OPCODE, which cleanly identifies it).
        //
        // The 0.05s delay is invisible to players: a 50ms shift between the .rdy
        // response and the countdown start is not perceptible. Phase 1 (stats
        // flush, 0.1s) and Phase 2 (Discord + roster, 0.2s) still fire after this
        // in the intended order.
        remove_task(g_taskMatchConfigApplyId);
        g_scoreRestoreAfterConfig = false;
        set_task(0.05, "task_apply_match_config_and_start", g_taskMatchConfigApplyId);

        // Build captain fields (no team-tag inference)
        new c1n[64], c2n[64];
        new c1t = g_captain1_team, c2t = g_captain2_team;
        copy(c1n, charsmax(c1n), g_captain1_name[0] ? g_captain1_name : "-");
        copy(c2n, charsmax(c2n), g_captain2_name[0] ? g_captain2_name : "-");

        // A continuation half with no match id is unrecoverable, not merely
        // untidy: every log line would carry `match_id=` empty, and hlstats'
        // getProperties reads past an empty quoted field into the next one and
        // invents an id from it. Refuse the continuation and start a fresh
        // match instead — the half still gets played, under an id that exists.
        if (g_secondHalfPending && !g_matchId[0]) {
            log_ktp("event=CONTINUATION_REFUSED reason=empty_match_id map=%s overtime=%d",
                    g_currentMap, g_inOvertime ? 1 : 0);
            announce_all("Previous match context was lost - starting a NEW match.");
            g_secondHalfPending = false;
            // Clearing g_inOvertime is load-bearing, not tidiness: the fresh-match
            // branch below gates reset_match_scores() + clear_match_roster() on
            // !g_inOvertime, so leaving it set starts the new match on the dead
            // one's scores and roster.
            g_inOvertime = false;
            g_otRound = 0;
            // The dead match's SCORE keys outlive it — the deferred Phase-2 save
            // rewrites identity but not these, so abandoning the fresh match would
            // report the dead one's half-1 scores under the new id.
            set_localinfo(LOCALINFO_H1_SCORES, "");
            set_localinfo(LOCALINFO_H2_SCORES, "");
            set_localinfo(LOCALINFO_REG_BASE, "");
            set_localinfo(LOCALINFO_REG_SCORES, "");
            set_localinfo(LOCALINFO_OT_SCORES, "");
            set_localinfo(LOCALINFO_OT_STATE, "");
        }

        // Half tracking: Determine if this is 1st half, 2nd half, or OT round
        new halfText[16];
        if (g_inOvertime && g_secondHalfPending && equali(g_matchMap, g_currentMap)) {
            // OVERTIME ROUND
            g_secondHalfPending = false;
            g_currentHalf = OT_HALF_BASE + g_otRound;
            g_otScoreBase[1] = 0;  // stays 0 unless the restore below actually runs
            g_otScoreBase[2] = 0;
            formatex(halfText, charsmax(halfText), "OT%d", g_otRound);

            // Calculate running OT totals
            new team1OtTotal = 0, team2OtTotal = 0;
            for (new r = 1; r < g_otRound; r++) {
                team1OtTotal += g_otScores[r][1];
                team2OtTotal += g_otScores[r][2];
            }

            // Announce OT round start
            announce_all("=== OVERTIME ROUND %d STARTING ===", g_otRound);
            announce_all("Regulation: %s %d - %d %s (TIED)", g_team1Name, g_regulationScore[1], g_regulationScore[2], g_team2Name);
            if (g_otRound > 1) {
                announce_all("OT Score: %s %d - %d %s", g_team1Name, team1OtTotal, team2OtTotal, g_team2Name);
            }

            // Announce side assignments
            if (g_otTeam1StartsAs == 1) {
                announce_all("%s = Allies | %s = Axis", g_team1Name, g_team2Name);
            } else {
                announce_all("%s = Axis | %s = Allies", g_team1Name, g_team2Name);
            }
            announce_all("%d-minute overtime round - first to break the tie wins!", ktp_ot_timelimit_mins());

            // =============== Restore grand total scores to scoreboard ===============
            // Grand total = regulation + all previous OT rounds
            new team1GrandTotal = g_regulationScore[1] + team1OtTotal;
            new team2GrandTotal = g_regulationScore[2] + team2OtTotal;

            #if defined HAS_DODX
            if (dodx_has_gamerules()) {
                // Map team identity to current side
                new alliesScore, axisScore;
                if (g_otTeam1StartsAs == 1) {
                    // Team 1 is Allies, Team 2 is Axis
                    alliesScore = team1GrandTotal;
                    axisScore = team2GrandTotal;
                } else {
                    // Team 1 is Axis, Team 2 is Allies
                    alliesScore = team2GrandTotal;
                    axisScore = team1GrandTotal;
                }

                // Sync g_matchScore for embed calculations
                g_matchScore[1] = alliesScore;
                g_matchScore[2] = axisScore;

                // Round end subtracts this to get THIS round's score.
                g_otScoreBase[1] = alliesScore;
                g_otScoreBase[2] = axisScore;

                log_ktp("event=OT_SCOREBOARD_RESTORE round=%d allies=%d axis=%d team1_total=%d team2_total=%d",
                        g_otRound, alliesScore, axisScore, team1GrandTotal, team2GrandTotal);

                // Use deferred restoration to avoid crashes
                g_pendingScoreAllies = alliesScore;
                g_pendingScoreAxis = axisScore;
                g_scoreRestoreAfterConfig = true;

                announce_all(">>> Scoreboard updated with grand totals <<<");
            }
            #endif
            // ===================================================================
        }
        else if (g_secondHalfPending && equali(g_matchMap, g_currentMap)) {
            // Same map as previous half, and we're expecting 2nd half
            g_currentHalf = 2;
            g_secondHalfPending = false;
            copy(halfText, charsmax(halfText), "2nd half");
            clear_reg_score_base();  // stays 0 unless the delayed restore verifies
            persist_reg_score_base();

            // Announce 2nd half with team side swap and first half scores
            announce_all("=== 2nd HALF STARTING ===");
            announce_all("Teams are switching sides!");
            // g_team1Name = team that started as Allies (now on Axis)
            // g_team2Name = team that started as Axis (now on Allies)
            // g_firstHalfScore[1] = Team 1's first half score, g_firstHalfScore[2] = Team 2's first half score
            announce_all("1st Half Score: %s %d - %d %s", g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
            announce_all("%s is now playing as Allies", g_team2Name);
            announce_all("%s is now playing as Axis", g_team1Name);

            // =============== KTP: Restore 1st half scores to scoreboard ===============
            // When 2nd half starts, teams have swapped sides:
            // - Current Allies = Team 2 (was Axis in 1st half) -> their 1st half score = g_firstHalfScore[2]
            // - Current Axis = Team 1 (was Allies in 1st half) -> their 1st half score = g_firstHalfScore[1]
            // NOTE: We use delayed restoration because the game resets scores on round restart
            #if defined HAS_DODX
            if (dodx_has_gamerules()) {
                // Immediate set only (NO broadcast - players not connected yet during map load)
                // The delayed tasks will broadcast once the game is stable
                dodx_set_team_score(1, g_firstHalfScore[2]);
                dodx_set_team_score(2, g_firstHalfScore[1]);

                // Sync g_matchScore immediately so embed calculations are correct
                // At 2nd half start, scoreboard = 1st half scores (2nd half portion = 0-0)
                g_matchScore[1] = g_firstHalfScore[2];  // Allies = Team 2's 1st half
                g_matchScore[2] = g_firstHalfScore[1];  // Axis = Team 1's 1st half

                log_ktp("event=SCOREBOARD_RESTORED allies_score=%d axis_score=%d (team2_1st=%d, team1_1st=%d)",
                        g_firstHalfScore[2], g_firstHalfScore[1], g_firstHalfScore[2], g_firstHalfScore[1]);

                // Set pending scores for delayed restoration
                g_pendingScoreAllies = g_firstHalfScore[2];  // Allies = Team 2's 1st half
                g_pendingScoreAxis = g_firstHalfScore[1];    // Axis = Team 1's 1st half

                // Delayed restoration, armed after the map config (round restart resets scores)
                g_scoreRestoreAfterConfig = true;

                // Chat announcement only - HUD will be shown by the match start HUD below
                announce_all(">>> Scoreboard updated with 1st half scores <<<");
            } else {
                log_ktp("event=SCOREBOARD_RESTORE_SKIPPED reason=gamerules_unavailable");
            }
            #endif
            // ===================================================================
        } else {
            // New match, first half

            // =============== KTP: HLStatsX Stats Integration ===============
            // If we were expecting 2nd half but got a different map, the previous
            // match was abandoned. Log KTP_MATCH_END for proper stats closure.
            if (g_secondHalfPending && g_matchId[0]) {
                // Previous match was abandoned after 1st half - close it for both
                // sinks. The AC half was missing here (same orphan class as .cancel).
                // Note this path keeps the "reason" key, not "status" — preserved
                // verbatim rather than unified.
                ktp_match_teardown_notify(g_matchId, g_matchMap, "match_abandoned", "reason", "abandoned");
                // g_matchType is already the new match's; _ktp_mtyp still holds this one's until go-live saves.
                new abandonedType[4];
                get_localinfo(LOCALINFO_MATCH_TYPE, abandonedType, charsmax(abandonedType));
                fire_match_aborted(g_matchId, g_matchMap, "abandoned", abandonedType[0] ? str_to_num(abandonedType) : -1);
                log_ktp("event=MATCH_ABANDONED previous_map=%s new_map=%s match_id=%s", g_matchMap, g_currentMap, g_matchId);
            }
            // ===============================================================

            // EXPLICIT_OT_INIT clears g_secondHalfPending, so a fresh .ktpOT /
            // .draftOT reaches this branch with g_inOvertime already set — it is
            // a new match whose first period is OT round 1, not a first half.
            g_secondHalfPending = false;
            copy(g_matchMap, charsmax(g_matchMap), g_currentMap);
            generate_match_id();
            if (g_inOvertime) {
                g_currentHalf = OT_HALF_BASE + g_otRound;
                formatex(halfText, charsmax(halfText), "OT%d", g_otRound);
            } else {
                g_currentHalf = 1;
                copy(halfText, charsmax(halfText), "1st half");
            }
        }

        // Half captains for logging (first .ready per team this half)
        // Falls back to original captains if not set (1st half scenario)
        new hc1n[64], hc2n[64];
        copy(hc1n, charsmax(hc1n), g_halfCaptain1_name[0] ? g_halfCaptain1_name : c1n);
        copy(hc2n, charsmax(hc2n), g_halfCaptain2_name[0] ? g_halfCaptain2_name : c2n);

        log_ktp("event=MATCH_START map=%s allies_ready=%d axis_ready=%d half_captain1='%s' half_captain2='%s' half=%s match_id=%s",
                g_currentMap, alliesReady, axisReady, hc1n, hc2n, halfText, g_matchId);

        // Use team names instead of generic "t1/t2" in captain display
        // g_teamName[1] = current Allies team name, g_teamName[2] = current Axis team name
        // c1t/c2t = captain's current side (1=Allies, 2=Axis), so use g_teamName[c1t]
        new c1TeamName[32], c2TeamName[32];
        copy(c1TeamName, charsmax(c1TeamName), (c1t >= 1 && c1t <= 2) ? g_teamName[c1t] : "?");
        copy(c2TeamName, charsmax(c2TeamName), (c2t >= 1 && c2t <= 2) ? g_teamName[c2t] : "?");
        // Chat announcement uses original captains (preserved for Discord/match record)
        announce_all("All players ready. Captains: %s (%s) vs %s (%s)", c1n, c1TeamName, c2n, c2TeamName);

        // Leave pending; clear ready UI/tasks
        g_matchPending = false;
        arrayset(g_ready, 0, sizeof g_ready);
        remove_task(g_taskPendingHudId);
        remove_task(g_taskUnreadyReminderId);
        ClearSyncHud(0, g_hudSync);  // Clear pending HUD immediately

        // First LIVE of this half → mark match live
        g_matchLive       = true;
        g_matchEnded      = false;  // Clear match-ended flag for new match
        g_inIntermission  = false;  // Clear intermission flag for new match
        g_changeLevelHandled = false;  // Reset changelevel guard - prevents stale flag from blocking half-end processing
        set_localinfo(LOCALINFO_LIVE, "1");  // Persist live state for abandoned match detection

        // Drop saves from the previous half in the SAME frame live flips on —
        // deferring this to Phase 1 left a ~100ms window where a rejoining
        // player's team-pick could restore stale cross-half rows (sides swap,
        // so the team-number gate alone doesn't block them).
        clear_saved_scores();

        // Set competitive mode indicator for other plugins (KTPCvarChecker)
        // Only .ktp and .ktpOT are competitive; 12man/scrim/draft are casual
        new isCompetitive = is_official_match_type(g_matchType) ? 1 : 0;
        set_cvar_num("ktp_match_competitive", isCompetitive);

        // Reset tech budgets only for NEW matches (1st half), not 2nd half continuation
        // Tech budget persists across halves (per-match budget, not per-half).
        // An OT round must never re-enter this block: it would refill the budget the
        // restore just brought back, and re-derive the team names from current sides
        // so round 3+ announces the wrong winner. OT carries its own half code, and
        // !g_inOvertime keeps that true even if something else forces the code to 1.
        if (g_currentHalf == 1 && !g_inOvertime) {
            g_techBudget[1]   = g_techBudgetSecs;
            g_techBudget[2]   = g_techBudgetSecs;
            // Reset match scores for new match (1st half only)
            reset_match_scores();
            // Clear roster for 1st half (capture deferred to Phase 2)
            clear_match_roster();
            // And the embed identity, for the same reason the roster is cleared:
            // an abandoned predecessor leaves its ids in localinfo.
            clear_discord_match_identity();
        }
        // Roster capture deferred to Phase 2 (task_deferred_discord_fwd) to reduce Phase 0 stall

        // =============== Deferred match start (3-phase) ===============
        // Heavy work is spread across multiple frames to avoid stalling the
        // player's command frame. The mp_clan_timer countdown hides 0.1-0.2s
        // delays from players.
        //
        // Phase 0 (this frame):  State changes, unpause, announcements, HUD
        // Phase 1 (0.1s):        Stats flush/reset, match ID setup
        // Phase 2 (0.2s):        Roster capture, hostname, Discord embed, forward, context save

        copy(g_deferredHalfText, charsmax(g_deferredHalfText), halfText);
        remove_task(g_taskDeferredStatsId);
        remove_task(g_taskDeferredDiscordFwdId);
        g_deferredDiscordFwdCount = 0;  // Arm for this match-start (gate in task_deferred_discord_fwd)
        copy(g_lastDeferredScheduleSrc, charsmax(g_lastDeferredScheduleSrc), "cmd_ready_all_ready");
        log_ktp("event=DEFERRED_FWD_SCHEDULED src=%s frame=%.3f match_id=%s",
            g_lastDeferredScheduleSrc, get_gametime(), g_matchId);
        set_task(0.1, "task_deferred_stats", g_taskDeferredStatsId);
        set_task(0.2, "task_deferred_discord_fwd", g_taskDeferredDiscordFwdId);

        log_ktp("event=HALF_START half=%s map=%s match_id=%s", halfText, g_currentMap, g_matchId);

        // Reset pause state — full session clear, not just the owner trio: a
        // pending-phase .tech that ends via go-live would otherwise leak
        // g_isTechPause/g_techPauseStartTime into the live half (mislabeling a
        // later ktp_pause as TECHNICAL and letting a .resume deduct a stale
        // interval). Pending-phase tech time is deliberately uncharged on this
        // exit — non-live tech pauses are never charged.
        clear_pause_session_state();

        // Go LIVE immediately - unpause if needed
        if (g_isPaused) {
            ktp_unpause_now("match_start");
        }
        announce_all("=== MATCH IS LIVE! ===");
        log_ktp("event=LIVE map=%s match_id=%s half=%s", g_currentMap, g_matchId, halfText);

        // Hostname update deferred to Phase 2 (task_deferred_discord_fwd)
        // If unpausing, ktp_unpause_now() already updated hostname above

        // HUD announcement for match half/OT start (all match types)
        {
            set_hudmessage(0, 255, 0, -1.0, 0.35, 0, 0.0, 8.0, 0.5, 0.5, -1);

            if (g_inOvertime) {
                // OT HUD: Show regulation + OT totals
                new team1OtTotal = 0, team2OtTotal = 0;
                for (new r = 1; r < g_otRound; r++) {
                    team1OtTotal += g_otScores[r][1];
                    team2OtTotal += g_otScores[r][2];
                }
                new team1Total = g_regulationScore[1] + team1OtTotal;
                new team2Total = g_regulationScore[2] + team2OtTotal;

                show_hudmessage(0, "%s (%d)  vs  %s (%d)^n^nOvertime Round %d",
                    g_team1Name, team1Total, g_team2Name, team2Total, g_otRound);
            } else {
                // Regulation HUD
                new score1 = 0, score2 = 0;
                if (g_currentHalf == 2) {
                    score1 = g_firstHalfScore[1];
                    score2 = g_firstHalfScore[2];
                }
                show_hudmessage(0, "%s (%d)  vs  %s (%d)^n^n%s",
                    g_team1Name, score1, g_team2Name, score2,
                    g_currentHalf == 1 ? "1st Half" : "2nd Half");
            }
        }

        // Start periodic score tracking for all halves
        // - 1st half: persists scores to localinfo for 2nd half restoration
        // - 2nd half: keeps g_matchScore updated for .score command and match end detection
        start_periodic_score_save();

    }
    return PLUGIN_HANDLED;
}

public cmd_notready(id) {
    if (!g_matchPending) return PLUGIN_HANDLED;
    if (!is_user_connected(id)) return PLUGIN_HANDLED;
    if (!g_ready[id]) { client_print(id, print_chat, "[KTP] You were not marked READY."); return PLUGIN_HANDLED; }

    g_ready[id] = false;

    new name[32], sid[44], ip[32], team[16], map[32];
    get_full_identity(id, name, charsmax(name), sid, charsmax(sid), ip, charsmax(ip), team, charsmax(team), map, charsmax(map));
    log_ktp("event=NOTREADY player='%s' steamid=%s ip=%s team=%s map=%s", name, safe_sid(sid), ip[0]?ip:"NA", team, map);

    new alliesPlayers, axisPlayers, alliesReady, axisReady;
    get_ready_counts(alliesPlayers, axisPlayers, alliesReady, axisReady);
    new need = get_required_ready_count();
    announce_all("%s [%s] is NOT READY. Allies %d/%d | Axis %d/%d (need %d each).", name, sid, alliesReady, alliesPlayers, axisReady, axisPlayers, need);
    return PLUGIN_HANDLED;
}

// =============== Deferred pending phase (0.1s after cmd_pre_confirm) ===============
// Logs + enter_pending_phase + RCON print deferred from confirm to reduce command stall.
public task_enter_pending_phase() {
    // Guard: if forcereset cleared the initiator in the 0.1s window, abort
    if (!g_pendingPhaseInitiator[0]) return;

    log_ktp("event=PRESTART_COMPLETE captain1='%s' c1_sid=%s c1_team=%d captain2='%s' c2_sid=%s c2_team=%d",
            g_captain1_name, g_captain1_sid[0]?g_captain1_sid:"NA", g_captain1_team,
            g_captain2_name, g_captain2_sid[0]?g_captain2_sid:"NA", g_captain2_team);

    log_ktp("event=PENDING_BEGIN map=%s need=%d", g_currentMap, get_required_ready_count());

    // Single entry point: sets g_matchPending, clears ready[], starts HUD, logs state
    enter_pending_phase(g_pendingPhaseInitiator);

    // RCON visibility
    console_print(0, "[KTP] Pending: need=%d (%s/%s).", get_required_ready_count(), g_teamName[1], g_teamName[2]);

    g_pendingPhaseInitiator[0] = EOS;
}

// =============== Deferred match-config + restartround — Phase 0.5 (0.05s after cmd_ready) ===============
// Runs the expensive server_cmd + server_exec sequence that the sync path in
// cmd_ready used to run. 2026-04-18 fleet telemetry showed `say .rdy` /
// `say .ready` KTP_OPCODE handler times of 140-162ms at match start — the
// exec_map_config() internal server_exec + the final mp_clan_restartround
// server_exec was synchronously parsing and processing a map config file with
// dozens of cvar sets plus broadcasting the restart to all clients, all inside
// the player's clc_stringcmd dispatch. Moving it here lets cmd_ready return
// promptly so the client's packet frame isn't stalled by server-side config
// work that doesn't need to happen before the response.
//
// This task reads g_matchType, g_12manDuration, g_scrimDuration, g_inOvertime,
// and g_otRound — all settled before this task RUNS, not before it is scheduled:
// the caller still mutates g_inOvertime/g_otRound after the set_task (a refused
// continuation clears both), and reading the post-guard values is what we want.
public task_apply_match_config_and_start() {
    new bool:restoreScores = g_scoreRestoreAfterConfig;
    g_scoreRestoreAfterConfig = false;

    // Guard: if match was reset/aborted in the 0.05s window, abort
    if (!g_matchLive) return;

    // Exec map-specific config first (may or may not find config)
    exec_map_config();

    // 12man duration override - set mp_timelimit after map config
    if (g_matchType == MATCH_TYPE_12MAN && g_12manDuration != 20) {
        server_cmd("mp_timelimit %d", g_12manDuration);
        log_ktp("event=12MAN_TIMELIMIT duration=%d", g_12manDuration);
    }

    // Scrim duration override - set mp_timelimit after map config
    if (g_matchType == MATCH_TYPE_SCRIM && g_scrimDuration != 20) {
        server_cmd("mp_timelimit %d", g_scrimDuration);
        log_ktp("event=SCRIM_TIMELIMIT duration=%d", g_scrimDuration);
    }

    // Draft duration override - 15 minute halves (vs 20 min standard)
    if (g_matchType == MATCH_TYPE_DRAFT) {
        server_cmd("mp_timelimit 15");
        log_ktp("event=DRAFT_TIMELIMIT duration=15");
    }

    // OT timelimit override - one OT round is one OT HALF (ruleset §1.10), not a
    // two-half overtime; g_otRound counts halves and each gets this clock.
    // Must be set BEFORE restart round so the timelimit takes effect on the restarted round
    if (g_inOvertime) {
        new otMins = ktp_ot_timelimit_mins();
        server_cmd("mp_timelimit %d", otMins);
        log_ktp("event=OT_TIMELIMIT duration=%d round=%d", otMins, g_otRound);
    }

    // ALWAYS execute restart round - even if no map config was found
    // This triggers the match countdown and respawn
    // Single server_exec() processes all queued commands (timelimit + restart)
    server_cmd("mp_clan_restartround 1");
    server_exec();

    // Re-read cached KTP tunables now that the map config has executed —
    // cmd_ready's comment promised this happened "when configs are executed"
    // but nothing did it, so per-map ktp_* overrides silently never applied.
    new prevBudgetSecs = g_techBudgetSecs;
    ktp_sync_config_from_cvars();

    if (restoreScores) schedule_score_restoration();

    // AMXX checks tasks every 0.1s and runs the due ones in slot order, so Phase 1
    // can arm the fallback before this config set mp_clan_timer. The countdown
    // starts here, so re-arm from here.
    if (g_awaitingRoundLive && !g_roundResetSeen) {
        new Float:timeout = ktp_arm_roundlive_fallback(
            ktp_clan_restart_wait_secs(ROUNDLIVE_FALLBACK_MARGIN_SECS));
        log_ktp("event=ROUNDLIVE_FALLBACK_REARMED reason=post_config timeout=%.1fs", timeout);
    }

    // Phase 0 seeded g_techBudget[] from the pre-config cache 50ms ago. If the
    // map config just changed ktp_tech_budget_seconds, re-seed — but only a
    // fresh match with untouched budgets (budget is per-match; a consumed
    // budget must never be refilled).
    // In OT only round 1 has a fresh budget: rounds 2+ restore theirs from
    // _ktp_otst, so a reseed there is a refill. Round 1's was seeded by
    // EXPLICIT_OT_INIT from the same pre-config cache, which is exactly what
    // this block exists to correct.
    new bool:freshBudget = g_inOvertime ? (g_otRound <= 1) : (g_currentHalf == 1);
    if (freshBudget && g_techBudgetSecs != prevBudgetSecs
        && g_techBudget[1] == prevBudgetSecs && g_techBudget[2] == prevBudgetSecs) {
        g_techBudget[1] = g_techBudgetSecs;
        g_techBudget[2] = g_techBudgetSecs;
        if (g_inOvertime) {
            // save_ot_state_to_localinfo() persists g_otTechBudget[], not
            // g_techBudget[] -- without this, round 2 inherits the pre-config
            // value.
            g_otTechBudget[1] = g_techBudgetSecs;
            g_otTechBudget[2] = g_techBudgetSecs;
        }
        log_ktp("event=TECH_BUDGET_RESEED old=%d new=%d ot=%d reason=map_config_override",
                prevBudgetSecs, g_techBudgetSecs, g_inOvertime ? g_otRound : 0);
    }
}

// =============== Deferred match start — Phase 1 (0.1s after cmd_ready) ===============
// Stats flush/reset + match ID setup. Separated from cmd_ready to avoid stalling
// the player's command frame. The mp_clan_timer countdown hides this delay.
public task_deferred_stats() {
    // Guard: if match was reset in the 0.1s window, abort
    if (!g_matchLive) return;

    // (Cross-half score-save clear happens in Phase 0, same frame live flips.)

    #if defined HAS_DODX
    if (g_hasDodxStatsNatives) {
        #if defined KTP_TEST_MODE
        if (g_testMatchActive) {
            // Test teardown clears the native match id, but stats_logging keeps
            // its last non-empty output buffer when dodx_get_match_id() returns
            // zero. Never emit a test warmup flush through that stale buffer.
            // Reset again here so anything delayed after accepted entry is also
            // discarded immediately before the first possible resume.
            ktp_reset_test_native_state("prelive");
        } else {
        #endif
            // 1. Flush warmup stats (logged WITHOUT matchid - these are pre-match stats)
            new flushed = dodx_flush_all_stats();
            log_ktp("event=STATS_FLUSH type=warmup players=%d", flushed);

            // 2. Reset all stats for fresh match tracking
            new reset = dodx_reset_all_stats();
            log_ktp("event=STATS_RESET players=%d", reset);
        #if defined KTP_TEST_MODE
        }
        #endif

        // 3. Countdown kills must not count: pause until the round goes live.
        ktp_await_initial_roundlive(g_deferredHalfText);
    }
    #endif
}

// =============== Deferred match start — Phase 2 (0.2s after cmd_ready) ===============
// Roster capture, hostname update, Discord embed, ktp_match_start forward, context save.
public task_deferred_discord_fwd() {
    // Guard: if match was reset in the 0.2s window, abort
    if (!g_matchLive) return;

    // Refuse the whole downstream fan-out when the match has no id. This runs at
    // T+0.2s -- BEFORE the KTP_MATCH_START emitters -- and it is where the empty id
    // actually escapes: the ktp_match_start forward feeds KTPHLTVRecorder's demo-glob
    // contract, the Discord embed announces the match, and the half-1 context save
    // writes the id back into localinfo. Guarding only the log emitters left every one
    // of those firing with an empty id, which is how Philly's phantom match id reached
    // 13 tables. An empty id does not read as absent downstream -- it reads as a
    // different, valid-looking id.
    if (!g_matchId[0]) {
        log_ktp("event=MATCH_START_REFUSED reason='empty_match_id' path=deferred_fwd map=%s",
                g_currentMap);
        // Go-live already set the match live, and a live match refuses every start
        // command, so the advice below is only true after a full reset.
        execute_force_reset(0, "auto (no match id)", "NA", "NA");
        announce_all("Match start aborted: no match id was assigned. Nothing was recorded — please re-run the start command.");
        return;
    }

    // One-shot guard for this match-start. ATL1 2026-05-08 fired this whole body
    // 5x within ~1s for `1.3-5885-ATL1`, duplicating ROSTER_SNAPSHOT, DISCORD,
    // FWD_MATCH_START, AC_MATCH_ANNOUNCE, and PROACTIVE_CONTEXT_SAVE. Renamer-side
    // dedup absorbed the user-visible cost, but every downstream consumer
    // (KTPHLTVRecorder, KTPAntiCheat API, KTPHudObserver) paid the duplicate
    // work. Reset happens in cmd_ready's all-ready entry (right before set_task),
    // so legitimate 2nd-half / OT / fresh-match starts re-arm cleanly.
    //
    // 0.10.138 diagnostics: count promoted bool->int + caller src stamp so the
    // next multi-fire occurrence names the trigger via DEFERRED_FWD_SUPPRESSED
    // (count=N + src=…) and the paired DEFERRED_FWD_SCHEDULED log at each
    // scheduler site. Pair count vs schedule-event count to disambiguate
    // "scheduled 1x, fired Nx" (engine bug) from "scheduled Nx, suppressed N-1x"
    // (caller bug).
    g_deferredDiscordFwdCount++;
    if (g_deferredDiscordFwdCount > 1) {
        log_ktp("event=DEFERRED_FWD_SUPPRESSED match_id=%s reason=already_fired count=%d src=%s frame=%.3f",
            g_matchId, g_deferredDiscordFwdCount, g_lastDeferredScheduleSrc, get_gametime());
        return;
    }
    log_ktp("event=DEFERRED_FWD_FIRED match_id=%s src=%s frame=%.3f",
        g_matchId, g_lastDeferredScheduleSrc, get_gametime());

    // Deferred from Phase 0: capture roster snapshot (loops all players, ~5-10ms)
    capture_roster_snapshot(team1_current_side());

    // Deferred from Phase 0: update server hostname with match state
    // (If unpaused during Phase 0, ktp_unpause_now already set it — this is a harmless no-op)
    update_server_hostname();

    // Discord notification - consolidated match embed
    #if defined HAS_CURL
    if (!g_disableDiscord) {
        new status[64];
        if (g_inOvertime) {
            formatex(status, charsmax(status), "OVERTIME ROUND %d - Match Live", g_otRound);
        } else if (g_currentHalf == 2) {
            copy(status, charsmax(status), "2nd Half - Match Live");
        } else {
            copy(status, charsmax(status), "1st Half - Match Live");
        }
        // Key on whether an embed exists, not on the period: a fresh .ktpOT
        // opens at OT round 1 with no message id, so every update no-ops and
        // the match produced no Discord output at all.
        if (!g_discordMatchMsgId[0]) {
            send_match_embed_create(status, team1_current_side());
        } else {
            send_match_embed_update(status);
        }
    }
    #endif

    // Fire ktp_match_start forward for ALL half/OT starts (KTPHLTVRecorder, etc.)
    // half parameter: 1=1st half, 2=2nd half, 101+=OT round — the encoding
    // g_currentHalf itself now carries, so no OT re-derivation here.
    {
        new ret;
        new half = g_currentHalf;
        // Consumers must cache the side mapping before they receive the
        // lifecycle signal which opens the score stream for this period.
        emit_match_side_map(half);
        ExecuteForward(g_fwdMatchStart, ret, g_matchId, g_currentMap, g_matchType, half);
        log_ktp("event=FWD_MATCH_START match_id=%s map=%s type=%d half=%d", g_matchId, g_currentMap, g_matchType, half);

        // Gap 2: announce match to KTPAntiCheat API. Idempotent — safe to call on every
        // half/OT start. Clears any stale ended_at so the row stays active across halves.
        #if defined HAS_CURL
        send_ac_match_announce(g_matchId);
        // Report-only: who has a live AC session as this period goes live.
        send_ac_roster_report(g_matchId);
        // Last arm of the episode; report-only like the two above.
        ac_arm_on_live();
        #endif
    }

    // Proactive context save, so an abandoned period restores as what it was. OT
    // used to get save_match_context_for_second_half() too, stamping _ktp_mode="h2"
    // over its own "otN" — an abandoned OT round then came back as a 2nd half.
    if (g_inOvertime) {
        save_ot_state_to_localinfo();
        log_ktp("event=PROACTIVE_CONTEXT_SAVE match_id=%s map=%s half=ot%d", g_matchId, g_matchMap, g_otRound);
    } else if (g_currentHalf == 1) {
        save_match_context_for_second_half();
        log_ktp("event=PROACTIVE_CONTEXT_SAVE match_id=%s map=%s half=1", g_matchId, g_matchMap);
    }
}

public cmd_status(id) {
    if (!g_matchPending) {
        client_print(id, print_chat, "[KTP] No pending match. Use .ktp, .draft, .12man, or .scrim to begin.");
        return PLUGIN_HANDLED;
    }

    new alliesPlayers, axisPlayers, alliesReady, axisReady;
    get_ready_counts(alliesPlayers, axisPlayers, alliesReady, axisReady);
    new need = get_required_ready_count();

    client_print(id, print_chat, "[KTP] ===== MATCH STATUS =====");
    client_print(id, print_chat, "[KTP] Allies: %d/%d ready (need %d)", alliesReady, alliesPlayers, need);
    client_print(id, print_chat, "[KTP] Axis: %d/%d ready (need %d)", axisReady, axisPlayers, need);

    // Show ready players
    // OPTIMIZED: Use index-based formatex instead of add() for 30-40% faster string building (Phase 5)
    new ids[32], num;
    get_players(ids, num, "ch");
    new readyList[256], notReadyList[256];
    new readyIdx = 0, notReadyIdx = 0;

    for (new i = 0; i < num; i++) {
        new player = ids[i];
        new name[32];
        get_user_name(player, name, charsmax(name));
        new tid = get_user_team_id(player);

        if (tid == 1 || tid == 2) {
            if (g_ready[player]) {
                if (readyIdx > 0) readyIdx += formatex(readyList[readyIdx], charsmax(readyList) - readyIdx, ", ");
                readyIdx += formatex(readyList[readyIdx], charsmax(readyList) - readyIdx, "%s", name);
            } else {
                if (notReadyIdx > 0) notReadyIdx += formatex(notReadyList[notReadyIdx], charsmax(notReadyList) - notReadyIdx, ", ");
                notReadyIdx += formatex(notReadyList[notReadyIdx], charsmax(notReadyList) - notReadyIdx, "%s", name);
            }
        }
    }

    if (readyList[0]) client_print(id, print_chat, "[KTP] Ready: %s", readyList);
    if (notReadyList[0]) client_print(id, print_chat, "[KTP] Not Ready: %s", notReadyList);

    return PLUGIN_HANDLED;
}

// On-demand unready list for the requester (.whoneedsready). Same list the
// periodic reminder builds, but both teams, printed only to the asker.
public cmd_whoneedsready(id) {
    if (!g_matchPending) {
        client_print(id, print_chat, "[KTP] No pending match - nobody needs to ready.");
        return PLUGIN_HANDLED;
    }

    // Global buffers, same rationale as unready_reminder_tick (AMX stack limit)
    g_unreadyAllies[0] = EOS;
    g_unreadyAxis[0] = EOS;
    new alliesIdx = 0, axisIdx = 0;
    new alliesCount = 0, axisCount = 0;

    new ids[32], num;
    get_players(ids, num, "ch");
    for (new i = 0; i < num; i++) {
        new player = ids[i];
        new tid = get_user_team_id(player);
        if ((tid == 1 || tid == 2) && !g_ready[player]) {
            new name[32];
            get_user_name(player, name, charsmax(name));
            if (tid == 1) {
                if (alliesIdx > 0) alliesIdx += formatex(g_unreadyAllies[alliesIdx], charsmax(g_unreadyAllies) - alliesIdx, ", ");
                alliesIdx += formatex(g_unreadyAllies[alliesIdx], charsmax(g_unreadyAllies) - alliesIdx, "%s", name);
                alliesCount++;
            } else {
                if (axisIdx > 0) axisIdx += formatex(g_unreadyAxis[axisIdx], charsmax(g_unreadyAxis) - axisIdx, ", ");
                axisIdx += formatex(g_unreadyAxis[axisIdx], charsmax(g_unreadyAxis) - axisIdx, "%s", name);
                axisCount++;
            }
        }
    }

    if (alliesCount == 0 && axisCount == 0) {
        client_print(id, print_chat, "[KTP] Everyone on a team is ready.");
        return PLUGIN_HANDLED;
    }
    if (alliesCount > 0)
        client_print(id, print_chat, "[KTP] Allies not ready (%d): %s", alliesCount, g_unreadyAllies);
    if (axisCount > 0)
        client_print(id, print_chat, "[KTP] Axis not ready (%d): %s", axisCount, g_unreadyAxis);
    return PLUGIN_HANDLED;
}

// Periodic reminder of unready players (runs every 30 seconds during pending phase)
public unready_reminder_tick() {
    if (!g_matchPending) {
        remove_task(g_taskUnreadyReminderId);
        return;
    }

    // Rate limit: prevent message spam if task fires faster than expected
    // (defensive guard against engine timing quirks during map load/round restart)
    static lastSendTime = 0;
    new now = get_systime();
    new minGap = floatround(g_unreadyReminderSecs);
    if (minGap < 10) minGap = 10;  // safety floor
    if (lastSendTime > 0 && (now - lastSendTime) < minGap) return;
    lastSendTime = now;

    // Build unready lists (shared with the pending HUD "Waiting on" line).
    new alliesCount, axisCount;
    build_unready_names(alliesCount, axisCount);

    new ids[32], num;
    get_players(ids, num, "ch");

    // Send team-specific reminders
    for (new i = 0; i < num; i++) {
        new player = ids[i];
        new tid = get_user_team_id(player);

        if (tid == 1 && alliesCount > 0) {
            // Tell Allies who on their team needs to ready
            client_print(player, print_chat, "[KTP] Waiting for: %s (%d players)", g_unreadyAllies, alliesCount);
        } else if (tid == 2 && axisCount > 0) {
            // Tell Axis who on their team needs to ready
            client_print(player, print_chat, "[KTP] Waiting for: %s (%d players)", g_unreadyAxis, axisCount);
        }
    }
}

stock enter_pending_phase(const initiator[]) {
    // flags
    g_matchLive    = false;
    g_matchPending = true;

    // clear any previous ready states
    for (new i = 1; i <= MAX_PLAYERS; i++) g_ready[i] = false;
    g_cvarGoliveHeld = false;

    // Clear half captains (will be set by first .ready per team)
    g_halfCaptain1_name[0] = g_halfCaptain1_sid[0] = EOS;
    g_halfCaptain2_name[0] = g_halfCaptain2_sid[0] = EOS;

    // start/refresh the pending HUD
    remove_task(g_taskPendingHudId);
    set_task(1.0, "pending_hud_tick", g_taskPendingHudId, _, _, "b");

    // Start periodic unready player reminder (configurable interval)
    remove_task(g_taskUnreadyReminderId);
    set_task(g_unreadyReminderSecs, "unready_reminder_tick", g_taskUnreadyReminderId, _, _, "b");

    // strong log so we see exact state
    log_ktp("event=PENDING_ENFORCE initiator='%s' map=%s paused=%d pending=%d live=%d",
            initiator, g_currentMap, g_isPaused, g_matchPending, g_matchLive);

    announce_all("KTP: Pending phase. Type .rdy when your team is ready (need %d each).",
                 get_required_ready_count());

    // Reminder about HLTV for auto-recording (only for 1st half - not 2nd half or OT continuation)
    if (!g_secondHalfPending && !g_inOvertime) {
        announce_all("[HLTV] Captains: Ensure HLTV is connected before match start for auto-recording.");
    }

#if defined HAS_CURL
    ac_arm_on_pending();
#endif
}

// ================= Server/RCON pause handlers =================
public cmd_rcon_pause(id) {
    if (id > 0 && !(get_user_flags(id) & ADMIN_RCON)) {
        console_print(id, "[KTP] Access denied. Requires RCON admin.");
        return PLUGIN_HANDLED;
    }

    // Determine source and name
    new name[32];
    new source[32];

    if (id == 0) {
        // Server console and rcon both arrive as id 0
        copy(name, charsmax(name), "Server");
        copy(source, charsmax(source), "server_console");
    } else if (is_user_connected(id)) {
        // An admin in the game, from their own console
        get_user_name(id, name, charsmax(name));
        copy(source, charsmax(source), "rcon");
    } else {
        // An admin still connecting
        copy(name, charsmax(name), "RCON");
        copy(source, charsmax(source), "rcon_remote");
    }

    log_ktp("event=PAUSE_CMD source='%s' admin='%s'", source, name);

    // Trigger countdown (auto-detect if pre-match or live)
    new bool:isPreMatch = !g_matchLive;
    trigger_pause_countdown(name, source, isPreMatch, id);

    return PLUGIN_HANDLED;
}

stock reset_captains() {
    g_captain1_name[0] = g_captain1_sid[0] = EOS;
    g_captain2_name[0] = g_captain2_sid[0] = EOS;
    g_captain1_team = g_captain2_team = 0;
    // Also clear half captains
    g_halfCaptain1_name[0] = g_halfCaptain1_sid[0] = EOS;
    g_halfCaptain2_name[0] = g_halfCaptain2_sid[0] = EOS;
}

// ========== ADMIN/DEBUG COMMANDS ==========

public cmd_ktpconfig(id) {
    new alliesPlayers, axisPlayers, alliesReady, axisReady;
    get_ready_counts(alliesPlayers, axisPlayers, alliesReady, axisReady);
    // OPTIMIZED: Use cached map name instead of get_mapname()
    new cfg[128]; new found = lookup_cfg_for_map(g_currentMap, cfg, charsmax(cfg));
    new techA = g_techBudget[1], techX = g_techBudget[2];

    new need = get_required_ready_count();
    client_print(id, print_chat,
        "[KTP] need=%d | tech_budget=%d | %s %d/%d (tech:%ds), %s %d/%d (tech:%ds) | map=%s cfg=%s (%s)",
        need, g_techBudgetSecs, g_teamName[1], alliesReady, alliesPlayers, techA, g_teamName[2], axisReady, axisPlayers, techX, g_currentMap, found?cfg:"-", found?"found":"MISS");
    client_print(id, print_console,
        "[KTP] need=%d | tech_budget=%d | %s %d/%d (tech:%ds), %s %d/%d (tech:%ds) | map=%s cfg=%s (%s)",
        need, g_techBudgetSecs, g_teamName[1], alliesReady, alliesPlayers, techA, g_teamName[2], axisReady, axisPlayers, techX, g_currentMap, found?cfg:"-", found?"found":"MISS");
    return PLUGIN_HANDLED;
}

// ============================================================================
// TEST-MODE COMMAND HANDLERS (KTP_TEST_MODE build only — production no-op)
// ============================================================================
// All handlers below compile to ZERO BYTES when -DKTP_TEST_MODE is not passed
// to amxxpc. This block exists exclusively to support
// KTPInfrastructure/tests/integration/ — no production codepath calls into it.
//
// Design: state-machine direct manipulation with synthetic captains. NO fake
// clients, NO chat-layer routing, NO new module dependencies (extension mode
// only loads amxxcurl + reapi + dodx; fakemeta is unavailable). The rcons
// drive the same internal state vars production code mutates and fire the
// same multi-forwards (`ktp_match_start`, `ktp_match_end`) — integration
// tests assert on those forwards and on state-readback rcons rather than on
// chat-layer dispatch (which Tier 1 smoke + production runtime cover).
//
// Threat surface: each handler is gated ADMIN_RCON so chat-connected clients
// cannot reach them — only RCON callers (test harness over UDP).
//
// State observability:
//   - amx_ktp_test_get_state: one-line JSON via console_print, short keys
//     (`mt`/`h`/`l`/`p`/`id`/`s1`/`s2`/`tb1`/`tb2`/`pn`/`c1`/`c2`/`rc`) to
//     fit the console_print ~256-char line cap.
//   - amx_ktp_test_get_localinfo: thin wrapper over get_localinfo() so tests
//     can inspect _ktp_h1, _ktp_state, _ktp_otst etc. without log-scraping.
//
// See KTPInfrastructure/TEST_INFRASTRUCTURE_PLAN.md § Tier 2 for the
// integration-test roadmap that depends on this surface.
#if defined KTP_TEST_MODE

stock testmatch_fail(const reason[]) {
    remove_task(g_taskTestMatchFillId);
    remove_task(g_taskTestMatchReadyId);
    remove_task(g_taskTestMatchLiveId);
    log_ktp("event=TESTMATCH_FAILED reason='%s'", reason);
    console_print(0, "KTP_TESTMATCH: ERROR reason=%s", reason);
    copy(g_testMatchError, charsmax(g_testMatchError), reason);
    if (g_matchLive || g_matchPending || g_preStartPending || g_matchId[0])
        execute_force_reset(0, "testmatch_guard", "TEST", "127.0.0.1");
    g_testMatchActive = false;
    g_disableDiscord = false;
}

stock begin_testmatch(id, targetPerTeam) {
    if (get_pcvar_num(g_cvarTestMatchEnabled) != 1) {
        console_print(id, "KTP_TESTMATCH: ERROR reason=disabled set_ktp_testmatch_enabled_1");
        return PLUGIN_HANDLED;
    }
    if (get_cvar_num("sv_lan") != 1) {
        console_print(id, "KTP_TESTMATCH: ERROR reason=sv_lan_required");
        return PLUGIN_HANDLED;
    }
    if (g_matchLive || g_matchPending || g_preStartPending || g_testMatchActive) {
        console_print(id, "KTP_TESTMATCH: ERROR reason=match_state_not_idle");
        return PLUGIN_HANDLED;
    }

    new players[32], num;
    get_players(players, num, "h");
    for (new i = 0; i < num; i++) {
        if (!is_user_bot(players[i])) {
            console_print(id, "KTP_TESTMATCH: ERROR reason=human_client_present");
            return PLUGIN_HANDLED;
        }
    }

    // This is the earliest accepted test-only boundary. The reset is silent
    // and stays ahead of bot creation, production match setup, every deferred
    // StatsMe path, and both round-live resume paths.
    ktp_reset_test_native_state("entry");

    // Lane B is deliberately the tournament-sized 6v6 shape.  Do not let an
    // RCON argument silently turn the contained test server into a larger one.
    targetPerTeam = 6;
    g_testMatchTargetPerTeam = targetPerTeam;
    g_testMatchPolls = 0;
    g_testMatchError[0] = EOS;
    g_testMatchActive = true;
    g_disableDiscord = true;
    g_matchType = MATCH_TYPE_COMPETITIVE;

    new allies = 0, axis = 0;
    for (new i = 0; i < num; i++) {
        if (!is_user_bot(players[i])) continue;
        new tid = get_user_team(players[i]);
        if (tid == 1) allies++;
        else if (tid == 2) axis++;
    }
    for (new i = allies; i < targetPerTeam; i++) server_cmd("addbot allies");
    for (new i = axis; i < targetPerTeam; i++) server_cmd("addbot axis");
    server_exec();

    log_ktp("event=TESTMATCH_FILL_BEGIN target_per_team=%d existing_allies=%d existing_axis=%d", targetPerTeam, allies, axis);
    console_print(id, "KTP_TESTMATCH: FILLING target_per_team=%d", targetPerTeam);
    remove_task(g_taskTestMatchFillId);
    set_task(0.5, "task_testmatch_fill", g_taskTestMatchFillId, _, _, "b");
    return PLUGIN_HANDLED;
}

public cmd_testmatch_chat(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    return begin_testmatch(id, 6);
}

public cmd_testmatch_rcon(id) {
    if (id != 0 && !(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    return begin_testmatch(id, 6);
}

public cmd_testmatch_status(id) {
    if (id != 0 && !(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    if (g_testMatchError[0])
        console_print(id, "KTP_TESTMATCH: ERROR reason=%s", g_testMatchError);
    else if (g_matchLive && g_testMatchActive)
        console_print(id, "KTP_TESTMATCH: LIVE match_id=%s bots_per_team=%d", g_matchId, g_testMatchTargetPerTeam);
    else if (g_testMatchActive)
        console_print(id, "KTP_TESTMATCH: ACTIVE");
    else
        console_print(id, "KTP_TESTMATCH: IDLE");
    return PLUGIN_HANDLED;
}

public task_testmatch_fill() {
    if (!g_testMatchActive) return;
    if (++g_testMatchPolls > 120) {
        testmatch_fail("bot_fill_timeout");
        return;
    }

    new players[32], num, allies = 0, axis = 0, captainAllies = 0, captainAxis = 0;
    get_players(players, num, "h");
    for (new i = 0; i < num; i++) {
        new id = players[i];
        if (!is_user_bot(id)) continue;
        new tid = get_user_team(id);
        if (tid == 1) { allies++; if (!captainAllies) captainAllies = id; }
        else if (tid == 2) { axis++; if (!captainAxis) captainAxis = id; }
    }
    if (allies < g_testMatchTargetPerTeam || axis < g_testMatchTargetPerTeam) return;

    remove_task(g_taskTestMatchFillId);
    new startCommand[96];
    formatex(startCommand, charsmax(startCommand), ".ktp %s", g_ktpMatchPassword);
    match_start_with_args(captainAllies, startCommand);
    g_disableDiscord = true;
    if (!g_preStartPending) {
        testmatch_fail("production_ktp_start_rejected");
        return;
    }
    cmd_pre_confirm(captainAllies);
    cmd_pre_confirm(captainAxis);
    log_ktp("event=TESTMATCH_PRESTART_DRIVEN allies=%d axis=%d", allies, axis);
    console_print(0, "KTP_TESTMATCH: PRESTART allies=%d axis=%d", allies, axis);
    g_testMatchPolls = 0;
    set_task(0.25, "task_testmatch_ready", g_taskTestMatchReadyId, _, _, "b");
}

public task_testmatch_ready() {
    if (!g_testMatchActive) return;
    if (!g_matchPending) {
        if (++g_testMatchPolls > 80) testmatch_fail("pending_timeout");
        return;
    }
    remove_task(g_taskTestMatchReadyId);

    new players[32], num;
    get_players(players, num, "h");
    for (new i = 0; i < num; i++) {
        new id = players[i];
        if (is_user_bot(id) && (get_user_team(id) == 1 || get_user_team(id) == 2))
            cmd_ready(id);
    }
    g_testMatchPolls = 0;
    set_task(0.25, "task_testmatch_live", g_taskTestMatchLiveId, _, _, "b");
}

public task_testmatch_live() {
    if (!g_testMatchActive) return;
    if (!g_matchLive) {
        if (++g_testMatchPolls > 80) testmatch_fail("live_timeout");
        return;
    }
    remove_task(g_taskTestMatchLiveId);
    log_ktp("event=TESTMATCH_LIVE match_id=%s bots_per_team=%d", g_matchId, g_testMatchTargetPerTeam);
    console_print(0, "KTP_TESTMATCH: LIVE match_id=%s bots_per_team=%d", g_matchId, g_testMatchTargetPerTeam);
}

// Set up the match state machine to PRESTART with synthetic captains.
//
// Args: <matchType> [<map>]
//   matchType: integer 0..5 matching MatchType enum (0=COMP, 1=SCRIM, 2=12MAN,
//              3=DRAFT, 4=KTP_OT, 5=DRAFT_OT)
//   map:       optional map name; defaults to current map.
//
// Sets: g_matchType, g_preStartPending=true, synthetic captain1/2 identities,
// g_matchMap (so HALF_START / KTP_MATCH_START log lines have a map field).
// The match_id is computed from get_systime() + a synthetic short-host suffix
// so it has the production shape (`<ts>-TEST`).
public cmd_test_setup_match(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    new mtArg[4], mapArg[32];
    read_argv(1, mtArg, charsmax(mtArg));
    read_argv(2, mapArg, charsmax(mapArg));
    new mt = str_to_num(mtArg);
    if (mt < 0 || mt > 5) {
        console_print(id, "KTP_TEST_SETUP: ERROR invalid_matchType=%d (expected 0..5)", mt);
        return PLUGIN_HANDLED;
    }

    g_matchType = MatchType:mt;
    g_preStartPending = true;
    g_matchPending = false;
    g_matchLive = false;
#if defined HAS_CURL
    ac_arm_state_reset();   // bypasses the password accept, so no earlier pre-start's nonce may carry
#endif

    // Mirror production per-type Discord-flag setting. Production:
    //   - SCRIM (cmd_start_scrim) sets g_disableDiscord=true
    //     (Discord notifications skipped entirely for scrim)
    //   - 12MAN (menu_12man_duration_handler), DRAFT (cmd_start_draft), COMPETITIVE,
    //     KTP_OT, DRAFT_OT all set g_disableDiscord=false; they emit to
    //     their type-specific channel via get_discord_channel_id().
    // Without this mirror, test_scrim_* would see Discord POSTs that
    // would never happen in production (scrim setup-via-menu always
    // disables Discord).
    if (g_matchType == MATCH_TYPE_SCRIM) {
        g_disableDiscord = true;
    } else {
        g_disableDiscord = false;
    }

    // Synthetic captains — names + sids that look real to log greps but are
    // unmistakably test data. Captain teams 1=Allies, 2=Axis (matches the
    // tid values cmd_pre_confirm assigns from get_user_team()).
    g_captain1_team = 1;
    copy(g_captain1_name, charsmax(g_captain1_name), "test_captain_allies");
    copy(g_captain1_sid,  charsmax(g_captain1_sid),  "STEAM_0:0:11111111");
    g_captain2_team = 2;
    copy(g_captain2_name, charsmax(g_captain2_name), "test_captain_axis");
    copy(g_captain2_sid,  charsmax(g_captain2_sid),  "STEAM_0:0:22222222");

    if (mapArg[0]) {
        copy(g_matchMap, charsmax(g_matchMap), mapArg);
        copy(g_currentMap, charsmax(g_currentMap), mapArg);
    }

    // Build a production-shaped match_id with a TEST suffix so log greps don't
    // confuse this with real matches. Uses the same `<systime>-<shortHost>`
    // pattern documented in CLAUDE.md.
    formatex(g_matchId, charsmax(g_matchId), "%d-TEST", get_systime());

    log_ktp("event=TEST_SETUP matchType=%d map=%s match_id=%s", mt, g_currentMap, g_matchId);
    console_print(id, "KTP_TEST_SETUP: matchType=%d match_id=%s map=%s", mt, g_matchId, g_currentMap);
    return PLUGIN_HANDLED;
}

// Advance from PRESTART → PENDING by calling the same enter_pending_phase()
// helper production uses (cmd_pre_confirm → task_enter_pending_phase →
// enter_pending_phase). Bypasses the .confirm chat dispatch + the 0.1s
// task_enter_pending_phase delay.
//
// Emits `PENDING_BEGIN` log_ktp line for production-shape parity — the real
// production event lives inside `task_enter_pending_phase` which
// this rcon bypasses. Downstream log scrapers + integration test 4 gate on
// this event name.
public cmd_test_advance_pending(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    if (!g_preStartPending) {
        console_print(id, "KTP_TEST_PENDING: ERROR not_in_prestart");
        return PLUGIN_HANDLED;
    }

    log_ktp("event=TEST_ADVANCE_PENDING match_id=%s map=%s", g_matchId, g_currentMap);
    log_ktp("event=PENDING_BEGIN map=%s need=%d", g_currentMap, get_required_ready_count());
    enter_pending_phase("test_harness");
    console_print(id, "KTP_TEST_PENDING: ok match_id=%s", g_matchId);
    return PLUGIN_HANDLED;
}

// Advance from PENDING → LIVE for a given half (1=h1, 2=h2, 101+=OT round).
//
// Schedules `task_deferred_discord_fwd` (200ms post-rcon) — the same Phase 2
// path production uses. That task fires `ktp_match_start` multi-forward
// (KTPWitness/KTPHLTVRecorder observe) AND emits the Discord embed via
// send_match_embed_create() / send_match_embed_update() — required by
// integration test 9. Skips `task_deferred_stats` since stats flush needs
// real DODX match context the test harness doesn't synthesize.
//
// Test consumers that observe the forward (KTPWitness JSONL, log_ktp
// FWD_MATCH_START line) must allow ~200ms post-rcon polling — both
// `wait_for_witness_event` and `wait_for_log_event` already use generous
// timeouts (≥3s).
public cmd_test_advance_live(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    new halfArg[4];
    read_argv(1, halfArg, charsmax(halfArg));
    new half = str_to_num(halfArg);
    if (half < 1) {
        console_print(id, "KTP_TEST_LIVE: ERROR invalid_half=%d (expected 1+)", half);
        return PLUGIN_HANDLED;
    }

    g_matchPending = false;
    g_matchLive = true;
    g_currentHalf = half;
    set_localinfo(LOCALINFO_LIVE, "1");

    // This bypasses cmd_ready, so it must do the fresh-match clear itself or the
    // suite's second match edits the first one's embed.
    if (half == 1) clear_discord_match_identity();

    log_ktp("event=TEST_ADVANCE_LIVE match_id=%s half=%d map=%s matchType=%d",
        g_matchId, half, g_currentMap, _:g_matchType);

    remove_task(g_taskDeferredDiscordFwdId);
    g_deferredDiscordFwdCount = 0;
    copy(g_lastDeferredScheduleSrc, charsmax(g_lastDeferredScheduleSrc), "test_advance_live");
    log_ktp("event=DEFERRED_FWD_SCHEDULED src=%s frame=%.3f match_id=%s",
        g_lastDeferredScheduleSrc, get_gametime(), g_matchId);
    set_task(0.2, "task_deferred_discord_fwd", g_taskDeferredDiscordFwdId);

    console_print(id, "KTP_TEST_LIVE: ok match_id=%s half=%d", g_matchId, half);
    return PLUGIN_HANDLED;
}

// Drive the production half-1-end logic (handle_first_half_end at line
// ~939) with the supplied scores. This:
//   - sets g_firstHalfScore[1/2] to the test scores so the embed update
//     has meaningful values
//   - calls handle_first_half_end() which emits the "1st Half Complete -
//     Score: %d-%d" Discord embed update (handle_first_half_end), logs
//     KTP_HALF_END for HLStatsX, persists match context to localinfo,
//     and fires `dod_stats_flush(id)` per connected client via
//     dodx_flush_all_stats()
//   - immediately remove_task()s the halftime watchdog so the
//     test environment doesn't get a forced map reload after 10s
//
// Args: <team1Score> <team2Score>
public cmd_test_end_first_half(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    new s1Arg[8], s2Arg[8];
    read_argv(1, s1Arg, charsmax(s1Arg));
    read_argv(2, s2Arg, charsmax(s2Arg));
    new s1 = str_to_num(s1Arg);
    new s2 = str_to_num(s2Arg);

    g_firstHalfScore[1] = s1;
    g_firstHalfScore[2] = s2;
    g_matchScore[1] = s1;
    g_matchScore[2] = s2;

    // Set the gamerules score too. handle_first_half_end() calls
    // save_first_half_scores() which calls update_match_scores_from_dodx()
    // — that READS from gamerules and OVERWRITES g_firstHalfScore[]. Without
    // this dodx_set_team_score(), the test-supplied scores get clobbered to
    // 0-0 (gamerules is empty in test mode since no actual rounds were
    // played). Surfaced by Tier 2 first run 2026-05-06 — test_13 / test_16
    // / restarthalf all asserted 3-1 / 7-4 / 3-1 scores but saw 0-0 because
    // of this overwrite.
    #if defined HAS_DODX
    if (g_hasDodxStatsNatives && dodx_has_gamerules()) {
        dodx_set_team_score(1, s1);
        dodx_set_team_score(2, s2);
    }
    #endif

    log_ktp("event=TEST_END_FIRST_HALF match_id=%s scores=%d-%d", g_matchId, s1, s2);

    handle_first_half_end();

    // Production path schedules a 10s watchdog (task_halftime_watchdog)
    // that force-reloads the map if changelevel
    // doesn't complete in time. In the test environment we don't want a
    // map reload mid-suite — kill the timer immediately. The state set by
    // handle_first_half_end() (g_secondHalfPending=true, scores saved,
    // localinfo populated, embed update sent) all stays in place.
    remove_task(g_taskHalftimeWatchdogId);

    console_print(id, "KTP_TEST_END_HALF1: ok match_id=%s scores=%d-%d", g_matchId, s1, s2);
    return PLUGIN_HANDLED;
}

// Bypass the chat-confirmation flow on `.forcereset` and call the stock
// `execute_force_reset()` helper directly with synthetic admin metadata.
// Production's cmd_forcereset (KTPMatchHandler.sma:6461-6511) requires
// the admin to type the command twice within 10s; for tests we want to
// exercise the cleanup path itself without the confirmation dance.
//
// The state guard (must have *something* to reset) is also
// bypassed: tests may want to call this on a clean state to verify it's
// idempotent / doesn't crash (defensive).
public cmd_test_forcereset(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    log_ktp("event=TEST_FORCERESET match_id=%s prev_state_live=%d pending=%d prestart=%d h2pending=%d",
        g_matchId, g_matchLive ? 1 : 0, g_matchPending ? 1 : 0,
        g_preStartPending ? 1 : 0, g_secondHalfPending ? 1 : 0);

    execute_force_reset(id, "test_admin", "STEAM_0:0:99999999", "127.0.0.1");

    console_print(id, "KTP_TEST_FORCERESET: ok");
    return PLUGIN_HANDLED;
}

// Bypass the chat-confirmation flow on `.restarthalf` and call the stock
// `execute_restart_half()` helper directly. Production's cmd_restarthalf
// (KTPMatchHandler.sma:6710-6770) requires confirmation AND validates
// state preconditions (live h2, not OT). The test rcon enforces the
// preconditions itself so the test failure is at the rcon layer (cleaner
// error messages) rather than inside execute_restart_half.
public cmd_test_restarthalf(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    if (!g_matchLive) {
        console_print(id, "KTP_TEST_RESTARTHALF: ERROR not_live");
        return PLUGIN_HANDLED;
    }
    if (g_currentHalf != 2) {
        console_print(id, "KTP_TEST_RESTARTHALF: ERROR not_half2 (current_half=%d)", g_currentHalf);
        return PLUGIN_HANDLED;
    }
    if (g_inOvertime) {
        console_print(id, "KTP_TEST_RESTARTHALF: ERROR in_overtime");
        return PLUGIN_HANDLED;
    }

    log_ktp("event=TEST_RESTARTHALF match_id=%s h1=%d-%d",
        g_matchId, g_firstHalfScore[1], g_firstHalfScore[2]);

    execute_restart_half(id, "test_admin", "STEAM_0:0:99999999", "127.0.0.1");

    console_print(id, "KTP_TEST_RESTARTHALF: ok match_id=%s", g_matchId);
    return PLUGIN_HANDLED;
}

// Drive `.setstate` without the chat layer: <half> <allies> <axis> <h1t1> <h1t2>.
//
// Unlike cmd_test_restarthalf above, this does NOT re-implement the
// preconditions — it calls the same setstate_parse_token(),
// setstate_gate_reason() and setstate_validate_scores() stocks cmd_setstate
// calls, so a rule that changes in one path cannot silently pass in the other.
//
// Skipped: splitting a chat string into tokens (the harness has no connected
// client to type one), and the retype-to-confirm window. The latter is NOT
// purely an interactive affordance — it also carries the slot-recycle identity
// guard, which therefore stays unexercised by any test.
//
// Reject reasons are emitted as names, not enum ordinals, and reuse the
// vocabulary already in the SETSTATE_REJECTED log lines so tests assert on
// meaning rather than on a number that shifts when the enum grows.
//
// execute_setstate() schedules the deferred Discord embed exactly as production
// does — the fake-ingest fixture observes it, same as the advance_live rcon.
public cmd_test_setstate(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    if (read_argc() != 6) {
        console_print(id, "KTP_TEST_SETSTATE: ERROR usage=<half> <allies> <axis> <h1team1> <h1team2>");
        return PLUGIN_HANDLED;
    }

    new arg[12], vals[5];
    for (new i = 0; i < 5; i++) {
        read_argv(i + 1, arg, charsmax(arg));
        if (!setstate_parse_token(arg, vals[i])) {
            console_print(id, "KTP_TEST_SETSTATE: REJECTED parse=bad_token pos=%d arg='%s'", i + 1, arg);
            return PLUGIN_HANDLED;
        }
    }
    new half = vals[0], allies = vals[1], axis = vals[2], h1t1 = vals[3], h1t2 = vals[4];

    switch (setstate_gate_reason()) {
        case SETSTATE_GATE_NOT_LIVE: {
            console_print(id, "KTP_TEST_SETSTATE: REJECTED gate=not_live");
            return PLUGIN_HANDLED;
        }
        case SETSTATE_GATE_OVERTIME: {
            console_print(id, "KTP_TEST_SETSTATE: REJECTED gate=overtime");
            return PLUGIN_HANDLED;
        }
        case SETSTATE_GATE_INTERMISSION: {
            console_print(id, "KTP_TEST_SETSTATE: REJECTED gate=intermission");
            return PLUGIN_HANDLED;
        }
    }

    new t1h2 = 0, t2h2 = 0;
    switch (setstate_validate_scores(half, allies, axis, h1t1, h1t2, t1h2, t2h2)) {
        case SETSTATE_SCORES_BAD_HALF: {
            console_print(id, "KTP_TEST_SETSTATE: REJECTED scores=bad_half half=%d", half);
            return PLUGIN_HANDLED;
        }
        case SETSTATE_SCORES_NEGATIVE_H2: {
            console_print(id, "KTP_TEST_SETSTATE: REJECTED scores=negative_h2 t1h2=%d t2h2=%d", t1h2, t2h2);
            return PLUGIN_HANDLED;
        }
        case SETSTATE_SCORES_H1_MISMATCH: {
            console_print(id, "KTP_TEST_SETSTATE: REJECTED scores=h1_mismatch");
            return PLUGIN_HANDLED;
        }
    }

    log_ktp("event=TEST_SETSTATE match_id=%s half=%d allies=%d axis=%d h1=%d,%d",
        g_matchId, half, allies, axis, h1t1, h1t2);

    // Mirror the production confirm branch, which clears the latch immediately
    // before executing. Unreachable in the harness (no connected client can arm
    // it), but leaving a stale latch behind would be a difference for no reason.
    g_setStatePending = 0;
    g_setStatePendingSid[0] = EOS;
    g_setStateTime = 0.0;

    execute_setstate(id, "test_admin", "STEAM_0:0:99999999", "127.0.0.1",
        half, allies, axis, h1t1, h1t2, t1h2, t2h2);

    console_print(id, "KTP_TEST_SETSTATE: ok half=%d allies=%d axis=%d h1=%d,%d h2=%d,%d",
        half, allies, axis, h1t1, h1t2, t1h2, t2h2);
    return PLUGIN_HANDLED;
}

// Emit `KTP_MATCH_START` (log_message → HLStatsX UDP + L*.log) and
// `event=ROUNDLIVE_MATCH_START_LOG` (log_ktp) using the current match
// state. Mirrors what production's `task_roundlive_match_context()`
// (KTPMatchHandler.sma:1480-1499) emits when the engine fires round-live
// after match start. The production task is gated on `g_matchLive` and
// the engine `RoundState=1` event, neither of which fires in the test
// environment without a real round; this rcon lets Tier 2 tests assert
// the log line emission directly.
//
// Half text format mirrors production: "1st" for half 1, "2nd" for
// half 2, "OT N" for OT round N (matches task_advance_live's halfText
// derivation).
public cmd_test_fire_match_start_log(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    new halfText[8];
    if (g_currentHalf == 1) {
        copy(halfText, charsmax(halfText), "1st");
    } else if (g_currentHalf == 2) {
        copy(halfText, charsmax(halfText), "2nd");
    } else if (g_currentHalf > OT_HALF_BASE) {
        formatex(halfText, charsmax(halfText), "OT%d", g_currentHalf - OT_HALF_BASE);
    } else {
        formatex(halfText, charsmax(halfText), "%d", g_currentHalf);
    }

    new startEpoch = get_systime();
    log_message("KTP_MATCH_START (matchid ^"%s^") (map ^"%s^") (half ^"%s^") (type ^"%d^") (event_epoch ^"%d^")",
        g_matchId, g_currentMap, halfText, _:g_matchType, startEpoch);
    log_ktp("event=ROUNDLIVE_MATCH_START_LOG matchid=%s map=%s half=%s type=%d",
        g_matchId, g_currentMap, halfText, _:g_matchType);

    // Mirror the KTP_MATCH_START line into the AMXX log directory so
    // tests/integration/log_tail.py can find it via wait_for_log_substring
    // (which polls dod/addons/ktpamx/logs/ — log_message writes to engine
    // dod/logs/ which the test infrastructure doesn't read). Production is
    // unaffected: the engine path remains the load-bearing route to
    // HLStatsX UDP via logaddress_add. Surfaced 2026-05-06 first Tier 2
    // run — test_8 timed out waiting on a substring that lived in a
    // different log dir.
    log_amx("KTP_MATCH_START (matchid ^"%s^") (map ^"%s^") (half ^"%s^") (type ^"%d^") (event_epoch ^"%d^") [test-mode mirror]",
        g_matchId, g_currentMap, halfText, _:g_matchType, startEpoch);

    console_print(id, "KTP_TEST_ROUNDLIVE_LOG: ok match_id=%s half=%s", g_matchId, halfText);
    return PLUGIN_HANDLED;
}

// Emit the production-shape 2nd-half-abandon Discord embed update
// (KTPMatchHandler.sma:4284-4288 — "MATCH ENDED (2nd half) - 1st half: %s %d - %d %s").
// The full production abandon-detection path runs in plugin_cfg / map-load
// and reads localinfo to reconstruct match context after a server restart
// during a 2nd-half match — too complex to drive from a single test rcon.
// Instead, this rcon uses the current `g_team1Name`/`g_team2Name`/
// `g_firstHalfScore[1/2]` state (populated by the test driver chain
// `setup_match → advance_pending → advance_live → end_first_half`) and
// emits the production-shape status string directly.
//
// What this DOES validate:
//   - The abandon-shape Discord embed update format is correct
//   - The /edit POST round-trips through Discord Relay with the right text
//   - send_match_embed_update() handles a "MATCH ENDED" status correctly
//
// What this DOES NOT validate:
//   - The localinfo-driven abandon-detection logic itself
//     (KTPMatchHandler.sma:4260-4298, lives in plugin_cfg / map-load path)
//   - HLStatsX `KTP_MATCH_END (status "abandoned_2nd_half")` log emission
//   - dodx_flush_all_stats() type=abandoned_2nd_half flushing
//
// Those gaps are documented in SESSION_3_DISCORD_EMISSION_AUDIT.md § Test
// 16 deferral notes; the matchday-time abandon recovery path is exercised
// manually rather than test-driven.
public cmd_test_abandon_match(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    // Mode arg: "h2" (default — backward compatible with the original 0.10.126
    // single-shape contract used by test 16) or "ot1"/"ot2" (OT-abandon shape,
    // added 0.10.136 for the test 16b OT variant — KTPMatchHandler.sma:4572-4612
    // production OT-abandon branch with status string
    // "MATCH ENDED (OT%d) - Regulation: %s %d - %d %s (tied)").
    new modeArg[8];
    read_argv(1, modeArg, charsmax(modeArg));
    if (!modeArg[0]) copy(modeArg, charsmax(modeArg), "h2");

    if (equal(modeArg, "ot1") || equal(modeArg, "ot2")) {
        new otRound = str_to_num(modeArg[2]);
        // Optional regulation-score args; default to 0-0 if absent. Production
        // OT-abandon reads from LOCALINFO_REG_SCORES (set during regulation
        // end); we accept them directly here since the test driver chain
        // doesn't include a full regulation-finish step.
        new regArg1[8], regArg2[8];
        read_argv(2, regArg1, charsmax(regArg1));
        read_argv(3, regArg2, charsmax(regArg2));
        new regS1 = str_to_num(regArg1);
        new regS2 = str_to_num(regArg2);

        log_ktp("event=TEST_ABANDON_MATCH match_id=%s mode=ot%d reg=%d-%d team1=%s team2=%s",
            g_matchId, otRound, regS1, regS2, g_team1Name, g_team2Name);

        #if defined HAS_CURL
        if (!g_disableDiscord) {
            new abandonedStatus[128];
            formatex(abandonedStatus, charsmax(abandonedStatus),
                "MATCH ENDED (OT%d) - Regulation: %s %d - %d %s (tied)",
                otRound, g_team1Name, regS1, regS2, g_team2Name);
            send_match_embed_update(abandonedStatus);
        }
        #endif

        g_matchLive = false;
        g_preStartPending = false;
        g_matchPending = false;
        g_inOvertime = false;
        g_otRound = 0;

        console_print(id, "KTP_TEST_ABANDON: ok match_id=%s mode=ot%d reg=%d-%d",
            g_matchId, otRound, regS1, regS2);
        return PLUGIN_HANDLED;
    }

    // Default path: 2nd-half-abandon shape (existing contract).
    log_ktp("event=TEST_ABANDON_MATCH match_id=%s mode=h2 h1=%d-%d team1=%s team2=%s",
        g_matchId, g_firstHalfScore[1], g_firstHalfScore[2], g_team1Name, g_team2Name);

    #if defined HAS_CURL
    if (!g_disableDiscord) {
        new abandonedStatus[128];
        formatex(abandonedStatus, charsmax(abandonedStatus),
            "MATCH ENDED (2nd half) - 1st half: %s %d - %d %s",
            g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
        send_match_embed_update(abandonedStatus);
    }
    #endif

    g_matchLive = false;
    g_preStartPending = false;
    g_matchPending = false;

    console_print(id, "KTP_TEST_ABANDON: ok match_id=%s h1=%d-%d",
        g_matchId, g_firstHalfScore[1], g_firstHalfScore[2]);
    return PLUGIN_HANDLED;
}

// Drive the production tech-pause helper directly. Skips the 5s pre-pause
// countdown (UX surface) and the cmd_tech_pause id-based validation
// (KTPMatchHandler.sma:5654 — team lookup, budget check, spectator guard) so
// the test can fire pause without a real player. Calls execute_pause() exactly
// as the prepause_countdown_tick final tick does on the production path
// (prepause_countdown_tick).
//
// Negative-path test contract (Tier 2 tests 10/11): pause should NOT cause any
// Discord embed update — pause status is a HUD-only feature
// (ReHLDS RH_SV_UpdatePausedHUD; see CLAUDE.md § Pause System). This rcon
// exercises the real execute_pause helper so a regression that adds Discord
// emission to the pause path is caught by the negative-path assertion.
//
// Use AFTER advance_live so g_matchLive=true (production guard in cmd_tech_pause).
public cmd_test_tech_pause(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    // Synthesize the minimum tech-pause state so unpause works cleanly + the
    // hostname update reflects the right owner. Production cmd_tech_pause sets
    // these before trigger_pause_countdown (KTPMatchHandler.sma:5694-5717).
    g_pauseOwnerTeam = 1;
    g_unpauseRequested = false;
    g_unpauseConfirmedOther = false;
    g_isTechPause = true;
    g_pauseDurationSec = 60;
    g_techPauseStartTime = get_systime();

    log_ktp("event=TEST_TECH_PAUSE match_id=%s", g_matchId);
    execute_pause("KTP-TEST", "tech_pause");

    console_print(id, "KTP_TEST_TECH_PAUSE: ok paused=%d", g_isPaused);
    return PLUGIN_HANDLED;
}

// Sibling to cmd_test_tech_pause — drives the production unpause helper
// (KTPMatchHandler.sma:2814). Same negative-path test contract: unpause should
// NOT emit Discord notifications. Pairs with cmd_test_tech_pause so the
// pause/unpause window can be asserted as a unit.
public cmd_test_tech_unpause(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    log_ktp("event=TEST_TECH_UNPAUSE match_id=%s", g_matchId);
    ktp_unpause_now("test");

    // Clear tech-pause state to match production unpause-completion flow.
    g_isTechPause = false;
    g_pauseOwnerTeam = 0;

    console_print(id, "KTP_TEST_TECH_UNPAUSE: ok paused=%d", g_isPaused);
    return PLUGIN_HANDLED;
}

// Fire `ktp_match_end` multi-forward with the supplied scores, log
// KTP_MATCH_END for HLStatsX parity, emit the production-shape match-end
// Discord embed update (a /edit POST against `g_discordMatchMsgId`, mirrors
// the production path at KTPMatchHandler.sma:776), and clear core state
// vars so subsequent test_setup_match calls start clean.
//
// Args: <team1Score> <team2Score>
public cmd_test_end_match(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    new s1Arg[8], s2Arg[8];
    read_argv(1, s1Arg, charsmax(s1Arg));
    read_argv(2, s2Arg, charsmax(s2Arg));
    new s1 = str_to_num(s1Arg);
    new s2 = str_to_num(s2Arg);

    // Cancel every deferred writer that can reopen stats or match context after
    // this command returns. In particular, task_roundlive_timeout() unpauses
    // DODX before task_roundlive_match_context() checks g_matchLive, so setting
    // the live flag false below is not sufficient to keep teardown quiescent.
    g_awaitingRoundLive = false;
    remove_task(g_taskRoundLiveTimeoutId);
    remove_task(g_taskSetMatchIdId);
    remove_task(g_taskMatchStartLogId);

    // Match production's ktp_match_teardown_notify ordering exactly: weapon
    // accumulators must flush while the daemon still holds match_id + half.
    // Emitting KTP_MATCH_END first clears that context, which made every Lane B
    // StatsMe row land with match_id=NULL/half=0 and left derived match damage
    // at zero even though weapon data itself was present.
    //
    // Lane B bots keep fighting after this RCON returns. Reset alone therefore
    // leaves a race: fresh post-end kills can enter DODX under the old native
    // match id and the next match's warmup flush emits them after HLStatsX has
    // already closed that id. Pause immediately after the final in-context
    // reset. The next full .testmatch follows cmd_ready -> task_deferred_stats
    // and resumes at RoundState=1 (or its timeout), exactly like production.
    #if defined HAS_DODX
    new flushed = dodx_flush_all_stats();
    new cleared = ktp_reset_test_wstats();
    dodx_set_stats_paused(1);
    log_ktp("event=STATS_FLUSH type=testmatch_end players=%d cleared=%d paused=1 match_id=%s",
        flushed, cleared, g_matchId);
    #endif

    log_ktp("event=TEST_END_MATCH match_id=%s final=%d-%d", g_matchId, s1, s2);
    log_message("KTP_MATCH_END (matchid ^"%s^") (map ^"%s^") (status ^"test^")",
        g_matchId, g_currentMap);

    // Production-shape match-end embed update — only fires if create-side
    // ran first (g_discordMatchMsgId set). send_match_embed_update no-ops
    // cleanly when msgId is empty (logs DISCORD_EDIT_SKIP). Status string
    // matches the production format at line 776.
    #if defined HAS_CURL
    if (!g_disableDiscord) {
        new finalStatus[128];
        new winner[64];
        if (s1 > s2) {
            formatex(winner, charsmax(winner), "%s wins!", g_team1Name);
        } else if (s2 > s1) {
            formatex(winner, charsmax(winner), "%s wins!", g_team2Name);
        } else {
            copy(winner, charsmax(winner), "Match tied!");
        }
        formatex(finalStatus, charsmax(finalStatus),
            "MATCH COMPLETE - Final: %d-%d - %s", s1, s2, winner);
        send_match_embed_update(finalStatus);
    }
    #endif

    new ret;
    ExecuteForward(g_fwdMatchEnd, ret, g_matchId, g_currentMap, g_matchType, s1, s2);

    // Production match-end (KTPMatchHandler.sma:785) also fires the AC
    // match-end POST. Mirror it here so the Tier 2 `test_17_ac_match_end_*`
    // test can assert the POST lands in FakeRelay's `received_ac_match_end`.
    // Test-mode-only by virtue of the `#if defined KTP_TEST_MODE` block
    // wrapping this entire function — production binary stays byte-identical.
    #if defined HAS_CURL
    send_ac_match_end(g_matchId);
    #endif

    // ORDER IS LOAD-BEARING: send_ac_match_end() drains the weapon timeline
    // and shot tail by reading DODX's native match id. Clear only after that
    // drain, while leaving stats paused so bot combat cannot reopen the closed
    // HLStatsX interval before the next test match reaches round-live.
    #if defined HAS_DODX
    ktp_set_match_context("");
    log_ktp("event=MATCH_ID_CLEARED reason=testmatch_end");
    #endif

    g_matchLive = false;
    g_preStartPending = false;
    g_matchPending = false;
    g_currentHalf = 0;

    if (g_testMatchActive) {
        g_testMatchActive = false;
        g_disableDiscord = false;
    }

    console_print(id, "KTP_TEST_END: ok match_id=%s final=%d-%d", g_matchId, s1, s2);
    return PLUGIN_HANDLED;
}

// The captain check lives in the chat hook, so the handler needs only an input state, no client.
// State 2 starts with an empty first entry, which no sanitized input equals: the confirm
// branch opens a menu, and an rcon caller has no player to show it to.
public cmd_test_13_queue_id_input(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    if (read_argc() != 3) {
        console_print(id, "KTP_TEST_13_QUEUE_ID: ERROR usage=<1|2> <input>");
        return PLUGIN_HANDLED;
    }

    new arg[8], input[128];
    read_argv(1, arg, charsmax(arg));
    read_argv(2, input, charsmax(input));
    trim(input);

    new inputState = str_to_num(arg);
    if ((inputState != 1 && inputState != 2) || arg[1] != EOS) {
        console_print(id, "KTP_TEST_13_QUEUE_ID: ERROR bad_state arg='%s'", arg);
        return PLUGIN_HANDLED;
    }
    if (!input[0]) {
        console_print(id, "KTP_TEST_13_QUEUE_ID: ERROR empty_input");
        return PLUGIN_HANDLED;
    }
    // Same refusal the 12man type menu applies before it opens the prompt.
    if (g_matchLive || g_preStartPending || g_matchPending) {
        console_print(id, "KTP_TEST_13_QUEUE_ID: ERROR match_in_progress");
        return PLUGIN_HANDLED;
    }

    g_is13CommunityMatch = true;
    g_13CaptainId = 0;
    g_13QueueId[0] = EOS;
    g_13QueueIdFirst[0] = EOS;
    g_13InputState = inputState;

    handle_13_queue_id_input(id, input);

    console_print(id, "KTP_TEST_13_QUEUE_ID: ok input_state=%d first=%s queue_id=%s",
        g_13InputState, g_13QueueIdFirst, g_13QueueId);
    return PLUGIN_HANDLED;
}

// Reset all match state to idle. Used by test teardown / setup-between-tests
// to guarantee a clean slate. Mirrors the cleanup ktp_forcereset performs
// without the confirmation dance.
public cmd_test_reset(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    g_matchType = MATCH_TYPE_COMPETITIVE;
#if defined HAS_CURL
    ac_arm_state_reset();
#endif
    g_preStartPending = false;
    g_matchPending = false;
    g_matchLive = false;
    g_currentHalf = 0;
    g_matchId[0] = EOS;
    g_matchMap[0] = EOS;
    g_matchScore[1] = 0;
    g_matchScore[2] = 0;
    g_captain1_team = 0;
    g_captain1_name[0] = EOS;
    g_captain1_sid[0] = EOS;
    g_captain2_team = 0;
    g_captain2_name[0] = EOS;
    g_captain2_sid[0] = EOS;
    set_localinfo(LOCALINFO_LIVE, "0");
    // Insulate Discord-emission tests from match-type ordering — `.scrim` sets
    // g_disableDiscord=true, and without an explicit reset here a test that
    // ran SCRIM before COMPETITIVE would silently lose the embed POST.
    g_disableDiscord = false;
    g_testMatchActive = false;
    // Discord persistent-embed state: cleared so a subsequent test_9b match-end
    // edit doesn't try to PATCH a stale message ID from a previous test run.
    clear_discord_match_identity();
    // Score-change guards used by task_periodic_score_save (sma:1290) — reset
    // to sentinel -1 so the first score event in the next test fires the
    // embed-update path instead of being suppressed as "no change" from a
    // stale prior-test value (e.g., 100/50 leftover from end_match).
    g_lastEmbedScore[1] = -1;
    g_lastEmbedScore[2] = -1;
    // An open Queue ID prompt left by amx_ktp_test_13_queue_id_input would
    // otherwise time out into the next test's log.
    g_13InputState = 0;
    g_13QueueIdFirst[0] = EOS;
    g_13QueueId[0] = EOS;
    g_is13CommunityMatch = false;
    g_13CaptainId = 0;
    remove_task(g_task13InputTimeoutId);
    log_ktp("event=TEST_RESET");
    console_print(id, "KTP_TEST_RESET: ok");
    return PLUGIN_HANDLED;
}

// Re-run load_discord_config() so a test that just swapped discord.ini on
// disk picks up the new values without a full plugin_init re-fire (which
// requires a changelevel — ~15s round trip). Used by test 9c which writes
// a deliberately wrong-secret discord.ini to verify auth-rejection routing.
public cmd_test_reload_discord_config(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    #if defined HAS_CURL
    load_discord_config();
    log_ktp("event=TEST_RELOAD_DISCORD_CONFIG status=ok");
    console_print(id, "KTP_TEST_RELOAD_DISCORD_CONFIG: ok");
    #else
    console_print(id, "KTP_TEST_RELOAD_DISCORD_CONFIG: ERROR no_curl");
    #endif
    return PLUGIN_HANDLED;
}

// Print current match-flow state as one-line JSON. Keys short to fit the
// console_print line cap.
//
// Field reference:
//   mt   = matchType enum int (0=COMP, 1=SCRIM, 2=12MAN, 3=DRAFT, 4=KTP_OT, 5=DRAFT_OT)
//   h    = currentHalf (0=none, 1/2=regulation, 101+=OT)
//   l    = matchLive (0/1)
//   p    = isPaused (0/1)
//   id   = matchId string
//   s1   = current Allies score
//   s2   = current Axis score
//   tb1  = tech budget remaining (allies, seconds)
//   tb2  = tech budget remaining (axis, seconds)
//   pn   = matchPending (0/1)
//   c1   = captain1 "name|sid"
//   c2   = captain2 "name|sid"
//   rc   = required ready count (post-bypass cvar)
public cmd_test_get_state(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    new c1[80], c2[80];
    formatex(c1, charsmax(c1), "%s|%s",
        g_captain1_name[0] ? g_captain1_name : "",
        g_captain1_sid[0]  ? g_captain1_sid  : "");
    formatex(c2, charsmax(c2), "%s|%s",
        g_captain2_name[0] ? g_captain2_name : "",
        g_captain2_sid[0]  ? g_captain2_sid  : "");

    console_print(id,
        "KTP_TEST_STATE: {^"mt^":%d,^"h^":%d,^"l^":%d,^"p^":%d,^"id^":^"%s^",^"s1^":%d,^"s2^":%d,^"tb1^":%d,^"tb2^":%d,^"pn^":%d,^"c1^":^"%s^",^"c2^":^"%s^",^"rc^":%d}",
        _:g_matchType,
        g_currentHalf,
        g_matchLive ? 1 : 0,
        g_isPaused ? 1 : 0,
        g_matchId,
        g_matchScore[1],
        g_matchScore[2],
        g_techBudget[1],
        g_techBudget[2],
        g_matchPending ? 1 : 0,
        c1,
        c2,
        get_required_ready_count());
    return PLUGIN_HANDLED;
}

// Pass-through for get_localinfo(). Tests use this to inspect persisted
// match-context keys (_ktp_mid, _ktp_h1, _ktp_state, _ktp_otst, etc.).
public cmd_test_get_localinfo(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;

    new key[64], val[256];
    read_argv(1, key, charsmax(key));
    if (!key[0]) {
        console_print(id, "KTP_TEST_LOCALINFO: ERROR missing_key");
        return PLUGIN_HANDLED;
    }

    get_localinfo(key, val, charsmax(val));
    console_print(id, "KTP_TEST_LOCALINFO: key=%s value=%s", key, val);
    return PLUGIN_HANDLED;
}

#endif // KTP_TEST_MODE

// Match server reservations (pickup blocks around booked matches)
#include "ktp_matchhandler_resv"
#include "ktp_matchhandler_handoff"
