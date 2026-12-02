# KTP Match Handler

**Version 0.10.192** - Advanced competitive match management system for Day of Defeat servers

A feature-rich AMX ModX plugin providing structured match workflows, ReAPI-powered pause controls with real-time HUD updates, Discord integration, HLStatsX stats integration, match type differentiation, half tracking with context persistence, and comprehensive logging capabilities.

> **Requires KTPAMXX** — not stock AMX Mod X. See Requirements below.

---

## Key Features

### Match Management
- **Structured Match Workflow**: Pre-start → Pending → Ready-up → LIVE
- **Match Type System**: Competitive, Scrim, 12-man, and Draft modes with distinct configs
- **Season Control**: Password-protected season toggle - disable competitive matches off-season
- **Match Password Protection**: Competitive matches require password entry
- **Half Tracking**: Automatic 1st/2nd half detection with map rotation adjustment
- **Overtime System**: Explicit OT via `.ktpOT`/`.draftOT` commands - 10-min halves (`ktp_ot_timelimit`), password-protected
- **Match Context Persistence**: Match ID, pause counts, tech budget, and OT state survive map changes via localinfo
- **Unique Match IDs**: Format `{timestamp}-{shortHostname}` for stats correlation (e.g. `1768174986-ATL1`; 1.3 Community 12mans use `1.3-{queueId}-{shortHostname}`)
- **Captain System**: Team confirmation before ready-up phase
- **Ready-Up System**: Configurable player count per team (default: 6)
- **Auto-Config Execution**: Map-specific AND match-type-specific server settings
- **Player Roster Logging**: Full team rosters with SteamIDs and IPs logged to Discord
- **AC Auto-Start Arm** (v0.10.187+): `.ktp`/`.ktpOT` tell the anti-cheat API who is on teams from the password accept through go-live, so a signed-in AC client can start its session before the match is live; at ready-up, each on-team player with no AC session gets one private chat line asking him to start it. Report-only: neither can hold up or change a match
- **Match State Tracking**: Full visibility into match progress

### HLStatsX Integration (v0.7.0+)
- **Stats Separation**: Clean separation of warmup vs match stats
- **Match Context**: All stats logged with `(matchid "xxx")` property
- **Automatic Flushing**: Stats flushed at half/match end
- **KTP_MATCH_START/END**: Log markers for HLStatsX daemon parsing
- **Per-Match Tracking**: Same match ID persists across both halves

### HLTV Recording Integration (v0.10.4+)
- **Automatic Demo Recording**: [KTPHLTVRecorder](https://github.com/afraznein/KTPHLTVRecorder) hooks into match events
- **Always-On Recording (1.7.0+)**: HLTV records continuously via its own config; the data-server renamer names demos `<type>_<matchid>_<half>` from the `ktp_match_start`/`ktp_match_end` forwards this plugin fires; a second-half `.cancel`, `.forcereset`, a pending second half dropped by a map change, or an OT round cut off by one closes the window through `ktp_match_aborted` (v0.10.188+; map-change abandon v0.10.189+; OT abandon v0.10.191+), which stats consumers do not see as a finished match. Consumer plugins `#include <ktp_matchhandler>` for the forward signatures
- **Match Events**: KTPHLTVRecorder consumes the forwards and announces recording state in chat

### Advanced Pause System (ReAPI Native)
- **ReAPI Pause Integration**: Direct pause control via `rh_set_server_pause()` - bypasses engine
- **Complete Time Freeze**: `host_frame` stops, `g_psv.time` frozen, physics halted
- **Works with `pausable 0`**: Block engine pause, only KTP system works
- **Unified Countdown**: 5-second pre-pause countdown, 5-second unpause countdown
- **Real-Time HUD Updates**: MM:SS timer during pause (KTP-ReHLDS + KTP-ReAPI)
- **Server Messages Work**: rcon say, join/leave events display during pause
- **Player Chat**: Server processes, client rendering WIP (KTP-ReHLDS feature)
- **Pause Type**: Technical only (`.tech`, per-team time budget) — tactical pauses are disabled
- **Pause Extensions**: optional via `ktp_pause_max_extensions` (default 0 = disabled)
- **Auto-Warnings**: 30-second and 10-second countdown alerts
- **Two-Team Unpause**: Both teams must confirm to resume
- **Disconnect Protection**: Auto-pause with 30-second cancellable countdown

### Logging & Notifications
- **Triple Logging**: AMX log + KTP match log + Discord webhooks
- **Discord Integration**: Real-time notifications with emoji-rich formatting
- **Per-Match-Type Channels**: Route competitive, scrim, and 12-man matches to different Discord channels
- **Player Roster Logging**: Complete team lineups logged at match start (competitive only)
- **Structured Event Logs**: Key=value format for easy parsing
- **Player Tracking**: SteamID, IP, team recorded for all events

### Platform Compatibility
- **Full**: KTP-ReHLDS + KTP-ReAPI + KTPAMXX — the only supported configuration
- **Degraded**: standard ReHLDS + standard ReAPI — pause works, HUD updates do not
  (`RH_SV_UpdatePausedHUD` is a KTP-ReHLDS addition)
- **Unsupported**: stock AMX Mod X — the plugin will not load

---

## Quick Start

### Requirements

**Required:**
- **KTPAMXX 2.6.2+** — not stock AMX Mod X. This plugin includes `ktp_discord`
  and `ktp_version_reporter` and calls DODX natives that stock AMXX lacks.
  (Individual features need newer builds; see CHANGELOG.)
- **[KTP-ReAPI](https://github.com/afraznein/KTP-ReAPI)** — supplies
  `rh_set_server_pause()`, which the pause system calls **unguarded**. There are
  no `_reapi_included` fallbacks, so without ReAPI the plugin does not compile,
  and a binary built with it will not load if the module is absent.
- **[KTP-ReHLDS](https://github.com/afraznein/KTP-ReHLDS)** — HUD updates during
  pause, via the `RH_SV_UpdatePausedHUD` hook.
- **KTPAmxxCurl** — `ktp_discord` is an unconditional include; Discord *delivery*
  is optional, the module is not.
  Since 0.10.192 every HTTPS call verifies the server certificate, which needs
  **KTPAmxxCurl 1.3.18-ktp or later** (it supplies the system CA bundle). On an
  older module every HTTPS AC and Discord call fails with curl code 77.

**Optional:**
- Discord configuration in `<configsdir>/discord.ini` — without it the plugin
  runs fine and simply sends nothing.
- [KTPHLTVRecorder](https://github.com/afraznein/KTPHLTVRecorder) (automatic HLTV demo recording on match start/end)

### Installation

1. **Compile** the plugin:
   ```bash
   bash compile.sh
   ```

   `compile.sh` is the supported entry point — it generates the build-info
   include (git SHA + build time) that `amx_ktp_versions` reports, and stages the
   output. A separate `KTP_TEST_MODE=1 bash compile.sh` variant exists for
   integration testing; it is not for fleet deploy.

   Test builds also expose `.testmatch` and `amx_ktp_testmatch`, which always
   run a tournament-sized 6v6 bot match on a 12-slot ephemeral server.
   They remain disabled until `ktp_testmatch_enabled 1` is set and refuse to run
   unless `sv_lan 1`, the server is idle, and no human client is connected.
   `.testmatch` uses bots to execute the normal `.ktp` / `.confirm` / `.ready`
   path, assigns a `-TEST` match ID, and suppresses Discord and anti-cheat HTTP
   output. Use it only in an ephemeral Lane B server tree.

2. **Install** to your server:
   - `addons/ktpamx/plugins/KTPMatchHandler.amxx`

   KTPAMXX only. This plugin includes `ktp_discord` and `ktp_version_reporter`
   and makes ~58 `dodx_*` / `rh_*` calls that stock AMX Mod X does not provide —
   it will not load there.

3. **Add to** `plugins.ini`:
   ```
   KTPMatchHandler.amxx
   ```

4. **Configure** maps in `<configsdir>/ktp_maps.ini`:
   ```ini
   [dod_avalanche]
   config = ktp_avalanche.cfg
   name = Avalanche
   type = competitive
   ```

5. **Configure** Discord (optional) in `<configsdir>/discord.ini`:
   ```ini
   discord_relay_url=https://your-relay.run.app/reply
   discord_channel_id=1234567890123456789
   discord_auth_secret=your-secret-here
   ```

6. **Add to** `server.cfg`:
   ```
   // CRITICAL: Disable engine pause, use ReAPI pause only
   pausable 0

   // Pause System
   ktp_pause_duration "300"              // 5-minute base pause
   ktp_pause_extension "120"             // 2-minute extensions
   ktp_pause_max_extensions "2"          // Max 2 extensions
   ktp_prepause_seconds "5"              // Countdown before pause (live match)
   ktp_prematch_pause_seconds "5"        // Countdown before pause (pre-match)
   ktp_pause_countdown "5"               // Unpause countdown duration

   // Match System
   // (ready count is fixed per match type: 6 for .ktp/.ktpOT, 5 for others)
   ktp_tech_budget_seconds "300"         // 5-min tech budget per team
   ktp_ot_timelimit "10"                 // Minutes per OT half (ruleset 1.10); 1-60
   ktp_blocked_cvar_match_types "61"     // Match types refusing .ready from a client blocking cvar corrections
   ktp_unready_reminder_secs "30"        // Unready reminder interval
   ktp_unpause_reminder_secs "15"        // Unpause reminder interval

   // File Paths (auto-detected, only set if using custom paths)
   // ktp_maps_file "<configsdir>/ktp_maps.ini"
   // ktp_discord_ini "<configsdir>/discord.ini"
   ```

> **Note:** The `ktp_maps_file` and `ktp_discord_ini` CVARs are automatically set to use `get_configsdir()` at runtime. You only need to override them if using non-standard paths.

7. **Deploy** KTP-ReHLDS server binaries

8. **Restart** server

---

## Usage

### Starting a Match

```
Player types: .ktp <password>    (password required for competitive)
     ↓
Both teams type: .confirm (one captain per team)
     ↓
Players type: .ready (6 per team by default)
     ↓
Match goes LIVE! (5-second countdown)
     ↓
Map config auto-executes
```

**Blocked cvar corrections.** With KTPCvarChecker 7.41+ loaded, a player whose client is blocking
its corrections (typically `cl_filterstuffcmd 1`) cannot `.ready`. Chat tells them the cvar and the
fix. If a blocked player is on a team when the last `.ready` arrives, the match is held and that
player is named; it goes live on any ready player's next `.ready` once they fix it, spectate or leave. Nothing
is done to anyone once the match is live, and nobody is kicked, so a blocked player who joins a team
after LIVE is not stopped. Scrims are exempt by default (`ktp_blocked_cvar_match_types`). Without
the checker, `.ready` is unchanged.

**Alternative Match Types (no password required):**
- `.draft` - Draft match (always available, competitive config)
- `.12man` - 12-man match (select Standard or 1.3 Community Discord, then duration)
- `.scrim` - Scrim match (practice)

### Pause System

**To Pause:**
```
.tech           Technical pause (uses team budget, 5-sec countdown → PAUSED)
```

> **Note:** Tactical pauses (`.pause` / `.tac`) are disabled. Only `.tech` is allowed.

`.tech` works during a live match **and** during the non-live match windows —
pre-start confirm, ready-up pending, and the post-map-change halftime/OT gap
(v0.10.148). It is refused when no match context exists at all, and during the
live half-end intermission (changelevel in flight). Non-live tech time is
never charged to the budget. A non-live pause is ended by the pause-owning
team with `.resume`, by an RCON admin (including one sitting in spectator —
v0.10.149), or by everyone readying up, which unpauses at go-live. Admins are
deliberately still barred from spectator-`.resume` on a **live** pause: that
path assigns the pause owner from the caller's team and would record a bogus
one.

**LAN mode (`ktp_lan_mode 1`, default 0):** tech pauses never expire (run until
resolved), the team budget neither gates nor gets charged, and the pause HUD
shows `Remaining: NO LIMIT (LAN)` instead of a countdown. The cvar is read live
at every decision point, so it can be flipped over rcon mid-match — even
mid-pause. With it at 0, pause behavior is exactly the pre-0.10.148 behavior.

> **Unsticking a LAN-mode pause when nobody can end it.** If the pause-owning
> team has left and no admin is available — on a team, or in spectator for a
> non-live pause — expiry is off and there is no in-game exit. The graceful fix
> is rcon **`ktp_lan_mode 0`**, which re-arms expiry. It does **not** unpause
> instantly: the pause still has to run past its duration, which for a tech
> pause is the team's remaining budget (5:00 by default, and LAN mode never
> charged it). Flip the cvar 90 seconds in and nothing visible happens until
> the 5:00 mark, with the usual 30s/10s warnings on the way. Give it time
> before reaching for `.forcereset`, which is the destructive fallback and at
> halftime costs you the match. One case the cvar cannot fix: if the budget was
> frozen by an earlier `.resume`, expiry is suppressed independently of LAN
> mode and only the auto-confirm-unpause timer will end it. None of this is
> discoverable in-game, so it belongs in the LAN runbook.

**During Pause (shows real-time HUD):**
```
  == GAME PAUSED ==

  Type: TECHNICAL
  By: PlayerName

  Elapsed: 2:34  |  Remaining: 2:26
  Extensions: 1/2

  Pauses Left: A:1 X:0

  .resume  |  .go  |  .ext
```

**To Unpause:**
```
Team 1: .resume    ← Initiates unpause request
Team 2: .go        ← Confirms (both teams must agree)
     ↓
5-second countdown → LIVE!
```

**Pause Features:**
- `.ext` - Add 2 minutes (max 2× = 4 minutes total). Requires
  `ktp_pause_max_extensions` > 0 — extensions ship **disabled by default**, and
  `.ext` is hidden until enabled.
- Auto-warnings at 30s and 10s remaining
- Auto-unpause when timer expires
- `.nodc` - Cancel disconnect auto-pause (30-sec window)

### All Commands

> **Note:** All commands work with both `/` and `.` prefixes (e.g., `.pause` or `/pause`). The `.` prefix is preferred as it's shorter.

#### Match Control
```
.ktp <pw>               Initiate competitive match (password required)
.draft                  Initiate draft match (no password, always available)
.12man                  Initiate 12-man match (Standard or 1.3 Community)
.scrim                  Initiate scrim match (no password)
.ktpOT <pw>             Start KTP overtime round (password required)
.draftOT                Start draft overtime round (no password)
.confirm                Confirm team ready for start
.notconfirm             Remove team confirmation
.ready, .rdy            Mark yourself ready
.notready               Mark yourself not ready
.status                 View detailed match status
.prestatus              View pre-start confirmation status
.cancel                 Cancel match/pre-start
```

The all-lowercase forms `.ktpot` and `.draftot` are registered too, and
deliberately so — a 2026-04-26 incident on CHI2 had the lowercase form silently
dropped mid-match.

#### Overtime
```
.ktpOT, .draftOT        Start an OT round (see Match Control above)
```
`.otbreak` and `.skip` still answer, but only to say OT breaks are not
supported — the subsystem never had a start path and was removed in 0.10.167.

#### Pause Control
```
.pause, .tac            Tactical pause (DISABLED - use .tech)
.tech, .technical       Technical pause (uses team budget)
.resume                 Request unpause (owner team)
.go                     Confirm unpause (other team)
.ext, .extend           Extend pause +2 minutes
.nodc, .stopdc          Cancel disconnect auto-pause
```

#### Team Names & Score
```
.setallies <name>       Set custom Allies team name (a player on Allies, or an admin; before the 1st half only)
.setaxis <name>         Set custom Axis team name (a player on Axis, or an admin; before the 1st half only)
.names                  Show current team names
.resetnames             Reset to default (Allies/Axis)
.score                  Show current match score
```

#### Help & Admin Commands
```
.commands, .cmds        Show all commands (printed to console)
ktp_pause               Server/RCON pause (ADMIN_RCON) — still works
.cfg                    View current CVARs
.whoneedsready          List players who have not readied up
```

`ktp_pause` is **not** the console equivalent of `.pause`. `.pause`/`.tac` are
hard-denied (see Pause Types below); `ktp_pause` calls the pause countdown
directly and bypasses that disable, so it remains the only working tactical
pause on the server.

#### Match Recovery (ADMIN_RCON, destructive)

Both require confirmation: run the command twice within 10 seconds, from the
same player. Console equivalents exist under the `ktp_` prefix.

```
.forcereset             Clear ALL match state — recovers an abandoned server
ktp_forcereset          Console equivalent

.restarthalf            Restart the 2nd half to 0-0, preserving 1st half scores
.h2restart              Alias
ktp_restarthalf         Console equivalent

.setstate <half> <allies> <axis> <h1team1> <h1team2>
                        Set match state directly (chat-only, no console form)
```

`.setstate` overwrites the current half, both scoreboard totals, and the saved
1st-half split, then persists everything to localinfo so it survives a map
change. `allies`/`axis` are the cumulative totals as shown on the scoreboard
NOW; `h1team1`/`h1team2` are 1st-half scores **by team identity** (team 1
started as Allies, team 2 as Axis — sides swap in the 2nd half). The command
echoes the derived 2nd-half split and refuses inconsistent numbers (negative
derived H2). Requires a live non-OT match; the confirmation retype must match
the first request exactly.

#### Ready-Limit Override

```
.override_ready_limits  Toggle the ready-count requirement for go-live
```

Gated by a **SteamID allowlist** (`OVERRIDE_ADMIN_SIDS`), not an admin flag — an
ADMIN_RCON admin who isn't on the list cannot use it, and adding someone means
editing the source. Intended for solo go-live validation, not routine play.

#### Additional Aliases
All commands also work with the `/` prefix and some have additional forms:
- `pause`, `resume`, `confirm`, `cancel`, `status` (without prefix)
- `/tactical`, `.tactical` (same as `.pause` — and disabled with it)
- `/technical` (same as `.tech`)

---

## ⏸️ Advanced Pause System

### ReAPI Pause Implementation (NEW in v0.4.0)

The plugin uses **ReAPI's `rh_set_server_pause()` native** instead of the engine's `pause` command:

**Benefits:**
- ✅ **No command conflicts** - No `Cmd_AddMallocCommand` errors
- ✅ **Works with `pausable 0`** - Completely blocks engine pause
- ✅ **Direct state control** - Sets `g_psv.paused` directly via ReHLDS
- ✅ **Complete time freeze** - `SV_Physics()` doesn't run, `g_psv.time` frozen
- ✅ **Full feature support** - Countdown, tracking, extensions, Discord all work

**How it works:**
```pawn
// ReAPI pause (recommended - KTP-ReHLDS + ReAPI)
rh_set_server_pause(true);   // Pause
rh_set_server_pause(false);  // Unpause

// Fallback (base HLDS/ReHLDS without ReAPI)
server_cmd("pause");         // Requires pausable 1
```

**What gets frozen when paused:**
- ✅ Physics (`SV_Physics()` - entities don't move)
- ✅ Time (`g_psv.time` - server time frozen)
- ✅ Player movement (blocked)
- ✅ Projectiles (stop mid-air)
- ✅ Entity think functions (don't execute)

**What still works (KTP-ReHLDS + KTP-ReAPI features):**
- ✅ HUD updates (via `RH_SV_UpdatePausedHUD` hook in KTP-ReAPI)
- ✅ Server messages (rcon say, join/leave events, plugin announcements)
- ✅ Network messages (pause info displayed)
- ✅ Plugin tasks (timer checks, warnings)
- ⚠️ Player chat (server processes, client rendering WIP)

### Pause Types

| Type | Limit | Duration | Extensions | Command | Budget |
|------|-------|----------|------------|---------|--------|
| ~~Tactical~~ | ~~1 per team/match~~ | ~~5 min~~ | ~~2x 2 min~~ | ~~`.pause`~~ | ~~No~~ |
| **Technical** | Unlimited | Uses budget | Per cvar | `.tech` | 5 min/team/match |
| **Disconnect** | Auto | Uses budget | Per cvar | Auto | From tech |

> **Note:** Tactical pauses are disabled. Only technical pauses (`.tech`) are allowed.

> **Note:** A disconnect that the engine reports as a **kick** or a **ban** does not
> arm the auto tech-pause — the server removed that player, so their team is not
> spending budget over it. Every other kind still arms, an ordinary quit included.
> The skip is logged as `AUTO_TECH_PAUSE_SKIPPED`.

> **Note (v0.7.1):** Tactical pause limits and tech budgets are now per-MATCH, not per-half. Teams cannot reset their pause allowance by going to 2nd half.

### Pause Flow

```
Player types .tech
         ↓
5-second countdown
  "Pausing in 5..."
  "Pausing in 4..."
  ...
         ↓
rh_set_server_pause(true)
         ↓
Game FREEZES
  - Physics stop
  - Time stops
  - HUD updates (ReAPI)
  - Chat works (KTP-ReHLDS)
         ↓
Real-time timer counts up
  - Elapsed: 0:05, 0:06, ...
  - Remaining: 4:55, 4:54, ...
         ↓
Warnings at 30s and 10s
         ↓
Auto-unpause OR .resume → .go
         ↓
5-second countdown
  "Unpausing in 5..."
         ↓
rh_set_server_pause(false)
         ↓
Game RESUMES (LIVE!)
```

---

## Configuration

### Map Configuration (`ktp_maps.ini`)

**New section-based format (v0.4.0+):**

```ini
[dod_avalanche]
config = ktp_avalanche.cfg
name = Avalanche
type = competitive

[dod_flash]
config = ktp_flash.cfg
name = Flash
type = competitive

[dod_donner]
config = ktp_donner.cfg
name = Donner
type = competitive
```

**On match start**, the plugin automatically executes the map's config file.

Only `config` is parsed. `name` and `type` are documentary — the plugin never reads either, and a
section that declares no `config` is skipped rather than rejected (the live table uses one for
`dod_pandemic_aim`, a practice map with no match config).

> **The fleet's `ktp_maps.ini` is owned by `afraznein/KTPDoDServerConfig`**, at
> `serverfiles/dod/addons/ktpamx/configs/ktp_maps.ini`. Edit it there. The `ktp_maps.ini` in this
> repo is a CI fixture for `tests/config_parse/test_ktp_maps_ini.py`; changing it changes nothing on
> any server.

### Discord Configuration (`discord.ini`)

**Relay-based integration:**

```ini
; Discord Relay Service URL (with /reply endpoint)
discord_relay_url=https://discord-relay-XXXXX.run.app/reply

; Discord Channel ID (18-digit snowflake)
discord_channel_id=1234567890123456789

; Authentication Secret (must match relay's RELAY_SHARED_SECRET)
discord_auth_secret=your-secret-here

; Per-match-type channels. NOT optional in the way they look — see below.
discord_channel_id_default=1234567890123456789
discord_channel_id_12man=1234567890123456789
discord_channel_id_scrim=1234567890123456789
discord_channel_id_draft=1234567890123456789
```

**Channel routing — the fallback is not symmetric.** `discord_channel_id` is the
competitive channel: `.ktp` and `.ktpOT` post there. The other three keys are
required for their match type, with **no fallback** — leave
`discord_channel_id_12man` unset and 12-man matches post *nowhere*, silently.
Same for `_scrim` and `_draft`/`.draftOT`. Only `discord_channel_id_default`
(non-match context: `.forcereset`, cancellations) falls back, to
`discord_channel_id`.

**Discord notifications sent for:**
- ⏸️ Pause initiated (with countdown)
- ⏸️➕ Pause extended (+2 min)
- ▶️ Unpause countdown started
- ✅ Game LIVE (after unpause)
- ⚠️ Pause warnings (30s, 10s)
- ⏱️ Pause timeout (auto-unpause)
- 📴 Disconnect auto-pause
- ❌ Pause cancelled
- 🎮 Match start/end events

**Setup Guide:** See [`documents/discord_guide.md`](documents/discord_guide.md) for complete Discord relay setup.

### All CVARs

```
// ===== Pause System =====
ktp_pause_duration "300"              // Base pause duration (seconds) - Default: 5 min
ktp_pause_extension "120"             // Extension time per .ext - Default: 2 min
ktp_pause_max_extensions "0"          // Max extensions allowed - Default: 0 (disabled; .ext hidden)
ktp_prepause_seconds "5"              // Countdown before pause (live match)
ktp_prematch_pause_seconds "5"        // Countdown before pause (pre-match)
ktp_pause_countdown "5"               // Unpause countdown duration
ktp_unpause_reminder_secs "15"        // Reminder interval for unpause confirmation

// ===== Match System =====
// (ready count is fixed per match type: 6 for .ktp/.ktpOT, 5 for scrim/12man/draft — the 12man 5/team is deliberate)
ktp_tech_budget_seconds "300"         // Technical pause budget per team (5 min)
ktp_ot_timelimit "10"                 // Minutes per OT HALF (ruleset 1.10), range 1-60.
                                      // OT total = 2 x this. Read live at each OT
                                      // go-live, never cached. Set at server-config
                                      // level only — a map config setting it makes the
                                      // chat announcement and the actual clock disagree
ktp_lan_mode "0"                      // 1 = LAN event mode: tech pauses never expire
                                      // and don't charge the budget. Read live —
                                      // flip over rcon any time, no restart needed
ktp_unready_reminder_secs "30"        // Reminder interval for unready players
ktp_blocked_cvar_match_types "61"     // Bitmask of (1 << match type): where a client blocking
                                      // cvar corrections cannot .ready and holds go-live.
                                      // Bits: 0 ktp, 1 scrim, 2 12man, 3 draft, 4 ktpOT,
                                      // 5 draftOT. 61 = all but scrim; 0 = off.
                                      // Needs KTPCvarChecker 7.41+, inert without it
ktp_match_competitive "0"             // 1 = competitive (.ktp/.ktpOT), 0 = casual.
                                      // Set by the plugin, read by KTPCvarChecker
                                      // to pick its enforcement tier — a cross-plugin
                                      // contract, not an operator knob.

// ===== Anti-Cheat Integration =====
ktp_ac_baseline_mode "0"              // 1 = solo spray-baseline capture; weapon-timeline
                                      // batches upload under a synthetic match_id

// ===== File Paths (auto-detected, override only if needed) =====
ktp_maps_file "<configsdir>/ktp_maps.ini"    // Auto-detected at runtime
ktp_discord_ini "<configsdir>/discord.ini"   // Auto-detected at runtime
ktp_cfg_basepath "configs/"           // Base path for map configs (relative to the ktpamx/amxmodx dir)
```

---

## Logging

### 1. AMX Log
**Location:** `<logsdir>/L[MMDD].log` (i.e. `addons/ktpamx/logs/`)

Standard Half-Life log format with timestamps:
```
L 11/17/2025 - 18:30:45: KTP: Game PAUSED by PlayerName (tactical_pause)
L 11/17/2025 - 18:33:15: KTP: Pause warning - 30 seconds remaining
L 11/17/2025 - 18:35:45: KTP: Game LIVE - Unpaused by PlayerName
```

### 2. KTP Match Log
**Location:** Configurable (default: `ktp_match.log`)

Structured event-based log with key=value pairs:
```
[2025-11-17 18:30:45] event=PAUSE_EXECUTED initiator='PlayerName' reason='tactical_pause' duration=300
[2025-11-17 18:32:15] event=PAUSE_EXTENDED player='PlayerName' extension=1/2 seconds=120
[2025-11-17 18:35:45] event=UNPAUSE_TOGGLE source=reapi reason='countdown'
[2025-11-17 18:40:00] event=MATCH_START map=dod_avalanche allies_ready=6 axis_ready=6
```

**Event types logged:**
- `PLUGIN_ENABLED` - Plugin initialization
- `MAPS_LOAD` - Map configuration loaded
- `DISCORD_CONFIG_LOAD` - Discord integration loaded
- `PAUSE_ATTEMPT` - Pause requested
- `PAUSE_TOGGLE` - Pause state changed (source=reapi or source=engine_cmd)
- `PAUSE_EXECUTED` - Pause started
- `PAUSE_EXTENDED` - Pause extended
- `UNPAUSE_ATTEMPT` - Unpause requested
- `UNPAUSE_TOGGLE` - Unpause executed
- `MAPCFG` - Map config executed
- `DISCORD_ERROR` - Discord notification failed

### 3. Discord Webhooks (Optional)
**Requirements:** cURL module + Discord relay service

Rich notifications with:
- 🎨 Emoji-based status indicators
- 📋 Structured message formatting
- ⏱️ Real-time event updates
- 📊 Player/team information

**See [`documents/discord_guide.md`](documents/discord_guide.md) for setup instructions.**

---

## Technical Architecture

### ReAPI Integration

**Pause Control:**
```pawn
// Direct pause state manipulation (bypasses engine command)
rh_set_server_pause(true);   // Freeze game
rh_set_server_pause(false);  // Resume game
bool:rh_is_server_paused();  // Check state
```

**HUD Updates During Pause:**
```pawn
// KTP-ReAPI custom hook (exposes KTP-ReHLDS pause HUD updates)
#if defined _reapi_included && defined RH_SV_UpdatePausedHUD
RegisterHookChain(RH_SV_UpdatePausedHUD, "OnPausedHUDUpdate", .post = false);
#endif

public OnPausedHUDUpdate() {
    // Called every frame while paused by KTP-ReHLDS
    // Update HUD for all players
    // Shows elapsed/remaining time, extensions, commands
    return HC_CONTINUE;
}
```

### Timing System

**Real-time tracking using `get_systime()`:**
```pawn
// Store pause start time (Unix timestamp)
g_pauseStartTime = get_systime();

// Calculate elapsed time (works even when host_frametime = 0)
new elapsed = get_systime() - g_pauseStartTime;

// Calculate remaining time
new remaining = g_pauseDurationSec - elapsed;
```

**Why this works:**
- `get_systime()` returns real-world time (not game time)
- Continues advancing even when `g_psv.time` is frozen
- Enables accurate timer during pause
- Powers auto-warnings and auto-unpause

### KTP-ReHLDS Modifications

**Custom ReHLDS changes for pause functionality:**

1. **Message Sending During Pause:**
   ```cpp
   // Force send_message = TRUE during pause
   if (g_psv.paused && cl->active && cl->spawned)
       cl->send_message = TRUE;
   ```

2. **HUD Update Hook:**
   ```cpp
   // New hook chain for pause HUD updates
   void SV_UpdatePausedHUD(void) {
       if (!g_psv.paused) return;
       g_RehldsHookchains.m_SV_UpdatePausedHUD.callChain(...);
   }
   ```

3. **Pause State Query:**
   ```cpp
   bool IsPaused(void) {
       return g_psv.paused != FALSE;
   }
   ```

### Performance Optimizations (v0.4.0)

**CVAR Caching:**
- Cache CVAR pointers on `plugin_init()`
- Use `get_pcvar_num()` instead of `get_cvar_num()`
- Reduces ~180 CVAR lookups per second during pause

**Safe Task Management:**
```pawn
// Check task exists before removing
if (task_exists(taskId)) {
    remove_task(taskId);
}
```

**Static Variables:**
```pawn
// Prevent duplicate warnings
static bool:warned_30sec = false;
static bool:warned_10sec = false;
```

---

## Platform Support

### Optimal: KTP-ReHLDS + KTP-ReAPI

**All features work:**
- ✅ ReAPI pause natives (`rh_set_server_pause()`)
- ✅ Real-time HUD updates during pause (via `RH_SV_UpdatePausedHUD` hook)
- ✅ Server messages work (rcon say, join/leave events)
- ⚠️ Player chat (server processes, client rendering WIP)
- ✅ Automatic timer checks (no player interaction needed)
- ✅ Complete time freeze
- ✅ Discord notifications
- ✅ All pause features (countdown, extensions, tracking)

### Good: Standard ReHLDS + Standard ReAPI

**Most features work:**
- ✅ ReAPI pause natives work
- ✅ Complete time freeze
- ✅ Discord notifications
- ❌ HUD updates limited (no `RH_SV_UpdatePausedHUD` hook)
- ❌ Chat frozen during pause (server messages and player chat)
- ⚠️ Timer checks require player commands

### Basic: Base AMX ModX

**Fallback mode:**
- ⚠️ Uses `server_cmd("pause")` fallback
- ⚠️ Requires `pausable 1`
- ⚠️ HUD frozen during pause
- ⚠️ Chat frozen during pause
- ⚠️ Timer checks require player commands
- ✅ Discord notifications still work
- ✅ Pause tracking works

---

## Changelog

### v0.10.67 (2026-02-02) - HLStatsX Stats Accuracy & Changelevel Diagnostics

**Fixed:**
- 🔧 **HLStatsX stats timing** - Reduced KTP_MATCH_START delay from 100ms to 10ms
  - Original delay caused 1-2 kills at match start to be missed by HLStatsX
- 🔧 **Abandoned match stats loss** - Added `dodx_flush_all_stats()` before KTP_MATCH_END
  - Previously abandoned matches didn't flush pending stats

**Added:**
- ✅ **Enhanced changelevel debug logging** - Diagnostics for map transition issues
  - `CHANGELEVEL_HOOK_FIRED` and `CHANGELEVEL_PASSTHROUGH` logs for troubleshooting

---

### v0.10.66 (2026-01-27) - HLStatsX First Half Stats Fix

**Fixed:**
- 🔧 **HLStatsX first half stats not recording** - KTP_MATCH_START log now uses delayed task
  - `log_message()` UDP send fails when called immediately after `dodx_flush_all_stats()`
  - Added 0.1s delay via `set_task()` to allow engine to stabilize before sending

---

### v0.10.59 (2026-01-13) - Hostname Timing Fix & Simplified Match IDs

**Fixed:**
- 🔧 **Hostname in demo filenames** - Was showing "Half_Life" due to early caching; now re-fetches at match start
- 🔧 **Match ID format** - Simplified to `{timestamp}-{shortHostname}` (e.g., `1768174986-ATL2`)

**Added:**
- ✅ **Short hostname codes** - ATL, DAL, etc. for cleaner demo filenames

---

### v0.10.55 (2026-01-13) - Cancel Command Expansion

**Added:**
- ✅ **`.cancel` during 2nd half pending** - Immediate cancel without confirmation
- ✅ **Discord embed uniformity** - All cancel/reset notifications use rich embeds

**Changed:**
- 🔧 **`.cancel` during live match** - Now suggests `.forcereset` for abandoned servers

---

### v0.10.53 (2026-01-12) - Auto-DC Tuning

**Changed:**
- 🔧 **Auto-DC countdown** - Increased from 10 to 30 seconds
- 🔧 **Auto-DC scope** - Only triggers for competitive modes (`.ktp`, `.ktpOT`, `.draft`, `.draftOT`)
- 🔧 **`.draftOT` password** - No longer requires password (only `.ktp` and `.ktpOT` require it)

---

### v0.10.47 (2026-01-10) - Force Reset Admin Command

**Added:**
- ✅ **`.forcereset` command** - Admins can recover abandoned servers
- ✅ **Requires ADMIN_RCON flag** - And confirmation step (type twice within 10s)
- ✅ **Clears ALL state** - Live, pending, prestart, pause, scores, rosters, localinfo

---

### v0.10.43 (2026-01-10) - Explicit Overtime Commands

**Added:**
- ✅ **`.ktpOT` and `.draftOT` commands** - Manually start overtime rounds
- ✅ **MATCH_TYPE_KTP_OT and MATCH_TYPE_DRAFT_OT** - New match types for explicit OT

**Changed:**
- 🔧 **No automatic OT** - Match flow simplified to h1 → h2 → done; captains control OT initiation

---

### v0.10.38 (2026-01-07) - 1.3 Community 12man Support

**Added:**
- ✅ **1.3 Community Discord 12man** - Queue ID input system for Discord integration
- ✅ **Queue ID confirmation** - Double-entry to prevent typos
- ✅ **Match ID format** - `1.3-{queueId}-{map}-{hostname}` for 1.3 Community matches
- ✅ **Queue ID cancel** - Type "cancel" or "abort" during entry to restart

---

### v0.10.36 (2026-01-06) - Discord 12man/Draft Channels

**Added:**
- ✅ **Discord channel for 12man** - `discord_channel_id_12man` config key
- ✅ **Discord channel for draft** - `discord_channel_id_draft` config key

---

### v0.10.35 (2026-01-06) - Tactical Pauses Disabled

**Changed:**
- 🔧 **Tactical pauses disabled** - Only `.tech` allowed; `.pause`/`.tac` rejected
- 🔧 **Pause extensions** - Disabled by default (`ktp_pause_max_extensions = 0`)

---

### v0.10.30 (January 2026) - Bug Fixes & Help Command

**Added:**
- ✅ **`.commands` / `.cmds`** - New help command that prints all available commands to console

**Fixed:**
- 🔧 **Intermission freeze** - No longer freezes at end of 2nd half/OT
- 🔧 **OT trigger** - Match now stays on same map for overtime instead of going to next in rotation
- 🔧 **2nd half pending HUD** - Now shows "=== 2ND HALF - Type .ready ===" with scores
- 🔧 **HLTV reminders** - Added at pre-start, pending, 2nd half, and OT continuation

**Removed:**
- ❌ Debug commands (`.sbtest`, `.teamtest`)

---

### v0.10.4 (2025-12-24) - External Plugin Forwards

**Added:**
- ✅ **ktp_match_start forward** - External plugins can hook match start events (used by KTPHLTVRecorder)
- ✅ **ktp_match_end forward** - External plugins can hook match end events
- ✅ **HLTV Recording integration** - KTPHLTVRecorder hooks these forwards for automatic demo recording

**Technical:**
- Forwards fire on 1st half start and match completion (regulation or OT)

---

### v0.10.0 (2025-12-23) - Overtime System

**Added:**
- ✅ **Automatic Overtime** - Triggers when regulation ends in a tie
- ✅ **5-minute OT rounds** - Each round is 5 minutes, first team ahead at round end wins
- ✅ **Side swaps** - Teams swap sides between OT rounds
- ✅ **Break system** - Optional 10-minute break before OT with `.otbreak` / `.skip` commands
- ✅ **Break extensions** - `.ext` adds 5 minutes (2x per team during break)
- ✅ **OT state persistence** - OT round, scores, tech budgets survive map changes via localinfo

**Technical:**
- New localinfo keys: `_ktp_reg` (regulation totals), `_ktp_ots` (OT scores), `_ktp_otst` (OT state)
- Mode-based context detection: `h2`, `ot1`, `ot2`, etc.

---

### v0.7.1 (2025-12-18) - Match Context Persistence & Per-Match Pause Limits

**Added:**
- ✅ **Match context persistence** - Match ID, pause counts, and tech budget survive map changes via localinfo
- ✅ **Per-match pause limits** - Tactical pauses and tech budget now persist across halves (teams can't reset by going to 2nd half)
- ✅ **2nd half announcements** - Shows match ID and pause usage status when continuing a match

**Fixed:**
- 🔧 **Match ID restoration** - Match ID now properly restored when 2nd half starts
- 🔧 **Pause count persistence** - Pause counts carry over from 1st to 2nd half
- 🔧 **Tech budget persistence** - Remaining tech budget carries over to 2nd half

**Technical:**
- Uses localinfo keys: `_ktp_match_id`, `_ktp_half_pending`, `_ktp_pause_allies/axis`, `_ktp_tech_allies/axis`
- Context saved in `handle_map_change()`, restored in `plugin_cfg()`

### v0.7.0 (2025-12-17) - HLStatsX Stats Integration

**Added:**
- ✅ **HLStatsX integration** - Clean separation of warmup vs match stats
- ✅ **DODX natives** - `dodx_flush_all_stats()`, `dodx_reset_all_stats()`, `dodx_set_match_id()`
- ✅ **KTP_MATCH_START** - Log marker for HLStatsX daemon parsing
- ✅ **KTP_MATCH_END** - Log marker for HLStatsX daemon parsing
- ✅ **Match ID in stats** - `(matchid "xxx")` property in weaponstats log lines

**Improved:**
- 🎯 **Automatic stats flushing** - Stats flushed at half/match end with appropriate matchid
- 🎯 **Warmup separation** - Warmup stats logged without matchid before match starts

**Requires:**
- DODX module with HLStatsX natives (KTPAMXX)
- HLStatsX daemon with KTP event handlers (KTPHLStatsX)

### v0.6.0 (2025-12-16) - Match ID System & Ready Enhancements

**Added:**
- ✅ **Unique match ID system** - Format: `KTP-{timestamp}-{mapname}`
- ✅ **Match ID persistence** - Same ID for both halves (MySQL/stats correlation)
- ✅ **Match ID in Discord** - Displayed in code block notifications
- ✅ **`/whoneedsready` command** - Shows unready players with Steam IDs
- ✅ **`/unready` alias** - Alias for `/whoneedsready`
- ✅ **Steam IDs in announcements** - READY/NOTREADY messages include Steam IDs
- ✅ **Periodic unready reminders** - Every 30 seconds during ready phase

**Improved:**
- 🎯 **Half tracking** - Logs match_id in HALF_START and HALF_END events
- 🎯 **Streamlined flow** - Match goes LIVE immediately when all ready (no pause)

**Removed:**
- ❌ Automatic pause during ready phase
- ❌ Unpause countdown at match start

### v0.5.2 (2025-12-03) - KTP AMX Compatibility

**Fixed:**
- 🔧 **Dynamic config paths** - Use `get_configsdir()` for automatic path resolution
- 🔧 **Removed hardcoded paths** - No more `addons/amxmodx` assumptions
- 🔧 **ReAPI message** - Changed from WARNING to informational note (ReAPI is optional)

**Improved:**
- 🎯 **Cross-platform support** - Works with both AMX Mod X and KTP AMX without modification
- 🎯 **Better user feedback** - Clearer messaging when optional features are unavailable

### v0.5.1 (2025-12-02) - Critical Bug Fixes

**Fixed:**
- 🔧 **[CRITICAL]** cURL header memory leak causing accumulation on every Discord message
- 🔧 **[CRITICAL]** Tech pause budget integer underflow from system clock adjustments
- 🔧 **[HIGH]** Buffer overflow in player roster concatenation with 12+ players per team
- 🔧 **[HIGH]** Inconsistent team ID validation before g_techBudget array access
- 🔧 **[MEDIUM]** Various state cleanup and validation improvements

### v0.5.0 (2025-11-24) - Major Feature Update

**Added:**
- ✅ **Match type system** - COMPETITIVE, SCRIM, 12MAN modes with distinct behaviors
- ✅ **Per-match-type configs** - Auto-load `mapname_12man.cfg` or `mapname_scrim.cfg` with fallback
- ✅ **Per-match-type Discord channels** - Route to different channels based on match type
- ✅ **Half tracking system** - Automatic 1st/2nd half detection and logging
- ✅ **Automatic map rotation** - Sets next map to current map for 2nd half
- ✅ **Half number in messages** - Discord shows "(1st half)" or "(2nd half)"
- ✅ **Player roster logging** - Full team lineups logged to Discord at match start (competitive only)
- ✅ **Dot command aliases** - All commands now work with `.` prefix (`.pause`, `.ready`, etc.)
- ✅ **`/draft` command** - Alias for `/start` and `/ktp`

**Changed:**
- 🔄 **`/startmatch` → `/ktp`** - Main match start command renamed (kept `/start`)
- 🔄 **`/start12man` → `/12man`** - Shorter command name with `.12man` alias
- 🔄 **`/startscrim` → `/scrim`** - Shorter command name with `.scrim` alias
- 🔄 **Removed `/ready` aliases** - Removed 'ready' and 'ktp' word aliases (conflict resolution)

**Improved:**
- 🎯 **Discord routing** - Match-type-specific channels with graceful fallback
- 🎯 **Config selection** - Tries match-type-specific configs first, falls back to standard
- 🎯 **Player accountability** - Full roster with SteamIDs and IPs logged for competitive matches

### v0.4.6 (2025-11-22) - Match Start Flow Fix

**Fixed:**
- 🐛 Match start entering uncontrollable tactical pause instead of LIVE countdown
- 🐛 Team confirmation triggering pre-pause countdown (wrong flow)
- 🐛 Countdown task not running during pause (tasks don't execute when paused)

**Changed:**
- 🔄 Countdown handling moved to `OnPausedHUDUpdate()` hook (runs during pause)
- 🔄 Confirmation now directly executes pause (no countdown)
- 🔄 Ready completion stays paused, starts countdown for smooth transition

### v0.4.5 (2025-11-22) - Critical Bug Fixes and Scrim Mode

**Added:**
- ✅ `/startscrim` and `/start12man` commands (skip Discord notifications)
- ✅ `g_disableDiscord` flag to control Discord webhook calls

**Fixed:**
- 🐛 Missing task cleanup before pre-pause countdown (race condition)
- 🐛 Missing pre-pause task cleanup in `plugin_end()` (memory leak)
- 🐛 Tech budgets not reset on match cancel (state carry-over)
- 🐛 Pre-pause state not cleared on match cancel
- 🐛 Double timestamp assignment race condition in pause flow
- 🐛 Disconnect state not cleared after unpause
- 🐛 Missing countdown task cleanup before `set_task()` (duplicate tasks)
- 🐛 Multiple simultaneous disconnects overwriting first disconnect info

**Optimized:**
- 📈 Removed duplicate config loading in `plugin_init()` (~25ms faster startup)

### v0.4.4 (2025-11-21) - Performance Optimizations

**Optimized:**
- 📈 Eliminated 8 redundant `get_mapname()` calls (use cached `g_currentMap`)
- 📈 Cached `g_pauseDurationSec` and `g_preMatchPauseSeconds` CVARs
- 📈 Index-based `formatex` in `cmd_status()` (30-40% faster string building)
- 📈 Switch statement in `get_ready_counts()` for cleaner team ID handling
- 📈 15-20% reduction in string operations during logging
- 📈 5-10% faster pause initialization with cached CVARs

### v0.4.3 (2025-11-20) - Discord Notification Filtering

**Added:**
- ✅ `send_discord_with_hostname()` helper function
- ✅ Hostname prefix to all Discord notifications

**Changed:**
- 🔄 Disabled non-essential Discord notifications
- 🔄 Only 3 essential notifications kept: Match start, Player pause, Disconnect auto-pause

### v0.4.2 (2025-11-20) - cURL Discord Integration Fix

**Fixed:**
- 🐛 Discord notifications not working (curl.inc was disabled)
- 🐛 Compilation errors with backslash character constants
- 🐛 JSON string escaping in formatex
- 🐛 Invalid cURL header constant

**Requires:**
- `curl_amxx.dll` module enabled in `modules.ini`
- `discord.ini` with relay URL, channel ID, and auth secret

### v0.4.1 (2025-11-17) - Pausable Cvar Removal

**Removed:**
- ❌ All pausable cvar manipulation code (no longer needed with ReAPI)
- ❌ `ktp_force_pausable` cvar
- ❌ `g_pcvarPausable` and `g_cvarForcePausable` variables

**Improved:**
- 🎯 Cleaner code (~33 lines removed)
- 🎯 Simpler client messages ("Game paused" vs "Pause enforced")

### v0.4.0 (2025-11-17) - ReAPI Pause + Major Overhaul

**Added:**
- ✅ **ReAPI pause natives** - `rh_set_server_pause()` for direct control
- ✅ **Works with `pausable 0`** - Block engine pause, use KTP system only
- ✅ **Unified countdown system** - ALL pause entry points use countdown
- ✅ **Pre-pause countdown** - 5-second warning before pause
- ✅ **Pause extensions** - `.ext` adds 2 minutes (max 2×)
- ✅ **Real-time HUD updates** - MM:SS timer via ReAPI hook
- ✅ **Auto-warnings** - 30-second and 10-second alerts
- ✅ **Auto-unpause** - When timer expires
- ✅ **Disconnect auto-pause** - 10-second cancellable countdown
- ✅ **Discord relay integration** - Relay service for webhooks
- ✅ **New map INI format** - Section-based configuration
- ✅ **Comprehensive logging** - AMX + KTP log + Discord

**Changed:**
- 🔄 **Pause implementation** - ReAPI natives replace `server_cmd("pause")`
- 🔄 **Main method** - Now `async Task Main` for ReAPI support
- 🔄 **Command registration** - Removed `pause` command (no conflicts)
- 🔄 **Platform degradation** - Graceful fallback for non-ReAPI servers

**Fixed:**
- 🐛 **`Cmd_AddMallocCommand` error** - No more pause command conflicts
- 🐛 **HUD during pause** - Real-time updates using `get_systime()`
- 🐛 **Server messages during pause** - rcon say and events work with KTP-ReHLDS
- 🐛 **Ready system bugs** - Undefined variable warnings
- 🐛 **Unsafe task removal** - All `remove_task()` calls now safe

**Performance:**
- 📈 **CVAR caching** - Reduced ~180 lookups/sec during pause
- 📈 **Static variables** - Prevent duplicate warnings
- 📈 **Optimized HUD** - Only updates when needed

**Documentation:**
- 📚 `deployment/REAPI_PAUSE_IMPLEMENTATION.md` - ReAPI pause technical guide
- 📚 `deployment/SERVER_TROUBLESHOOTING.md` - Debugging guide

### v0.3.3 - Previous Stable

- Two-team unpause confirmation
- Per-team tactical pause limits
- Technical pause budget system
- Disconnect detection
- Pre-start confirmation
- Discord webhook integration (direct)

**[Full Changelog](CHANGELOG.md)**

---

## Contributing

Contributions welcome! Please:

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/amazing-feature`)
3. Make your changes
4. Test thoroughly on KTP-ReHLDS + ReAPI
5. Commit changes (`git commit -m 'Add amazing feature'`)
6. Push to branch (`git push origin feature/amazing-feature`)
7. Open a pull request

**Areas for contribution:**
- 🎯 Additional pause features (e.g., coach system)
- 📊 Enhanced statistics tracking
- 🎨 Improved Discord embed formatting
- 🐛 Bug fixes and optimizations
- 📖 Documentation improvements
- 🧪 Unit tests and benchmarks

---

## License

MIT License - See [LICENSE](LICENSE) file for details

---

## Links

**KTP Projects:**
- **GitHub Repository**: [KTPMatchHandler](https://github.com/afraznein/KTPMatchHandler)
- **GitHub Issues**: [Report Bugs](https://github.com/afraznein/KTPMatchHandler/issues)
- **KTP-ReHLDS**: [Custom ReHLDS Fork](https://github.com/afraznein/KTP-ReHLDS)
- **KTP-ReAPI**: [Custom ReAPI Fork](https://github.com/afraznein/KTP-ReAPI)
- **KTPHLTVRecorder**: [Automatic HLTV Demo Recording](https://github.com/afraznein/KTPHLTVRecorder)

**Upstream Projects:**
- **ReAPI**: [Original ReAPI](https://github.com/s1lentq/reapi)
- **ReHLDS**: [Original ReHLDS](https://github.com/dreamstalker/rehlds)
- **AMX Mod X**: [Official Website](https://www.amxmodx.org/)

---

## Documentation

- **[deployment/REAPI_PAUSE_IMPLEMENTATION.md](deployment/REAPI_PAUSE_IMPLEMENTATION.md)** - Complete guide to ReAPI pause system
- **[deployment/SERVER_TROUBLESHOOTING.md](deployment/SERVER_TROUBLESHOOTING.md)** - Server setup and debugging
- **[CHANGELOG.md](CHANGELOG.md)** - Full version history

---

## Author

**Nein_**
- GitHub: [@afraznein](https://github.com/afraznein)
- Project: KTP Competitive Infrastructure

For support and questions, please open an issue on GitHub.

---

## Acknowledgments

- **s1lentq** - Original ReAPI and ReGameDLL development
- **dreamstalker** - Original ReHLDS project
- **ReHLDS Team** - Engine enhancements and architecture
- **ReAPI Team** - Module framework and hooks system
- **AMX Mod X Team** - Scripting platform
- **KTP Community** - Testing, feedback, and competitive insights
- **Discord Relay Project** - Webhook relay service

---

## Security Notes

**Important:**
- Never commit `discord.ini` to git (contains auth secrets)
- Keep `RELAY_SHARED_SECRET` private
- Use `.gitignore` to protect sensitive configs
- Restrict server file permissions appropriately

---

## Status

- **Current Version**: v0.10.192
- **Status**: Production (fleet-wide on KTP-ReHLDS extension mode; score persistence in live verification)
- **Tested On**: KTP-ReHLDS + KTP-ReAPI + KTPAMXX 2.7.x (extension mode, no Metamod)
- **Last Updated**: August 2026
- **Platforms**: Day of Defeat 1.3

---

## Quick Reference Card

```
╔════════════════════════════════════════════════════════════╗
║             KTP MATCH HANDLER v0.10.192                    ║
║              Quick Command Reference                       ║
╠════════════════════════════════════════════════════════════╣
║  MATCH CONTROL                                             ║
║  .ktp <pw>      Start competitive match (password req)     ║
║  .draft         Start draft match (no password)            ║
║  .12man         Start 12-man (Standard/1.3 Community)      ║
║  .scrim         Start scrim match (no password)            ║
║  .ktpOT <pw>    Start KTP overtime round (password req)    ║
║  .draftOT       Start draft overtime round (no password)   ║
║  .confirm       Confirm team ready                         ║
║  .ready         Mark yourself ready                        ║
║  .status        View match status                          ║
║  .score         View current match score                   ║
║                                                            ║
║  PAUSE CONTROL                                             ║
║  .tech          Technical pause (team time budget)         ║
║  .resume        Request unpause (your team)                ║
║  .go            Confirm unpause (other team)               ║
║  .nodc          Cancel disconnect auto-pause               ║
║                                                            ║
║  TEAM NAMES                                                ║
║  .setallies     Set Allies team name                       ║
║  .setaxis       Set Axis team name                         ║
║  .names         Show current team names                    ║
║                                                            ║
║  MATCH TYPES                                               ║
║  COMPETITIVE    .ktp (password + season required)          ║
║  DRAFT          .draft (always allowed)                    ║
║  12MAN          .12man (Standard or 1.3 Community)         ║
║  SCRIM          .scrim (always allowed)                    ║
║  KTP OT         .ktpOT (password required)                 ║
║  DRAFT OT       .draftOT (always allowed)                  ║
╚════════════════════════════════════════════════════════════╝
```

---

**KTP Match Handler v0.10.192** - Making competitive Day of Defeat matches better, one pause at a time.
