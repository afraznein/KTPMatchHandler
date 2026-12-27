// KTPMatchHandler public forwards.
// Include this in a consumer plugin so its public handlers are checked against
// the signatures KTPMatchHandler registers with CreateMultiForward. The
// MatchType tag is the consumer's own enum; the values are KTPMatchHandler's
// MATCH_TYPE_* (0 competitive, 1 scrim, 2 12man, 3 draft, 4 ktpOT, 5 draftOT).

#if defined _ktp_matchhandler_included
    #endinput
#endif
#define _ktp_matchhandler_included

// half: 1 = first, 2 = second, 101+ = overtime round.
forward ktp_match_start(const matchId[], const map[], MatchType:matchType, half);

// Side-to-team map, delivered before the matching ktp_match_start. matchType is a string here.
forward ktp_match_side_map(const matchId[], const map[], const matchType[], half, alliesSlot, axisSlot);

// A period that ends without ending the match, before the changelevel: the first
// half (half 1) and each OT round that ends still tied (101+). Scores are that
// period's own, in team order. A tied regulation ends with ktp_match_end instead.
forward ktp_half_end(const matchId[], const map[], MatchType:matchType, half, team1Score, team2Score);

// A match that finished (regulation or OT). Stats consumers treat it as a result.
forward ktp_match_end(const matchId[], const map[], MatchType:matchType, team1Score, team2Score);

// A match closed with no result: a second-half .cancel ("secondhalf_cancel"),
// a .forcereset ("forcereset"), a pending second half dropped by a map change
// or left with no players when its map ran out ("abandoned", "abandoned_pending"), a regulation half cut off by a map change
// ("abandoned_regulation"), an OT round cut off by a map change
// or left with no players before it started ("abandoned_ot"), a 2nd half finished across a map change whose score
// cannot be verified ("score_unverified"), or a pickup's 2nd half that had to leave a reserved server: claimed by
// another one, where the same match id goes on ("relocated"), not claimed by any ("relocation_failed"), or moved here
// and then blocked by a reservation ("relocation_blocked") or not started in time ("relocation_abandoned"). None of these fires ktp_match_end, so a
// consumer that only scores results can ignore this one.
forward ktp_match_aborted(const matchId[], const map[], MatchType:matchType, const reason[]);
