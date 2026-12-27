// ================= Pickup 2nd-half relocation =================
// A pickup (.12man, or a .scrim that is not the booked teams' own) whose 2nd half would
// start while this server's reservation block is active may not play that half here,
// ever. Server A posts its halftime state to the site, tells players the free servers the
// site offers, and closes its side with a `relocated` teardown once one of them claims it.
// Server B, on a claim, writes the state into the same _ktp_* keys halftime writes and
// changes to the match map, so the existing 2nd-half restore runs unchanged: one match id,
// sides swapped, scores and roster carried. No free server, no site, or no claim in the
// window: the pickup ends after half 1.
//
// Mode is ktp_resv_mode: audit logs and posts what would happen and moves nothing.
// Included after ktp_matchhandler_resv.inc. The .sma calls in only through untagged functions.

#define HO_NONE 0
#define HO_A_POSTING 1
#define HO_A_OFFERED 2
#define HO_A_FINAL 3
#define HO_A_AUDITED 4
#define HO_B_LOADING 11
#define HO_B_INBOUND 12

#define HO_KEEP 0
#define HO_WOULD 1
#define HO_MOVE 2
#define HO_END 3

#define HO_TICK 5.0
#define HO_ANNOUNCE_EVERY 30
#define HO_POLL_EVERY 20
#define HO_RETRY_EVERY 60
#define HO_NO_OFFER_WINDOW 600
#define HO_MAX_WINDOW 1200
#define HO_MIN_WINDOW 60
#define HO_FINAL_WAIT 30
#define HO_ARRIVAL_WINDOW 900
#define HO_AUTO_CLAIM_GAP 15
#define HO_MANUAL_CLAIM_GAP 10
#define HO_INFLIGHT_STALE 30
#define HO_TIMEOUT 8
// B will not claim with its own block starting this soon: a moved half must fit before it.
#define HO_CLAIM_LOOKAHEAD 2400
#define HO_LOAD_DELAY 5.0
#define HO_JOIN_DELAY 8.0
#define HO_MAX_OFFERS 3
#define HO_MAX_MINUTES 60

#define HO_BODY_SIZE 8192
#define HO_POST_SIZE 6144
#define HO_LINE_SIZE 192
#define HO_ID_SIZE 40
#define HO_LABEL_SIZE 48
#define HO_LOAD_STUCK 60
#define HO_ADDR_SIZE 24
#define HO_MID_SIZE 64

#define HO_TASK_TICK 55790
#define HO_TASK_LOAD 55791
#define HO_TASK_INBOUND_MSG 55792
#define HO_TASK_JOIN_BASE 55800

new g_cvarHoMinRoster;

new g_hoUrl[192];
new g_hoSecret[128];
new bool:g_hoConfigured = false;
#if defined HAS_CURL
new curl_slist: g_hoCurlHeaders = SList_Empty;   // persistent, never freed (async safety)
#endif
new g_hoHeaderSecret[128];
new g_hoHeaderLine[192];

new g_hoState = HO_NONE;
new g_hoSeq;                          // bumped by every reset; a callback carrying an older value is stale
new g_hoMatchId[HO_MID_SIZE];         // the match the state belongs to
new g_hoId[HO_ID_SIZE];               // the site's handoff id (A: ours; B: the one we claimed)
new g_hoTriggerAt;
new g_hoDeadline;
new g_hoNextPostAt;
new g_hoLastAnnounceAt;
new g_hoLastPollAt;
new g_hoFinalAt;
new g_hoInFlightAt;                   // A's POST or status GET
new g_hoFailNotices;                  // site failures told to players this episode
new g_hoBlockTitle[RESV_TITLE_SIZE];
new g_hoNoOffer[48];                  // why the last POST gave no server
new g_hoOfferNum;
new g_hoOfferLabel[HO_MAX_OFFERS][HO_LABEL_SIZE];
new g_hoOfferAddr[HO_MAX_OFFERS][HO_ADDR_SIZE];
new bool:g_hoOccStale = false;
new g_hoEmbedAddr[HO_ADDR_SIZE];      // the first offer the embed last named

new g_hoClaimInFlightAt;              // B's claim GET
new g_hoLastAutoAt;
new g_hoLastManualAt;
new g_hoFrom[HO_LABEL_SIZE];          // B: where the moved half came from
new g_hoClaimedAt;
new g_hoH1Count1;                     // B: how many roster entries per team are first-half players
new g_hoH1Count2;

#if defined KTP_TEST_MODE
new bool:g_hoTestNoNet = false;
#endif

// One parsed reply. Filled only by handoff_parse; every reply kind lands here.
new g_hoBody[HO_BODY_SIZE];
new g_hoPost[HO_POST_SIZE];
new bool:g_hoPostOverflow = false;
new g_hpId[HO_ID_SIZE];
new g_hpStatus[16];
new g_hpExpires;
new g_hpOccupancy[8];
new g_hpOfferNum;
new g_hpOfferLabel[HO_MAX_OFFERS][HO_LABEL_SIZE];
new g_hpOfferAddr[HO_MAX_OFFERS][HO_ADDR_SIZE];
new g_hpNone[32];
new g_hpFromLabel[HO_LABEL_SIZE];
new g_hpFromAddr[HO_ADDR_SIZE];
new g_hpClaimedLabel[HO_LABEL_SIZE];
new g_hpClaimedAddr[HO_ADDR_SIZE];
new g_hpMatch[HO_MID_SIZE];
new g_hpType;
new g_hpMap[32];
new g_hpMinutes;
new bool:g_hpHaveH1 = false;
new g_hpH1a;
new g_hpH1b;
new g_hpState[32];
new g_hpT1n[32];
new g_hpT2n[32];
new g_hpCaps[128];
new g_hpEmbedChan[32];
new g_hpEmbedMsg[32];
new g_hpR1Num;
new g_hpR1[MAX_ROSTER_ENTRIES][80];
new g_hpR2Num;
new g_hpR2[MAX_ROSTER_ENTRIES][80];
new g_hpSkipped;

// ---------- pure decisions (also run by tests/config_parse through _pawn_sim) ----------

// What a pending 2nd half does, given the reservation decision resv_decide() made for it.
// A half moved here once is never moved again: inside a block it ends instead.
stock handoff_h2_decide(bool:h2Pending, bool:inOT, bool:live, bool:relocatedIn, decision) {
    if (!h2Pending || inOT || live) return HO_KEEP;
    if (decision == RESV_REFUSE) {
        if (relocatedIn) return HO_END;
        return HO_MOVE;
    }
    if (decision == RESV_WOULD_REFUSE) return HO_WOULD;
    return HO_KEEP;
}

// When A stops waiting. With no offer it is a fixed window; with one it is the site's
// expiry, capped, so A never outlives or undercuts the row by much.
stock handoff_deadline(triggerAt, expires, now) {
    if (expires <= 0) return triggerAt + HO_NO_OFFER_WINDOW;
    new d = expires;
    if (d > triggerAt + HO_MAX_WINDOW) d = triggerAt + HO_MAX_WINDOW;
    if (d < now + HO_MIN_WINDOW) d = now + HO_MIN_WINDOW;
    return d;
}

// A team whose first half had fewer players than the minimum needs all of them.
stock handoff_roster_need(minRoster, rosterCount) {
    if (minRoster < 1) minRoster = 1;
    if (rosterCount < minRoster) return rosterCount;
    return minRoster;
}

stock bool:handoff_roster_ok(have1, need1, have2, need2) {
    return (have1 >= need1 && have2 >= need2);
}

// ---------- small helpers ----------

stock bool:handoff_enabled() {
#if defined KTP_TEST_MODE
    if (g_hoTestNoNet) return true;
#endif
    return g_hoConfigured;
}

stock bool:handoff_server_busy() {
    return (g_matchLive || g_matchPending || g_preStartPending || g_secondHalfPending || g_hoState == HO_B_LOADING);
}

stock bool:handoff_a_active() {
    return (g_hoState == HO_A_POSTING || g_hoState == HO_A_OFFERED || g_hoState == HO_A_FINAL);
}

// Untagged for the .sma and the resv include.
stock handoff_active() {
    return handoff_a_active() ? 1 : 0;
}

stock handoff_loading() {
    return (g_hoState == HO_B_LOADING) ? 1 : 0;
}

stock handoff_state_name(out[], len) {
    switch (g_hoState) {
        case HO_A_POSTING: copy(out, len, "a_posting");
        case HO_A_OFFERED: copy(out, len, "a_offered");
        case HO_A_FINAL: copy(out, len, "a_final");
        case HO_A_AUDITED: copy(out, len, "a_audited");
        case HO_B_LOADING: copy(out, len, "b_loading");
        case HO_B_INBOUND: copy(out, len, "b_inbound");
        default: copy(out, len, "none");
    }
}

stock handoff_minutes() {
    return (g_matchType == MATCH_TYPE_SCRIM) ? g_scrimDuration : g_12manDuration;
}

stock bool:handoff_is_digits_max(const s[], maxLen) {
    new n = strlen(s);
    return (n >= 1 && n <= maxLen && resv_is_digits(s));
}

// Match ids and map names: letters, digits, _ - . only, so they are safe in a URL, a log
// field and a localinfo value.
stock bool:handoff_token_ok(const s[], maxLen) {
    new n = strlen(s);
    if (n < 1 || n > maxLen) return false;
    for (new i = 0; i < n; i++) {
        new c = s[i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.') continue;
        return false;
    }
    return true;
}

// "a.b.c.d:port"
stock bool:handoff_addr_ok(const s[]) {
    new n = strlen(s);
    if (n < 9 || n > HO_ADDR_SIZE - 1) return false;
    new colon = -1, dots = 0;
    for (new i = 0; i < n; i++) {
        new c = s[i];
        if (c == ':') {
            if (colon >= 0) return false;
            colon = i;
        } else if (c == '.') {
            if (colon >= 0) return false;
            dots++;
        } else if (c < '0' || c > '9') {
            return false;
        }
    }
    return (colon > 0 && dots == 3 && n - colon - 1 >= 1 && n - colon - 1 <= 5);
}

// "STEAM_x:y:z"
stock bool:handoff_sid_ok(const s[]) {
    if (!equal(s, "STEAM_", 6)) return false;
    if (s[6] < '0' || s[6] > '9' || s[7] != ':') return false;
    return resv_id_shape_ok(s[8]);
}

// Printable ASCII without the characters an info string, the roster format or chat mangle.
stock handoff_clean(const src[], out[], len) {
    new o = 0;
    for (new i = 0; src[i] && o < len; i++) {
        new c = src[i];
        if (c < 32 || c > 126 || c == '"' || c == '\' || c == '|' || c == '%') continue;
        out[o++] = c;
    }
    out[o] = EOS;
    trim(out);
}

stock bool:handoff_state_ok(const s[]) {
    new n = strlen(s), commas = 0;
    if (n < 7 || n > 31) return false;
    for (new i = 0; i < n; i++) {
        if (s[i] == ',') {
            commas++;
            if (i == 0 || i == n - 1 || s[i - 1] == ',') return false;
        } else if (s[i] < '0' || s[i] > '9') {
            return false;
        }
    }
    return (commas == 3);
}

// "label|ip:port"
stock bool:handoff_split_offer(const rest[], label[], labelLen, addr[], addrLen) {
    static l[HO_LINE_SIZE], r[HO_LINE_SIZE];
    strtok2(rest, l, charsmax(l), r, charsmax(r), '|', 1);
    resv_clean_text(l, label, labelLen);
    copy(addr, addrLen, r);
    trim(addr);
    if (!label[0]) copy(label, labelLen, addr);
    return handoff_addr_ok(addr);
}

stock handoff_admins_print(const msg[]) {
    new players[MAX_PLAYERS], num;
    get_players(players, num, "ch");
    for (new i = 0; i < num; i++) {
        if (get_user_flags(players[i]) & ADMIN_RCON) client_print(players[i], print_chat, "[KTP] %s", msg);
    }
}

// Booked teams' own scrim: a first-half player is on an active block's id list.
stock bool:handoff_roster_booked(const blocks[], nblocks) {
    new tail[RESV_ID_SIZE];
    for (new t = 1; t <= 2; t++) {
        new count = (t == 1) ? g_matchRosterTeam1Count : g_matchRosterTeam2Count;
        for (new i = 0; i < count; i++) {
            new pipePos = (t == 1) ? contain(g_matchRosterTeam1[i], "|") : contain(g_matchRosterTeam2[i], "|");
            if (pipePos < 0) continue;
            if (t == 1) resv_sid_tail(g_matchRosterTeam1[i][pipePos + 1], tail, charsmax(tail));
            else resv_sid_tail(g_matchRosterTeam2[i][pipePos + 1], tail, charsmax(tail));
            if (tail[0] && resv_id_in_blocks(tail, blocks, nblocks)) return true;
        }
    }
    return false;
}

// Called by the reservation tick for a live pickup in block b: 1 when the warning should
// say the 2nd half moves.
stock handoff_warn_first_half(b) {
    if (!g_matchLive || g_inOvertime || g_currentHalf != 1) return 0;
    if (g_matchType != MATCH_TYPE_12MAN && g_matchType != MATCH_TYPE_SCRIM) return 0;
    if (g_matchType == MATCH_TYPE_SCRIM) {
        new one[1];
        one[0] = b;
        if (handoff_roster_booked(one, 1)) return 0;
    }
    return 1;
}

// ---------- the decision for this server's pending 2nd half ----------

stock handoff_evaluate(&b) {
    b = -1;
    new mode = resv_mode();
    if (mode == RESV_MODE_OFF || !resv_enabled()) return HO_KEEP;
    new now = resv_now();
    new bool:trusted = resv_trusted(now);
    if (!trusted) return HO_KEEP;
    new blocks[RESV_MAX_BLOCKS];
    new nblocks = resv_active_blocks(now, blocks, sizeof(blocks));
    if (nblocks) b = blocks[0];
    new bool:overridden = resv_override_active(g_resvOverrideUntil, now);
    new bool:exempt = (g_matchType == MATCH_TYPE_SCRIM && nblocks > 0 && handoff_roster_booked(blocks, nblocks));
    new decision = resv_decide(g_matchType, mode, trusted, nblocks > 0, overridden, exempt);
    return handoff_h2_decide(g_secondHalfPending, g_inOvertime, g_matchLive, g_hoState == HO_B_INBOUND, decision);
}

// Runs from the tick and from the go-live. Returns what the pending 2nd half must do.
stock handoff_check(const phase[]) {
    if (handoff_a_active()) return HO_MOVE;     // latched: once moving, never played here
    if (g_inIntermission || !g_matchId[0]) return HO_KEEP;
    new b;
    new d = handoff_evaluate(b);
    if (d == HO_WOULD) {
        if (g_hoState == HO_A_AUDITED && equal(g_hoMatchId, g_matchId)) return HO_WOULD;
        if (g_hoState == HO_NONE) handoff_audit(b, phase);
        return HO_WOULD;
    }
    if (d == HO_MOVE) {
        handoff_begin(b, phase);
        return HO_MOVE;
    }
    if (d == HO_END) {
        new title[RESV_TITLE_SIZE];
        resv_title(b, title, charsmax(title));
        log_ktp("event=RESV_H2_MOVED_IN_BLOCKED match_id=%s block=%s phase=%s", g_matchId, g_resvMid[b], phase);
        announce_all("This server is now reserved for %s. A 2nd half moved here is not moved again.", title);
        handoff_end_here("relocation_blocked", "ended_after_h1");
        return HO_END;
    }
    return HO_KEEP;
}

// ---------- server A ----------

stock handoff_audit(b, const phase[]) {
    g_hoState = HO_A_AUDITED;
    copy(g_hoMatchId, charsmax(g_hoMatchId), g_matchId);
    new typeName[16];
    resv_type_name(g_matchType, typeName, charsmax(typeName));
    log_ktp("event=RESV_H2_WOULD_RELOCATE type=%s match_id=%s block=%s phase=%s configured=%d",
        typeName, g_matchId, b >= 0 ? g_resvMid[b] : "?", phase, handoff_enabled() ? 1 : 0);
    if (handoff_enabled()) {
        handoff_post(true);
        return;
    }
    handoff_audit_post("handoff not configured on this server");
}

stock handoff_audit_post(const outcome[]) {
    new desc[384], typeName[16];
    resv_type_name(g_matchType, typeName, charsmax(typeName));
    formatex(desc, charsmax(desc),
        "Audit mode: this **%s**'s 2nd half (match %s, 1st half %d-%d) would have been moved off this server.^nOutcome: %s",
        typeName, g_matchId, g_firstHalfScore[1], g_firstHalfScore[2], outcome);
    resv_post_admin("<:KTP:1002382703020212245> Reservation (audit): would move a 2nd half", desc, DISCORD_COLOR_BLUE);
}

stock handoff_begin(b, const phase[]) {
    new now = get_systime();
    g_hoState = HO_A_POSTING;
    g_hoSeq++;
    copy(g_hoMatchId, charsmax(g_hoMatchId), g_matchId);
    g_hoId[0] = EOS;
    g_hoTriggerAt = now;
    g_hoDeadline = handoff_deadline(now, 0, now);
    g_hoNextPostAt = now;
    g_hoLastAnnounceAt = 0;
    g_hoLastPollAt = 0;
    g_hoInFlightAt = 0;
    g_hoFailNotices = 0;
    g_hoOfferNum = 0;
    g_hoNoOffer[0] = EOS;
    g_hoEmbedAddr[0] = EOS;
    if (b >= 0) resv_title(b, g_hoBlockTitle, charsmax(g_hoBlockTitle));
    else copy(g_hoBlockTitle, charsmax(g_hoBlockTitle), "a booked match");

    new typeName[16];
    resv_type_name(g_matchType, typeName, charsmax(typeName));
    log_ktp("event=RESV_H2_RELOCATE type=%s match_id=%s block=%s phase=%s configured=%d",
        typeName, g_matchId, b >= 0 ? g_resvMid[b] : "?", phase, handoff_enabled() ? 1 : 0);
    announce_all("This server is reserved for %s, so your 2nd half can't be played here.", g_hoBlockTitle);
    announce_all("Finding a free server. The 1st half score (%s %d - %d %s) carries over.",
        g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);

    if (!handoff_enabled()) {
        copy(g_hoNoOffer, charsmax(g_hoNoOffer), "not_configured");
        handoff_fail("not_configured");
        return;
    }
    handoff_post(false);
}

// The POST body. Budgets and names come from the halftime save, by team identity, so the
// receiving restore swaps them exactly as a same-server one would.
stock handoff_build_post() {
    g_hoPost[0] = EOS;
    g_hoPostOverflow = false;
    new st[32], caps[128];
    get_localinfo(LOCALINFO_STATE, st, charsmax(st));
    if (!handoff_state_ok(st)) {
        // The restore swapped the live budgets to 2nd-half sides; swap them back.
        format_state(st, charsmax(st), g_pauseCountTeam[2], g_pauseCountTeam[1], g_techBudget[2], g_techBudget[1]);
    }
    get_localinfo(LOCALINFO_CAPTAINS, caps, charsmax(caps));

    handoff_line("KTPHANDOFF 1");
    handoff_line("match %s", g_matchId);
    handoff_line("type %d", _:g_matchType);
    handoff_line("map %s", g_matchMap);
    handoff_line("minutes %d", handoff_minutes());
    handoff_line("h1 %d %d", g_firstHalfScore[1], g_firstHalfScore[2]);
    handoff_line("state %s", st);
    handoff_line("t1n %s", g_team1Name);
    handoff_line("t2n %s", g_team2Name);
    if (caps[0] && !equal(caps, "|||")) handoff_line("caps %s", caps);
    if (g_discordMatchChannelId[0] && g_discordMatchMsgId[0]) handoff_line("embed %s %s", g_discordMatchChannelId, g_discordMatchMsgId);
    for (new t = 1; t <= 2; t++) {
        new count = (t == 1) ? g_matchRosterTeam1Count : g_matchRosterTeam2Count;
        for (new i = 0; i < count; i++) {
            static entry[80], name[40], sid[44];
            if (t == 1) copy(entry, charsmax(entry), g_matchRosterTeam1[i]);
            else copy(entry, charsmax(entry), g_matchRosterTeam2[i]);
            strtok2(entry, name, charsmax(name), sid, charsmax(sid), '|', 1);
            if (!handoff_sid_ok(sid)) continue;
            handoff_line("r%d %s|%s", t, sid, name);
        }
    }
    handoff_line("end");
    return !g_hoPostOverflow;
}

stock handoff_line(const fmt[], any:...) {
    static line[HO_LINE_SIZE];
    vformat(line, charsmax(line), fmt, 2);
    new have = strlen(g_hoPost), need = strlen(line) + 1;
    if (have + need >= charsmax(g_hoPost)) {
        g_hoPostOverflow = true;
        return;
    }
    add(g_hoPost, charsmax(g_hoPost), line);
    add(g_hoPost, charsmax(g_hoPost), "^n");
}

#if defined HAS_CURL
stock CURL:handoff_curl(const url[]) {
    new CURL:curl = curl_easy_init();
    if (!curl) return curl;
    curl_easy_setopt(curl, CURLOPT_URL, url);
    ktp_curl_tls(curl);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, g_hoCurlHeaders);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, HO_TIMEOUT);
    return curl;
}

// Reads the reply into g_hoBody and frees the handle. Returns the HTTP status, or -1 when
// there was no HTTP answer and -2 when the body did not fit.
stock handoff_take_reply(CURL:curl, CURLcode:code, const what[]) {
    g_hoBody[0] = EOS;
    if (code != CURLE_OK) {
        new error[64];
        curl_easy_strerror(code, error, charsmax(error));
        curl_easy_cleanup(curl);
        log_ktp("event=HANDOFF_HTTP_FAILED what=%s curl_code=%d error='%s'", what, _:code, error);
        return -1;
    }
    new http;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, http);
    new bytes = curl_get_response_body(curl, g_hoBody, charsmax(g_hoBody));
    curl_easy_cleanup(curl);
    g_hoBody[HO_BODY_SIZE - 1] = EOS;
    if (bytes >= HO_BODY_SIZE - 1) {
        log_ktp("event=HANDOFF_HTTP_FAILED what=%s reason=truncated bytes=%d", what, bytes);
        g_hoBody[0] = EOS;
        return -2;
    }
    return http;
}
#endif

stock bool:handoff_endpoint_ok() {
    return (g_acServerEndpoint[0] && !equal(g_acServerEndpoint, "0.0.0.0", 7));
}

stock handoff_post(bool:dry) {
#if defined KTP_TEST_MODE
    if (g_hoTestNoNet) {
        log_ktp("event=HANDOFF_POST_SKIPPED reason=test_no_net dry=%d", dry ? 1 : 0);
        return;
    }
#endif
#if defined HAS_CURL
    if (!handoff_endpoint_ok()) {
        log_ktp("event=HANDOFF_POST_FAILED reason=no_endpoint endpoint='%s'", g_acServerEndpoint);
        if (dry) handoff_audit_post("this server does not know its own address");
        return;
    }
    if (!handoff_build_post()) {
        log_ktp("event=HANDOFF_POST_FAILED reason=body_overflow match_id=%s", g_matchId);
        if (dry) handoff_audit_post("the halftime state did not fit in one request");
        return;
    }
    new url[256];
    formatex(url, charsmax(url), "%s?server=%s%s", g_hoUrl, g_acServerEndpoint, dry ? "&dry=1" : "");
    new CURL:curl = handoff_curl(url);
    if (!curl) {
        log_ktp("event=HANDOFF_POST_FAILED reason=curl_init_failed");
        return;
    }
    curl_easy_setopt(curl, CURLOPT_COPYPOSTFIELDS, g_hoPost);
    new data[2];
    data[0] = g_hoSeq;
    data[1] = dry ? 1 : 0;
    if (!dry) g_hoInFlightAt = get_systime();
    log_ktp("event=HANDOFF_POST match_id=%s dry=%d bytes=%d", g_matchId, data[1], strlen(g_hoPost));
    new performRc = curl_easy_perform(curl, "handoff_post_callback", data, sizeof(data));
    if (performRc != 0) ktp_curl_not_started(curl, "handoff_post_callback", performRc);
    if (performRc != 0 && !dry) g_hoInFlightAt = 0;
#endif
}

#if defined HAS_CURL
public handoff_post_callback(CURL:curl, CURLcode:code, const data[]) {
    new http = handoff_take_reply(curl, code, "post");
    if (data[0] != g_hoSeq) {
        log_ktp("event=HANDOFF_REPLY_STALE what=post http=%d", http);
        // The match this was for has closed; a row the site opened for it must not stay claimable.
        // Not while B is loading: the parse would overwrite the claim it is about to write.
        if (!data[1] && http >= 200 && http < 300 && g_hoState != HO_B_LOADING) {
            new reason[64];
            if (handoff_parse(g_hoBody, reason, charsmax(reason)) && g_hpId[0]) {
                log_ktp("event=HANDOFF_STALE_ROW_CANCELLED id=%s", g_hpId);
                handoff_send_delete(g_hpId, false);
            }
        }
        return;
    }
    if (!data[1]) g_hoInFlightAt = 0;
    handoff_on_post_reply(http, data[1] != 0);
}
#endif

stock handoff_on_post_reply(http, bool:dry) {
    new reason[64];
    new bool:parsed = (http == 200) && handoff_parse(g_hoBody, reason, charsmax(reason));

    if (dry) {
        new outcome[192];
        if (!parsed) formatex(outcome, charsmax(outcome), "dry run failed (http %d, %s)", http, reason[0] ? reason : "no body");
        else if (g_hpOfferNum > 0) formatex(outcome, charsmax(outcome), "the site would offer %s (%s), %d offer(s), occupancy %s",
            g_hpOfferLabel[0], g_hpOfferAddr[0], g_hpOfferNum, g_hpOccupancy[0] ? g_hpOccupancy : "?");
        else formatex(outcome, charsmax(outcome), "no free server (%s): the pickup would end after the 1st half", g_hpNone[0] ? g_hpNone : "none");
        log_ktp("event=RESV_H2_AUDIT_RESULT match_id=%s http=%d parsed=%d offers=%d none='%s' reason='%s'",
            g_hoMatchId, http, parsed ? 1 : 0, parsed ? g_hpOfferNum : 0, g_hpNone, reason);
        handoff_audit_post(outcome);
        return;
    }

    if (g_hoState != HO_A_POSTING || !g_secondHalfPending || !equal(g_hoMatchId, g_matchId)) {
        log_ktp("event=HANDOFF_REPLY_IGNORED what=post state=%d match_id=%s", g_hoState, g_hoMatchId);
        return;
    }
    new now = get_systime();
    if (!parsed || !g_hpId[0] || (g_hpOfferNum > 0 && (!equal(g_hpStatus, "open") || g_hpExpires <= 0))
        || (!g_hpOfferNum && !g_hpNone[0])) {
        if (!reason[0]) copy(reason, charsmax(reason), parsed ? "missing_fields" : "no_body");
        log_ktp("event=HANDOFF_POST_FAILED http=%d reason='%s' match_id=%s", http, reason, g_hoMatchId);
        copy(g_hoNoOffer, charsmax(g_hoNoOffer), "site_unreachable");
        g_hoNextPostAt = now + HO_RETRY_EVERY;
        if (g_hoFailNotices++ == 0) announce_all("Can't reach ktpleague.gg to find a server. Retrying every minute.");
        return;
    }
    copy(g_hoId, charsmax(g_hoId), g_hpId);
    if (!g_hpOfferNum) {
        copy(g_hoNoOffer, charsmax(g_hoNoOffer), g_hpNone);
        g_hoNextPostAt = now + HO_RETRY_EVERY;
        log_ktp("event=HANDOFF_NO_FREE_SERVER match_id=%s id=%s reason='%s'", g_hoMatchId, g_hoId, g_hpNone);
        if (g_hoFailNotices++ == 0) announce_all("No free server right now. Retrying every minute.");
        return;
    }

    g_hoOfferNum = g_hpOfferNum;
    for (new i = 0; i < g_hpOfferNum; i++) {
        copy(g_hoOfferLabel[i], charsmax(g_hoOfferLabel[]), g_hpOfferLabel[i]);
        copy(g_hoOfferAddr[i], charsmax(g_hoOfferAddr[]), g_hpOfferAddr[i]);
    }
    g_hoOccStale = (equal(g_hpOccupancy, "stale") != 0);
    g_hoDeadline = handoff_deadline(g_hoTriggerAt, g_hpExpires, now);
    g_hoState = HO_A_OFFERED;
    g_hoLastPollAt = now;
    log_ktp("event=HANDOFF_OFFERED match_id=%s id=%s offers=%d first='%s' first_addr=%s occupancy=%s deadline=%d",
        g_hoMatchId, g_hoId, g_hoOfferNum, g_hoOfferLabel[0], g_hoOfferAddr[0], g_hpOccupancy, g_hoDeadline);
    handoff_announce();
    handoff_embed_offer();

    new desc[384];
    formatex(desc, charsmax(desc), "A pickup's 2nd half (match %s, 1st half %d-%d) is moving off this server for %s.^nOffered: %s (%s)%s",
        g_hoMatchId, g_firstHalfScore[1], g_firstHalfScore[2], g_hoBlockTitle, g_hoOfferLabel[0], g_hoOfferAddr[0],
        g_hoOfferNum > 1 ? " and alternates" : "");
    resv_post_admin("<:KTP:1002382703020212245> Pickup 2nd half moving", desc, DISCORD_COLOR_ORANGE);
}

stock handoff_announce() {
    if (!g_hoOfferNum) return;
    g_hoLastAnnounceAt = get_systime();
    announce_all("This server is reserved for %s. Your 2nd half moves to %s.", g_hoBlockTitle, g_hoOfferLabel[0]);
    announce_all("Open console and type: connect %s   (1st half %d-%d carries over)", g_hoOfferAddr[0], g_firstHalfScore[1], g_firstHalfScore[2]);
    if (g_hoOfferNum == 2) {
        announce_all("Also free: %s (%s). On any free server, type .resume", g_hoOfferLabel[1], g_hoOfferAddr[1]);
    } else if (g_hoOfferNum >= 3) {
        announce_all("Also free: %s (%s), %s (%s). On any free server, type .resume",
            g_hoOfferLabel[1], g_hoOfferAddr[1], g_hoOfferLabel[2], g_hoOfferAddr[2]);
    }
    if (g_hoOccStale) announce_all("Check the server is empty before you all join.");
    client_print(0, print_console, "[KTP] Your 2nd half moves to another server. Copy one of these lines:");
    for (new i = 0; i < g_hoOfferNum; i++) {
        client_print(0, print_console, "connect %s", g_hoOfferAddr[i]);
    }
}

stock handoff_embed_offer() {
    if (equal(g_hoEmbedAddr, g_hoOfferAddr[0])) return;
    copy(g_hoEmbedAddr, charsmax(g_hoEmbedAddr), g_hoOfferAddr[0]);
#if defined HAS_CURL
    new status[128];
    formatex(status, charsmax(status), "1st half %d-%d. 2nd half moving to %s (%s)",
        g_firstHalfScore[1], g_firstHalfScore[2], g_hoOfferLabel[0], g_hoOfferAddr[0]);
    send_match_embed_update(status);
#endif
}

stock handoff_poll(bool:final) {
#if defined KTP_TEST_MODE
    if (g_hoTestNoNet) return;
#endif
#if defined HAS_CURL
    if (!g_hoId[0] || !handoff_endpoint_ok()) return;
    new url[256];
    formatex(url, charsmax(url), "%s?server=%s&id=%s", g_hoUrl, g_acServerEndpoint, g_hoId);
    new CURL:curl = handoff_curl(url);
    if (!curl) return;
    new data[2];
    data[0] = g_hoSeq;
    data[1] = final ? 1 : 0;
    g_hoInFlightAt = get_systime();
    g_hoLastPollAt = g_hoInFlightAt;
    new performRc = curl_easy_perform(curl, "handoff_status_callback", data, sizeof(data));
    if (performRc != 0) ktp_curl_not_started(curl, "handoff_status_callback", performRc);
    if (performRc != 0) g_hoInFlightAt = 0;
#endif
}

#if defined HAS_CURL
public handoff_status_callback(CURL:curl, CURLcode:code, const data[]) {
    new http = handoff_take_reply(curl, code, "status");
    if (data[0] != g_hoSeq) {
        log_ktp("event=HANDOFF_REPLY_STALE what=status http=%d", http);
        return;
    }
    g_hoInFlightAt = 0;
    handoff_on_status_reply(http, data[1] != 0);
}
#endif

stock handoff_on_status_reply(http, bool:final) {
    if ((g_hoState != HO_A_OFFERED && g_hoState != HO_A_FINAL) || !g_secondHalfPending || !equal(g_hoMatchId, g_matchId)) {
        log_ktp("event=HANDOFF_REPLY_IGNORED what=status state=%d match_id=%s", g_hoState, g_hoMatchId);
        return;
    }
    new reason[64];
    new bool:ok = (http == 200) && handoff_parse(g_hoBody, reason, charsmax(reason))
        && equal(g_hpId, g_hoId) && g_hpStatus[0];
    if (ok && equal(g_hpStatus, "claimed")) {
        handoff_relocated();
        return;
    }
    if (ok && (equal(g_hpStatus, "cancelled") || equal(g_hpStatus, "expired"))) {
        log_ktp("event=HANDOFF_STATUS match_id=%s id=%s status=%s", g_hoMatchId, g_hoId, g_hpStatus);
        handoff_fail(equal(g_hpStatus, "expired") ? "no_claim" : "cancelled_on_site");
        return;
    }
    if (!ok) log_ktp("event=HANDOFF_STATUS_FAILED http=%d reason='%s' final=%d", http, reason, final ? 1 : 0);
    if (final || g_hoState == HO_A_FINAL) handoff_fail(ok ? "no_claim" : "status_unreachable");
}

// A claimed it on another server: close this server's side of the match.
stock handoff_relocated() {
    new label[HO_LABEL_SIZE], addr[HO_ADDR_SIZE];
    copy(label, charsmax(label), g_hpClaimedLabel[0] ? g_hpClaimedLabel : "another server");
    copy(addr, charsmax(addr), g_hpClaimedAddr);
    log_ktp("event=RESV_H2_RELOCATED match_id=%s id=%s to='%s' to_addr=%s", g_hoMatchId, g_hoId, label, addr);
    announce_all("Your 2nd half is now on %s%s%s%s. This server is free for the booked match.",
        label, addr[0] ? " (" : "", addr, addr[0] ? ")" : "");
    if (addr[0]) client_print(0, print_console, "connect %s", addr);
#if defined HAS_CURL
    new status[128];
    formatex(status, charsmax(status), "1st half %d-%d. 2nd half moved to %s%s%s%s",
        g_firstHalfScore[1], g_firstHalfScore[2], label, addr[0] ? " (" : "", addr, addr[0] ? ")" : "");
    send_match_embed_update(status);
#endif
    new desc[320];
    formatex(desc, charsmax(desc), "Match %s's 2nd half was claimed by %s %s. This server's side is closed (relocated).",
        g_hoMatchId, label, addr);
    resv_post_admin("<:KTP:1002382703020212245> Pickup 2nd half moved", desc, DISCORD_COLOR_GREEN);
    g_hoState = HO_NONE;     // claimed: nothing on the site to cancel
    handoff_close("relocated", "relocated");
}

// No server, no site, no claim: the pickup ends after the first half. Never a 2nd half here.
stock handoff_fail(const why[]) {
    log_ktp("event=RESV_H2_ENDED_AFTER_H1 match_id=%s id=%s why=%s last_no_offer='%s'", g_hoMatchId, g_hoId, why, g_hoNoOffer);
    announce_all("No server could take the 2nd half, so the match ends after the 1st half: %s %d - %d %s.",
        g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
    new msg[192];
    formatex(msg, charsmax(msg), "Admins: to replay the 2nd half elsewhere, start a pickup there and use .setstate with 1st half %d-%d.",
        g_firstHalfScore[1], g_firstHalfScore[2]);
    handoff_admins_print(msg);
#if defined HAS_CURL
    new status[128];
    formatex(status, charsmax(status), "Ended after the 1st half (%d-%d): server reserved, no server took the 2nd half",
        g_firstHalfScore[1], g_firstHalfScore[2]);
    send_match_embed_update(status);
#endif
    new desc[320];
    formatex(desc, charsmax(desc), "Match %s ended after the 1st half (%d-%d): its 2nd half could not move (%s).",
        g_hoMatchId[0] ? g_hoMatchId : g_matchId, g_firstHalfScore[1], g_firstHalfScore[2], why);
    resv_post_admin("<:KTP:1002382703020212245> Pickup ended after 1st half", desc, DISCORD_COLOR_RED);
    if (handoff_a_active() && g_hoId[0]) handoff_send_delete(g_hoId, false);
    g_hoState = HO_NONE;
    handoff_close("relocation_failed", "ended_after_h1");
}

// A 2nd half moved here that cannot be played: in a block, or nobody came.
stock handoff_end_here(const reason[], const statusValue[]) {
    announce_all("The match ends after the 1st half: %s %d - %d %s.",
        g_team1Name, g_firstHalfScore[1], g_firstHalfScore[2], g_team2Name);
    new desc[256];
    formatex(desc, charsmax(desc), "Match %s (moved here from %s) ended after the 1st half: %s.",
        g_matchId, g_hoFrom[0] ? g_hoFrom : "another server", reason);
    resv_post_admin("<:KTP:1002382703020212245> Moved 2nd half ended", desc, DISCORD_COLOR_RED);
    g_hoState = HO_NONE;
    handoff_close(reason, statusValue);
}

// The teardown for every relocation exit. Same order as the .cancel branch: close both
// sinks, tell the HLTV recorder the window is over, then clear.
stock handoff_close(const reason[], const statusValue[]) {
    new savedId[HO_MID_SIZE], savedMap[32];
    copy(savedId, charsmax(savedId), g_matchId);
    copy(savedMap, charsmax(savedMap), g_matchMap[0] ? g_matchMap : g_currentMap);
    log_ktp("event=HANDOFF_TEARDOWN reason=%s status=%s match_id=%s map=%s", reason, statusValue, savedId, savedMap);
    ktp_match_teardown_notify(savedId, savedMap, reason, "status", statusValue);
    fire_match_aborted(savedId, savedMap, reason);
    clear_competitive_match_flags(reason);
    h2_pending_state_clear(reason);
    // A global that outlives the match: the next one must not edit this embed.
    clear_discord_match_identity();
}

// ---------- server B ----------

stock bool:handoff_blocked_here() {
    if (!resv_enabled()) return false;
    new now = resv_now();
    if (!resv_trusted(now)) return false;
    if (resv_override_active(g_resvOverrideUntil, now)) return false;
    new blocks[RESV_MAX_BLOCKS];
    if (resv_active_blocks(now, blocks, sizeof(blocks))) return true;
    return (resv_next_block(now, HO_CLAIM_LOOKAHEAD) >= 0);
}

stock handoff_tell(id, const msg[]) {
    if (id > 0 && is_user_connected(id)) client_print(id, print_chat, "[KTP] %s", msg);
}

stock handoff_try_claim(id, bool:auto) {
    if (!handoff_enabled()) {
        if (!auto) handoff_tell(id, "Moving a 2nd half here is not set up on this server.");
        return;
    }
    if (resv_mode() != RESV_MODE_ENFORCE) return;
    if (handoff_server_busy() || g_hoState != HO_NONE) {
        if (!auto) handoff_tell(id, "This server already has a match. Use a free server.");
        return;
    }
    if (handoff_blocked_here()) {
        if (!auto) handoff_tell(id, "This server is reserved soon. Use another free server.");
        return;
    }
    new sid[44], tail[RESV_ID_SIZE];
    get_user_authid(id, sid, charsmax(sid));
    if (!resv_sid_tail(sid, tail, charsmax(tail)) || !resv_id_shape_ok(tail)) return;
    new now = get_systime();
    if (g_hoClaimInFlightAt && now - g_hoClaimInFlightAt < HO_INFLIGHT_STALE) {
        if (!auto) handoff_tell(id, "Already checking for a moved match. Wait a moment.");
        return;
    }
    if (auto) {
        if (g_hoLastAutoAt && now - g_hoLastAutoAt < HO_AUTO_CLAIM_GAP) return;
        g_hoLastAutoAt = now;
    } else {
        if (g_hoLastManualAt && now - g_hoLastManualAt < HO_MANUAL_CLAIM_GAP) {
            handoff_tell(id, "Just checked for a moved match. Try again in a few seconds.");
            return;
        }
        g_hoLastManualAt = now;
    }
#if defined KTP_TEST_MODE
    if (g_hoTestNoNet) {
        log_ktp("event=HANDOFF_CLAIM_SKIPPED reason=test_no_net sid=%s auto=%d", sid, auto ? 1 : 0);
        return;
    }
#endif
#if defined HAS_CURL
    if (!handoff_endpoint_ok()) {
        log_ktp("event=HANDOFF_CLAIM_FAILED reason=no_endpoint endpoint='%s'", g_acServerEndpoint);
        return;
    }
    new url[256];
    formatex(url, charsmax(url), "%s?server=%s&sid=%s%s", g_hoUrl, g_acServerEndpoint, tail, auto ? "&auto=1" : "");
    new CURL:curl = handoff_curl(url);
    if (!curl) return;
    // data: seq, slot, auto, then the slot's authid; the slot alone is not an identity.
    new data[52];
    data[0] = g_hoSeq;
    data[1] = id;
    data[2] = auto ? 1 : 0;
    copy(data[3], sizeof(data) - 4, sid);
    g_hoClaimInFlightAt = now;
    log_ktp("event=HANDOFF_CLAIM_SENT sid=%s auto=%d", sid, data[2]);
    if (!auto) handoff_tell(id, "Looking for your moved match...");
    new performRc = curl_easy_perform(curl, "handoff_claim_callback", data, sizeof(data));
    if (performRc != 0) ktp_curl_not_started(curl, "handoff_claim_callback", performRc);
    if (performRc != 0) g_hoClaimInFlightAt = 0;
#endif
}

#if defined HAS_CURL
public handoff_claim_callback(CURL:curl, CURLcode:code, const data[]) {
    new http = handoff_take_reply(curl, code, "claim");
    g_hoClaimInFlightAt = 0;
    handoff_on_claim_reply(http, data[1], data[2] != 0, data[3], data[0] == g_hoSeq);
}
#endif

stock handoff_on_claim_reply(http, slot, bool:auto, const authid[], bool:fresh) {
    // Tell the person who asked, and only if the slot is still that person.
    new who = 0;
    if (slot > 0 && slot <= MAX_PLAYERS && is_user_connected(slot)) {
        new cur[44];
        get_user_authid(slot, cur, charsmax(cur));
        if (equal(cur, authid)) who = slot;
    }
    new reason[64];
    new bool:parsed = (http == 200) && handoff_parse(g_hoBody, reason, charsmax(reason));
    if (!parsed) {
        if (http != 200 && !reason[0]) {
            // An error body is never the header: its first line names the error.
            handoff_parse(g_hoBody, reason, charsmax(reason));
        }
        log_ktp("event=HANDOFF_CLAIM_FAILED http=%d reason='%s' auto=%d sid=%s", http, reason, auto ? 1 : 0, authid);
        if (auto) return;
        if (containi(reason, "no-handoff") != -1) handoff_tell(who, "No moved match is waiting for you.");
        else if (containi(reason, "server-reserved") != -1) handoff_tell(who, "This server is reserved soon. Use another free server.");
        else if (containi(reason, "server-busy") != -1) handoff_tell(who, "The site sees this server as busy. Use another free server.");
        else if (containi(reason, "expired") != -1) handoff_tell(who, "That match's move expired. Start a new pickup.");
        else handoff_tell(who, "Couldn't reach ktpleague.gg. Try .resume again in a moment.");
        return;
    }
    new missing[24];
    if (!handoff_claim_complete(missing, charsmax(missing))) {
        log_ktp("event=HANDOFF_CLAIM_BAD_BODY missing=%s id=%s", missing, g_hpId);
        if (g_hpId[0]) handoff_send_delete(g_hpId, true);
        handoff_tell(who, "The moved match could not be read. It is still open for another server.");
        return;
    }
    if (!fresh || handoff_server_busy() || g_hoState != HO_NONE) {
        log_ktp("event=HANDOFF_CLAIM_RELEASED reason=busy id=%s fresh=%d state=%d", g_hpId, fresh ? 1 : 0, g_hoState);
        handoff_send_delete(g_hpId, true);
        handoff_tell(who, "This server just got busy. Your match is still open: use another free server.");
        return;
    }
    if (!is_map_valid(g_hpMap)) {
        log_ktp("event=HANDOFF_CLAIM_RELEASED reason=no_map map=%s id=%s", g_hpMap, g_hpId);
        handoff_send_delete(g_hpId, true);
        handoff_tell(who, "This server doesn't have that map. Use another free server.");
        return;
    }
    handoff_load(who, authid, auto);
}

// Which required field a claim reply lacks; true when it is complete.
stock bool:handoff_claim_complete(missing[], len) {
    missing[0] = EOS;
    if (!g_hpId[0]) copy(missing, len, "id");
    else if (!equal(g_hpStatus, "claimed")) copy(missing, len, "status");
    else if (!g_hpMatch[0]) copy(missing, len, "match");
    else if (g_hpType != _:MATCH_TYPE_12MAN && g_hpType != _:MATCH_TYPE_SCRIM) copy(missing, len, "type");
    else if (!g_hpMap[0]) copy(missing, len, "map");
    else if (g_hpMinutes < 1) copy(missing, len, "minutes");
    else if (!g_hpHaveH1) copy(missing, len, "h1");
    else if (!g_hpState[0]) copy(missing, len, "state");
    else if (!g_hpT1n[0] || !g_hpT2n[0]) copy(missing, len, "team_names");
    else if (!g_hpR1Num || !g_hpR2Num) copy(missing, len, "roster");
    return (missing[0] == EOS);
}

// Writes the claimed state into the keys handle_first_half_end() writes, then changes to
// the match map so the existing restore turns it into a pending 2nd half.
stock handoff_load(who, const authid[], bool:auto) {
    new now = get_systime();
    new from[HO_LABEL_SIZE];
    sanitize_name_for_localinfo(g_hpFromLabel[0] ? g_hpFromLabel : "another server", from, charsmax(from));

    // Nothing is written to localinfo until the changelevel itself: a map change from
    // elsewhere in the next seconds would otherwise restore A's match here and close it.
    g_hoState = HO_B_LOADING;
    copy(g_hoId, charsmax(g_hoId), g_hpId);
    copy(g_hoMatchId, charsmax(g_hoMatchId), g_hpMatch);
    copy(g_hoFrom, charsmax(g_hoFrom), from);
    g_hoClaimedAt = now;

    log_ktp("event=HANDOFF_CLAIMED id=%s match_id=%s map=%s from='%s' from_addr=%s by=%s auto=%d roster=%d,%d",
        g_hpId, g_hpMatch, g_hpMap, from, g_hpFromAddr, authid, auto ? 1 : 0, g_hpR1Num, g_hpR2Num);
    announce_all("Moving the %s vs %s 2nd half here from %s (1st half %d-%d).", g_hpT1n, g_hpT2n, from, g_hpH1a, g_hpH1b);
    announce_all("Changing to %s in 5 seconds.", g_hpMap);
    if (who) client_print(who, print_chat, "[KTP] Tell your teams: they can join this server now.");
    new desc[320];
    formatex(desc, charsmax(desc), "This server claimed match %s's 2nd half from %s (%s), 1st half %d-%d, map %s.",
        g_hpMatch, from, g_hpFromAddr, g_hpH1a, g_hpH1b, g_hpMap);
    resv_post_admin("<:KTP:1002382703020212245> Pickup 2nd half moved in", desc, DISCORD_COLOR_GREEN);
    remove_task(HO_TASK_LOAD);
    set_task(HO_LOAD_DELAY, "task_handoff_load", HO_TASK_LOAD);
}

// Writes the claimed state into the keys handle_first_half_end() writes. 0 = a write was
// rejected (an info write that fails keeps the old value and still reports success).
stock handoff_inject() {
    set_localinfo(LOCALINFO_MATCH_ID, g_hpMatch);
    set_localinfo(LOCALINFO_MATCH_MAP, g_hpMap);
    set_localinfo(LOCALINFO_MODE, "h2");
    set_localinfo(LOCALINFO_LIVE, "");
    set_localinfo(LOCALINFO_H2_SCORES, "");
    set_localinfo(LOCALINFO_STATE, g_hpState);
    new buf[32];
    format_scores(buf, charsmax(buf), g_hpH1a, g_hpH1b);
    set_localinfo(LOCALINFO_H1_SCORES, buf);
    set_localinfo(LOCALINFO_TEAMNAME1, g_hpT1n);
    set_localinfo(LOCALINFO_TEAMNAME2, g_hpT2n);
    set_localinfo(LOCALINFO_DISCORD_MSG, g_hpEmbedMsg);
    set_localinfo(LOCALINFO_DISCORD_CHAN, g_hpEmbedChan);
    set_localinfo(LOCALINFO_MATCH_TYPE, fmt("%d", g_hpType));
    set_localinfo(LOCALINFO_CAPTAINS, g_hpCaps);

    new key[16], failed = 0;
    for (new i = 0; i < MAX_ROSTER_ENTRIES; i++) {
        formatex(key, charsmax(key), "%s_%d", LOCALINFO_ROSTER1, i);
        if (i < g_hpR1Num) failed += save_roster_entry_verified(key, g_hpR1[i]);
        else set_localinfo(key, "");
        formatex(key, charsmax(key), "%s_%d", LOCALINFO_ROSTER2, i);
        if (i < g_hpR2Num) failed += save_roster_entry_verified(key, g_hpR2[i]);
        else set_localinfo(key, "");
    }

    set_localinfo(LOCALINFO_HALF_MINUTES, fmt("%d", g_hpMinutes));
    // id|claimed_at|first-half count team1|team2|from. from is last: it is the free text.
    new hin[128];
    formatex(hin, charsmax(hin), "%s|%d|%d|%d|%s", g_hoId, g_hoClaimedAt, g_hpR1Num, g_hpR2Num, g_hoFrom);
    set_localinfo(LOCALINFO_HANDOFF_IN, hin);

    new check[HO_MID_SIZE], mode[8], hinBack[128];
    get_localinfo(LOCALINFO_MATCH_ID, check, charsmax(check));
    get_localinfo(LOCALINFO_MODE, mode, charsmax(mode));
    get_localinfo(LOCALINFO_HANDOFF_IN, hinBack, charsmax(hinBack));
    if (!equal(check, g_hpMatch) || !equal(mode, "h2") || !equal(hinBack, hin)) {
        log_ktp("event=HANDOFF_LOAD_FAILED reason=localinfo_rejected id=%s roster_failed=%d", g_hoId, failed);
        return 0;
    }
    if (failed) log_ktp("event=HANDOFF_LOAD_ROSTER_PARTIAL id=%s roster_failed=%d", g_hoId, failed);
    return 1;
}

public task_handoff_load() {
    if (g_hoState != HO_B_LOADING) return;
    if (g_matchLive || g_matchPending || g_preStartPending || g_secondHalfPending
        || !equal(g_hpMatch, g_hoMatchId)) {
        log_ktp("event=HANDOFF_LOAD_ABORTED reason=server_busy id=%s", g_hoId);
        announce_all("A match started here first; the moved 2nd half stays open for another server.");
        // The keys belong to the match that started here: release only (handoff_reset).
        handoff_reset();
        return;
    }
    if (!handoff_inject()) {
        announce_all("This server could not take the match. It is still open for another server.");
        // Releases the claim (handoff_reset) and drops whatever part was written.
        clear_localinfo_match_context();
        return;
    }
    log_ktp("event=HANDOFF_LOAD id=%s map=%s", g_hoId, g_hpMap);
    server_cmd("changelevel %s", g_hpMap);
    arm_changelevel_watchdog(g_hpMap);
}

public task_handoff_inbound_msg() {
    if (g_hoState != HO_B_INBOUND || !g_secondHalfPending) return;
    new need = get_pcvar_num(g_cvarHoMinRoster);
    announce_all("This 2nd half moved here from %s. It starts once %d first-half players per team are here and ready.",
        g_hoFrom, need < 1 ? 1 : need);
}

// 1 or 2 when the player is on that team's FIRST-HALF roster. .ready appends to the roster,
// so only the entries the claim brought (the first g_hoH1CountN) count.
stock handoff_h1_roster_team(id) {
    new authid[44], sid[44];
    get_user_authid(id, authid, charsmax(authid));
    for (new i = 0; i < g_hoH1Count1 && i < g_matchRosterTeam1Count; i++) {
        new p = contain(g_matchRosterTeam1[i], "|");
        if (p == -1) continue;
        copy(sid, charsmax(sid), g_matchRosterTeam1[i][p + 1]);
        if (equal(sid, authid)) return 1;
    }
    for (new i = 0; i < g_hoH1Count2 && i < g_matchRosterTeam2Count; i++) {
        new p = contain(g_matchRosterTeam2[i], "|");
        if (p == -1) continue;
        copy(sid, charsmax(sid), g_matchRosterTeam2[i][p + 1]);
        if (equal(sid, authid)) return 2;
    }
    return 0;
}

// The go-live gate on B: enough of each team's first-half players must be present.
stock handoff_roster_short() {
    if (g_hoState != HO_B_INBOUND || !g_secondHalfPending) return 0;
    new have1 = 0, have2 = 0;
    new players[MAX_PLAYERS], num;
    get_players(players, num, "ch");
    for (new i = 0; i < num; i++) {
        new side = get_user_team(players[i]);
        if (side != 1 && side != 2) continue;
        new t = handoff_h1_roster_team(players[i]);
        if (t == 1) have1++;
        else if (t == 2) have2++;
    }
    new minRoster = get_pcvar_num(g_cvarHoMinRoster);
    new need1 = handoff_roster_need(minRoster, g_hoH1Count1);
    new need2 = handoff_roster_need(minRoster, g_hoH1Count2);
    if (handoff_roster_ok(have1, need1, have2, need2)) return 0;
    log_ktp("event=HANDOFF_ROSTER_SHORT team1=%d/%d team2=%d/%d match_id=%s", have1, need1, have2, need2, g_matchId);
    if (have1 < need1) announce_all("Waiting for more first-half players: %s has %d of the %d needed.", g_team1Name, have1, need1);
    if (have2 < need2) announce_all("Waiting for more first-half players: %s has %d of the %d needed.", g_team2Name, have2, need2);
    return 1;
}

// ---------- shared ----------

stock handoff_send_delete(const id[], bool:release) {
#if defined KTP_TEST_MODE
    if (g_hoTestNoNet) {
        log_ktp("event=HANDOFF_DELETE_SKIPPED reason=test_no_net id=%s release=%d", id, release ? 1 : 0);
        return;
    }
#endif
#if defined HAS_CURL
    if (!id[0] || !g_hoConfigured || !handoff_endpoint_ok()) return;
    new url[256];
    formatex(url, charsmax(url), "%s?server=%s&id=%s%s", g_hoUrl, g_acServerEndpoint, id, release ? "&release=1" : "");
    new CURL:curl = handoff_curl(url);
    if (!curl) return;
    curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, "DELETE");
    new data[1];
    data[0] = release ? 1 : 0;
    log_ktp("event=HANDOFF_DELETE id=%s release=%d", id, data[0]);
    new performRc = curl_easy_perform(curl, "handoff_delete_callback", data, sizeof(data));
    if (performRc != 0) ktp_curl_not_started(curl, "handoff_delete_callback", performRc);
#endif
}

#if defined HAS_CURL
public handoff_delete_callback(CURL:curl, CURLcode:code, const data[]) {
    new http = handoff_take_reply(curl, code, "delete");
    log_ktp("event=HANDOFF_DELETE_DONE http=%d release=%d", http, data[0]);
}
#endif

// Every exit lands here (clear_localinfo_match_context, reset_match_state_after_finalize).
// Idempotent. An open handoff on the site is cancelled so no server claims a dead match.
stock handoff_reset() {
    if (handoff_a_active() && g_hoId[0]) {
        log_ktp("event=HANDOFF_CANCELLED_BY_EXIT match_id=%s id=%s", g_hoMatchId, g_hoId);
        handoff_send_delete(g_hoId, false);
    } else if (g_hoState == HO_B_LOADING && g_hoId[0]) {
        log_ktp("event=HANDOFF_RELEASED_BY_EXIT id=%s", g_hoId);
        handoff_send_delete(g_hoId, true);
    }
    if (g_hoState != HO_NONE) {
        new st[16];
        handoff_state_name(st, charsmax(st));
        log_ktp("event=HANDOFF_RESET state=%s match_id=%s", st, g_hoMatchId);
    }
    g_hoState = HO_NONE;
    g_hoSeq++;
    g_hoMatchId[0] = EOS;
    g_hoId[0] = EOS;
    g_hoTriggerAt = 0;
    g_hoDeadline = 0;
    g_hoNextPostAt = 0;
    g_hoLastAnnounceAt = 0;
    g_hoLastPollAt = 0;
    g_hoFinalAt = 0;
    g_hoInFlightAt = 0;
    g_hoFailNotices = 0;
    g_hoOfferNum = 0;
    g_hoNoOffer[0] = EOS;
    g_hoEmbedAddr[0] = EOS;
    g_hoOccStale = false;
    g_hoFrom[0] = EOS;
    g_hoClaimedAt = 0;
    g_hoH1Count1 = 0;
    g_hoH1Count2 = 0;
    remove_task(HO_TASK_LOAD);
    remove_task(HO_TASK_INBOUND_MSG);
    set_localinfo(LOCALINFO_HANDOFF_IN, "");
    set_localinfo(LOCALINFO_HALF_MINUTES, "");
}

public task_handoff_tick() {
    new now = get_systime();

    // A state that no longer matches the match is from an exit that bypassed the reset.
    if (handoff_a_active() && (!g_secondHalfPending || !equal(g_hoMatchId, g_matchId))) {
        log_ktp("event=HANDOFF_ORPHAN state=%d match_id=%s current=%s", g_hoState, g_hoMatchId, g_matchId);
        handoff_reset();
        return;
    }

    switch (g_hoState) {
        case HO_NONE, HO_A_AUDITED, HO_B_INBOUND: {
            if (g_hoState == HO_B_INBOUND && g_secondHalfPending && !g_matchLive && g_hoClaimedAt
                && now - g_hoClaimedAt > HO_ARRIVAL_WINDOW) {
                log_ktp("event=HANDOFF_ARRIVAL_TIMEOUT match_id=%s claimed_at=%d", g_matchId, g_hoClaimedAt);
                announce_all("The moved 2nd half did not start within %d minutes.", HO_ARRIVAL_WINDOW / 60);
                handoff_end_here("relocation_abandoned", "abandoned");
                return;
            }
            if (g_secondHalfPending && !g_matchLive) handoff_check("tick");
        }
        case HO_A_POSTING: {
            // Wait out a POST in flight first: its reply may carry the id the fail must cancel.
            if (g_hoInFlightAt && now - g_hoInFlightAt < HO_INFLIGHT_STALE) return;
            if (now >= g_hoDeadline) {
                handoff_fail(g_hoNoOffer[0] ? g_hoNoOffer : "no_offer");
                return;
            }
            if (now >= g_hoNextPostAt) {
                g_hoNextPostAt = now + HO_RETRY_EVERY;
                handoff_post(false);
            }
        }
        case HO_A_OFFERED: {
            if (now >= g_hoDeadline) {
                if (g_hoInFlightAt && now - g_hoInFlightAt < HO_INFLIGHT_STALE) return;
                g_hoState = HO_A_FINAL;
                g_hoFinalAt = now;
                log_ktp("event=HANDOFF_FINAL_CHECK match_id=%s id=%s", g_hoMatchId, g_hoId);
                handoff_poll(true);
                return;
            }
            if (now - g_hoLastAnnounceAt >= HO_ANNOUNCE_EVERY) handoff_announce();
            if (g_hoInFlightAt && now - g_hoInFlightAt < HO_INFLIGHT_STALE) return;
            if (now - g_hoLastPollAt >= HO_POLL_EVERY) handoff_poll(false);
        }
        case HO_A_FINAL: {
            if (now - g_hoFinalAt > HO_FINAL_WAIT) handoff_fail("final_status_timeout");
        }
        case HO_B_LOADING: {
            // The changelevel never happened (the watchdog failed too): give the claim back.
            if (now - g_hoClaimedAt > HO_LOAD_STUCK) {
                log_ktp("event=HANDOFF_LOAD_STUCK id=%s claimed_at=%d", g_hoId, g_hoClaimedAt);
                if (g_matchLive || g_matchPending || g_preStartPending || g_secondHalfPending) handoff_reset();
                else clear_localinfo_match_context();
            }
        }
    }
}

// The go-live gate on A (and on B for a moved half inside a block). 1 = do not start.
stock handoff_h2_refused() {
    if (!g_secondHalfPending || g_inOvertime) return 0;
    new d = handoff_check("golive");
    if (d == HO_END) return 1;
    if (d != HO_MOVE) return 0;
    log_ktp("event=RESV_H2_REFUSED match_id=%s state=%d", g_matchId, g_hoState);
    if (!handoff_a_active()) return 1;     // already ended
    announce_all("The 2nd half can't be played on this server: it is reserved for %s.", g_hoBlockTitle);
    if (g_hoOfferNum) handoff_announce();
    else announce_all("Still looking for a free server. The 1st half score carries over.");
    return 1;
}

// ---------- the one parser: every assumption about the site's reply format lives here ----------
//   KTPHANDOFF 1                         first line, exactly; an error body never starts with it
//   id <token>                           letters, digits, _ - .
//   status open|claimed|cancelled|expired
//   expires <epoch>                      site clock
//   occupancy fresh|stale
//   offer <label>|<ip:port>              up to three, best first; more are skipped
//   none <reason>                        in place of offers
//   from <label>|<ip:port>               claim reply: the source server
//   claimed <label>|<ip:port>            status reply: who claimed it
//   match, type, map, minutes, h1, state, t1n, t2n, caps, embed, r1, r2: the POST's own lines
//   r1/r2 <STEAM_x:y:z>|<name>           up to 24 a team
//   end                                  required, last; a body without it is rejected whole
// Unknown keywords are skipped. An error body's first line ("error <why>") is returned in
// reason so callers can tell no-handoff, server-reserved, server-busy and expired apart.
stock handoff_parse_reset() {
    g_hpId[0] = EOS;
    g_hpStatus[0] = EOS;
    g_hpExpires = 0;
    g_hpOccupancy[0] = EOS;
    g_hpOfferNum = 0;
    g_hpNone[0] = EOS;
    g_hpFromLabel[0] = EOS;
    g_hpFromAddr[0] = EOS;
    g_hpClaimedLabel[0] = EOS;
    g_hpClaimedAddr[0] = EOS;
    g_hpMatch[0] = EOS;
    g_hpType = -1;
    g_hpMap[0] = EOS;
    g_hpMinutes = 0;
    g_hpHaveH1 = false;
    g_hpH1a = 0;
    g_hpH1b = 0;
    g_hpState[0] = EOS;
    g_hpT1n[0] = EOS;
    g_hpT2n[0] = EOS;
    g_hpCaps[0] = EOS;
    g_hpEmbedChan[0] = EOS;
    g_hpEmbedMsg[0] = EOS;
    g_hpR1Num = 0;
    g_hpR2Num = 0;
    g_hpSkipped = 0;
}

stock handoff_parse(const body[], reason[], reasonLen) {
    handoff_parse_reset();
    reason[0] = EOS;
    static line[HO_LINE_SIZE];
    new pos = 0, lineNo = 0;
    new bool:sawEnd = false;
    while (body[pos]) {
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
        lineNo++;
        if (lineNo == 1) {
            if (!tooLong && equal(line, "KTPHANDOFF 1")) continue;
            if (equal(line, "error ", 6)) resv_clean_text(line, reason, reasonLen);
            else copy(reason, reasonLen, "bad_header");
            return 0;
        }
        if (tooLong) {
            copy(reason, reasonLen, "line_too_long");
            return 0;
        }
        if (!line[0]) continue;
        if (sawEnd) {
            copy(reason, reasonLen, "data_after_end");
            return 0;
        }
        if (equal(line, "end")) {
            sawEnd = true;
            continue;
        }
        if (handoff_parse_line(line, reason, reasonLen) < 0) return 0;
    }
    if (!lineNo) {
        copy(reason, reasonLen, "empty");
        return 0;
    }
    if (!sawEnd) {
        copy(reason, reasonLen, "no_end");
        return 0;
    }
    return 1;
}

stock handoff_parse_line(const line[], reason[], reasonLen) {
    static kw[16], rest[HO_LINE_SIZE];
    strtok2(line, kw, charsmax(kw), rest, charsmax(rest), ' ', 1);

    if (equal(kw, "id")) {
        if (!handoff_token_ok(rest, HO_ID_SIZE - 1)) return handoff_bad(reason, reasonLen, "bad_id");
        copy(g_hpId, charsmax(g_hpId), rest);
    } else if (equal(kw, "status")) {
        if (!handoff_token_ok(rest, charsmax(g_hpStatus))) return handoff_bad(reason, reasonLen, "bad_status");
        copy(g_hpStatus, charsmax(g_hpStatus), rest);
    } else if (equal(kw, "expires")) {
        if (!handoff_is_digits_max(rest, 11)) return handoff_bad(reason, reasonLen, "bad_expires");
        g_hpExpires = str_to_num(rest);
    } else if (equal(kw, "occupancy")) {
        if (!equal(rest, "fresh") && !equal(rest, "stale")) return handoff_bad(reason, reasonLen, "bad_occupancy");
        copy(g_hpOccupancy, charsmax(g_hpOccupancy), rest);
    } else if (equal(kw, "offer")) {
        if (g_hpOfferNum >= HO_MAX_OFFERS) {
            g_hpSkipped++;
            return 0;
        }
        new o = g_hpOfferNum;
        if (!handoff_split_offer(rest, g_hpOfferLabel[o], charsmax(g_hpOfferLabel[]), g_hpOfferAddr[o], charsmax(g_hpOfferAddr[]))) {
            g_hpSkipped++;
            return 0;
        }
        g_hpOfferNum++;
    } else if (equal(kw, "none")) {
        resv_clean_text(rest, g_hpNone, charsmax(g_hpNone));
        if (!g_hpNone[0]) copy(g_hpNone, charsmax(g_hpNone), "none");
    } else if (equal(kw, "from")) {
        if (!handoff_split_offer(rest, g_hpFromLabel, charsmax(g_hpFromLabel), g_hpFromAddr, charsmax(g_hpFromAddr))) {
            g_hpFromAddr[0] = EOS;
        }
    } else if (equal(kw, "claimed")) {
        if (!handoff_split_offer(rest, g_hpClaimedLabel, charsmax(g_hpClaimedLabel), g_hpClaimedAddr, charsmax(g_hpClaimedAddr))) {
            g_hpClaimedAddr[0] = EOS;
        }
    } else if (equal(kw, "match")) {
        if (!handoff_token_ok(rest, HO_MID_SIZE - 1)) return handoff_bad(reason, reasonLen, "bad_match");
        copy(g_hpMatch, charsmax(g_hpMatch), rest);
    } else if (equal(kw, "type")) {
        if (!handoff_is_digits_max(rest, 2)) return handoff_bad(reason, reasonLen, "bad_type");
        g_hpType = str_to_num(rest);
    } else if (equal(kw, "map")) {
        if (!handoff_token_ok(rest, charsmax(g_hpMap))) return handoff_bad(reason, reasonLen, "bad_map");
        copy(g_hpMap, charsmax(g_hpMap), rest);
    } else if (equal(kw, "minutes")) {
        if (!handoff_is_digits_max(rest, 3)) return handoff_bad(reason, reasonLen, "bad_minutes");
        g_hpMinutes = str_to_num(rest);
        if (g_hpMinutes < 1 || g_hpMinutes > HO_MAX_MINUTES) return handoff_bad(reason, reasonLen, "bad_minutes");
    } else if (equal(kw, "h1")) {
        new a[12], b[12];
        if (parse(rest, a, charsmax(a), b, charsmax(b)) != 2 || !handoff_is_digits_max(a, 4) || !handoff_is_digits_max(b, 4)) {
            return handoff_bad(reason, reasonLen, "bad_h1");
        }
        g_hpH1a = str_to_num(a);
        g_hpH1b = str_to_num(b);
        g_hpHaveH1 = true;
    } else if (equal(kw, "state")) {
        if (!handoff_state_ok(rest)) return handoff_bad(reason, reasonLen, "bad_state");
        copy(g_hpState, charsmax(g_hpState), rest);
    } else if (equal(kw, "t1n") || equal(kw, "t2n")) {
        static clean[32];
        handoff_clean(rest, clean, charsmax(clean));
        if (kw[1] == '1') sanitize_name_for_localinfo(clean, g_hpT1n, charsmax(g_hpT1n));
        else sanitize_name_for_localinfo(clean, g_hpT2n, charsmax(g_hpT2n));
    } else if (equal(kw, "caps")) {
        // name|sid|name|sid: '|' is the format here, so only info-string breakers go.
        new o = 0;
        // 126: the engine refuses an info value of 127 characters or more.
        for (new i = 0; rest[i] && o < charsmax(g_hpCaps) - 1; i++) {
            new c = rest[i];
            if (c < 32 || c > 126 || c == '"' || c == '\' || c == '%' || c == ';') continue;
            // The engine rejects an info value holding "..".
            if (c == '.' && o > 0 && g_hpCaps[o - 1] == '.') continue;
            g_hpCaps[o++] = c;
        }
        g_hpCaps[o] = EOS;
    } else if (equal(kw, "embed")) {
        new ch[32], msg[32];
        if (parse(rest, ch, charsmax(ch), msg, charsmax(msg)) == 2 && handoff_is_digits_max(ch, 25) && handoff_is_digits_max(msg, 25)) {
            copy(g_hpEmbedChan, charsmax(g_hpEmbedChan), ch);
            copy(g_hpEmbedMsg, charsmax(g_hpEmbedMsg), msg);
        }
    } else if (equal(kw, "r1") || equal(kw, "r2")) {
        new team = (kw[1] == '1') ? 1 : 2;
        if ((team == 1 ? g_hpR1Num : g_hpR2Num) >= MAX_ROSTER_ENTRIES) {
            g_hpSkipped++;
            return 0;
        }
        static sid[HO_LINE_SIZE], rawName[HO_LINE_SIZE], name[32], safe[32];
        strtok2(rest, sid, charsmax(sid), rawName, charsmax(rawName), '|', 1);
        handoff_clean(rawName, name, charsmax(name));
        if (!handoff_sid_ok(sid)) {
            g_hpSkipped++;
            return 0;
        }
        sanitize_name_for_localinfo(name, safe, charsmax(safe));
        if (!safe[0]) copy(safe, charsmax(safe), "player");
        if (team == 1) formatex(g_hpR1[g_hpR1Num++], charsmax(g_hpR1[]), "%s|%s", safe, sid);
        else formatex(g_hpR2[g_hpR2Num++], charsmax(g_hpR2[]), "%s|%s", safe, sid);
    }
    return 0;
}

stock handoff_bad(reason[], reasonLen, const why[]) {
    copy(reason, reasonLen, why);
    return -1;
}

// ---------- config ----------

// reservations.ini: handoff_url, handoff_secret. Either missing means relocation is off here,
// and in enforce mode a pickup that must move then ends after its 1st half.
stock handoff_load_config() {
    g_hoUrl[0] = EOS;
    g_hoSecret[0] = EOS;
    g_hoConfigured = false;
    new configsDir[128], path[192];
    get_configsdir(configsDir, charsmax(configsDir));
    formatex(path, charsmax(path), "%s/reservations.ini", configsDir);
    new fp = fopen(path, "rt");
    if (!fp) return;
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
        if (equal(key, "handoff_url")) {
            copy(g_hoUrl, charsmax(g_hoUrl), val);
            new len = strlen(g_hoUrl);
            if (len > 0 && g_hoUrl[len - 1] == '/') g_hoUrl[len - 1] = EOS;
        } else if (equal(key, "handoff_secret")) {
            copy(g_hoSecret, charsmax(g_hoSecret), val);
        }
    }
    fclose(fp);
    if (containi(g_hoSecret, "PLACEHOLDER") != -1) g_hoSecret[0] = EOS;
    g_hoConfigured = (g_hoUrl[0] && g_hoSecret[0]);
    log_ktp("event=HANDOFF_CONFIG_LOAD url_set=%s secret_set=%s min_roster=%d",
        g_hoUrl[0] ? "yes" : "no", g_hoSecret[0] ? "yes" : "no", get_pcvar_num(g_cvarHoMinRoster));
#if defined HAS_CURL
    if (g_hoConfigured && !equal(g_hoHeaderSecret, g_hoSecret)) {
        formatex(g_hoHeaderLine, charsmax(g_hoHeaderLine), "x-internal-server-handoff: %s", g_hoSecret);
        g_hoCurlHeaders = curl_slist_append(SList_Empty, g_hoHeaderLine);
        g_hoCurlHeaders = curl_slist_append(g_hoCurlHeaders, "Content-Type: text/plain");
        copy(g_hoHeaderSecret, charsmax(g_hoHeaderSecret), g_hoSecret);
    }
#endif
}

// ---------- hooks called from the .sma ----------

stock handoff_register() {
    g_cvarHoMinRoster = register_cvar("ktp_handoff_min_roster", "3");
    register_concmd("ktp_handoff_status", "cmd_handoff_status", ADMIN_RCON, "- print this server's 2nd-half relocation state");
#if defined KTP_TEST_MODE
    register_concmd("amx_ktp_test_handoff_offer", "cmd_test_handoff_offer", ADMIN_RCON,
        "[TEST-MODE] <file in datadir> - start a relocation without the network and apply a POST reply");
    register_concmd("amx_ktp_test_handoff_status", "cmd_test_handoff_status", ADMIN_RCON,
        "[TEST-MODE] <file in datadir> - apply a status reply to the relocation in progress");
    register_concmd("amx_ktp_test_handoff_load", "cmd_test_handoff_load", ADMIN_RCON,
        "[TEST-MODE] <file in datadir> - apply a claim reply on this server (changes level)");
#endif
}

// After restore_match_context_from_localinfo(): tasks did not survive the map change, and
// a claim that changed level here is now a restored pending 2nd half.
stock handoff_plugin_cfg() {
    handoff_load_config();

    new hin[128];
    get_localinfo(LOCALINFO_HANDOFF_IN, hin, charsmax(hin));
    if (hin[0] && g_secondHalfPending && !g_inOvertime) {
        new parts[5][HO_LABEL_SIZE];
        new count = explode_string(hin, "|", parts, 5, HO_LABEL_SIZE - 1);
        copy(g_hoId, charsmax(g_hoId), parts[0]);
        g_hoClaimedAt = (count >= 2) ? str_to_num(parts[1]) : get_systime();
        // Without the counts, the whole restored roster counts as first-half.
        g_hoH1Count1 = (count >= 4) ? str_to_num(parts[2]) : g_matchRosterTeam1Count;
        g_hoH1Count2 = (count >= 4) ? str_to_num(parts[3]) : g_matchRosterTeam2Count;
        copy(g_hoFrom, charsmax(g_hoFrom), (count >= 5) ? parts[4] : "another server");
        copy(g_hoMatchId, charsmax(g_hoMatchId), g_matchId);
        g_hoState = HO_B_INBOUND;
        new mins[8];
        get_localinfo(LOCALINFO_HALF_MINUTES, mins, charsmax(mins));
        new m = str_to_num(mins);
        if (m >= 1 && m <= HO_MAX_MINUTES) {
            if (g_matchType == MATCH_TYPE_SCRIM) g_scrimDuration = m;
            else g_12manDuration = m;
        }
        // A scrim runs with Discord off; a fresh process on B would otherwise default it on.
        g_disableDiscord = (g_matchType == MATCH_TYPE_SCRIM);
        log_ktp("event=HANDOFF_INBOUND_RESTORED match_id=%s id=%s from='%s' minutes=%d claimed_at=%d",
            g_matchId, g_hoId, g_hoFrom, m, g_hoClaimedAt);
        remove_task(HO_TASK_INBOUND_MSG);
        set_task(8.0, "task_handoff_inbound_msg", HO_TASK_INBOUND_MSG);
    } else if (hin[0] || g_hoState == HO_B_LOADING || g_hoState == HO_B_INBOUND) {
        // The restore did not produce the moved half (map mismatch, or it was closed).
        log_ktp("event=HANDOFF_INBOUND_DROPPED hin='%s' state=%d h2=%d", hin, g_hoState, g_secondHalfPending ? 1 : 0);
        handoff_reset();
    }

    remove_task(HO_TASK_TICK);
    set_task(HO_TICK, "task_handoff_tick", HO_TASK_TICK, _, _, "b");
}

stock handoff_on_putinserver(id) {
    remove_task(HO_TASK_JOIN_BASE + id);
    set_task(HO_JOIN_DELAY, "task_handoff_join", HO_TASK_JOIN_BASE + id);
}

stock handoff_on_client_left(id) {
    remove_task(HO_TASK_JOIN_BASE + id);
}

// Joining an offered server claims the move automatically; the site answers auto=1 only
// for a server it offered to this player's match.
public task_handoff_join(taskid) {
    new id = taskid - HO_TASK_JOIN_BASE;
    if (id < 1 || id > MAX_PLAYERS || !is_user_connected(id) || is_user_bot(id) || is_user_hltv(id)) return;
    if (!handoff_enabled() || resv_mode() != RESV_MODE_ENFORCE) return;
    if (handoff_server_busy() || g_hoState != HO_NONE) return;
    handoff_try_claim(id, true);
}

// Untagged for the .sma, whose cmd_chat_resume owns the .resume strings: KTPAMXX ignores a
// second handler for the same command. A half that already arrived gets its own answer.
stock handoff_takes_resume() {
    if (g_hoState == HO_B_INBOUND && g_secondHalfPending) return 1;
    // Players are not told about moves until they are enforced.
    if (resv_mode() != RESV_MODE_ENFORCE) return 0;
    return handoff_server_busy() ? 0 : 1;
}

public cmd_handoff_resume(id) {
    if (g_hoState == HO_B_INBOUND && g_secondHalfPending) {
        client_print(id, print_chat, "[KTP] The moved 2nd half is already here. Type .ready when your team is in.");
        return PLUGIN_HANDLED;
    }
    handoff_try_claim(id, false);
    return PLUGIN_HANDLED;
}

public cmd_handoff_status(id) {
    if (id > 0 && !(get_user_flags(id) & ADMIN_RCON)) {
        console_print(id, "[KTP] Access denied. Requires RCON admin.");
        return PLUGIN_HANDLED;
    }
    new st[16];
    handoff_state_name(st, charsmax(st));
    new now = get_systime();
    console_print(id, "[KTP] handoff state=%s configured=%d match_id=%s id=%s deadline_in=%d offers=%d from='%s' claimed_at=%d min_roster=%d",
        st, g_hoConfigured ? 1 : 0, g_hoMatchId, g_hoId, g_hoDeadline ? g_hoDeadline - now : -1, g_hoOfferNum,
        g_hoFrom, g_hoClaimedAt, get_pcvar_num(g_cvarHoMinRoster));
    for (new i = 0; i < g_hoOfferNum; i++) {
        console_print(id, "[KTP] handoff offer=%d label='%s' addr=%s", i, g_hoOfferLabel[i], g_hoOfferAddr[i]);
    }
    return PLUGIN_HANDLED;
}

#if defined KTP_TEST_MODE
stock bool:handoff_test_read(id, const what[]) {
    new name[64], dir[128], path[192];
    read_argv(1, name, charsmax(name));
    if (!name[0] || contain(name, "..") != -1 || contain(name, "/") != -1) {
        console_print(id, "KTP_TEST_HANDOFF_%s: ERROR bad_name", what);
        return false;
    }
    get_datadir(dir, charsmax(dir));
    formatex(path, charsmax(path), "%s/%s", dir, name);
    if (resv_read_file(path) < 0) {
        console_print(id, "KTP_TEST_HANDOFF_%s: ERROR unreadable path=%s", what, path);
        return false;
    }
    copy(g_hoBody, charsmax(g_hoBody), g_resvBody);
    g_hoTestNoNet = true;
    return true;
}

public cmd_test_handoff_offer(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    if (!handoff_test_read(id, "OFFER")) return PLUGIN_HANDLED;
    if (g_hoState == HO_NONE && g_secondHalfPending) {
        new b = -1, blocks[RESV_MAX_BLOCKS];
        if (resv_active_blocks(resv_now(), blocks, sizeof(blocks))) b = blocks[0];
        handoff_begin(b, "test");
    }
    handoff_on_post_reply(200, false);
    console_print(id, "KTP_TEST_HANDOFF_OFFER: state=%d offers=%d id=%s", g_hoState, g_hoOfferNum, g_hoId);
    return PLUGIN_HANDLED;
}

public cmd_test_handoff_status(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    if (!handoff_test_read(id, "STATUS")) return PLUGIN_HANDLED;
    handoff_on_status_reply(200, false);
    console_print(id, "KTP_TEST_HANDOFF_STATUS: state=%d h2_pending=%d", g_hoState, g_secondHalfPending ? 1 : 0);
    return PLUGIN_HANDLED;
}

public cmd_test_handoff_load(id) {
    if (!(get_user_flags(id) & ADMIN_RCON)) return PLUGIN_HANDLED;
    if (!handoff_test_read(id, "LOAD")) return PLUGIN_HANDLED;
    handoff_on_claim_reply(200, 0, false, "", true);
    console_print(id, "KTP_TEST_HANDOFF_LOAD: state=%d", g_hoState);
    return PLUGIN_HANDLED;
}
#endif
