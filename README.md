# KTP Match Handler

**Version 0.10.205** - Advanced competitive match management system for Day of Defeat servers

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
- **Always-On Recording (1.7.0+)**: HLTV records continuously via its own config; the data-server renamer names demos `<type>_<matchid>_<half>` from the `ktp_match_start`/`ktp_match_end` forwards this plugin fires; a second-half `.cancel`, `.forcereset`, a pending second half dropped by a map change, a second-half or OT ready-up with no players left when the timelimit runs out, or an OT round cut off by a map change closes the window through `ktp_match_aborted` (v0.10.188+; map-change abandon v0.10.189+; OT abandon v0.10.191+), which stats consumers do not see as a finished match. Consumer plugins `#include <ktp_matchhandler>` for the forward signatures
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
- **Logging**: AMX log (structured `[KTP] event=` lines) + Discord webhooks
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
   and makes `dodx_*` / `rh_*` calls that stock AMX Mod X does not provide —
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
.resetnames             Reset to default (Allies/Axis) (a player on a team, or an admin; before the 1st half only)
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
- `pause`, `resume`, `confirm`, `status` (without prefix). `cancel` needs the `.` or `/`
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
rh_set_server_pause(true);   // Pause
rh_set_server_pause(false);  // Unpause
```

There is no `server_cmd("pause")` fallback: without ReAPI the plugin does not load.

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

**Setup:** the template is [`documents/discord.ini.example`](documents/discord.ini.example); the relay itself is [KTPDiscordRelay](https://github.com/afraznein/KTPDiscordRelay).

### Match Server Reservations (`reservations.ini`, v0.10.199+)

A league match booked on ktpleague.gg reserves its server from one hour before the
booked hold to the hold's end. Inside that block `.12man` is refused and `.scrim`
needs a rostered player or approved ringer from either booked team on Allies or Axis
(checked at the command, the menu and again at first-half go-live). `.draft`,
`.ktp`, `.ktpOT` and `.draftOT` are unaffected. A pickup already in its 2nd half when a
block starts finishes, with chat warnings at block start and 30/15/5 minutes before
kickoff.

**A pickup's 2nd half never starts inside a block (v0.10.200+).** It moves: the server
posts its halftime state to the site, prints the free servers the site offers (chat and
copyable `connect ip:port` console lines every 30 s) and edits the Discord embed.
Joining an offered server, or typing `.resume` on any free server, claims it there; that
server restores the 2nd half with the same match id, swapped sides, 1st-half score,
budgets and roster, and goes live once `ktp_handoff_min_roster` (3) first-half players
per team are present. No free server, no site or no claim in time: the pickup ends after
its 1st half. Needs `handoff_url` and `handoff_secret` in `reservations.ini`.

The plugin polls `feed_url?server=<ip:port>` every 3 minutes with the
`x-internal-server-blocks` header and caches the last good answer in
`<datadir>/ktp_resv_cache.txt`. If the site stays unreachable the cache is enforced
for `ktp_resv_cache_max_age` seconds, then pickups are allowed and one admin alert is
posted. Template: [`documents/reservations.ini.example`](documents/reservations.ini.example).
No file means the feature is off.

Commands: `.reserved` (current or next block), `.resvoverride [off]` / rcon
`ktp_resv_override [off]` (ADMIN_RCON: lift the block on this server until it ends,
logged and posted to Discord), rcon `ktp_resv_status`, `.resume` (claim a moved 2nd
half), rcon `ktp_handoff_status`.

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

// ===== Match Server Reservations =====
ktp_resv_mode "1"                     // 0 off, 1 audit (log + Discord what WOULD be
                                      // refused, refuse nothing), 2 enforce. Fleet
                                      // value lives in the distributed dodserver.cfg
ktp_resv_cache_max_age "43200"        // Seconds the last good feed answer is enforced
                                      // with the site unreachable; then fail open + one alert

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

There is no separate match log file (`ktp_match_logfile` was removed). Plain
`KTP:` lines and structured `[KTP] event=` lines both go to the AMX log:
```
KTP: Game PAUSED by PlayerName (tech_pause) - Duration: 300 seconds
[KTP] event=PAUSE_EXECUTED initiator='PlayerName' reason='tech_pause' duration=300
[KTP] event=UNPAUSE_TOGGLE reason='countdown'
[KTP] event=MATCH_START map=dod_avalanche allies_ready=6 axis_ready=6 ...
```

**Some event types logged** (grep the source for `event=` for the full set):
- `PLUGIN_ENABLED` - Plugin initialization
- `MAPS_LOAD` - Map configuration loaded
- `PAUSE_EXECUTED` / `PAUSE_EXTENDED` / `PAUSE_TIMEOUT` / `PAUSE_REFUSED`
- `UNPAUSE_ATTEMPT` - Unpause requested
- `UNPAUSE_TOGGLE` - Unpause executed
- `MAPCFG` - Map config executed
- `MATCH_START` / `MATCH_START_REFUSED` / `MATCH_START_FAILED`

These lines stay in `addons/ktpamx/logs`; HLStatsX does not ingest them.

### 2. Discord Webhooks (Optional)
**Requirements:** cURL module + Discord relay service

Rich notifications with:
- 🎨 Emoji-based status indicators
- 📋 Structured message formatting
- ⏱️ Real-time event updates
- 📊 Player/team information

See **Discord Configuration** above for setup.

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
RegisterHookChain(RH_SV_UpdatePausedHUD, "OnPausedHUDUpdate", .post = false);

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

### Unsupported: stock AMX Mod X

The plugin will not load: it needs KTPAMXX's DODX natives and includes, and it
calls `rh_set_server_pause()` with no `server_cmd("pause")` fallback.

---

## Changelog

See [CHANGELOG.md](CHANGELOG.md) for the full version history.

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

GPL-3.0 - See [LICENSE](LICENSE) file for details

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

- **[documents/HLSTATSX_INTEGRATION.md](documents/HLSTATSX_INTEGRATION.md)** - HLStatsX match-stats integration design
- **[documents/IMPLEMENTATION_HISTORY.md](documents/IMPLEMENTATION_HISTORY.md)** - Implementation history, v0.6 to v0.9 (frozen)
- **[documents/WallPenetrationDebugSummary.md](documents/WallPenetrationDebugSummary.md)** - Why the stack runs without Metamod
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

- **Current Version**: v0.10.205
- **Status**: Production on KTP-ReHLDS extension mode. The version above is this tree's; which
  build the fleet runs is recorded by md5 outside this repo, not here
- **Runs On**: KTP-ReHLDS + KTP-ReAPI + KTPAMXX (extension mode, no Metamod)
- **Platforms**: Day of Defeat 1.3

---

## Quick Reference Card

```
╔════════════════════════════════════════════════════════════╗
║             KTP MATCH HANDLER v0.10.205                    ║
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

**KTP Match Handler v0.10.205** - Making competitive Day of Defeat matches better, one pause at a time.
