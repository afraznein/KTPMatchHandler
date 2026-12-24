"""Runs the plugin's own go-live roster render against live-sessions replies.

The render walks a fixed buffer with loops the small Pawn interpreter here does not
cover, so its functions are read out of the .sma, respelled as C++ and compiled against
stand-in natives. A cell is a wchar_t, so buffers keep the size the plugin declares and
AddressSanitizer sees any overrun. Skipped without a compiler, except in CI.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess

import pytest

from .conftest import REPO_ROOT

SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")
FUNCTIONS = (
    "ac_roster_object_end", "ac_roster_parse_ttl", "ac_roster_not_current_reason",
    "ac_roster_announce_unavailable", "ac_roster_announce_names", "ac_roster_print_line",
    "ac_roster_tell_admins", "ac_roster_render",
)
DEFINES = r"^#define[ \t]+((?:AC_ROSTER|AC_LIVE|AC_ROW|AC_SLOT|AC_SEEN)_\w+|MAX_PLAYERS)[ \t]+(.+)$"
SEEN_LABEL = "AC live, game not seen yet (admins only):"
NONE_LABEL = "No live AC session (admins only):"

PRELUDE = r"""
#include <cstdarg>
#include <cstdio>
#include <cwchar>
#include <iostream>
#include <iterator>
#include <sstream>
#include <string>
typedef wchar_t cell;
#define EOS 0
#define ADMIN_RCON 1
#define print_chat 3
#define charsmax(a) ((int)(sizeof(a) / sizeof((a)[0])) - 1)
struct Player { bool connected = false, admin = false, bot = false, hltv = false; std::wstring authid, name; } players_[64];
static int put(cell* out, int max, const std::wstring& s) {
    int n = 0;
    for (; n < max && n < (int)s.size(); n++) out[n] = s[n];
    out[n] = 0;
    return n;
}
static std::wstring fmtv(const cell* f, va_list ap) {
    static cell big[8192];
    vswprintf(big, 8192, f, ap);
    return big;
}
static void emit(const char* kind, const std::wstring& s) {
    printf("%s ", kind);
    for (cell c : s) putchar((char)c);
    putchar('\n');
}
#define VA(f) va_list ap; va_start(ap, f); std::wstring s = fmtv(f, ap); va_end(ap)
static void log_ktp(const cell* f, ...) { VA(f); emit("LOG", s); }
static void announce_all(const cell* f, ...) { VA(f); emit("ALL", s); }
static void client_print(int id, int, const cell* f, ...) { VA(f); emit(("TO" + std::to_string(id)).c_str(), s); }
static int formatex(cell& out, int max, const cell* f, ...) { VA(f); return put(&out, max, s); }
static int contain(const cell* a, const cell* b) { const cell* p = wcsstr(a, b); return p ? (int)(p - a) : -1; }
static int contain(const cell& a, const cell* b) { return contain(&a, b); }
static int strlen(const cell* a) { return (int)wcslen(a); }
static bool equal(const cell* a, const cell* b) { return !wcscmp(a, b); }
static int copy(cell* o, int max, const cell* s) { return put(o, max, s); }
static bool isdigit(cell c) { return c >= L'0' && c <= L'9'; }
static int str_to_num(const cell* s) { return (int)wcstol(s, nullptr, 10); }
static bool is_user_connected(int id) { return players_[id].connected; }
static int get_user_authid(int id, cell* o, int max) { return put(o, max, players_[id].authid); }
static int get_user_name(int id, cell* o, int max) { return put(o, max, players_[id].name); }
static int get_user_flags(int id) { return players_[id].admin ? ADMIN_RCON : 0; }
static int min(int a, int b) { return a < b ? a : b; }
static void get_players(cell* o, cell& n, const cell* flags) {
    n = 0;
    for (int i = 1; i < 64; i++) {
        const Player& p = players_[i];
        if (!p.connected || (p.bot && wcschr(flags, L'c')) || (p.hltv && wcschr(flags, L'h'))) continue;
        o[n++] = i;
    }
}
static bool g_matchLive = true;
static cell g_matchId[64] = L"m1", g_acRosterMatchId[64] = L"m1";
"""

MAIN = r"""
int main() {
    std::string line;
    std::getline(std::cin, line);
    int count = std::stoi(line);
    for (int i = 0; i < count; i++) {
        std::getline(std::cin, line);
        std::istringstream in(line);
        int slot, admin, asked; std::string sent, now, name, kind;
        in >> slot >> admin >> asked >> sent >> now >> name >> kind;
        players_[slot].connected = now != "-";
        players_[slot].admin = admin;
        players_[slot].bot = kind == "bot";
        players_[slot].hltv = kind == "hltv";
        players_[slot].authid = std::wstring(now.begin(), now.end());
        players_[slot].name = std::wstring(name.begin(), name.end());
        if (!asked) continue;
        put(g_acLiveIds[g_acLiveNum], charsmax(g_acLiveIds[0]), std::wstring(sent.begin(), sent.end()));
        g_acLiveSlots[g_acLiveNum++] = slot;
    }
    std::string body((std::istreambuf_iterator<char>(std::cin)), {});
    int bytes = put(g_acRosterBody, charsmax(g_acRosterBody), std::wstring(body.begin(), body.end()));
    ac_roster_render(200, bytes);
}
"""


def _body(name: str, source: str) -> tuple[str, str]:
    m = re.search(rf"^stock (?:bool:)?{name}\((.*?)\) \{{\n(.*?)^\}}", source, re.M | re.S)
    assert m, f"{name} not found"
    return m.group(1), m.group(2)


def _respell(code: str) -> str:
    """Pawn to C++, for the subset these functions use."""
    code = re.sub(r"(?m)//.*$", "", code)
    strings: list[str] = []

    def stash(m: re.Match) -> str:
        text = m.group(1).replace('^"', '\\"').replace("%s", "%ls")
        strings.append(f'L"{text}"')
        return f"@{len(strings) - 1}@"

    code = code.replace("'\\'", "92").replace("'\"'", "34")
    code = re.sub(r'"((?:\^"|[^"\n])*)"', stash, code)
    code = code.replace("bool:", "")
    code = re.sub(r"\bnew ", "cell ", code)
    code = re.sub(r"\breturn;", "return 0;", code)
    return re.sub(r"@(\d+)@", lambda m: strings[int(m.group(1))], code)


def _to_cpp(source: str) -> str:
    heads, bodies = [], []
    for name in FUNCTIONS:
        params, body = _body(name, source)
        args = ", ".join(
            ("const " if "const " in p else "") + "cell " + p.replace("const ", "").strip()
            for p in filter(None, params.split(","))
        )
        heads.append(f"static cell {name}({args});")
        bodies.append(f"static cell {name}({args}) {{\n{_respell(body)}\nreturn 0;\n}}")
    defines = [f"#define {k} {_respell(v)}" for k, v in re.findall(DEFINES, source, re.M)]
    storage = [
        "static cell g_acLiveIds[AC_LIVE_MAX_IDS][AC_LIVE_ID_SIZE], g_acLiveSlots[AC_LIVE_MAX_IDS];",
        "static cell g_acLiveNum, g_acLiveUnsendable, g_acRosterBody[AC_ROSTER_BODY_SIZE];",
    ]
    return "\n".join([PRELUDE, *defines, *storage, *heads, *bodies, MAIN])


def build(source: str, where) -> str:
    compiler = shutil.which("g++")
    if not compiler:
        assert not os.environ.get("CI"), "CI must run these, not skip them"
        pytest.skip("no g++ on this machine")
    cpp, exe = where / "render.cpp", where / "render"
    cpp.write_text(_to_cpp(source), encoding="utf-8")
    done = subprocess.run(
        [compiler, "-std=c++17", "-w", "-g", "-fsanitize=address,undefined",
         "-fno-sanitize-recover=all", str(cpp), "-o", str(exe)],
        capture_output=True, text=True,
    )
    assert done.returncode == 0, done.stderr[:4000]
    return str(exe)


@pytest.fixture(scope="module")
def render(tmp_path_factory):
    return build(SOURCE, tmp_path_factory.mktemp("render"))


MISSING = object()


def row(sid: str, seen=MISSING, active=True, blind=False, age=5) -> dict:
    """One reply row, in the order and spelling the API writes it."""
    out = {"steamId": sid, "active": active, "lastSeenSecondsAgo": age,
           "endedGracefully": False, "captureBlind": blind}
    if seen is not MISSING:
        out["gameSeen"] = seen
    return out


def reply(rows) -> str:
    return json.dumps({"ttlSeconds": 90, "sessions": rows}, separators=(",", ":"))


def run(exe: str, players, body: str) -> list[str]:
    """players: (slot, admin, asked, id sent, id in the slot now or '-', name[, 'bot' or 'hltv'])."""
    lines = [str(len(players))] + [" ".join(str(int(f) if isinstance(f, bool) else f) for f in p) for p in players]
    done = subprocess.run([exe], input="\n".join(lines) + "\n" + body, capture_output=True, text=True)
    assert done.returncode == 0, done.stderr[:4000]
    return done.stdout.splitlines()


def sid(n: int) -> str:
    return f"STEAM_0:1:{n:08d}"


ADMIN = (20, True, False, "x", "STEAM_0:0:900", "Admin")


def one(render, **fields) -> tuple[list[str], str]:
    """One player asked about, plus a watching admin. Returns the lines and his log line."""
    out = run(render, [(1, False, True, sid(1), sid(1), "Pat"), ADMIN], reply([row(sid(1), **fields)]))
    return out, next(line for line in out if "AC_ROSTER_PLAYER" in line)


def test_an_explicit_no_tells_admins_and_nobody_else(render) -> None:
    out, log = one(render, seen=False)
    assert [line for line in out if "game not seen" in line] == [f"TO20 [KTP] {SEEN_LABEL} Pat"]
    assert log.endswith("state=live slot=present game_seen=no")
    assert "ALL AC live: Pat" in out, "the public list still counts him as live"


@pytest.mark.parametrize("seen, logged", [(True, "yes"), (None, "unknown"), (MISSING, "unknown"),
                                          ("false", "unknown"), (0, "unknown")])
def test_anything_but_a_literal_false_shows_nothing(render, seen, logged) -> None:
    out, log = one(render, seen=seen)
    assert not [line for line in out if line.startswith("TO")]
    assert log.endswith(f"state=live slot=present game_seen={logged}")


def test_public_chat_is_the_same_whatever_the_value(render) -> None:
    public = {
        tuple(line for line in one(render, seen=seen)[0] if line.startswith("ALL"))
        for seen in (True, False, None, MISSING)
    }
    assert len(public) == 1 and len(next(iter(public))) == 3


def test_a_capture_blind_session_is_listed_too(render) -> None:
    out, log = one(render, seen=False, blind=True)
    assert f"TO20 [KTP] {SEEN_LABEL} Pat" in out
    assert log.endswith("state=capture_blind slot=present game_seen=no")


def test_an_ended_session_is_only_named_as_not_live(render) -> None:
    out, log = one(render, seen=False, active=False)
    assert [line for line in out if line.startswith("TO")] == [f"TO20 [KTP] {NONE_LABEL} Pat"]
    assert log.endswith("state=no_session slot=present game_seen=no")


def test_a_recycled_or_empty_slot_is_never_named(render) -> None:
    players = [(1, False, True, sid(1), sid(77), "Stranger"), (2, False, True, sid(2), "-", "Gone"), ADMIN]
    out = run(render, players, reply([row(sid(1), False), row(sid(2), False)]))
    assert not [line for line in out if line.startswith("TO")]
    assert sum("game_seen=no" in line for line in out) == 2


def test_each_answer_stays_with_its_own_player(render) -> None:
    values = [False, True, None, MISSING, False]
    players = [(i + 1, False, True, sid(i), sid(i), f"P{i}") for i in range(5)] + [ADMIN]
    rows = [row(sid(i), v) for i, v in enumerate(values)]
    # Key order is not promised, and neither is row order.
    rows = [dict(reversed(list(r.items()))) for r in reversed(rows)]
    out = run(render, players, reply(rows))
    assert [line for line in out if "game not seen" in line] == [f"TO20 [KTP] {SEEN_LABEL} P4, P0"]
    logged = dict(re.findall(r"steamid=(\S+) .* game_seen=(\w+)$", "\n".join(out), re.M))
    assert logged == {sid(0): "no", sid(1): "yes", sid(2): "unknown", sid(3): "unknown", sid(4): "no"}


def test_a_bot_or_the_hltv_proxy_is_never_sent_the_admin_lists(render) -> None:
    """Both can carry admin flags, and neither is somebody to tell."""
    players = [(1, False, True, sid(1), sid(1), "Pat"), (2, False, True, sid(2), sid(2), "Sam"), ADMIN,
               (21, True, False, "x", "BOT", "Bot", "bot"), (22, True, False, "x", "HLTV", "Proxy", "hltv")]
    out = run(render, players, reply([row(sid(1), False), row(sid(2), active=False)]))
    assert [line.split()[0] for line in out if line.startswith("TO")] == ["TO20", "TO20"]


def test_only_the_long_label_wraps_early(render, tmp_path) -> None:
    """The same names through a flat wrap for every list: all but the new list must match."""
    label_wrap = "min(AC_ROSTER_WRAP, AC_ROSTER_LABEL_AND_NAMES - strlen(label))"
    assert SOURCE.count(label_wrap) == 1
    flat = build(SOURCE.replace(label_wrap, "132"), tmp_path)
    early = 0
    for width in range(3, 32):
        for blind in (False, True):
            players = [(i + 1, False, True, sid(i), sid(i), f"{i:02d}".ljust(width, "n")) for i in range(32)]
            # The last ones are not live, so both admin lists print too.
            players[0] = (1, True, *players[0][2:])
            body = reply([row(sid(i), False, active=i < 20, blind=blind) for i in range(32)])
            ours, theirs = run(render, players, body), run(flat, players, body)
            assert [x for x in ours if SEEN_LABEL not in x] == [x for x in theirs if SEEN_LABEL not in x]
            early += ours != theirs
    assert early, "no width reached the difference, so the comparison proved nothing"


def test_a_reply_that_breaks_the_contract_says_nothing_about_anyone(render) -> None:
    players = [(1, False, True, sid(1), sid(1), "Pat"), (2, False, True, sid(2), sid(2), "Sam"), ADMIN]
    out = run(render, players, reply([row(sid(1), False)]))
    assert not [line for line in out if line.startswith("TO") or "AC_ROSTER_PLAYER" in line]
    assert any("AC_ROSTER_ECHO_MISMATCH" in line for line in out)


def test_a_full_server_at_the_widest_row_parses_whole(render) -> None:
    ids = [f"STEAM_0:1:{i:033d}" for i in range(32)]
    assert len(ids[0]) == 43
    players = [(i + 1, i == 0, True, s, s, "N" * 29 + f"{i:02d}") for i, s in enumerate(ids)]
    body = reply([row(s, False, active=True, age=2147483647) for s in ids])
    out = run(render, players, body)
    parse = next(line for line in out if "event=AC_ROSTER_PARSE" in line)
    assert f"bytes={len(body)} truncated=no" in parse
    assert "rows=32 echoed=32 on_teams=32 matched=32" in parse
    assert sum("game_seen=no" in line for line in out) == 32
    told = [line.split(" ", 1)[1] for line in out if line.startswith("TO")]
    assert len(told) == 2 and told[-1].endswith("more)"), "the list is capped at two lines"
    assert all(len(line) + 1 <= 190 for line in told)
