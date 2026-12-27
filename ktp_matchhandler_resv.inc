// ================= Match server reservations =================
// A league match booked on the site reserves this server from an hour before its hold
// to the hold's end. Inside that window .12man is refused and .scrim needs a player
// from one of the booked teams on Allies or Axis. .draft and the password-gated types
// are untouched. The site is the only source of truth; this side polls it, keeps the
// last good answer in memory and on disk, and fails open once that answer is too old.
//
// Included at the end of KTPMatchHandler.sma, so every global above is in scope. The
// .sma calls into this file only through untagged functions (no forced reparse).

#define RESV_MODE_OFF 0
#define RESV_MODE_AUDIT 1
#define RESV_MODE_ENFORCE 2
#define RESV_CACHE_REFRESH 3600

#define RESV_ALLOW 0
#define RESV_ALLOW_BOOKED 1
#define RESV_WOULD_REFUSE 2
#define RESV_REFUSE 3

#define RESV_POLL_INTERVAL 180.0
#define RESV_TICK_INTERVAL 30.0
#define RESV_FETCH_TIMEOUT 5
// A request whose callback never came must not block every later poll.
#define RESV_INFLIGHT_STALE 30
#define RESV_LEAD_NOTICE_SECS 900
#define RESV_CONNECT_LOOKAHEAD 3600
// One Discord post per would-refuse episode, not one per phase of the same attempt.
#define RESV_AUDIT_POST_DEBOUNCE 600

#define RESV_MAX_BLOCKS 16
#define RESV_MAX_IDS 384
#define RESV_MID_SIZE 40
#define RESV_TEXT_SIZE 24
#define RESV_TITLE_SIZE 64
// "Y:Z" with Z at most ten digits.
#define RESV_ID_SIZE 16
#define RESV_LINE_SIZE 256
#define RESV_BODY_SIZE 16384
#define RESV_WARN_MEMO 48

#define RESV_TASK_CONNECT_BASE 55700

new g_cvarResvMode;
new g_cvarResvMaxAge;
new g_taskResvPollId = 55636;
new g_taskResvTickId = 55637;

new g_resvFeedUrl[192];
new g_resvFeedSecret[128];
new bool:g_resvConfigured = false;
#if defined HAS_CURL
new curl_slist: g_resvCurlHeaders = SList_Empty;   // persistent, never freed (async safety)
#endif
new g_resvHeaderSecret[128];                         // the secret the slist above was built with
new g_resvHeaderLine[192];

// Live list: replaced whole by every accepted body, never edited in place.
new g_resvNum;
new g_resvMid[RESV_MAX_BLOCKS][RESV_MID_SIZE];
new g_resvStart[RESV_MAX_BLOCKS];
new g_resvKick[RESV_MAX_BLOCKS];
new g_resvEnd[RESV_MAX_BLOCKS];
new g_resvStartText[RESV_MAX_BLOCKS][RESV_TEXT_SIZE];
new g_resvEndText[RESV_MAX_BLOCKS][RESV_TEXT_SIZE];
new g_resvKickText[RESV_MAX_BLOCKS][RESV_TEXT_SIZE];
new g_resvTitle[RESV_MAX_BLOCKS][RESV_TITLE_SIZE];
new g_resvIdNum;
new g_resvId[RESV_MAX_IDS][RESV_ID_SIZE];
new g_resvIdBlock[RESV_MAX_IDS];
new g_resvGenerated;                 // the site's clock at the accepted answer; 0 = none
new g_resvAcceptedAt;                // this host's clock when it was accepted
new g_resvSource[8];                 // site, cache or test
new g_resvServerLabel[48];

// Staging: a body is parsed here and copied over the live list only once it is whole.
new g_resvStageNum;
new g_resvStageMid[RESV_MAX_BLOCKS][RESV_MID_SIZE];
new g_resvStageStart[RESV_MAX_BLOCKS];
new g_resvStageKick[RESV_MAX_BLOCKS];
new g_resvStageEnd[RESV_MAX_BLOCKS];
new g_resvStageStartText[RESV_MAX_BLOCKS][RESV_TEXT_SIZE];
new g_resvStageEndText[RESV_MAX_BLOCKS][RESV_TEXT_SIZE];
new g_resvStageKickText[RESV_MAX_BLOCKS][RESV_TEXT_SIZE];
new g_resvStageTitle[RESV_MAX_BLOCKS][RESV_TITLE_SIZE];
new g_resvStageIdNum;
new g_resvStageId[RESV_MAX_IDS][RESV_ID_SIZE];
new g_resvStageIdBlock[RESV_MAX_IDS];
new g_resvStageGenerated;
new g_resvStageServer[48];
new g_resvStageSkipped;              // blocks past the cap, ids past the cap or malformed, orphan lines

new g_resvBody[RESV_BODY_SIZE];
new g_resvInFlightAt;
new g_resvFetchAttempts;
new g_resvLastFetchOk;               // host clock of the last accepted site answer
new g_resvLastFetchFail;
new g_resvLastFailReason[48];
new bool:g_resvStaleAlerted = false;
new bool:g_resvCacheWriteWarned = false;
new bool:g_resvNoEndpointWarned = false;

new g_resvOverrideUntil;
new g_resvOverrideMid[RESV_MID_SIZE];

new g_resvCacheSig;                  // content hash of the body last written to disk; 0 = none this process
new bool:g_resvCacheSigSet = false;
new g_resvCacheGenerated;            // `generated` of the body last written to disk

new g_resvAuditPostKey[RESV_MID_SIZE + 8];
new g_resvAuditPostAt;

new g_resvWarnMemo[RESV_WARN_MEMO][RESV_MID_SIZE + 4];
new g_resvWarnNext;

#if defined KTP_TEST_MODE
new g_resvTestNow;
new bool:g_resvTestLoaded = false;
#endif

// ---------- pure decisions (also run by tests/config_parse through _pawn_sim) ----------

stock resv_decide(MatchType:type, mode, bool:trusted, bool:inBlock, bool:overridden, bool:bookedPresent) {
    if (mode <= RESV_MODE_OFF) return RESV_ALLOW;
    // .draft is allowed by ruling; .ktp/.ktpOT/.draftOT are the matches a block protects.
    if (type != MATCH_TYPE_12MAN && type != MATCH_TYPE_SCRIM) return RESV_ALLOW;
    if (!trusted || !inBlock || overridden) return RESV_ALLOW;
    if (type == MATCH_TYPE_SCRIM && bookedPresent) return RESV_ALLOW_BOOKED;
    if (mode >= RESV_MODE_ENFORCE) return RESV_REFUSE;
    return RESV_WOULD_REFUSE;
}

stock bool:resv_block_covers(start, end, now) {
    return (now >= start && now < end);
}

// generated is the site's clock. A host clock far behind it must not keep a cache alive forever.
stock bool:resv_age_trusted(generated, now, maxAge) {
    if (generated <= 0) return false;
    new age = now - generated;
    if (age > maxAge) return false;
    if (age < -maxAge) return false;
    return true;
}

stock bool:resv_override_active(until, now) {
    return (until > now);
}

// Which warning a running pickup is owed: -1 none, 0 block started, 1/2/3 at 30/15/5
// minutes to kickoff, 4 at kickoff. The highest due stage wins, so a server that comes
// up late in a block does not replay the earlier ones.
stock resv_overrun_stage(start, kick, now) {
    if (now < start) return -1;
    if (now >= kick) return 4;
    new left = kick - now;
    if (left <= 300) return 3;
    if (left <= 900) return 2;
    if (left <= 1800) return 1;
    return 0;
}

// ---------- small helpers ----------

stock resv_now() {
#if defined KTP_TEST_MODE
    if (g_resvTestNow > 0) return g_resvTestNow;
#endif
    return get_systime();
}

stock resv_mode() {
    return clamp(get_pcvar_num(g_cvarResvMode), RESV_MODE_OFF, RESV_MODE_ENFORCE);
}

stock resv_max_age() {
    new v = get_pcvar_num(g_cvarResvMaxAge);
    return (v > 0) ? v : 43200;
}

stock bool:resv_enabled() {
#if defined KTP_TEST_MODE
    if (g_resvTestLoaded) return true;
#endif
    return g_resvConfigured;
}

stock bool:resv_trusted(now) {
    return resv_age_trusted(g_resvGenerated, now, resv_max_age());
}

stock resv_type_name(MatchType:type, out[], len) {
    if (type == MATCH_TYPE_12MAN) copy(out, len, "12man");
    else if (type == MATCH_TYPE_SCRIM) copy(out, len, "scrim");
    else if (type == MATCH_TYPE_DRAFT) copy(out, len, "draft");
    else formatex(out, len, "type%d", _:type);
}

stock bool:resv_is_digits(const s[]) {
    if (!s[0]) return false;
    for (new i = 0; s[i]; i++) {
        if (s[i] < '0' || s[i] > '9') return false;
    }
    return true;
}

// The site sends the part of a legacy SteamID after "STEAM_x:", so the universe digit
// (STEAM_0 against STEAM_1) never decides a match. Bots, HLTV and pending ids carry no
// colon and never match.
stock bool:resv_id_shape_ok(const s[]) {
    if ((s[0] != '0' && s[0] != '1') || s[1] != ':') return false;
    new n = strlen(s[2]);
    if (n < 1 || n > 10) return false;
    return resv_is_digits(s[2]);
}

stock resv_sid_tail(const sid[], out[], len) {
    new c = contain(sid, ":");
    if (c < 0) {
        out[0] = EOS;
        return 0;
    }
    return copy(out, len, sid[c + 1]);
}

// Printable ASCII only: the label goes to chat, logs and a Discord embed.
stock resv_clean_text(const src[], out[], len) {
    new o = 0;
    for (new i = 0; src[i] && o < len; i++) {
        if (src[i] >= 32 && src[i] <= 126) out[o++] = src[i];
    }
    out[o] = EOS;
    trim(out);
}

stock resv_title(b, out[], len) {
    if (g_resvTitle[b][0]) copy(out, len, g_resvTitle[b]);
    else copy(out, len, "a booked match");
}

stock resv_time_text(const text[], at, now, out[], len) {
    if (text[0]) {
        copy(out, len, text);
        return;
    }
    new mins = (at - now) / 60;
    if (mins > 0) formatex(out, len, "%d min from now", mins);
    else if (mins < 0) formatex(out, len, "%d min ago", -mins);
    else copy(out, len, "now");
}

stock resv_post_admin(const title[], const desc[], color) {
    // A scrim switches Discord off for the match; a notice about the server still has to go out.
    new bool:was = g_disableDiscord;
    g_disableDiscord = false;
    send_discord_admin_embed(title, desc, color);
    g_disableDiscord = was;
}

stock resv_cache_path(out[], len) {
    new dir[128];
    get_datadir(dir, charsmax(dir));
    formatex(out, len, "%s/ktp_resv_cache.txt", dir);
}

// ---------- the live list ----------

// Every block covering now, in feed order. Returns how many were written.
stock resv_active_blocks(now, out[], max) {
    new n = 0;
    for (new b = 0; b < g_resvNum && n < max; b++) {
        if (resv_block_covers(g_resvStart[b], g_resvEnd[b], now)) out[n++] = b;
    }
    return n;
}

// The block that starts soonest after now and within horizon seconds, or -1.
stock resv_next_block(now, horizon) {
    new best = -1;
    for (new b = 0; b < g_resvNum; b++) {
        if (g_resvStart[b] <= now || g_resvStart[b] - now > horizon) continue;
        if (best < 0 || g_resvStart[b] < g_resvStart[best]) best = b;
    }
    return best;
}

stock bool:resv_id_in_blocks(const tail[], const blocks[], nblocks) {
    for (new i = 0; i < g_resvIdNum; i++) {
        if (!equal(g_resvId[i], tail)) continue;
        for (new k = 0; k < nblocks; k++) {
            if (g_resvIdBlock[i] == blocks[k]) return true;
        }
    }
    return false;
}

// A connected human on Allies or Axis whose id is on any active block's list.
// Spectators do not count: the rule is about who is in the scrim.
stock resv_find_booked_player(const blocks[], nblocks, outSid[], sidLen, outName[], nameLen) {
    new players[MAX_PLAYERS], num;
    get_players(players, num, "ch");
    for (new i = 0; i < num; i++) {
        new side = get_user_team(players[i]);
        if (side != 1 && side != 2) continue;
        new sid[44], tail[RESV_ID_SIZE];
        get_user_authid(players[i], sid, charsmax(sid));
        if (!resv_sid_tail(sid, tail, charsmax(tail))) continue;
        if (resv_id_in_blocks(tail, blocks, nblocks)) {
            copy(outSid, sidLen, sid);
            get_user_name(players[i], outName, nameLen);
            return players[i];
        }
    }
    return 0;
}

// ---------- the gate ----------

// Whether a pickup of this type may start now. One decision for the command, the menu
// and the go-live, so the three cannot drift. id is the player asking, 0 at go-live.
// Returns 1 to allow, 0 when refused (the refusal has already been told and logged).
stock resv_gate(id, MatchType:type, const phase[]) {
    new mode = resv_mode();
    if (mode == RESV_MODE_OFF || !resv_enabled()) return 1;
    if (type != MATCH_TYPE_12MAN && type != MATCH_TYPE_SCRIM) return 1;

    new now = resv_now();
    new bool:trusted = resv_trusted(now);
    if (!trusted) {
        resv_check_stale(now);
        return 1;
    }

    new blocks[RESV_MAX_BLOCKS];
    new nblocks = resv_active_blocks(now, blocks, sizeof(blocks));
    if (!nblocks) {
        resv_heads_up(id, now, mode, phase);
        return 1;
    }

    new bool:overridden = resv_override_active(g_resvOverrideUntil, now);
    new bookedSid[44], bookedName[32];
    new booked = 0;
    if (type == MATCH_TYPE_SCRIM && !overridden) {
        booked = resv_find_booked_player(blocks, nblocks, bookedSid, charsmax(bookedSid), bookedName, charsmax(bookedName));
    }

    new decision = resv_decide(type, mode, trusted, true, overridden, booked > 0);
    new b = blocks[0];
    new typeName[16], by[44];
    resv_type_name(type, typeName, charsmax(typeName));
    if (id > 0 && is_user_connected(id)) get_user_authid(id, by, charsmax(by));
    else copy(by, charsmax(by), "none");

    if (overridden) {
        log_ktp("event=RESV_OVERRIDE_ALLOWED type=%s phase=%s match_id=%s until=%d by=%s",
            typeName, phase, g_resvMid[b], g_resvOverrideUntil, by);
        return 1;
    }

    new title[RESV_TITLE_SIZE], startText[RESV_TEXT_SIZE], endText[RESV_TEXT_SIZE], kickText[RESV_TEXT_SIZE];
    resv_title(b, title, charsmax(title));
    resv_time_text(g_resvStartText[b], g_resvStart[b], now, startText, charsmax(startText));
    resv_time_text(g_resvEndText[b], g_resvEnd[b], now, endText, charsmax(endText));
    resv_time_text(g_resvKickText[b], g_resvKick[b], now, kickText, charsmax(kickText));

    if (decision == RESV_ALLOW_BOOKED) {
        log_ktp("event=RESV_SCRIM_ALLOWED phase=%s match_id=%s matched_sid=%s mode=%d",
            phase, g_resvMid[b], bookedSid, mode);
        if (mode == RESV_MODE_ENFORCE && !equal(phase, "golive")) {
            announce_all("Reserved for %s at %s. Scrim allowed: %s is on a booked roster.", title, kickText, bookedName);
        }
        return 1;
    }

    if (decision == RESV_WOULD_REFUSE) {
        log_ktp("event=RESV_WOULD_REFUSE type=%s phase=%s match_id=%s block_start=%d block_end=%d by=%s",
            typeName, phase, g_resvMid[b], g_resvStart[b], g_resvEnd[b], by);
        resv_audit_post(b, typeName, phase);
        return 1;
    }

    if (decision != RESV_REFUSE) return 1;

    log_ktp("event=RESV_REFUSED type=%s phase=%s match_id=%s block_start=%d block_end=%d by=%s",
        typeName, phase, g_resvMid[b], g_resvStart[b], g_resvEnd[b], by);

    if (equal(phase, "golive")) {
        announce_all("Start cancelled: this server is reserved from %s for %s.", startText, title);
        if (type == MATCH_TYPE_SCRIM) {
            announce_all("A rostered player or approved ringer from either team must be on Allies or Axis.");
        } else {
            announce_all("12mans can't start here until %s. Pick another server: ktpleague.gg/servers", endText);
        }
        return 0;
    }

    if (type == MATCH_TYPE_SCRIM) {
        client_print(id, print_chat, "[KTP] This server is reserved until %s for %s. Only those teams can scrim here now.", endText, title);
        client_print(id, print_chat, "[KTP] A rostered player or approved ringer from either team must be on Allies or Axis. Is your Steam linked on ktpleague.gg?");
    } else {
        client_print(id, print_chat, "[KTP] This server is reserved %s to %s for %s. 12mans can't start here now.", startText, endText, title);
        client_print(id, print_chat, "[KTP] Pick another server: ktpleague.gg/servers");
    }
    return 0;
}

// A pickup allowed now but with a block starting within the hour: a 2nd half that would
// start inside it is moved to another server (ktp_matchhandler_handoff.inc).
stock resv_heads_up(id, now, mode, const phase[]) {
    if (mode != RESV_MODE_ENFORCE || id <= 0 || !equal(phase, "command")) return;
    new b = resv_next_block(now, RESV_CONNECT_LOOKAHEAD);
    if (b < 0) return;
    new s[RESV_TEXT_SIZE], k[RESV_TEXT_SIZE];
    resv_time_text(g_resvStartText[b], g_resvStart[b], now, s, charsmax(s));
    resv_time_text(g_resvKickText[b], g_resvKick[b], now, k, charsmax(k));
    client_print(id, print_chat, "[KTP] Heads up: this server is reserved from %s (%s kickoff). A 2nd half that would start after that moves to another server.", s, k);
}

stock resv_audit_post(b, const typeName[], const phase[]) {
    new key[RESV_MID_SIZE + 8];
    formatex(key, charsmax(key), "%s/%s", g_resvMid[b], typeName);
    new now = get_systime();
    if (equal(key, g_resvAuditPostKey) && now - g_resvAuditPostAt < RESV_AUDIT_POST_DEBOUNCE) return;
    copy(g_resvAuditPostKey, charsmax(g_resvAuditPostKey), key);
    g_resvAuditPostAt = now;

    new title[RESV_TITLE_SIZE], desc[320];
    resv_title(b, title, charsmax(title));
    formatex(desc, charsmax(desc),
        "Audit mode: a **%s** start (%s) would have been refused on this server.^nReserved for %s (match %s), block %s to %s.",
        typeName, phase, title, g_resvMid[b], g_resvStartText[b][0] ? g_resvStartText[b] : "?", g_resvEndText[b][0] ? g_resvEndText[b] : "?");
    resv_post_admin("<:KTP:1002382703020212245> Reservation (audit): would refuse", desc, DISCORD_COLOR_BLUE);
}

// The first-half go-live of a pickup. A continuation is not gated here: a pickup's pending
// 2nd half is refused by handoff_h2_refused() and moved. Returns 1 when the start was
// refused and the pending phase has been backed out.
stock resv_golive_refused() {
    // Any 2nd-half pending is excluded, not only a same-map one: the teardown below only
    // undoes a first half and would strand a continuation's state.
    if (g_secondHalfPending) return 0;
    if (g_inOvertime) return 0;
    if (resv_gate(0, g_matchType, "golive")) return 0;
    log_ktp("event=RESV_GOLIVE_CANCELLED map=%s", g_currentMap);
    pending_setup_teardown("resv_golive_refused");
    return 1;
}

// ---------- staleness: keep enforcing a recent answer, then fail open once, loudly ----------

stock resv_check_stale(now) {
    if (!resv_enabled() || resv_trusted(now)) return;
    // Not before the first attempt has answered: at boot an empty list is only "not yet".
    if (!g_resvFetchAttempts) return;
    if (g_resvStaleAlerted) return;
    g_resvStaleAlerted = true;

    new age = g_resvGenerated ? (now - g_resvGenerated) : -1;
    log_ktp("event=RESV_STALE_FAIL_OPEN age=%d max_age=%d source=%s blocks=%d last_fail='%s'",
        age, resv_max_age(), g_resvSource[0] ? g_resvSource : "none", g_resvNum, g_resvLastFailReason);
    if (resv_mode() == RESV_MODE_OFF) return;

    new desc[256];
    if (age < 0) {
        formatex(desc, charsmax(desc),
            "This server has no usable reservation data (last failure: %s). Pickups are allowed until the site answers.",
            g_resvLastFailReason[0] ? g_resvLastFailReason : "unknown");
    } else {
        formatex(desc, charsmax(desc),
            "The reservation feed has not answered for %d h. Pickups are allowed until it does (last failure: %s).",
            age / 3600, g_resvLastFailReason[0] ? g_resvLastFailReason : "unknown");
    }
    resv_post_admin("<:KTP:1002382703020212245> Reservation feed unreachable", desc, DISCORD_COLOR_ORANGE);
}

// ---------- the feed ----------

stock resv_stage_find(const mid[]) {
    for (new b = 0; b < g_resvStageNum; b++) {
        if (equal(g_resvStageMid[b], mid)) return b;
    }
    return -1;
}

// Everything the feed format assumes lives in this function and resv_parse below:
//   KTPBLOCKS 1                                  first line, exactly
//   generated <epoch>                            site clock, required
//   server <label>                               informational
//   block <match_id> <start> <kickoff> <end>     UTC epoch seconds, start <= kickoff < end
//   label <match_id> <start>|<kickoff>|<end>|<title>     display text, Eastern time
//   ids <match_id> <Y:Z> ...                     allowed accounts, after the block line
//   end                                          required; anything without it is rejected whole
// Unknown keywords are ignored so the site can add lines without breaking older builds.
// Returns 0 when the line was taken or skipped, or a negative value to reject the body.
stock resv_parse_line(const line[], reason[], reasonLen) {
    // Static: this runs inside a curl callback, and the line buffers below would
    // otherwise sit on the plugin's small default stack.
    static kw[16], rest[RESV_LINE_SIZE];
    strtok2(line, kw, charsmax(kw), rest, charsmax(rest), ' ', 1);

    if (equal(kw, "generated")) {
        if (!resv_is_digits(rest)) {
            copy(reason, reasonLen, "bad_generated");
            return -1;
        }
        g_resvStageGenerated = str_to_num(rest);
        return 0;
    }
    if (equal(kw, "server")) {
        copy(g_resvStageServer, charsmax(g_resvStageServer), rest);
        return 0;
    }
    if (equal(kw, "block")) {
        new mid[RESV_MID_SIZE], a[16], k[16], e[16];
        if (parse(rest, mid, charsmax(mid), a, charsmax(a), k, charsmax(k), e, charsmax(e)) != 4
            || !resv_is_digits(a) || !resv_is_digits(k) || !resv_is_digits(e)) {
            copy(reason, reasonLen, "bad_block");
            return -1;
        }
        new start = str_to_num(a), kick = str_to_num(k), end = str_to_num(e);
        if (start > kick || kick >= end) {
            copy(reason, reasonLen, "bad_block_order");
            return -1;
        }
        if (resv_stage_find(mid) >= 0) {
            copy(reason, reasonLen, "duplicate_block");
            return -1;
        }
        if (g_resvStageNum >= RESV_MAX_BLOCKS) {
            g_resvStageSkipped++;
            return 0;
        }
        new b = g_resvStageNum++;
        copy(g_resvStageMid[b], charsmax(g_resvStageMid[]), mid);
        g_resvStageStart[b] = start;
        g_resvStageKick[b] = kick;
        g_resvStageEnd[b] = end;
        g_resvStageStartText[b][0] = EOS;
        g_resvStageEndText[b][0] = EOS;
        g_resvStageKickText[b][0] = EOS;
        g_resvStageTitle[b][0] = EOS;
        return 0;
    }
    if (equal(kw, "label")) {
        static mid[RESV_MID_SIZE], text[RESV_LINE_SIZE];
        strtok2(rest, mid, charsmax(mid), text, charsmax(text), ' ', 1);
        new b = resv_stage_find(mid);
        if (b < 0) {
            g_resvStageSkipped++;
            return 0;
        }
        static f1[RESV_LINE_SIZE], r1[RESV_LINE_SIZE], f2[RESV_LINE_SIZE], r2[RESV_LINE_SIZE], f3[RESV_LINE_SIZE], f4[RESV_LINE_SIZE];
        strtok2(text, f1, charsmax(f1), r1, charsmax(r1), '|', 1);
        strtok2(r1, f2, charsmax(f2), r2, charsmax(r2), '|', 1);
        strtok2(r2, f3, charsmax(f3), f4, charsmax(f4), '|', 1);
        resv_clean_text(f1, g_resvStageStartText[b], charsmax(g_resvStageStartText[]));
        resv_clean_text(f2, g_resvStageKickText[b], charsmax(g_resvStageKickText[]));
        resv_clean_text(f3, g_resvStageEndText[b], charsmax(g_resvStageEndText[]));
        resv_clean_text(f4, g_resvStageTitle[b], charsmax(g_resvStageTitle[]));
        return 0;
    }
    if (equal(kw, "ids")) {
        static mid[RESV_MID_SIZE], list[RESV_LINE_SIZE];
        strtok2(rest, mid, charsmax(mid), list, charsmax(list), ' ', 1);
        new b = resv_stage_find(mid);
        if (b < 0) {
            g_resvStageSkipped++;
            return 0;
        }
        static tok[RESV_LINE_SIZE], tail[RESV_LINE_SIZE];
        // Bounded: a line holds far fewer tokens than this, so a tokenizer that stops
        // advancing ends the loop instead of the server.
        for (new guard = 0; list[0] && guard < RESV_LINE_SIZE; guard++) {
            strtok2(list, tok, charsmax(tok), tail, charsmax(tail), ' ', 1);
            copy(list, charsmax(list), tail);
            if (!tok[0]) continue;
            if (!resv_id_shape_ok(tok) || g_resvStageIdNum >= RESV_MAX_IDS) {
                g_resvStageSkipped++;
                continue;
            }
            copy(g_resvStageId[g_resvStageIdNum], charsmax(g_resvStageId[]), tok);
            g_resvStageIdBlock[g_resvStageIdNum] = b;
            g_resvStageIdNum++;
        }
        return 0;
    }
    return 0;
}

// Parses a whole body into the staging list. Returns 1 when it is whole and usable.
// A Vercel error page or a truncated body must never read as "nothing reserved".
stock resv_parse(const body[], reason[], reasonLen) {
    g_resvStageNum = 0;
    g_resvStageIdNum = 0;
    g_resvStageGenerated = 0;
    g_resvStageServer[0] = EOS;
    g_resvStageSkipped = 0;
    reason[0] = EOS;

    static line[RESV_LINE_SIZE];
    new pos = 0, lineNo = 0;
    new bool:sawEnd = false;
    while (body[pos] && !sawEnd) {
        new n = 0;
        new bool:tooLong = false;
        while (body[pos] && body[pos] != '^n') {
            if (n < charsmax(line)) line[n++] = body[pos];
            else tooLong = true;
            pos++;
        }
        if (body[pos] == '^n') pos++;
        line[n] = EOS;
        if (n > 0 && line[n - 1] == '^r') line[n - 1] = EOS;
        if (tooLong) {
            copy(reason, reasonLen, "line_too_long");
            return 0;
        }
        lineNo++;
        if (lineNo == 1) {
            if (!equal(line, "KTPBLOCKS 1")) {
                copy(reason, reasonLen, "bad_header");
                return 0;
            }
            continue;
        }
        if (!line[0]) continue;
        if (equal(line, "end")) {
            sawEnd = true;
            continue;
        }
        if (resv_parse_line(line, reason, reasonLen) < 0) return 0;
    }
    if (!lineNo) {
        copy(reason, reasonLen, "empty");
        return 0;
    }
    if (!sawEnd) {
        copy(reason, reasonLen, "no_end");
        return 0;
    }
    if (!g_resvStageGenerated) {
        copy(reason, reasonLen, "no_generated");
        return 0;
    }
    return 1;
}

stock resv_commit_stage(const source[]) {
    g_resvNum = g_resvStageNum;
    for (new b = 0; b < g_resvStageNum; b++) {
        copy(g_resvMid[b], charsmax(g_resvMid[]), g_resvStageMid[b]);
        g_resvStart[b] = g_resvStageStart[b];
        g_resvKick[b] = g_resvStageKick[b];
        g_resvEnd[b] = g_resvStageEnd[b];
        copy(g_resvStartText[b], charsmax(g_resvStartText[]), g_resvStageStartText[b]);
        copy(g_resvEndText[b], charsmax(g_resvEndText[]), g_resvStageEndText[b]);
        copy(g_resvKickText[b], charsmax(g_resvKickText[]), g_resvStageKickText[b]);
        copy(g_resvTitle[b], charsmax(g_resvTitle[]), g_resvStageTitle[b]);
    }
    g_resvIdNum = g_resvStageIdNum;
    for (new i = 0; i < g_resvStageIdNum; i++) {
        copy(g_resvId[i], charsmax(g_resvId[]), g_resvStageId[i]);
        g_resvIdBlock[i] = g_resvStageIdBlock[i];
    }
    g_resvGenerated = g_resvStageGenerated;
    g_resvAcceptedAt = get_systime();
    copy(g_resvSource, charsmax(g_resvSource), source);
    copy(g_resvServerLabel, charsmax(g_resvServerLabel), g_resvStageServer);
}

// Parse, and replace the live list only if the body is whole. Returns 1 when accepted.
stock resv_accept_body(const body[], const source[]) {
    new reason[32];
    if (!resv_parse(body, reason, charsmax(reason))) {
        log_ktp("event=RESV_BODY_REJECTED source=%s reason=%s blocks_kept=%d", source, reason, g_resvNum);
        formatex(g_resvLastFailReason, charsmax(g_resvLastFailReason), "%s body %s", source, reason);
        return 0;
    }
    // A cache older than what is already in memory never replaces it.
    if (!equal(source, "site") && g_resvGenerated && g_resvStageGenerated < g_resvGenerated) {
        log_ktp("event=RESV_BODY_OLDER source=%s generated=%d current=%d", source, g_resvStageGenerated, g_resvGenerated);
        return 0;
    }
    resv_commit_stage(source);
    new now = get_systime();
    log_ktp("event=RESV_FETCH_OK source=%s server='%s' blocks=%d ids=%d skipped=%d generated=%d skew=%d",
        source, g_resvServerLabel, g_resvNum, g_resvIdNum, g_resvStageSkipped, g_resvGenerated, now - g_resvGenerated);
    if (g_resvStaleAlerted && resv_trusted(resv_now())) {
        g_resvStaleAlerted = false;
        log_ktp("event=RESV_FEED_RECOVERED source=%s", source);
    }
    return 1;
}

// Hash of a body without its generated line, which changes on every poll.
stock resv_body_sig(const body[]) {
    new h = 5381;
    new bool:skip = false, bool:lineStart = true;
    for (new i = 0; body[i]; i++) {
        if (lineStart) skip = (equal(body[i], "generated ", 10) != 0);
        lineStart = (body[i] == '^n');
        if (!skip) h = h * 33 + body[i];
    }
    return h;
}

// Not on every poll: a synchronous write on the game thread is a stall risk. But a restart
// judges the file by its own `generated`, so unchanged blocks still need an hourly refresh.
stock bool:resv_cache_write_due(bool:written, sig, writtenSig, generated, writtenGenerated) {
    if (!written || sig != writtenSig) return true;
    return (generated - writtenGenerated >= RESV_CACHE_REFRESH || writtenGenerated - generated >= RESV_CACHE_REFRESH);
}

stock resv_write_cache(const body[]) {
    new sig = resv_body_sig(body);
    if (!resv_cache_write_due(g_resvCacheSigSet, sig, g_resvCacheSig, g_resvGenerated, g_resvCacheGenerated)) return;
    new path[192];
    resv_cache_path(path, charsmax(path));
    new fp = fopen(path, "wt");
    if (!fp) {
        if (!g_resvCacheWriteWarned) {
            g_resvCacheWriteWarned = true;
            log_ktp("event=RESV_CACHE_WRITE_FAILED path='%s' (memory only; a restart during an outage fails open)", path);
        }
        return;
    }
    fputs(fp, body);
    fclose(fp);
    g_resvCacheSig = sig;
    g_resvCacheSigSet = true;
    g_resvCacheGenerated = g_resvGenerated;
}

// Reads a whole file into g_resvBody. Returns bytes read, or -1 when absent or too big.
stock resv_read_file(const path[]) {
    new fp = fopen(path, "rt");
    if (!fp) return -1;
    new line[RESV_LINE_SIZE];
    new at = 0;
    g_resvBody[0] = EOS;
    while (!feof(fp)) {
        if (fgets(fp, line, charsmax(line)) <= 0) break;
        if (at + strlen(line) >= charsmax(g_resvBody)) {
            fclose(fp);
            return -1;
        }
        at += copy(g_resvBody[at], charsmax(g_resvBody) - at, line);
    }
    fclose(fp);
    return at;
}

stock resv_load_cache() {
    // Pawn globals outlive a map change, so the cache is only needed after a restart.
    if (g_resvGenerated) return;
    new path[192];
    resv_cache_path(path, charsmax(path));
    if (resv_read_file(path) < 0) {
        log_ktp("event=RESV_CACHE_ABSENT path='%s'", path);
        return;
    }
    resv_accept_body(g_resvBody, "cache");
}

#if defined HAS_CURL
public resv_fetch_callback(CURL:curl, CURLcode:code) {
    g_resvInFlightAt = 0;
    g_resvFetchAttempts++;
    if (code != CURLE_OK) {
        new error[64];
        curl_easy_strerror(code, error, charsmax(error));
        curl_easy_cleanup(curl);
        log_ktp("event=RESV_FETCH_FAILED reason=curl curl_code=%d error='%s' blocks_kept=%d", _:code, error, g_resvNum);
        formatex(g_resvLastFailReason, charsmax(g_resvLastFailReason), "curl %d", _:code);
        g_resvLastFetchFail = get_systime();
        resv_check_stale(resv_now());
        return;
    }
    new httpCode;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, httpCode);
    if (httpCode < 200 || httpCode >= 300) {
        curl_easy_cleanup(curl);
        // 401 is a wrong secret, 503 an unset one, 404 a server the site does not know.
        log_ktp("event=RESV_FETCH_FAILED reason=http http=%d blocks_kept=%d", httpCode, g_resvNum);
        formatex(g_resvLastFailReason, charsmax(g_resvLastFailReason), "http %d", httpCode);
        g_resvLastFetchFail = get_systime();
        resv_check_stale(resv_now());
        return;
    }
    g_resvBody[0] = EOS;
    new bytes = curl_get_response_body(curl, g_resvBody, charsmax(g_resvBody));
    curl_easy_cleanup(curl);
    g_resvBody[RESV_BODY_SIZE - 1] = EOS;
    if (bytes >= RESV_BODY_SIZE - 1) {
        log_ktp("event=RESV_BODY_REJECTED source=site reason=truncated bytes=%d blocks_kept=%d", bytes, g_resvNum);
        copy(g_resvLastFailReason, charsmax(g_resvLastFailReason), "site body truncated");
        g_resvLastFetchFail = get_systime();
        resv_check_stale(resv_now());
        return;
    }
    if (resv_accept_body(g_resvBody, "site")) {
        g_resvLastFetchOk = get_systime();
        resv_write_cache(g_resvBody);
    } else {
        g_resvLastFetchFail = get_systime();
        resv_check_stale(resv_now());
    }
}
#endif

public task_resv_poll() {
#if defined HAS_CURL
    if (!g_resvConfigured || resv_mode() == RESV_MODE_OFF) return;
    if (!g_acServerEndpoint[0] || equal(g_acServerEndpoint, "0.0.0.0", 7)) {
        if (!g_resvNoEndpointWarned) {
            g_resvNoEndpointWarned = true;
            log_ktp("event=RESV_FETCH_SKIPPED reason=no_endpoint endpoint='%s'", g_acServerEndpoint);
        }
        return;
    }
    new now = get_systime();
    if (g_resvInFlightAt && now - g_resvInFlightAt < RESV_INFLIGHT_STALE) return;

    new url[256];
    formatex(url, charsmax(url), "%s?server=%s", g_resvFeedUrl, g_acServerEndpoint);
    new CURL:curl = curl_easy_init();
    if (!curl) {
        log_ktp("event=RESV_FETCH_FAILED reason=curl_init_failed");
        return;
    }
    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_resvCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, RESV_FETCH_TIMEOUT);
    g_resvInFlightAt = now;
    new performRc = curl_easy_perform(curl, "resv_fetch_callback");
    if (performRc != 0) ktp_curl_not_started(curl, "resv_fetch_callback", performRc);
    if (performRc != 0) g_resvInFlightAt = 0;
#endif
}

// ---------- config ----------

// reservations.ini in the configs dir: feed_url, feed_secret. Absent means the feature is off.
stock resv_load_config() {
    g_resvFeedUrl[0] = EOS;
    g_resvFeedSecret[0] = EOS;
    g_resvConfigured = false;

    new configsDir[128], path[192];
    get_configsdir(configsDir, charsmax(configsDir));
    formatex(path, charsmax(path), "%s/reservations.ini", configsDir);
    new fp = fopen(path, "rt");
    if (!fp) {
        log_ktp("event=RESV_CONFIG_LOAD status=skip reason='file_not_found' path='%s' (reservations disabled)", path);
        return;
    }
    new line[256], key[64], val[192];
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
        if (!val[0]) continue;
        if (equal(key, "feed_url")) {
            copy(g_resvFeedUrl, charsmax(g_resvFeedUrl), val);
            new len = strlen(g_resvFeedUrl);
            if (len > 0 && g_resvFeedUrl[len - 1] == '/') g_resvFeedUrl[len - 1] = EOS;
        } else if (equal(key, "feed_secret")) {
            copy(g_resvFeedSecret, charsmax(g_resvFeedSecret), val);
        }
    }
    fclose(fp);

    // A placeholder left in from the .example must not be sent as a secret.
    if (containi(g_resvFeedSecret, "PLACEHOLDER") != -1) g_resvFeedSecret[0] = EOS;
    g_resvConfigured = (g_resvFeedUrl[0] && g_resvFeedSecret[0]);
    log_ktp("event=RESV_CONFIG_LOAD status=ok url_set=%s secret_set=%s mode=%d path='%s'",
        g_resvFeedUrl[0] ? "yes" : "no", g_resvFeedSecret[0] ? "yes" : "no", resv_mode(), path);

#if defined HAS_CURL
    if (g_resvConfigured && !equal(g_resvHeaderSecret, g_resvFeedSecret)) {
        formatex(g_resvHeaderLine, charsmax(g_resvHeaderLine), "x-internal-server-blocks: %s", g_resvFeedSecret);
        g_resvCurlHeaders = curl_slist_append(SList_Empty, g_resvHeaderLine);
        copy(g_resvHeaderSecret, charsmax(g_resvHeaderSecret), g_resvFeedSecret);
    }
#endif
}

// ---------- hooks called from the .sma ----------

stock resv_register() {
    // 1 = audit: log and post what would be refused, refuse nothing. The fleet value
    // lives in the distributed dodserver.cfg, which every map change re-executes.
    g_cvarResvMode = register_cvar("ktp_resv_mode", "1");
    g_cvarResvMaxAge = register_cvar("ktp_resv_cache_max_age", "43200");

    register_concmd("ktp_resv_override", "cmd_resv_override", ADMIN_RCON, "[off] - lift the active match reservation on this server until its block ends");
    register_concmd("ktp_resv_status", "cmd_resv_status", ADMIN_RCON, "- print this server's match reservation state");
    // .resvoverride takes an argument, so the .sma's say hook routes it.
    register_clcmd("say .reserved", "cmd_resv_reserved");
    register_clcmd("say_team .reserved", "cmd_resv_reserved");
    register_clcmd("say /reserved", "cmd_resv_reserved");
    register_clcmd("say_team /reserved", "cmd_resv_reserved");

#if defined KTP_TEST_MODE
    register_concmd("amx_ktp_test_resv_load", "cmd_test_resv_load", ADMIN_RCON,
        "[TEST-MODE] <file in datadir> - parse a reservation feed body from a file");
    register_concmd("amx_ktp_test_resv_now", "cmd_test_resv_now", ADMIN_RCON,
        "[TEST-MODE] <epoch|0> - set the reservation clock (0 = real time)");
    register_concmd("amx_ktp_test_resv_gate", "cmd_test_resv_gate", ADMIN_RCON,
        "[TEST-MODE] <12man|scrim> [command|menu] - ask the pickup gate whether that start is allowed now");
#endif
}

stock resv_plugin_cfg() {
    resv_load_config();
    if (g_resvConfigured) resv_load_cache();
    // Tasks do not survive a map change. A random first offset keeps 24 servers off one beat.
    remove_task(g_taskResvPollId);
    remove_task(g_taskResvTickId);
    if (g_resvConfigured) {
        set_task(float(random_num(5, 65)), "task_resv_poll_first", g_taskResvPollId);
    }
    set_task(RESV_TICK_INTERVAL, "task_resv_tick", g_taskResvTickId, _, _, "b");
}

public task_resv_poll_first() {
    task_resv_poll();
    set_task(RESV_POLL_INTERVAL, "task_resv_poll", g_taskResvPollId, _, _, "b");
}

stock resv_on_putinserver(id) {
    remove_task(RESV_TASK_CONNECT_BASE + id);
    set_task(10.0, "task_resv_connect_line", RESV_TASK_CONNECT_BASE + id);
}

stock resv_on_client_left(id) {
    remove_task(RESV_TASK_CONNECT_BASE + id);
}

public task_resv_connect_line(taskid) {
    new id = taskid - RESV_TASK_CONNECT_BASE;
    if (id < 1 || id > MAX_PLAYERS || !is_user_connected(id)) return;
    if (resv_mode() != RESV_MODE_ENFORCE || !resv_enabled()) return;
    new now = resv_now();
    if (!resv_trusted(now)) return;
    new blocks[RESV_MAX_BLOCKS];
    new b = resv_active_blocks(now, blocks, sizeof(blocks)) ? blocks[0] : resv_next_block(now, RESV_CONNECT_LOOKAHEAD);
    if (b < 0) return;
    new title[RESV_TITLE_SIZE], s[RESV_TEXT_SIZE], e[RESV_TEXT_SIZE];
    resv_title(b, title, charsmax(title));
    resv_time_text(g_resvStartText[b], g_resvStart[b], now, s, charsmax(s));
    resv_time_text(g_resvEndText[b], g_resvEnd[b], now, e, charsmax(e));
    client_print(id, print_chat, "[KTP] Reserved %s to %s for %s. No 12mans; scrims for those teams only.", s, e, title);
}

// The idle hint's first line during a block. Returns 1 when it printed in place of the usual line.
stock resv_idle_hint() {
    if (resv_mode() != RESV_MODE_ENFORCE || !resv_enabled()) return 0;
    new now = resv_now();
    if (!resv_trusted(now) || resv_override_active(g_resvOverrideUntil, now)) return 0;
    new blocks[RESV_MAX_BLOCKS];
    if (!resv_active_blocks(now, blocks, sizeof(blocks))) return 0;
    new b = blocks[0];
    new title[RESV_TITLE_SIZE], e[RESV_TEXT_SIZE];
    resv_title(b, title, charsmax(title));
    resv_time_text(g_resvEndText[b], g_resvEnd[b], now, e, charsmax(e));
    client_print(0, print_chat, "[KTP] Reserved until %s for %s. No 12mans; scrims for those teams only. .draft is open.", e, title);
    return 1;
}

stock bool:resv_warn_seen(const key[]) {
    for (new i = 0; i < RESV_WARN_MEMO; i++) {
        if (g_resvWarnMemo[i][0] && equal(g_resvWarnMemo[i], key)) return true;
    }
    return false;
}

stock resv_warn_mark(const key[]) {
    copy(g_resvWarnMemo[g_resvWarnNext], charsmax(g_resvWarnMemo[]), key);
    g_resvWarnNext = (g_resvWarnNext + 1) % RESV_WARN_MEMO;
}

// A pickup live when the block starts finishes the half it is in, with warnings. A first
// half is told its 2nd half moves; a 2nd half (or a booked teams' own scrim) is told to
// finish before kickoff. Nothing here ends a match.
stock resv_warn_overrun(b, now, firstHalf) {
    new stage = resv_overrun_stage(g_resvStart[b], g_resvKick[b], now);
    if (stage < 0) return;
    new key[RESV_MID_SIZE + 4];
    formatex(key, charsmax(key), "%s#%d", g_resvMid[b], stage);
    if (resv_warn_seen(key)) return;
    // Lower stages are spent too, so a late start does not replay them.
    for (new s = 0; s <= stage; s++) {
        formatex(key, charsmax(key), "%s#%d", g_resvMid[b], s);
        if (!resv_warn_seen(key)) resv_warn_mark(key);
    }

    new mode = resv_mode();
    new typeName[16];
    resv_type_name(g_matchType, typeName, charsmax(typeName));
    new minsToKick = (g_resvKick[b] - now) / 60;
    new title[RESV_TITLE_SIZE], kick[RESV_TEXT_SIZE], startText[RESV_TEXT_SIZE];
    resv_title(b, title, charsmax(title));
    resv_time_text(g_resvKickText[b], g_resvKick[b], now, kick, charsmax(kick));
    resv_time_text(g_resvStartText[b], g_resvStart[b], now, startText, charsmax(startText));

    if (stage == 4) {
        log_ktp("event=RESV_OVERRUN_AT_KICKOFF type=%s match_id=%s pickup_match_id=%s mode=%d first_half=%d",
            typeName, g_resvMid[b], g_matchId, mode, firstHalf);
        new desc[256];
        formatex(desc, charsmax(desc), "A %s is still running at the kickoff of %s (match %s).",
            typeName, title, g_resvMid[b]);
        if (mode != RESV_MODE_OFF) resv_post_admin("<:KTP:1002382703020212245> Pickup running at match kickoff", desc, DISCORD_COLOR_ORANGE);
        if (mode == RESV_MODE_ENFORCE) {
            if (firstHalf) announce_all("The booked match (%s) is due to start now. Finish this half; your 2nd half moves to another server.", title);
            else announce_all("The booked match (%s) is due to start now. Please wrap up this game.", title);
        }
        return;
    }
    log_ktp("event=RESV_OVERRUN_WARN stage=%d mins_to_kickoff=%d type=%s match_id=%s mode=%d first_half=%d",
        stage, minsToKick, typeName, g_resvMid[b], mode, firstHalf);
    if (mode != RESV_MODE_ENFORCE) return;
    if (firstHalf) {
        announce_all("This server is reserved from %s for %s. Finish this half; your 2nd half will be moved to a free server with the score kept.", startText, title);
    } else if (stage == 0) {
        announce_all("Heads up: this server is reserved from %s for %s. Finish before the %s kickoff; no new pickup can start.", startText, title, kick);
    } else {
        announce_all("Booked match kickoff in %d minutes (%s). Please finish this game.", minsToKick, title);
    }
}

public task_resv_tick() {
    if (!resv_enabled() || resv_mode() == RESV_MODE_OFF) return;
    new now = resv_now();
    resv_check_stale(now);
    if (!resv_trusted(now)) return;

    new bool:pickupRunning = (g_matchType == MATCH_TYPE_12MAN || g_matchType == MATCH_TYPE_SCRIM)
        && (g_matchLive || g_secondHalfPending);
    new bool:anyMatch = g_matchLive || g_matchPending || g_preStartPending || g_secondHalfPending;
    new mode = resv_mode();

    for (new b = 0; b < g_resvNum; b++) {
        if (now >= g_resvEnd[b]) continue;
        if (pickupRunning && now >= g_resvStart[b] && !resv_override_active(g_resvOverrideUntil, now)) {
            // A pending 2nd half being moved or ended is told by the handoff itself.
            if (!g_matchLive && handoff_active()) continue;
            resv_warn_overrun(b, now, handoff_warn_first_half(b));
            continue;
        }
        // Lead notice, once per block, to a server about to become reserved.
        if (g_resvStart[b] > now && g_resvStart[b] - now <= RESV_LEAD_NOTICE_SECS) {
            new key[RESV_MID_SIZE + 4];
            formatex(key, charsmax(key), "%s#lead", g_resvMid[b]);
            if (resv_warn_seen(key)) continue;
            resv_warn_mark(key);
            log_ktp("event=RESV_LEAD_NOTICE match_id=%s block_start=%d mode=%d", g_resvMid[b], g_resvStart[b], mode);
            if (mode != RESV_MODE_ENFORCE) continue;
            new title[RESV_TITLE_SIZE], s[RESV_TEXT_SIZE];
            resv_title(b, title, charsmax(title));
            resv_time_text(g_resvStartText[b], g_resvStart[b], now, s, charsmax(s));
            if (anyMatch) announce_all("This server is reserved from %s for %s. Finish before then; no new pickup can start after that.", s, title);
            else announce_all("This server is reserved from %s for %s. 12mans can't start after that.", s, title);
        }
    }
}

// ---------- commands ----------

public cmd_resv_override(id) {
    if (id > 0 && !(get_user_flags(id) & ADMIN_RCON)) {
        client_print(id, print_chat, "[KTP] Access denied. Requires RCON admin.");
        return PLUGIN_HANDLED;
    }
    new args[64];
    read_args(args, charsmax(args));
    remove_quotes(args);
    trim(args);
    new bool:off = (containi(args, "off") != -1);

    new name[32], sid[44];
    if (id > 0) {
        get_user_name(id, name, charsmax(name));
        get_user_authid(id, sid, charsmax(sid));
    } else {
        copy(name, charsmax(name), "console");
        copy(sid, charsmax(sid), "rcon");
    }

    new now = resv_now();
    if (off) {
        g_resvOverrideUntil = 0;
        log_ktp("event=RESV_OVERRIDE_CLEARED admin='%s' sid=%s match_id=%s", name, sid, g_resvOverrideMid);
        g_resvOverrideMid[0] = EOS;
        resv_reply(id, "Reservation override cleared.");
        return PLUGIN_HANDLED;
    }

    new blocks[RESV_MAX_BLOCKS];
    new nblocks = resv_trusted(now) ? resv_active_blocks(now, blocks, sizeof(blocks)) : 0;
    if (!nblocks) {
        resv_reply(id, "No active reservation block on this server.");
        return PLUGIN_HANDLED;
    }
    // Until the end of the union of the active blocks: the override is for "this block".
    new until = 0, b = blocks[0];
    for (new i = 0; i < nblocks; i++) {
        if (g_resvEnd[blocks[i]] > until) {
            until = g_resvEnd[blocks[i]];
            b = blocks[i];
        }
    }
    g_resvOverrideUntil = until;
    copy(g_resvOverrideMid, charsmax(g_resvOverrideMid), g_resvMid[b]);

    log_ktp("event=RESV_OVERRIDE admin='%s' sid=%s match_id=%s until=%d", name, sid, g_resvMid[b], until);

    new title[RESV_TITLE_SIZE], e[RESV_TEXT_SIZE], desc[320];
    resv_title(b, title, charsmax(title));
    resv_time_text(g_resvEndText[b], until, now, e, charsmax(e));
    formatex(desc, charsmax(desc), "**%s** (%s) lifted the reservation block on this server until %s.^nReserved for %s (match %s).",
        name, sid, e, title, g_resvMid[b]);
    resv_post_admin("<:KTP:1002382703020212245> Reservation override", desc, DISCORD_COLOR_ORANGE);
    announce_all("Admin %s lifted the reservation block on this server until %s.", name, e);
    resv_reply(id, "Reservation override set.");
    return PLUGIN_HANDLED;
}

stock resv_reply(id, const msg[]) {
    if (id > 0) client_print(id, print_chat, "[KTP] %s", msg);
    else console_print(id, "[KTP] %s", msg);
}

public cmd_resv_reserved(id) {
    new mode = resv_mode();
    if (mode == RESV_MODE_OFF || !resv_enabled()) {
        client_print(id, print_chat, "[KTP] Match reservations are not active on this server.");
        return PLUGIN_HANDLED;
    }
    new now = resv_now();
    if (!resv_trusted(now)) {
        client_print(id, print_chat, "[KTP] No current reservation data; pickups are allowed.");
        return PLUGIN_HANDLED;
    }
    new blocks[RESV_MAX_BLOCKS];
    new b = resv_active_blocks(now, blocks, sizeof(blocks)) ? blocks[0] : resv_next_block(now, 172800);
    if (b < 0) {
        client_print(id, print_chat, "[KTP] No booked match on this server in the next 48 hours.");
        return PLUGIN_HANDLED;
    }
    new title[RESV_TITLE_SIZE], s[RESV_TEXT_SIZE], e[RESV_TEXT_SIZE];
    resv_title(b, title, charsmax(title));
    resv_time_text(g_resvStartText[b], g_resvStart[b], now, s, charsmax(s));
    resv_time_text(g_resvEndText[b], g_resvEnd[b], now, e, charsmax(e));
    client_print(id, print_chat, "[KTP] %s %s to %s for %s. No 12mans; scrims for those teams only.",
        (now >= g_resvStart[b]) ? "Reserved now:" : "Next reservation:", s, e, title);
    if (resv_override_active(g_resvOverrideUntil, now)) client_print(id, print_chat, "[KTP] An admin has lifted the block on this server.");
    else if (mode == RESV_MODE_AUDIT) client_print(id, print_chat, "[KTP] (Not enforced yet: reservations are in audit mode.)");
    return PLUGIN_HANDLED;
}

public cmd_resv_status(id) {
    if (id > 0 && !(get_user_flags(id) & ADMIN_RCON)) {
        console_print(id, "[KTP] Access denied. Requires RCON admin.");
        return PLUGIN_HANDLED;
    }
    new now = resv_now();
    console_print(id, "[KTP] resv mode=%d enabled=%d configured=%d source=%s generated=%d age=%d trusted=%d blocks=%d ids=%d",
        resv_mode(), resv_enabled() ? 1 : 0, g_resvConfigured ? 1 : 0, g_resvSource[0] ? g_resvSource : "none",
        g_resvGenerated, g_resvGenerated ? now - g_resvGenerated : -1, resv_trusted(now) ? 1 : 0, g_resvNum, g_resvIdNum);
    console_print(id, "[KTP] resv accepted_at=%d attempts=%d last_ok=%d last_fail=%d last_fail_reason='%s' override_until=%d stale_alerted=%d",
        g_resvAcceptedAt, g_resvFetchAttempts, g_resvLastFetchOk, g_resvLastFetchFail, g_resvLastFailReason, g_resvOverrideUntil, g_resvStaleAlerted ? 1 : 0);
    for (new b = 0; b < g_resvNum; b++) {
        new n = 0;
        for (new i = 0; i < g_resvIdNum; i++) if (g_resvIdBlock[i] == b) n++;
        console_print(id, "[KTP] resv block=%s start=%d kickoff=%d end=%d active=%d ids=%d title='%s'",
            g_resvMid[b], g_resvStart[b], g_resvKick[b], g_resvEnd[b],
            resv_block_covers(g_resvStart[b], g_resvEnd[b], now) ? 1 : 0, n, g_resvTitle[b]);
    }
    return PLUGIN_HANDLED;
}

#if defined KTP_TEST_MODE
public cmd_test_resv_load(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    new name[64], dir[128], path[192];
    read_argv(1, name, charsmax(name));
    if (!name[0] || contain(name, "..") != -1 || contain(name, "/") != -1) {
        console_print(id, "KTP_TEST_RESV_LOAD: ERROR bad_name");
        return PLUGIN_HANDLED;
    }
    get_datadir(dir, charsmax(dir));
    formatex(path, charsmax(path), "%s/%s", dir, name);
    if (resv_read_file(path) < 0) {
        console_print(id, "KTP_TEST_RESV_LOAD: ERROR unreadable path=%s", path);
        return PLUGIN_HANDLED;
    }
    g_resvGenerated = 0;    // a test body always replaces what is in memory
    new ok = resv_accept_body(g_resvBody, "test");
    if (ok) g_resvTestLoaded = true;
    console_print(id, "KTP_TEST_RESV_LOAD: ok=%d blocks=%d ids=%d reason='%s'", ok, g_resvNum, g_resvIdNum, g_resvLastFailReason);
    return PLUGIN_HANDLED;
}

public cmd_test_resv_now(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    new arg[16];
    read_argv(1, arg, charsmax(arg));
    g_resvTestNow = str_to_num(arg);
    console_print(id, "KTP_TEST_RESV_NOW: now=%d", resv_now());
    return PLUGIN_HANDLED;
}

// The same resv_gate the .12man/.scrim command and menu call first, so its answer is the
// one a player would get. Go-live is left out: its refusal tears down a pending match.
public cmd_test_resv_gate(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    new typeArg[16], phase[16];
    read_argv(1, typeArg, charsmax(typeArg));
    read_argv(2, phase, charsmax(phase));
    new MatchType:type;
    if (equali(typeArg, "12man")) type = MATCH_TYPE_12MAN;
    else if (equali(typeArg, "scrim")) type = MATCH_TYPE_SCRIM;
    else {
        console_print(id, "KTP_TEST_RESV_GATE: ERROR bad_type=%s", typeArg);
        return PLUGIN_HANDLED;
    }
    if (!phase[0]) copy(phase, charsmax(phase), "command");
    if (!equal(phase, "command") && !equal(phase, "menu")) {
        console_print(id, "KTP_TEST_RESV_GATE: ERROR bad_phase=%s", phase);
        return PLUGIN_HANDLED;
    }
    new allowed = resv_gate(0, type, phase);
    console_print(id, "KTP_TEST_RESV_GATE: allowed=%d type=%s phase=%s mode=%d now=%d",
        allowed, typeArg, phase, resv_mode(), resv_now());
    return PLUGIN_HANDLED;
}
#endif
