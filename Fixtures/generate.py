#!/usr/bin/python3
"""Writes the JSON test cases next to this file from the real functions of the Python engine.

This file is documentation: it needs a copy of the Python engine (its lastest/ package), which is not part of this
repository. Never point it at a live installation. Work on a copy:

    /usr/bin/python3 -B generate.py /path/to/copy-of-engine [output folder]

The output folder defaults to the folder of this file. All data is synthetic, nothing touches the network."""
import base64
import contextlib
import json
import os
import sqlite3
import sys
import tempfile
import urllib.parse
from pathlib import Path
from unittest import mock

if len(sys.argv) < 2:
    sys.exit(__doc__)
sys.path.insert(0, str(Path(sys.argv[1]).resolve()))
OUT = Path(sys.argv[2] if len(sys.argv) > 2 else Path(__file__).parent).resolve()

from lastest import audit, counts, history, ledger, macplays, plays, send, shadow  # noqa: E402

T = 1_800_000_000
CASES = []  # (folder, name, what_it_protects, input, expected)


def case(folder, name, protects, inp, expected):
    CASES.append((folder, name, protects, inp, expected))


# ----------------------------------------------------------------------------------------------------------------
# macplays

A, B, C = "A" * 16, "B" * 16, "C" * 16


def ev(at, state, name="A", pid="auto", ms=200_000, artist="Artist"):
    if pid == "auto":
        pid = name[0].upper() * 16 if name else None
    return {"at": T + at, "state": state, "name": name, "artist": artist, "album": "Album", "total_ms": ms, "pid": pid}


def play(at, *a, **k):
    return ev(at, "Playing", *a, **k)


def pause(at, *a, **k):
    return ev(at, "Paused", *a, **k)


def stop(at, *a, **k):
    return ev(at, "Stopped", *a, **k)


def system(at, what, **k):
    return dict({"at": T + at, "event": what}, **k)


def start(at, last_alive, **k):
    return system(at, "start", last_alive=None if last_alive is None else T + last_alive, **k)


def matches(row, want):
    for k, v in want.items():
        got = row[k]
        if k in ("start", "end", "until", "run"):
            got -= T
        if isinstance(v, float) or (isinstance(v, int) and not isinstance(v, bool)):
            assert abs(got - v) < 0.01, (k, got, v)
        else:
            assert got == v, (k, got, v)


def mp(name, protects, events, now=100_000, want=None):
    """want: per play a few values that the Python tests assert, checked here so a typo cannot slip into a case."""
    rows = macplays.build(events, T + now)
    if want is not None:
        assert len(rows) == len(want), (name, len(rows), len(want))
        for row, w in zip(rows, want):
            try:
                matches(row, w)
            except AssertionError as e:
                raise AssertionError(name, row, e)
    case("macplays", name, protects, {"kind": "build", "now": T + now, "events": events}, {"plays": rows})


DONE = dict(ok=True, finished=True)

mp("empty", "no events give no plays", [], want=[])
mp("system_events_only", "system events and a stop without a track create nothing",
   [start(0, None), system(1, "sleep"), system(2, "wake"), stop(3)], want=[])
mp("single_play", "shape of a play row", [play(0), stop(200)], want=[dict(DONE, start=0, end=200, listened=200)])
mp("album_run", "back to back tracks each finish once", [play(0), play(200, "B"), play(400, "C"), stop(600, "C")],
   want=[DONE, DONE, DONE])
mp("skip_after_5s", "a skipped track does not count", [play(0), play(5, "B"), stop(205, "B")],
   want=[dict(listened=5, ok=False, finished=False), DONE])
mp("skip_after_half", "past half is scrobbled but not finished, so the library count stays unexplained",
   [play(0), play(120, "B")], want=[dict(listened=120, ok=True, finished=False), dict(listened=201)])
mp("ok_at_exactly_half", "threshold is inclusive: exactly half the duration passes", [play(0), stop(100)],
   want=[dict(ok=True, finished=False)])
mp("not_ok_just_under_half", "just under half does not pass", [play(0), stop(99.9)], want=[dict(ok=False)])
for at, fin in ((196.9, False), (197, True), (200.4, True)):
    for label, make in (("next_track", lambda t: play(t, "B")), ("stop", stop), ("pause", pause)):
        if at == 200.4 and label != "stop":
            continue
        rows_want = [dict(finished=fin)] + ([{}] if label == "next_track" else [])
        mp("end_%s_at_%s" % (label, str(at).replace(".", "_")),
           "finished needs all but the last 3 s (stop near the end)", [play(0), make(at)], want=rows_want)
mp("listened_is_capped", "listened time never exceeds duration + 1", [play(0), play(5000, "B")],
   want=[dict(listened=201, ok=True), {}])
mp("short_track_30s", "tracks of 30 s or less never scrobble", [play(0, ms=30_000), play(30, "B")],
   want=[dict(ok=False, finished=True), {}])
mp("track_just_over_30s", "31 s is long enough", [play(0, ms=31_000), stop(31, ms=31_000)], want=[dict(DONE)])
mp("long_track_239s", "a long track needs 4 minutes", [play(0, ms=1_200_000), play(239, "B")],
   want=[dict(ok=False), {}])
mp("long_track_240s", "4-minute rule", [play(0, ms=1_200_000), play(240, "B")],
   want=[dict(ok=True, finished=False), {}])
mp("open_play", "the last track is still open and past half", [play(0), play(200, "B")], now=320,
   want=[dict(open=False), dict(open=True, end=320, listened=120, ok=True, finished=False)])
mp("open_long_past_end", "an open play that ran far past the end is capped", [play(0)], now=5000,
   want=[dict(open=True, listened=201, finished=False, end=201, hold=macplays.RAN_PAST)])
mp("open_now_before_start", "a clock before the start gives zero listened time", [play(0)], now=-5,
   want=[dict(open=True, listened=0, end=0)])
mp("paused_at_end_of_file", "a paused play is not open", [play(0), pause(50)],
   want=[dict(open=False, end=50, listened=50)])
mp("pause_and_resume", "a short pause continues the same play", [play(0), pause(60), play(360), play(500, "B")],
   want=[dict(DONE, start=0, end=500, listened=200), {}])
mp("other_track_while_paused", "moving on while paused does not finish the play",
   [play(0), pause(60), play(300, "B")], want=[dict(end=60, listened=60, ok=False, finished=False), {}])
mp("pause_exactly_30_minutes", "a pause of exactly 30 minutes still continues",
   [play(0), pause(60), play(1860), stop(2000)], want=[dict(listened=200)])
mp("pause_just_over_30_minutes", "a longer pause starts a new play", [play(0), pause(60), play(1861), stop(2001)],
   want=[dict(listened=60), dict(listened=140)])
mp("long_pause_split", "only the last piece of a split run is finished",
   [play(0), pause(120), play(4000), play(4080, "B")],
   want=[dict(listened=120, ok=True, finished=False), dict(start=4000, listened=80, ok=False, finished=True), {}])
mp("long_pause_then_skip", "a skip after a long pause does not finish",
   [play(0), pause(120), play(4000), play(4030, "B")], want=[{}, dict(listened=30, finished=False), {}])
mp("pieces_never_pass", "without a passing piece the library count is the only trace: nothing is finished",
   [play(0), pause(70), play(4000), pause(4070), play(8000), play(8060, "B")],
   want=[dict(ok=False, finished=False)] * 3 + [{}])
mp("long_pause_then_whole_track", "a whole play after a long pause is its own run and scrobbles",
   [play(0), pause(120), play(4000), play(4200, "B")],
   want=[dict(ok=True, run=0), dict(DONE, listened=200, run=4000), {}])
mp("pause_in_last_tenth", "a pause in the last 10% splits; one run scrobbles once",
   [play(0), pause(185), play(300), play(315, "B")],
   want=[dict(ok=True, finished=False), dict(ok=False, finished=True), {}])
mp("pause_in_last_seconds", "a pause in the last 3 s finishes the play exactly once",
   [play(0), pause(198), play(300), play(302, "B")], want=[dict(finished=True), dict(finished=False), {}])
mp("replay_after_stop", "playing again after a finished play is a new play", [play(0), stop(200), play(260), stop(460)],
   want=[DONE, DONE])
mp("repeat_one", "track repeat: each round is its own play", [play(0), play(200), play(400), stop(600)],
   want=[dict(DONE, start=0), dict(DONE, start=200), dict(DONE, start=400)])
mp("duplicate_notifications", "the same notification within 1 s is noise",
   [play(0), play(0.3), play(200, "B"), play(200.9, "B"), stop(400, "B"), stop(400.5, "B")],
   want=[dict(listened=200), dict(start=200, listened=200, finished=True)])
mp("duplicates_with_repeat", "duplicates do not add plays with repeat on",
   [play(0), play(0.2), play(200), play(200.2), stop(400)], want=[dict(listened=200), dict(listened=200)])
mp("seek_playing_mid_track", "a fresh Playing mid-track (seek) continues the play",
   [play(0), play(90), play(200, "B")], want=[dict(listened=200, finished=True), {}])
mp("seek_in_last_tenth", "a fresh Playing past 90% is a new play, only one piece is finished and one ok",
   [play(0), play(190), play(200, "B")],
   want=[dict(finished=False, ok=True), dict(finished=True, ok=False), {}])
mp("quick_pause_toggle", "a quick pause and resume is not a duplicate", [play(0), pause(0.3), play(0.6), stop(200.3)],
   want=[dict(listened=200, finished=True)])
mp("late_stop_of_previous_track", "the previous track's stop arriving within 2 s ends nothing",
   [play(0), play(200, "B"), stop(200.2, "A"), play(400, "C")],
   want=[{}, dict(listened=200, finished=True), {}])
mp("paused_on_another_track", "Paused on another track ends the play",
   [play(0), pause(80, "B"), play(90), stop(290)], want=[dict(listened=80), dict(listened=200)])
mp("stop_without_name", "a stop without a name ends the play", [play(0), stop(80, None)],
   want=[dict(listened=80, open=False)])
mp("playing_without_name", "Playing without a name ends the play and starts none",
   [play(0), play(200, None), play(300, "B")], want=[dict(listened=200, finished=True), {}])
mp("same_title_other_pid", "the persistent id tells copies apart", [play(0, pid=A), play(50, pid=B), stop(250, pid=B)],
   want=[{}, {}])
mp("restart_closes_at_last_alive", "listener restart with gap: dead time is never listened", [play(0), start(5000, 80)],
   want=[dict(end=80, listened=80, ok=False, finished=False, open=False)])
for label, alive in (("null", None), ("older_than_events", -50)):
    mp("restart_last_alive_%s" % label, "without a usable last_alive the previous event time closes the play",
       [play(0), pause(10), play(20), play(60), start(5000, alive)], want=[dict(end=60, listened=50)])
mp("restart_last_alive_in_future", "last_alive is bounded by the start event", [play(0), start(100, 900)],
   want=[dict(end=100, listened=100)])
mp("restart_then_resume", "the restart gap is not counted as listening",
   [play(0), start(60, 40), play(60.1), play(200, "B")], want=[dict(DONE, listened=179.9), {}])
mp("restart_quick_playing", "a Playing right after a restart is news, not a duplicate",
   [play(0), start(0.4, 0.2), play(0.6), stop(200)], want=[dict(listened=199.6, finished=True)])
mp("restart_without_new_playing", "the pieces around a dead listener add up to a natural end",
   [play(0), start(130, 120), play(200, "B")], want=[dict(DONE, end=200, listened=120), {}])
mp("replay_after_partial_end", "a replay after an end seen only in part is a new play",
   [play(0), start(130, 120), stop(200), play(210), stop(410)],
   want=[dict(listened=120, finished=True), dict(listened=200, finished=True)])
for next_at in (170, 900):
    mp("dead_time_does_not_fit_%d" % next_at, "dead time that does not fit the track length is not a finish",
       [play(0), start(130, 120), play(next_at, "B")], want=[dict(finished=False), {}])
mp("restart_while_paused", "a restart while paused changes nothing",
   [play(0), pause(60), start(100, 90), play(110), stop(250)], want=[dict(listened=200, finished=True)])
mp("sleep_and_resume", "sleep mid-play closes the interval; resume continues",
   [play(0), system(80, "sleep"), system(900, "wake"), play(905), play(1025, "B")], want=[dict(DONE, listened=200), {}])
mp("sleep_without_resume", "sleep closes the play where it was", [play(0), system(80, "sleep"), system(900, "wake")],
   want=[dict(end=80, listened=80, ok=False, open=False)])
mp("sleep_never_finishes", "sleep just before the end never finishes a play",
   [play(0), system(199, "sleep"), system(900, "wake"), play(5000, "B")], want=[dict(ok=True, finished=False), {}])
mp("pause_after_sleep", "a pause delivered after sleep does not double count",
   [play(0), system(80, "sleep"), pause(81), system(900, "wake"), play(905), stop(1025)],
   want=[dict(listened=200, finished=True)])
mp("end_capped_when_no_event", "end is capped when the next event is long after the track end",
   [play(0), pause(50), play(100), play(5000, "B")], want=[dict(end=251), {}])
mp("ran_far_past_end_next_track", "a play that passes only through a missed end is on hold",
   [play(0), play(36000, "B")], want=[dict(ok=True, finished=False, hold=macplays.RAN_PAST), {}])
mp("slow_stream_59s_over", "up to 60 s over is a slow stream, not a missed end", [play(0), play(259, "B")],
   want=[dict(finished=True, hold=None), {}])
mp("no_hold_when_passed_before", "no hold when the known part already passes",
   [play(0), pause(150), play(200), play(9000, "B")], want=[dict(DONE, hold=None, end=251), {}])
mp("no_hold_when_passed_before_open", "the same while still open", [play(0), pause(150), play(200)], now=9000,
   want=[dict(DONE, hold=None, end=251)])
mp("restart_in_long_track", "a restart in a one hour track still finishes",
   [play(0, ms=3_600_000), start(600, 595), play(3600, "B")], want=[dict(DONE, listened=595, end=3600, until=3600), {}])
mp("restart_near_end_then_hours", "the end of a play is not moved to hours later", [play(0), start(900, 198),
                                                                                    play(5000, "B")],
   want=[dict(finished=True), {}])
SLEPT = [play(0, ms=400_000), system(250, "sleep"), system(2600, "wake")]
mp("slept_then_next_track", "until is late when the end was not seen after sleep", SLEPT + [play(2750, "B")],
   want=[dict(end=250, until=2750, finished=False), {}])
mp("slept_still_open", "while asleep flag is set, until is now", SLEPT, now=2700, want=[dict(until=2700)])
mp("slept_long_pause_new_piece", "a pause after a long sleep starts a new piece",
   SLEPT + [play(2610, ms=400_000), pause(2640, ms=400_000)], want=[{}, dict(end=2640, until=2640)])
mp("sleep_resume_then_pause", "until is reset by a resume",
   [play(0), system(80, "sleep"), system(900, "wake"), play(905), pause(950)], want=[dict(end=950, until=950)])
mp("damaged_event", "a lost event ends what is known", [play(0), dict(at=T, event="damaged"), play(205, "B")],
   want=[dict(listened=0, ok=False, finished=False, until=205), {}])
K = dict(ms=3_600_000)
mp("run_later_pieces_do_not_scrobble", "one run-through is one scrobble, even cut into three pieces",
   [play(0, **K), pause(1200, **K), play(4000, **K), pause(5200, **K), play(9000, **K), play(10200, "B")],
   want=[dict(ok=True, finished=False, run=0), dict(ok=False, finished=False, run=0),
         dict(ok=False, finished=True, run=0), {}])
mp("run_later_piece_scrobbles", "a later piece scrobbles when the earlier one did not pass",
   [play(0), pause(50), play(4000), play(4150, "B")],
   want=[dict(ok=False, finished=False, run=0), dict(DONE, run=0), {}])
mp("run_repeat_after_resumed_piece", "repeat right after a resumed piece is a new run",
   [play(0), pause(145), play(4000), play(4055), stop(4255)],
   want=[dict(ok=True, finished=False), dict(ok=False, finished=True), dict(DONE)])
mp("run_missed_end_of_resumed_piece", "a missed end on a second piece is not held and not ok",
   [play(0), pause(147), play(4000), play(4900, "B")],
   want=[{}, dict(ok=False, finished=True, hold=None, run=0, until=4900), {}])
mp("run_tail_after_last_second_pause", "the tail after a pause in the last seconds belongs to the finished run",
   [play(0), pause(199), play(4000), stop(4001)],
   want=[dict(ok=True, finished=True, run=0), dict(ok=False, finished=False, run=0)])
mp("run_sleep_while_listener_dead", "sleep while the listener was dead is not listening",
   [play(0, **K), start(440, 433), system(1400, "sleep"), system(1700, "wake"), pause(2815, **K), play(5200, **K),
    stop(6100, **K)], want=[dict(ok=True, run=0), dict(ok=False, run=0)])
mp("run_without_duration", "without a duration nothing is ok",
   [play(0, ms=None), pause(120, ms=None), play(4000, ms=None), stop(4200, ms=None)],
   want=[dict(ok=False), dict(ok=False)])
k = dict(pid=None)
mp("stream_without_pid", "without ids the normalised title and artist identify the track (accents, case)",
   [play(0, "Séance", **k), pause(50, "Séance", **k), play(70, "seance", **k), play(220, "Next", **k)],
   want=[dict(DONE, listened=200, pid=None), {}])
mp("pid_missing_on_one_side", "a missing id falls back to the name and is learned later",
   [play(0, pid=None), pause(50), play(60), stop(210)], want=[dict(listened=200, pid=A)])
for label, ms in (("null", None), ("zero", 0)):
    mp("missing_duration_%s" % label, "missing duration: never ok, never finished, never capped",
       [play(0, ms=ms), stop(5000, ms=ms)], want=[dict(dur=None, listened=5000, ok=False, finished=False)])
mp("duration_arrives_later", "a duration from a later event is used", [play(0, ms=None), play(0.5), stop(200)],
   want=[dict(DONE, dur=200)])
e = play(0)
e["artist"] = e["album"] = None
mp("null_artist_album", "null artist and album become empty strings", [e], want=[dict(artist="", album="")])


def mp_read(name, protects, data):
    with tempfile.NamedTemporaryFile(suffix=".jsonl", delete=False) as f:
        f.write(data)
    out = macplays.read(f.name)
    os.unlink(f.name)
    case("macplays", name, protects, {"kind": "read", "content_base64": base64.b64encode(data).decode()},
         {"events": out})


mp_read("read_good_file", "one JSON object per line; U+2028 inside a string does not split a line",
        "".join(json.dumps(x, ensure_ascii=False) + "\n" for x in (start(0, None), play(1, "Séance\u2028x"))).encode())
mp_read("read_damaged_last_line", "a half written last line is skipped",
        b'{"at": 1, "event": "wake"}\n{"at": 2, "name": "\xc3')
mp_read("read_damaged_middle_line", "a damaged line in the middle becomes a lost event at the previous time",
        b'{"at": 1, "event": "wake"}\n{"at": 2, "na\n{"at": 3, "event": "wake"}\n')
mp_read("read_damaged_first_line", "a damaged first line gets time 0", b'x\n{"at": 3, "event": "wake"}\n')
mp_read("read_start_glued_to_broken_line", "a start line glued to a broken line is kept",
        b'{"album":"Di{"at":5.0,"event":"start","last_alive":4.0}\n{"at":6.0,"event":"wake"}\n')


def mp_periods(name, protects, events, alive):
    case("macplays", name, protects, {"kind": "periods", "events": events, "alive": alive},
         {"periods": shadow.periods(events, alive), "gaps": shadow.gaps(events)})


mp_periods("periods_one_run", "heartbeat extends the running period", [start(0, None), play(10), stop(200)], T + 900)
mp_periods("periods_restart_is_gap", "time between last_alive and the next start is a blind spot",
           [start(0, None), play(10), start(1200, 600), play(1300)], T + 5000)
mp_periods("periods_mac_off_is_not_gap", "time before boot is not blind, the Mac was off",
           [start(0, None), dict(start(7000, 600), boot=T + 6900)], T + 7100)
mp_periods("periods_boot_before_gap", "a boot older than the gap does not widen it",
           [start(0, None), dict(start(1200, 600), boot=T - 500)], None)
mp_periods("periods_damaged", "a damaged line is a gap until the next readable event",
           [start(0, None), stop(100), dict(at=T + 100, event="damaged"), dict(at=T + 100, event="damaged"),
            play(300)], T + 400)

# ----------------------------------------------------------------------------------------------------------------
# counts

PREV, SNAP = T, T + 6 * 3600
NOW = SNAP + 60
DUR = 200.0


def change(before=3, after=4, played=PREV + 10000, **kw):
    c = dict(pid=A, snap_at=SNAP, prev_snap_at=PREV, name="Song", artist="Band", album="LP", dur=DUR, cloud="matched",
             count_before=before, count_after=after, played=played)
    c.update(kw)
    return c


def mac(end, finished=True, pid=A, title="Song", artist="Band", ok=True, listened=DUR, **kw):
    return dict(start=end - listened, end=end, title=title, artist=artist, album="LP", dur=DUR, listened=listened,
                pid=pid, ok=ok, finished=finished, open=False, key=[plays.norm(title), plays.norm(artist)], **kw)


def spent_list(spent):
    return [{"start": s, "pid": p} for s, p in sorted(spent.items())]


def derive_once(changes, macs, now, spent, since):
    spent = dict(spent)
    macs = [dict(m, key=tuple(m["key"])) for m in macs]
    out = counts.derive(changes, macs, now, spent, since)
    return out, spent


def cd(name, protects, changes, macs=(), now=NOW, spent=(), since=0, late=None, check=None):
    changes = changes if isinstance(changes, list) else [changes]
    before = {s["start"]: s["pid"] for s in spent}
    out, after = derive_once(changes, list(macs), now, before, since)
    if check:
        assert check(out), (name, out)
    expected = {"plays": out, "spent_after": spent_list(after), "total_guard": counts.total_guard(out)}
    inp = {"kind": "derive", "now": now, "since": since, "spent": list(spent), "changes": changes,
           "mac_plays": list(macs)}
    if late is not None:
        inp["late_pids"] = late
        expected["late_guard"] = counts.late_guard(out, set(late))
    case("counts", name, protects, inp, expected)


def st(*want):
    return lambda out: [p["status"] for p in out] == list(want)


def count(n):
    return lambda out: len(out) == n


cd("single_play", "one rise is one play, started one duration before the library date", change(), check=st("would_send"))
cd("no_changes", "nothing in, nothing out", [], check=count(0))
cd("mac_play_subtracted", "a count caused by this Mac is not scrobbled again", change(), [mac(PREV + 10000)],
   check=count(0))
cd("two_mac_plays_subtracted", "both rises are Mac plays", change(3, 5), [mac(PREV + 10000), mac(PREV + 5000)],
   check=count(0))
cd("more_mac_plays_than_rise", "surplus Mac plays are ignored", change(), [mac(PREV + 10000), mac(PREV + 5000)],
   check=count(0))
for label, end, n in (("before_prev_minus_slack", PREV - 120, 1), ("inside_prev_slack", PREV - 119, 0),
                      ("at_snapshot", SNAP, 0), ("after_snapshot", SNAP + 60, 1)):
    cd("window_" + label, "which Mac play ends belong to this snapshot (120 s slack)", change(), [mac(end)],
       check=count(n))
cd("mac_play_after_snapshot_proven_by_date", "a slowly read snapshot: the library date proves the play is in it",
   change(played=SNAP + 60), [mac(SNAP + 60)], check=count(0))
cd("pid_decides", "a matching id subtracts even with another title", change(),
   [mac(PREV + 5000, title="Other", artist="Else")], check=count(0))
cd("name_match_without_pid", "a stream without id matches on normalised title and artist", change(),
   [mac(PREV + 5000, pid=None, title="SONG!", artist="band")], check=count(0))
cd("name_match_unknown_pid", "a Mac play with an id nobody knows still counts by name", change(),
   [mac(PREV + 5000, pid=C)], check=count(0))
cd("name_mismatch_artist", "another artist does not match", change(), [mac(PREV + 5000, pid=None, artist="Else")],
   check=count(1))
cd("name_mismatch_title", "another title and id do not match", change(), [mac(PREV + 5000, pid=C, title="Other")],
   check=count(1))
cd("other_copy_owns_its_mac_play", "a Mac play belongs to the copy whose count rose",
   [change(), change(pid=B, played=PREV + 5000)], [mac(PREV + 5000, pid=B)],
   check=lambda o: [p["pid"] for p in o] == [A])
cd("mixed_phone_last", "one Mac play, the later phone play gets the exact date", change(3, 5), [mac(PREV + 5000)],
   check=lambda o: [(p["ts"], p["exact"]) for p in o] == [(PREV + 9800, True)])
cd("mixed_mac_last", "the Mac play holds the date, the phone play is estimated before it", change(3, 5),
   [mac(PREV + 10050)], check=lambda o: [(p["ts"], p["exact"]) for p in o] == [(PREV + 10050 - 200 - 201, False)])
cd("mac_end_121s_from_date", "121 s from the date is not the dated play", change(3, 5), [mac(PREV + 10000 - 121)],
   check=lambda o: o[0]["exact"])
cd("unfinished_mac_play_not_subtracted", "a Mac play that did not finish did not raise the count", change(),
   [mac(PREV + 5000, finished=False, listened=150)], check=st("would_send"))
cd("early_end_at_library_date", "an early end right at the library date is that play", change(),
   [mac(PREV + 10001, finished=False, listened=DUR - 8)], check=count(0))
cd("early_end_30s_from_date", "but not when it is 30 s off", change(),
   [mac(PREV + 10030, finished=False, listened=DUR - 8)], check=count(1))
cd("early_end_not_ok", "an early end the Mac does not scrobble is not subtracted", change(),
   [mac(PREV + 10001, finished=False, listened=DUR - 8, ok=False)], check=count(1))
cd("early_end_on_hold", "an early end that is on hold is not subtracted", change(),
   [mac(PREV + 10001, finished=False, listened=DUR - 8, hold="missed end")], check=count(1))
cd("repeat_three", "three rises: the dated one is exact, earlier ones one duration apart", change(3, 6),
   check=lambda o: [p["ts"] for p in o] == [PREV + 9398, PREV + 9599, PREV + 9800])
cd("repeats_avoid_mac_plays", "estimated times never overlap a Mac play, finished or not", change(3, 7),
   [mac(PREV + 9700), mac(PREV + 9400, finished=False, listened=120)], check=count(3))
cd("repeats_stay_after_previous_snapshot", "plays that do not fit are packed from the previous snapshot on",
   change(3, 7, played=PREV + 500), check=lambda o: min(p["ts"] for p in o) >= PREV and len(o) == 4)
cd("before_snapshot_unavoidable", "the dated play itself began before the snapshot",
   change(3, 5, played=PREV + 100), check=lambda o: [p["ts"] for p in o] == [PREV - 301, PREV - 100])
cd("before_snapshot_gap_full", "a Mac play fills the whole gap", change(3, 5, played=PREV + 210), [mac(PREV + 210)],
   check=lambda o: o[0]["ts"] < PREV)
for d in (199.4, 200.6, 31.01):
    m = mac(PREV + 9000.7)
    cd("fractional_duration_%s" % str(d).replace(".", "_"), "fractional durations never overlap Mac plays",
       change(3, 8, dur=d, played=m["end"] + .3), [m], check=count(4))
cd("new_track_three", "new track with an old count: only the dated play goes out", change(None, 3),
   check=st("held", "held", "would_send"))
cd("new_track_one", "new track with one recent play", change(None, 1), check=st("would_send"))
cd("new_track_old_date", "new track last played before the snapshot: all held", change(None, 2, played=PREV - 9999),
   check=st("held", "held"))
cd("new_track_date_at_previous_snapshot", "for a new track the date must be after the previous snapshot, no slack",
   change(None, 1, played=PREV), check=st("held"))
cd("new_track_no_date", "new track without a date", change(None, 2, played=None), check=st("held", "held"))
cd("new_track_last_play_was_mac", "nothing left after the Mac play", change(None, 1), [mac(PREV + 10000)],
   check=count(0))
cd("new_track_mac_last_and_more", "the rest of a new track count stays held", change(None, 3), [mac(PREV + 10000)],
   check=st("held", "held"))
cd("new_track_big_count", "more than 5 per track wins over the new track reason", change(None, 40), check=count(40))
cd("five_per_track", "5 plays of one track in a snapshot pass", change(3, 8), check=st(*["would_send"] * 5))
cd("six_per_track", "more than 5 per track: all held", change(3, 9), check=st(*["held"] * 6))
cd("six_rise_one_on_mac", "the limit counts plays left after subtracting the Mac", change(3, 9), [mac(PREV + 100)],
   check=st(*["would_send"] * 5))
for label, played, status in (("at_prev_minus_slack", PREV - 120, "held"), ("long_ago", PREV - 90000, "held"),
                              ("missing", None, "held"), ("inside_slack", PREV - 119, "would_send")):
    cd("no_new_date_" + label, "count rose without a new play date (no moved flag)", change(played=played),
       check=st(status))
cd("moved_true_old_date", "the date moved, so an old date is a late sync and passes",
   change(played=PREV - 36000, moved=True), check=st("would_send"))
cd("moved_false_recent_date", "with a moved flag an unmoved date is stale even when recent", change(moved=False),
   check=st("held"))
cd("age_exactly_13_days", "13 days old is still sent", change(), now=PREV + 9800 + 13 * 86400, check=st("would_send"))
cd("age_over_13_days", "older than 13 days is held", change(), now=PREV + 9800 + 13 * 86400 + 1, check=st("held"))
for label, d, n in (("null", None, 0), ("zero", 0, 0), ("30", 30, 0), ("30_5", 30.5, 1)):
    cd("duration_" + label, "tracks of 30 s or less, or without duration, are skipped", change(dur=d), check=count(n))
cd("count_before_zero", "a count that goes from 0 to 1 is not a new track", change(0, 1), check=st("would_send"))
cd("two_copies_same_moment", "the same song counted twice at one moment: one held", [change(), change(pid=B)],
   check=lambda o: sorted(p["status"] for p in o) == ["held", "would_send"])


def batch(n, snap=SNAP):
    return [change(pid="%016X" % i, name="Song %d" % i, snap_at=snap) for i in range(n)]


cd("total_guard_150", "150 plays in one snapshot are allowed", batch(150), check=count(150))
cd("total_guard_151", "more than 150 plays in one snapshot: the caller holds the whole snapshot", batch(151),
   check=lambda o: "151" in counts.total_guard(o))
cd("late_guard_51", "more than 50 tracks with a date from before the previous snapshot", batch(51),
   late=["%016X" % i for i in range(51)])
cd("late_guard_50", "50 late tracks are allowed", batch(51), late=["%016X" % i for i in range(50)])


def cds(name, protects, steps):
    """Several derive calls that share the spent map."""
    spent, outs = {}, []
    for s in steps:
        out, spent = derive_once(s["changes"], s["mac_plays"], s["now"], spent, s.get("since", 0))
        outs.append({"plays": out, "spent_after": spent_list(spent)})
    case("counts", name, protects, {"kind": "derive_sequence", "steps": steps}, {"steps": outs})


m = mac(PREV - 2400)
late_count = dict(changes=[change(played=PREV - 2400, moved=True)], mac_plays=[m], now=NOW, since=0)
cds("spent_count_arrives_later", "a Mac play is subtracted once, in whichever snapshot its count arrives",
    [late_count, late_count])
cds("spent_since_start", "Mac plays from before counting began are not subtracted", [dict(late_count, since=PREV)])
m = mac(SNAP + 60)
cds("spent_play_around_snapshot", "a play just after the snapshot is left for the next one",
    [dict(changes=[change()], mac_plays=[m], now=NOW, since=0),
     dict(changes=[change(4, 5, played=SNAP + 60, prev_snap_at=SNAP, snap_at=SNAP + 3600)], mac_plays=[m],
          now=NOW + 3600, since=0)])


# library snapshot diff (audit.snapshot)

def tr(pid, name="Song", artist="Band", album="LP", dur=200.5, count=3, played=1000, cloud="matched"):
    return dict(pid=pid, name=name, artist=artist, album=album, dur=dur, count=count, played=played, cloud=cloud)


def cs(name, protects, steps):
    db = sqlite3.connect(":memory:")
    outs = []
    for s in steps:
        tracks = s.get("tracks", [])
        data = {f: [t[f] for t in tracks] for f in audit.FIELDS}
        data["same"] = s.get("same", True)
        r = mock.Mock(returncode=1 if s.get("error") else 0, stdout=json.dumps(data), stderr=s.get("error") or "")
        with mock.patch.object(audit, "music_running", return_value=s.get("music_running", True)), \
                mock.patch.object(audit.subprocess, "run", return_value=r), \
                mock.patch.object(audit.time, "time", return_value=s["at"]):
            res = audit.snapshot(db)
        rows = db.execute("SELECT * FROM count_change WHERE snap_at=? ORDER BY pid", (s["at"],))
        cols = [d[0] for d in rows.description]
        outs.append({"result": res, "count_changes": [dict(zip(cols, x)) for x in rows],
                     "moved_pids": [x[0] for x in db.execute("SELECT pid FROM lib_change WHERE seen_at=? ORDER BY pid",
                                                             (s["at"],))]})
    case("counts", name, protects, {"kind": "snapshot_diff", "steps": steps}, {"steps": outs})


H = 3600
cs("snapshot_baseline", "the first snapshot only records, it reports no plays",
   [dict(at=T, tracks=[tr("A"), tr("B", "Two", count=0, played=None)])])
cs("snapshot_count_rose", "a rise and a new date give a count change",
   [dict(at=T, tracks=[tr("A")]), dict(at=T + H, tracks=[tr("A", count=5, played=T + 100)])])
cs("snapshot_new_track", "a new track has count_before null; a never played one is not reported",
   [dict(at=T, tracks=[tr("A")]),
    dict(at=T + H, tracks=[tr("A"), tr("C", "New", count=2, played=5500), tr("D", "Never", count=0, played=None)])])
cs("snapshot_count_down_and_back", "a count that drops or a track that returns is not a rise",
   [dict(at=T, tracks=[tr("A"), tr("B", "Two")]), dict(at=T + H, tracks=[tr("A", count=2), tr("B", "Two")]),
    dict(at=T + 2 * H, tracks=[tr("B", "Two")]), dict(at=T + 3 * H, tracks=[tr("A", count=2), tr("B", "Two")])])
cs("snapshot_date_moves_by_1s", "a date that moves 1 s or less is not moved",
   [dict(at=T, tracks=[tr("A")]), dict(at=T + H, tracks=[tr("A", count=4, played=1001)]),
    dict(at=T + 2 * H, tracks=[tr("A", count=5, played=1002.5)])])
cs("snapshot_min_gap", "at most one snapshot per hour",
   [dict(at=T, tracks=[tr("A")]), dict(at=T + H - 1, tracks=[tr("A", count=4)]),
    dict(at=T + H, tracks=[tr("A", count=4)])])
cs("snapshot_inconsistent_read", "a library that changed during the read is an error and changes nothing",
   [dict(at=T, tracks=[tr("A")]), dict(at=T + H, tracks=[tr("A", count=9, played=2000)], same=False),
    dict(at=T + 2 * H, tracks=[tr("A", count=4, played=2000)])])
cs("snapshot_music_closed", "Music closed: skipped, nothing recorded",
   [dict(at=T, tracks=[tr("A")]), dict(at=T + H, music_running=False),
    dict(at=T + 2 * H, tracks=[tr("A", count=4, played=2000)])])


# the whole pass over a snapshot: listener, subtraction and the guards (shadow.add_mac + shadow.add_counts)

T0 = T
P0, S0 = T0 + 3600, T0 + 7200
PNOW = T0 + 6 * 3600


def pid(n):
    return "%016X" % n


def track(at, state, n, name=None, ms=200_000):
    return {"at": at, "state": state, "name": name or "Song %d" % n, "artist": "Band", "album": "Disc",
            "total_ms": ms, "pid": pid(n)}


def played_(at, n, seconds=200):
    return [track(at, "Playing", n), track(at + seconds, "Stopped", n)]


def boot(at, last=None, **kw):
    return dict({"at": at, "event": "start", "last_alive": last}, **kw)


def chg(n, before, after, date, prev=P0, snap=S0, dur=200, moved=True, name=None):
    return dict(pid=pid(n), snap_at=snap, prev_snap_at=prev, name=name or "Song %d" % n, artist="Band", album="Disc",
                dur=dur, count_before=before, count_after=after, played=date, moved=moved)


def rows_of(db, order="source,ts,title,pid"):
    cur = db.execute("SELECT source,ts,title,artist,album,dur,pid,exact,status,reason FROM scrobbles ORDER BY " + order)
    cols = [d[0] for d in cur.description]
    return [dict(zip(cols, r)) for r in cur]


def pipeline(name, protects, events, changes, alive=PNOW, now=PNOW, snapshots=(P0, S0), lastfm=(), begin=None,
             check=None, existing=()):
    db = sqlite3.connect(":memory:")
    shadow.ensure_schema(db)
    db.executescript(history.SCHEMA)
    for at in snapshots:
        db.execute("INSERT INTO lib_snap VALUES(?,1,0,NULL)", (at,))
    for c in changes:
        db.execute("INSERT INTO count_change VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                   (c["pid"], c["snap_at"], c["prev_snap_at"], c["name"], c["artist"], c["album"], c["dur"], "",
                    c["count_before"], c["count_after"], c["played"]))
        if c["moved"]:
            db.execute("INSERT INTO lib_change(pid,played,seen_at) VALUES(?,?,?)", (c["pid"], c["played"], c["snap_at"]))
    for h in lastfm:
        db.execute("INSERT INTO lf VALUES(?,?,?,0,0,0)", (h["ts"], h["title"], h["artist"]))
    if begin is not None:
        db.execute("INSERT INTO snap_done VALUES(?,NULL,0,'begin',0,NULL)", (begin,))
    for r in existing:
        ledger.add(db, r["source"], r["play"], r["status"], r["reason"], now)
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "mac-events.jsonl"
        path.write_text("".join(json.dumps(e) + "\n" for e in events) if isinstance(events, list) else events)
        if alive is not None:
            beat = Path(tmp) / "listener.alive"
            beat.touch()
            os.utime(beat, (alive, alive))
        listener = shadow.Listener(path, now)
        parsed = macplays.read(path)
    mac_added = shadow.add_mac(db, listener)
    result = shadow.add_counts(db, listener, [], None, None)
    rows = rows_of(db)
    if check:
        assert check(rows, result), (name, rows, result)
    done = [dict(zip(("snap_at", "prev_snap_at", "basis", "added", "note"), r)) for r in db.execute(
        "SELECT snap_at,prev_snap_at,basis,added,note FROM snap_done ORDER BY snap_at")]
    spent = [{"start": s, "pid": p, "snap_at": a} for s, p, a in db.execute("SELECT * FROM mac_spent ORDER BY start")]
    case("counts", name, protects,
         {"kind": "pipeline", "now": now, "listener_alive": alive, "events": parsed, "snapshots": list(snapshots),
          "count_changes": list(changes), "lastfm_history": list(lastfm), "begin_at": begin,
          "ledger_before": list(existing)},
         {"mac_added": mac_added, "result": result, "rows": rows, "snap_done": done, "mac_spent": spent})


def cn(rows):
    return [(r["title"], r["status"]) for r in rows if r["source"] == "counts"]


pipeline("pass_subtract_mac", "Mac plays are subtracted, the rest is added as counts plays",
         [boot(T0)] + played_(P0 + 100, 1), [chg(1, 3, 4, P0 + 300), chg(2, 0, 1, P0 + 900)],
         check=lambda r, x: cn(r) == [("Song 2", "would_send")])
pipeline("pass_mac_plays_closed_ok_only", "only closed plays that pass enter the ledger",
         [boot(T0)] + played_(T0 + 10, 1) + played_(T0 + 400, 2, 20) + [track(PNOW - 150, "Playing", 3)], [],
         check=lambda r, x: [(y["title"], y["source"]) for y in r] == [("Song 1", "mac")])
pipeline("pass_missed_end_held", "a Mac play with a missed end enters the ledger as held",
         [boot(T0), track(T0 + 10, "Playing", 1), track(T0 + 9000, "Playing", 2)], [], now=T0 + 9100,
         alive=T0 + 9100, check=lambda r, x: r[0]["status"] == "held")
pipeline("pass_listener_gap", "plays that may fall in a listener gap are held",
         [boot(T0), boot(P0 + 1200, P0 + 600)],
         [chg(2, 0, 1, P0 + 900), chg(3, 0, 1, P0 + 590), chg(4, 0, 1, P0 + 1390), chg(5, 0, 2, P0 + 3000)])
pipeline("pass_mac_off_is_not_gap", "time with the Mac off is not a gap",
         [boot(T0), boot(S0 - 40, P0 + 600, boot=S0 - 60)],
         [chg(2, 0, 1, P0 + 1500), chg(3, 0, 2, P0 + 2400), chg(4, 0, 1, S0 - 50)])
pipeline("pass_boot_before_gap", "a boot from before the gap explains nothing",
         [boot(T0), boot(P0 + 1200, P0 + 600, boot=T0 - 500)], [chg(2, 0, 1, P0 + 900), chg(3, 0, 1, P0 + 590)])
ev_damaged = [boot(T0)] + played_(P0 + 100, 1) + played_(P0 + 2000, 3)
text = [json.dumps(x) + "\n" for x in ev_damaged]
pipeline("pass_damaged_line", "a damaged line holds only what is around it",
         "".join(text[:3]) + '{"album":"x\n' + "".join(text[3:]),
         [chg(1, 3, 4, P0 + 300), chg(2, 0, 1, P0 + 900), chg(4, 0, 1, P0 + 3000)],
         check=lambda r, x: cn(r) == [("Song 2", "held"), ("Song 4", "would_send")])
pipeline("pass_snapshot_too_young", "a snapshot waits 120 s for Mac events to be written", [boot(T0)],
         [chg(2, 0, 1, S0 - 600)], now=S0 + 60, alive=S0 + 65, check=lambda r, x: x["waiting"] == 1)
pipeline("pass_waits_for_heartbeat", "a snapshot waits for a heartbeat after it", [boot(T0)],
         [chg(2, 0, 1, P0 + 900)], alive=S0 - 10, check=lambda r, x: x["waiting"] == 1)
pipeline("pass_dead_listener_after_a_day", "after 24 h a snapshot stops waiting for a heartbeat; only the time after "
         "the last heartbeat is blind", [boot(T0)], [chg(2, 0, 1, P0 + 900), chg(3, 0, 1, P0 + 1500)],
         alive=P0 + 1000, now=S0 + 86400,
         check=lambda r, x: cn(r) == [("Song 2", "would_send"), ("Song 3", "held")])
pipeline("pass_no_listener", "without any listener events the Mac plays cannot be subtracted: all held", [],
         [chg(2, 0, 1, P0 + 900)], alive=None, check=lambda r, x: cn(r) == [("Song 2", "held")])
pipeline("pass_listener_started_within_15_min", "a listener that started under 15 minutes before the previous "
         "snapshot does not cover it", [boot(P0 - 600)], [chg(2, 0, 1, P0 + 900)],
         check=lambda r, x: cn(r) == [("Song 2", "held")])
pipeline("pass_on_mac_same_time", "a Mac play without a natural end at the library date is not added again",
         [boot(T0)] + played_(P0 + 100, 1, 180), [chg(1, 3, 4, P0 + 300)],
         check=lambda r, x: cn(r) in ([("Song 1", "held")], []))
pipeline("pass_maybe_mac", "an unexplained rise next to an unfinished Mac play is held",
         [boot(T0)] + played_(P0 + 100, 1, 180) + played_(P0 + 900, 1), [chg(1, 3, 5, P0 + 1100)],
         check=lambda r, x: cn(r) == [("Song 1", "held")])
pipeline("pass_late_sync", "a play that syncs hours later keeps its own time; an unmoved date is held",
         [boot(P0 - 40000)], [chg(2, 0, 1, P0 - 36000), chg(3, 0, 1, P0 - 36000, moved=False)],
         check=lambda r, x: sorted(cn(r)) == [("Song 2", "would_send"), ("Song 3", "held")])
pipeline("pass_total_guard", "151 plays in one snapshot: all held, with a warning", [boot(T0)],
         [chg(n, 0, 1, P0 + 900 + n) for n in range(151)],
         check=lambda r, x: all(y["status"] == "held" for y in r) and len(r) == 151)
pipeline("pass_too_many_adds_nothing", "over 2000 new plays in one snapshot add no rows at all", [boot(T0)],
         [chg(1, None, 5000, P0 + 900)], check=lambda r, x: r == [] and x["warn"])

BEGIN = P0 - 3600
ALL = (BEGIN, P0, S0)


def song(at, state, ms=400_000, n=1, name=None):
    return track(P0 + at, state, n, name, ms)


def after(at):
    return [song(at, "Playing", 200_000, 9), song(at + 10, "Stopped", 200_000, 9)]


def one(name, protects, events, changes, start_at=P0 - 5000, want=None, **kw):
    """One listen, one scrobble. want: [(source, ts - previous snapshot)] of rows that would be sent."""
    def check(rows, result):
        got = [(r["source"], r["ts"] - P0) for r in rows if r["status"] == "would_send" and r["title"] != "Song 9"]
        assert want is None or got == want, (name, got, want)
        return True
    pipeline("one_" + name, protects, [boot(start_at)] + events, changes, snapshots=ALL, begin=BEGIN, check=check, **kw)


LONG = [song(100, "Playing"), song(350, "Paused"), song(2900, "Playing")] + after(3042)
for label, off in (("exact", 0), ("off_60s", 60)):
    one("long_pause_early_end_" + label, "long pause then early end: the Mac scrobbles it, counts must not",
        LONG, [chg(1, 3, 4, P0 + 3042 + off, dur=400)], want=[("mac", 100)])
one("end_event_never_came_open", "the library knows it was played to the end while the listener saw no end",
    [song(100, "Playing", 200_000)], [chg(1, 3, 4, P0 + 300)], want=[("counts", 100)])
one("end_event_never_came_next", "the same with the next track hours later",
    [song(100, "Playing", 200_000)] + after(9000), [chg(1, 3, 4, P0 + 300)], want=[("counts", 100)])
one("repeats_without_events", "repeats the listener did not see give one play per rise",
    [song(100, "Playing", 200_000)] + after(9000), [chg(1, 3, 6, P0 + 700)])
one("restart_in_long_track", "listener restart in a one hour track: one scrobble",
    [song(-600, "Playing", 3_600_000), boot(P0 - 200, P0 - 205)] + after(3000), [chg(1, 3, 4, P0 + 3000, dur=3600)],
    want=[("mac", -600)])
one("mac_count_arrives_late", "a Mac count that reaches the library after the snapshot is subtracted later",
    [song(-1200, "Playing", 200_000)] + after(-1000), [chg(1, 3, 4, P0 - 1000)], want=[("mac", -1200)])
one("phone_after_uncounted_mac", "a phone play after a Mac play that never counted: the second rise is held",
    [song(-1200, "Playing", 200_000)] + after(-1000), [chg(1, 3, 5, P0 + 3000)],
    want=[("counts", 2800), ("mac", -1200)])
one("early_end_late_with_next", "an early end arriving together with the next play",
    [song(-1200, "Playing", 200_000)] + after(-1008) + [song(2800, "Playing", 200_000)] + after(3000),
    [chg(1, 3, 5, P0 + 3000)], want=[("mac", -1200), ("mac", 2800)])
one("two_library_copies", "two copies of one song rise together: still one scrobble",
    [song(100, "Playing", 200_000)] + after(300), [chg(1, 3, 4, P0 + 300), chg(2, 3, 4, P0 + 300, name="Song 1")],
    want=[("mac", 100)])
one("other_spelling_without_id", "a Mac play with another title ending at the same moment holds the count",
    [dict(song(100, "Playing", 200_000, name="Sonng 1"), pid=None)] + after(300), [chg(1, 3, 4, P0 + 300)],
    want=[("mac", 100)])
one("phone_when_other_mac_track_ends", "a phone play ending when another Mac track ends passes",
    [song(100, "Playing", 200_000)] + after(300), [chg(1, 3, 4, P0 + 300), chg(2, 3, 4, P0 + 302)],
    want=[("counts", 102), ("mac", 100)])
one("half_hour_pause_in_mix", "a long pause inside a long mix",
    [song(100, "Playing", 1_000_000), song(600, "Paused", 1_000_000), song(3000, "Playing", 1_000_000)] + after(3500),
    [chg(1, 3, 4, P0 + 3500, dur=1000)], want=[("mac", 100)])
one("resumed_after_sleep_without_event", "resumed after sleep without a Playing event",
    [song(100, "Playing"), {"at": P0 + 350, "event": "sleep"}, {"at": P0 + 2700, "event": "wake"}] + after(2850),
    [chg(1, 3, 4, P0 + 2850, dur=400)], want=[("mac", 100)])
one("pieces_never_passed", "a Mac play that never passed leaves the library play to counts",
    [song(100, "Playing", 200_000), song(150, "Paused", 200_000)], [chg(1, 3, 4, P0 + 3000)], want=[("counts", 2800)])
pipeline("pass_merge_moves_dates", "a merge that moves many old dates is held by the late guard",
         [boot(P0 - 5 * 86400)], [chg(n, 3, 4, P0 - 3 * 86400 - n * 300) for n in range(60)],
         snapshots=ALL, begin=BEGIN, check=lambda r, x: all(y["status"] == "held" for y in r) and len(r) == 60)
pipeline("pass_already_on_lastfm", "a count play that is on Last.fm already is held", [boot(P0 - 5000)],
         [chg(1, 3, 4, P0 + 1000), chg(2, 3, 4, P0 + 1000)], snapshots=ALL, begin=BEGIN,
         lastfm=[{"ts": P0 + 802, "title": "SONG 1", "artist": "Band"}],
         check=lambda r, x: sorted(cn(r)) == [("Song 1", "held"), ("Song 2", "would_send")])

# ----------------------------------------------------------------------------------------------------------------
# ledger

LNOW = T + 1000


def P(ts, title="t", artist="a", dur=200, **kw):
    return dict(dict(ts=ts, title=title, artist=artist, album="", dur=dur, pid=None, exact=True), **kw)


def add(source, play_, status, reason=None, now=LNOW):
    return {"op": "add", "source": source, "play": play_, "status": status, "reason": reason, "now": now}


def all_rows(db):
    cur = db.execute("SELECT rowid AS id,* FROM scrobbles ORDER BY rowid")
    cols = [d[0] for d in cur.description]
    return [dict(zip(cols, r)) for r in cur]


def lg(name, protects, ops, check=None):
    db = sqlite3.connect(":memory:")
    db.executescript(ledger.SCHEMA + history.SCHEMA)
    results = []
    for o in ops:
        kind = o["op"]
        if kind == "add":
            res = ledger.add(db, o["source"], o["play"], o["status"], o["reason"], o["now"])
        elif kind == "promote":
            n, warn = ledger.promote(db, o["config"], o["app_running"])
            res = {"promoted": n, "warning": warn}
        elif kind == "decide":
            res = ledger.decide(db, o["ids"], o["approve"], o["sending"])
        elif kind == "open_held":
            res = [r[0] for r in ledger.open_held(db, o["now"])]
        elif kind == "counts":
            res = ledger.counts(db)
        elif kind == "history":
            db.execute("INSERT INTO lf VALUES(?,?,?,0,0,0)", (o["ts"], o["title"], o["artist"]))
            db.commit()
            res = None
        results.append(res)
    if check:
        assert check(results, all_rows(db)), (name, results, all_rows(db))
    case("ledger", name, protects, {"kind": "sequence", "ops": ops}, {"results": results, "rows": all_rows(db)})


lg("add_never_changes_existing", "a row that is there is never changed by a second add",
   [add("counts", P(100, "X", "Y", None, exact=False), "would_send"),
    add("counts", P(100, "X", "Y", None, exact=False), "pending", "new", LNOW + 1), {"op": "counts"}],
   check=lambda r, rows: r[:2] == [True, False])
lg("add_key_includes_source", "the key is source, ts, title, artist: two sources give two rows",
   [add("mac", P(100, "X", "Y"), "would_send"), add("counts", P(100, "X", "Y"), "would_send"),
    add("mac", P(100, "x", "Y"), "would_send"), add("mac", P(101, "X", "Y"), "would_send")],
   check=lambda r, rows: r == [True, True, True, True])
lg("add_null_text", "null title and artist are stored as empty strings so duplicates still collide",
   [add("mac", P(100, None, None), "would_send"), add("mac", P(100, None, None), "would_send")],
   check=lambda r, rows: r == [True, False])
lg("add_mac_play_uses_start", "a Mac play is stored at its truncated start, duration rounded half to even",
   [add("mac", dict(start=T + 0.7, title="S", artist="B", album="R", dur=200.5, pid="AB" * 8), "pending")],
   check=lambda r, rows: rows[0]["ts"] == T and rows[0]["dur"] == 200)

SHADOW = [add(s, P(t, "t%d" % t), status) for s, t, status in (
    ("mac", 900, "would_send"), ("mac", 1100, "would_send"), ("mac", 1200, "held"), ("counts", 400, "would_send"),
    ("counts", 600, "would_send"), ("counts", 700, "would_send"))]
ON = {"sending_enabled": True, "send_from": {"mac": 1000, "counts": 500}}


def promote(cfg, app=False):
    return {"op": "promote", "config": cfg, "app_running": app}


lg("promote_off", "nothing is promoted unless sending_enabled is the boolean true",
   SHADOW + [promote({"sending_enabled": False, "send_from": ON["send_from"]}),
             promote({"sending_enabled": "true", "send_from": ON["send_from"]}),
             promote({"sending_enabled": 1, "send_from": ON["send_from"]}), promote({})],
   check=lambda r, rows: all(x == {"promoted": 0, "warning": None} for x in r[6:]))
lg("promote_from_start_time", "only rows from send_from on, never held rows", SHADOW + [promote(ON)],
   check=lambda r, rows: r[-1]["promoted"] == 3)
lg("promote_start_time_inclusive", "a row exactly at send_from is promoted",
   [add("mac", P(1000), "would_send"), promote(ON)], check=lambda r, rows: r[-1]["promoted"] == 1)
lg("promote_no_start_time", "a source without a numeric start time is left alone",
   SHADOW + [promote({"sending_enabled": True}), promote({"sending_enabled": True, "send_from": {"mac": True}})],
   check=lambda r, rows: r[-1]["promoted"] == 0 and r[-2]["promoted"] == 0)
lg("promote_app_running", "while Last.fm.app runs Mac plays are rejected for good, also after it quits",
   SHADOW + [promote(ON, True), promote(ON, False)],
   check=lambda r, rows: r[-2]["promoted"] == 2 and r[-1]["promoted"] == 0)
lg("promote_app_running_no_mac_rows", "no warning when there was no Mac row to close",
   [add("counts", P(600), "would_send"), promote(ON, True)],
   check=lambda r, rows: r[-1] == {"promoted": 1, "warning": None})
lg("promote_limit", "promote_limit caps one run", SHADOW + [promote(dict(ON, promote_limit=1))],
   check=lambda r, rows: r[-1]["promoted"] == 1)
lg("promote_limit_across_sources", "the limit is shared by both sources, mac first",
   SHADOW + [promote(dict(ON, promote_limit=2))],
   check=lambda r, rows: [x["status"] for x in rows].count("pending") == 2)


def decide(ids, approve, sending):
    return {"op": "decide", "ids": ids, "approve": approve, "sending": sending}


HELD = [add("counts", P(T - 5000, "H", dur=200), "held", "why")]
lg("decide_approve_sending", "approve while sending is on makes the row pending", HELD + [decide([1], True, True)],
   check=lambda r, rows: rows[0]["status"] == "pending")
lg("decide_approve_not_sending", "approve while sending is off joins would_send",
   HELD + [decide([1], True, False)], check=lambda r, rows: rows[0]["status"] == "would_send")
lg("decide_dismiss", "a dismissed row stays as rejected so it cannot come back",
   HELD + [decide([1], False, True), add("counts", P(T - 5000, "H"), "would_send"), decide([1], True, True)],
   check=lambda r, rows: r[1:] == [1, False, 0] and rows[0]["status"] == "rejected")
lg("decide_only_held", "only held rows can be decided",
   [add("mac", P(T), "would_send"), decide([1, 99], True, True)], check=lambda r, rows: r[-1] == 0)
lg("decide_refuses_double_of_row", "approving a double of a ledger row is refused, dismissing is not",
   [add("mac", P(T - 5000, "A", "B"), "would_send"), add("counts", P(T - 5001, "A", "B"), "held", "why"),
    decide([2], True, True), decide([2], False, True)], check=lambda r, rows: r[2:] == [0, 1])
lg("decide_refuses_double_of_history", "approving a play that is on Last.fm is refused",
   [{"op": "history", "ts": T - 5000, "title": "H", "artist": "a"}] + HELD + [decide([1], True, True)],
   check=lambda r, rows: r[-1] == 0)
lg("decide_two_copies", "of two held rows for one listen only one can be approved",
   [add("counts", P(T - 5000, "H"), "held", "why"), add("counts", P(T - 5001, "H"), "held", "why"),
    decide([1, 2], True, True)], check=lambda r, rows: r[-1] == 1)
lg("open_held_13_days", "held rows are listed while they can still be sent, oldest first",
   [add("counts", P(T - n, "H%d" % n), "held", "why") for n in (3600, 12 * 86400, 14 * 86400, 13 * 86400)]
   + [{"op": "open_held", "now": T}], check=lambda r, rows: r[-1] == [2, 1])


def fd(name, protects, history_rows, ledger_rows, probes, where="status IN ('sending','sent','unknown')"):
    db = sqlite3.connect(":memory:")
    db.executescript(ledger.SCHEMA + history.SCHEMA)
    for h in history_rows:
        db.execute("INSERT INTO lf VALUES(?,?,?,0,0,0)", (h["ts"], h["title"], h["artist"]))
    for r in ledger_rows:
        ledger.add(db, r["source"], r["play"], r["status"], None, LNOW)
    known = ledger.Known(db, where)
    case("ledger", name, protects, {"kind": "find_double", "history": history_rows, "ledger_rows": ledger_rows,
                                    "counted_statuses": ["sending", "sent", "unknown"], "probes": probes},
         {"found": [known.find(p["ts"], p["title"], p["artist"], p["dur"]) for p in probes]})


def probe(ts, title="Song", artist="Band", dur=200):
    return dict(ts=ts, title=title, artist=artist, dur=dur)


HIST = [{"ts": T, "title": "Song", "artist": "Band"}]
fd("double_window_with_duration", "a double starts less than 0.9 x duration away", HIST, [],
   [probe(T), probe(T + 179), probe(T + 180), probe(T - 179), probe(T - 180)])
fd("double_window_without_duration", "without a duration only the same 60 s count", HIST, [],
   [probe(T + 59, dur=None), probe(T + 60, dur=None), probe(T - 59, dur=0)])
fd("double_history_before_ledger", "history is named first; which ledger statuses count", HIST,
   [{"source": "mac", "play": P(T + 10, "Song", "Band"), "status": "sent"},
    {"source": "mac", "play": P(T + 1000, "Song", "Band"), "status": "unknown"},
    {"source": "mac", "play": P(T + 2000, "Song", "Band"), "status": "rejected"},
    {"source": "mac", "play": P(T + 3000, "Song", "Band"), "status": "would_send"}],
   [probe(T + 10), probe(T + 1000), probe(T + 2000), probe(T + 3000)])
fd("double_normalised_names", "case, accents, punctuation and spacing do not matter; artist must match",
   [{"ts": T, "title": "Don’t Stop (Séance)", "artist": "Die Straße"}], [],
   [probe(T, "DON'T STOP SEANCE", "die strasse"), probe(T, "Dont Stop Seance", "Die Strasse"),
    probe(T, "Don't Stop", "Die Straße"), probe(T, "Don't Stop (Séance)", "Strasse")])
fd("double_empty_title", "a title of only punctuation normalises to nothing and never matches",
   [{"ts": T, "title": "???", "artist": "Band"}], [], [probe(T, "!!!"), probe(T, "")])

STRINGS = ["Song", "SONG!", "Séance", "Se\u0301ance", "Don’t Stop", "Don't Stop", "Straße", "STRASSE", "Ø", "Œuvre",
           "ﬁre", "Ⅻ", "x²", "½", "が", "か", "한", "Ελλάδα ΟΔΟΣ", "İstanbul", "हिन्दी", "ไม้", "Ａｂｃ１２３",
           "  A - B_C.d  ", "!!!", "", "🎵 Tune 🎵", "AC/DC", "Sigur Rós", "µ", "K"]
case("ledger", "name_normalisation", "the exact key used to match titles and artists",
     {"kind": "normalise", "strings": STRINGS}, {"normalised": [plays.norm(s) for s in STRINGS]})

# ----------------------------------------------------------------------------------------------------------------
# send

SNOW = T
KEYS = ("fake-api-key", "fake-secret", "fake-session")


def reply(codes, timestamps=None, status=200, text="Track was ignored"):
    items = []
    for i, code in enumerate(codes):
        item = {"track": {"corrected": "0", "#text": "t"}, "artist": {"corrected": "0", "#text": "a"},
                "ignoredMessage": {"code": code, "#text": "" if code == "0" else text}}
        if timestamps:
            item["timestamp"] = str(timestamps[i])
        items.append(item)
    ok = sum(c == "0" for c in codes)
    body = {"scrobbles": {"scrobble": items[0] if len(items) == 1 else items,
                          "@attr": {"accepted": ok, "ignored": len(codes) - ok}}}
    return http(status, json.dumps(body))


def http(status, body):
    return {"type": "http", "status": status, "body": body}


def err(code, status=200):
    return http(status, json.dumps({"error": code, "message": "synthetic"}))


ACCEPT = {"type": "accept_all"}


def signature_base(params):
    return "".join("%s%s" % (k, params[k]) for k in sorted(params) if k not in ("format", "callback", "api_sig")) \
        + "{secret}"


def srow(ago, title="Song 0", status="pending", source="mac", artist="Band", album="Record", dur=200.4, reason=None,
         sent_at=None, now=SNOW):
    return dict(source=source, ts=now - ago, title=title, artist=artist, album=album, dur=dur, status=status,
                reason=reason, sent_at=sent_at)


def bulk(n, title="Song", ago=3600, status="pending", sent_at=None):
    """n rows, ts = now - ago - n + i for i in 0..<n, title "<title> <i>"."""
    return dict(bulk=n, title=title, ago=ago, status=status, sent_at=sent_at)


def insert(db, r, first_seen):
    if "bulk" in r:
        for i in range(r["bulk"]):
            insert(db, srow(r["ago"] + r["bulk"] - i, "%s %d" % (r["title"], i), r["status"], sent_at=r["sent_at"]),
                   first_seen)
        return
    ledger.add(db, r["source"], r, r["status"], r["reason"], first_seen)
    if r["sent_at"] is not None:
        db.execute("UPDATE scrobbles SET sent_at=? WHERE rowid=last_insert_rowid()", (r["sent_at"],))


def make_transport(queue, log, compact):
    def transport(url, data, timeout):
        q = dict(urllib.parse.parse_qsl(data.decode("ascii"), keep_blank_values=True))
        n = sum(k.startswith("track[") for k in q)
        assert q["api_sig"] == send.sign(q, KEYS[1])
        public = {k: v for k, v in q.items() if k not in ("api_key", "sk", "api_sig")}
        entry = {"url": url, "timeout": timeout, "count": n}
        if compact:
            entry.update(first_track=q["track[0]"], last_track=q["track[%d]" % (n - 1)])
        else:
            entry.update(params=public, signature_base=signature_base(q), api_sig=q["api_sig"])
        log.append(entry)
        a = queue.pop(0) if queue else ACCEPT
        if a["type"] == "exception":
            raise {"timeout": TimeoutError, "connection": OSError}[a["kind"]]("sk=" + KEYS[2])
        if a["type"] == "crash":
            raise KeyboardInterrupt
        if a["type"] == "accept_all":
            a = reply(["0"] * n)
        return a["status"], a["body"].encode("utf-8")
    return transport


def sd(name, protects, rows, responses=(), config=None, history_rows=(), fetched=SNOW, runs=None, keys=True,
       stopped_file=False, lock_busy=False, compact=False, check=None, fetch_error_at=None):
    import fcntl
    config = {"sending_enabled": True} if config is None else config
    runs = [{"now": SNOW}] if runs is None else runs
    queue, outs = list(responses), []
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        (d / "keys.json").write_text(json.dumps({"api_key": KEYS[0], "shared_secret": KEYS[1]}))
        (d / "session.json").write_text(json.dumps({"key": KEYS[2]}) if keys else "not json")
        if stopped_file:
            (d / "STOPPED").write_text("earlier")
        db = sqlite3.connect(":memory:")
        db.executescript(ledger.SCHEMA + history.SCHEMA)
        for r in rows:
            insert(db, r, SNOW)
        for h in history_rows:
            db.execute("INSERT INTO lf VALUES(?,?,?,0,0,0)", (h["ts"], h["title"], h["artist"]))
        if fetched is not None:
            db.execute("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", (fetched,))
        if fetch_error_at is not None:
            db.execute("INSERT INTO lf_fetch VALUES(?,0,0,0,'URLError: down')", (fetch_error_at,))
        db.commit()
        with mock.patch.object(send, "STATE", d), mock.patch.object(send, "KEYS", d / "keys.json"), \
                mock.patch("urllib.request.urlopen", side_effect=AssertionError("network")):
            for run in runs:
                if "history_fetched_at" in run:
                    db.execute("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", (run["history_fetched_at"],))
                    db.commit()
                log = []
                t = make_transport(queue, log, compact)
                lock = open(d / "send.lock", "a") if lock_busy else None
                if lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                try:
                    res = send.send_pending(db, config, transport=t, now=run["now"])
                except KeyboardInterrupt:
                    res = {"crashed": True}
                if lock:
                    lock.close()
                assert KEYS[2] not in json.dumps(res)
                out = {"result": res, "requests": log, "stopped_file_exists": (d / "STOPPED").exists()}
                if compact:
                    out["status_counts"] = ledger.counts(db)
                else:
                    out["rows"] = [{k: x[k] for k in ("id", "source", "ts", "title", "artist", "status", "reason",
                                                      "sent_at")} for x in all_rows(db)]
                outs.append(out)
        if check:
            assert check(outs, ledger.counts(db)), (name, outs, ledger.counts(db))
    case("send", name, protects,
         {"kind": "send", "config": config, "keys": dict(zip(("api_key", "shared_secret", "session_key"), KEYS))
          if keys else None, "stopped_file": stopped_file, "lock_busy": lock_busy, "history_fetched_at": fetched,
          "history_fetch_failed_at": fetch_error_at, "history": list(history_rows), "ledger_rows": list(rows),
          "responses": list(responses), "runs": runs},
         {"runs": outs})


def statuses(*want):
    return lambda o, c: [r["status"] for r in o[-1]["rows"]] == list(want)


TWO = [srow(3600, "Song 0"), srow(3599, "Song 1")]
sd("batch_accepted", "request shape; only pending rows are sent, oldest first",
   TWO + [srow(50, "Shadow", "would_send"), srow(60, "Held", "held")],
   check=statuses("sent", "sent", "would_send", "held"))
sd("optional_fields_left_out", "album and duration are left out when empty; non-ASCII is signed as UTF-8",
   [srow(3600, "Halo", artist="Beyoncé", album="", dur=None)], check=statuses("sent"))
sd("single_item_answer", "Last.fm returns an object, not a list, for one item", [srow(3601)],
   [reply(["0"], [SNOW - 3601])], check=statuses("sent"))
sd("partial_rejection", "ignored items are rejected with the code and text",
   [srow(3600 - i, "Song %d" % i) for i in range(3)], [reply(["0", "3", "0"])],
   check=statuses("sent", "rejected", "sent"))
sd("ignored_without_text", "a reason without text has no trailing colon", [srow(3600)], [reply(["1"], text="")],
   check=statuses("rejected"))
sd("ignored_daily_limit", "ignored code 5 stops the run after recording the batch", [bulk(60)],
   [reply(["0"] * 49 + ["5"])], compact=True,
   check=lambda o, c: c == {"sent": 49, "rejected": 1, "pending": 10} and len(o[0]["requests"]) == 1)
UNSURE = [
    ("timeout", "a timeout leaves the outcome unknown", {"type": "exception", "kind": "timeout"}),
    ("connection_error", "a connection error leaves the outcome unknown", {"type": "exception", "kind": "connection"}),
    ("http_500_accepted_body", "a 5xx is unknown whatever the body says", dict(reply(["0"]), status=500)),
    ("http_500_rate_limit_body", "a 5xx with error 29 is still unknown", err(29, 500)),
    ("http_500_auth_body", "a 5xx with error 9 is unknown and does not stop", err(9, 500)),
    ("http_503_html", "HTTP 503", http(503, "<html>")),
    ("unreadable_200", "an unreadable 200 is unknown", http(200, "<html>")),
    ("empty_object", "an answer without scrobbles is unknown", http(200, "{}")),
    ("error_11", "error 11 (service offline) is unknown", err(11)),
    ("error_16", "error 16 (try again) is unknown", err(16)),
    ("http_404", "a 4xx without an error code is unknown", http(404, "{}")),
    ("short_answer", "an answer that does not cover the batch is unknown", reply(["0"])),
    ("out_of_order", "timestamps that do not match the batch are unknown", reply(["0"] * 50, [1] * 50)),
]
for label, protects, response in UNSURE:
    sd("unknown_" + label, protects + "; unknown rows are never sent again", [bulk(60)], [response], compact=True,
       runs=[{"now": SNOW}, {"now": SNOW}],
       check=lambda o, c: c == {"unknown": 50, "sent": 10} and len(o[0]["requests"]) == 1)
sd("error_9_stops", "invalid session: rows go back to pending, a stop flag is set, nothing more is sent", [bulk(60)],
   [err(9, 403)], compact=True, runs=[{"now": SNOW}, {"now": SNOW}],
   check=lambda o, c: c == {"pending": 60} and o[0]["stopped_file_exists"] and not o[1]["requests"])
for code in (4, 10, 13, 26):
    sd("error_%d_stops" % code, "auth error %d refuses the whole request and stops" % code, [srow(3600)], [err(code)],
       check=lambda o, c: c == {"pending": 1} and o[0]["stopped_file_exists"])
sd("error_29_rate_limit", "rate limit keeps rows pending for the next run, no stop", [bulk(2)], [err(29)],
   runs=[{"now": SNOW}, {"now": SNOW}], compact=True, check=lambda o, c: c == {"sent": 2})
sd("crash_recovery", "a row left in sending becomes unknown and is not sent", [srow(3600, status="sending")],
   check=lambda o, c: c == {"unknown": 1} and not o[0]["requests"])
sd("crash_during_request", "rows are committed as sending before the request", [srow(3600)], [{"type": "crash"}],
   runs=[{"now": SNOW}, {"now": SNOW}], check=lambda o, c: c == {"unknown": 1} and len(o[0]["requests"]) == 1)
for label, cfg in (("missing", {}), ("false", {"sending_enabled": False}), ("string", {"sending_enabled": "true"}),
                   ("number", {"sending_enabled": 1})):
    sd("disabled_%s" % label, "nothing happens unless sending_enabled is the boolean true",
       [srow(3600), srow(50, "Mid", "sending")], config=cfg,
       check=lambda o, c: c == {"pending": 1, "sending": 1} and not o[0]["requests"])
sd("disabled_by_stop_flag", "the stop flag blocks every run", [srow(3600)], stopped_file=True,
   check=lambda o, c: c == {"pending": 1})
sd("second_sender_refused", "two runs at once could send the same rows", [srow(3600)], lock_busy=True,
   check=lambda o, c: c == {"pending": 1})
sd("missing_keys", "unreadable keys: warning, rows stay pending", [srow(3600)], keys=False,
   check=lambda o, c: c == {"pending": 1})
sd("old_future_nameless_held", "too old, future and nameless rows are held before sending",
   [srow(14 * 86400, "Old"), srow(-600, "Future"), srow(12 * 86400, "Fine"), srow(10, "x", artist="")],
   check=lambda o, c: c == {"held": 3, "sent": 1})
sd("age_boundaries", "exactly 13 days old and exactly now are sent, 1 s beyond is held",
   [srow(13 * 86400 + 1, "Older"), srow(13 * 86400, "Edge"), srow(0, "Now"), srow(-1, "Later")],
   check=lambda o, c: c == {"held": 2, "sent": 2})
sd("run_cap_200", "at most 4 batches of 50 per run, oldest first", [bulk(230)], compact=True,
   check=lambda o, c: c == {"sent": 200, "pending": 30} and len(o[0]["requests"]) == 4)
sd("day_cap_600", "at most 600 posted per 24 h", [bulk(580, "Done", 5000, "sent", SNOW - 3600), bulk(30)],
   compact=True, runs=[{"now": SNOW}, {"now": SNOW}, {"now": SNOW + 86400, "history_fetched_at": SNOW + 86400}],
   check=lambda o, c: c == {"sent": 610} and o[0]["result"]["sent"] == 20 and o[2]["result"]["sent"] == 10)
sd("day_cap_counts_rejected_and_unknown", "rejected and unknown rows keep sent_at and count toward the daily cap",
   [bulk(300, "R", 9000, "rejected", SNOW - 3600), bulk(290, "U", 7000, "unknown", SNOW - 3600), bulk(20)],
   compact=True, check=lambda o, c: o[0]["result"]["sent"] == 10)
sd("same_listen_two_sources", "of two pending rows for one listen the Mac's is sent",
   [srow(5001, "Song", source="counts"), srow(5000, "Song")], check=statuses("held", "sent"))
sd("double_of_history_or_ledger", "on Last.fm or sent, unknown, sending before: held",
   [srow(5000, "Song")] + [r for i, s in enumerate(("sent", "unknown", "sending"))
                           for r in (srow(9000, "T%d" % i, s), srow(8900, "T%d" % i, source="counts"))],
   history_rows=[{"ts": SNOW - 5100, "title": "SONG!", "artist": "Band"}],
   check=lambda o, c: c == {"held": 4, "sent": 1, "unknown": 2} and not o[0]["requests"])
sd("repeats_and_other_songs_pass", "a repeat one duration later and another song are not doubles",
   [srow(5000, "Song"), srow(4808, "Song"), srow(4999, "Other", source="counts"),
    srow(4000, "Song", "would_send", "counts"), srow(4001, "Song", source="counts")],
   history_rows=[{"ts": SNOW - 5200, "title": "Song", "artist": "Band"}],
   check=lambda o, c: c["sent"] == 4)
sd("history_two_hours_old", "a history copy of exactly 2 h is recent enough", [srow(3600)], fetched=SNOW - 7200,
   check=lambda o, c: c == {"sent": 1})
sd("history_stale", "a history copy older than 2 h sends nothing", [srow(3600)], fetched=SNOW - 7201,
   check=lambda o, c: c == {"pending": 1} and not o[0]["requests"])
sd("history_never_fetched", "without a history copy nothing is sent", [srow(3600)], fetched=None,
   fetch_error_at=SNOW, check=lambda o, c: c == {"pending": 1})


def signing(name, protects, params, secret):
    case("send", name, protects, {"kind": "sign", "params": params, "secret": secret},
         {"signature_base": signature_base(params), "api_sig": send.sign(params, secret)})


signing("sign_hand_computed", "sorted key+value pairs plus secret, format left out",
        {"token": "TOK", "method": "auth.getSession", "api_key": "KEY123", "format": "json"}, "secret")
signing("sign_utf8_and_index_order", "keys sort as plain strings (artist[10] before artist[2]); md5 over UTF-8",
        {"track[0]": "Halo", "artist[0]": "Beyoncé", "artist[2]": "b", "artist[10]": "c", "callback": "x",
         "api_sig": "old"}, "s")


def resolve(name, protects, rows, lf, check):
    db = sqlite3.connect(":memory:")
    db.executescript(ledger.SCHEMA)
    for r in rows:
        insert(db, r, SNOW)
    n = send.resolve_unknown(db, [(h["ts"], h["title"], h["artist"]) for h in lf])
    out = [{k: x[k] for k in ("id", "ts", "title", "status", "reason", "sent_at")} for x in all_rows(db)]
    assert check(n, out), (name, n, out)
    case("send", name, protects, {"kind": "resolve_unknown", "ledger_rows": rows, "history": lf},
         {"resolved": n, "rows": out})


resolve("resolve_unknown", "unknown rows found in the history become sent; empty titles never match",
        [srow(100 + len(t), t, "unknown", artist="B") for t in ("Don't Stop", "Other", "!!!")]
        + [srow(50, "Waiting", artist="B")],
        [{"ts": SNOW - 110, "title": "DON’T STOP", "artist": "B"}, {"ts": SNOW - 104, "title": "Other", "artist": "B"},
         {"ts": SNOW - 103, "title": "???", "artist": "B"}, {"ts": SNOW - 50, "title": "Waiting", "artist": "B"}],
        lambda n, o: n == 1)
resolve("resolve_unknown_exact_ts_any_artist", "timestamp must be exact; the artist is not compared; sent_at is kept",
        [srow(100, "X", "unknown", sent_at=SNOW - 5), srow(500, "Y", "unknown")],
        [{"ts": SNOW - 100, "title": "x", "artist": "Somebody else"}, {"ts": SNOW - 501, "title": "Y", "artist": "Band"}],
        lambda n, o: n == 1)


def cycle(name, protects, config, app_running, rows, history_rows, check):
    """The order of one scheduled run: resolve_unknown, promote, send_pending."""
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        (d / "keys.json").write_text(json.dumps({"api_key": KEYS[0], "shared_secret": KEYS[1]}))
        (d / "session.json").write_text(json.dumps({"key": KEYS[2]}))
        db = sqlite3.connect(":memory:")
        db.executescript(ledger.SCHEMA + history.SCHEMA)
        for r in rows:
            insert(db, r, SNOW)
        for h in history_rows:
            db.execute("INSERT INTO lf VALUES(?,?,?,0,0,0)", (h["ts"], h["title"], h["artist"]))
        db.execute("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", (SNOW,))
        log = []
        with mock.patch.object(send, "STATE", d), mock.patch.object(send, "KEYS", d / "keys.json"):
            resolved = send.resolve_unknown(db, db.execute("SELECT ts,title,artist FROM lf").fetchall())
            promoted, warn = ledger.promote(db, config, app_running)
            res = send.send_pending(db, config, transport=make_transport([], log, False), now=SNOW)
        out = [{k: x[k] for k in ("id", "source", "ts", "title", "status", "reason", "sent_at")} for x in all_rows(db)]
    assert check(out), (name, out)
    case("send", name, protects, {"kind": "cycle", "now": SNOW, "config": config, "app_running": app_running,
                                  "keys": dict(zip(("api_key", "shared_secret", "session_key"), KEYS)),
                                  "history_fetched_at": SNOW, "history": history_rows, "ledger_rows": rows},
         {"resolved": resolved, "promoted": promoted, "promote_warning": warn, "result": res, "requests": log,
          "rows": out})


CYCLE_ROWS = [srow(3000, "New mac", "would_send"), srow(5000, "Lost", "unknown"),
              srow(7000, "Phone", "would_send", "counts"), srow(9000, "Before switch", "would_send"),
              srow(2000, "Held", "held")]
CYCLE_CFG = {"sending_enabled": True, "send_from": {"mac": SNOW - 8000, "counts": SNOW - 8000}}
CYCLE_LF = [{"ts": SNOW - 5000, "title": "Lost", "artist": "Band"}]
cycle("cycle_resolve_promote_send", "one run: settle unknowns, promote, send", CYCLE_CFG, False, CYCLE_ROWS, CYCLE_LF,
      lambda o: [r["status"] for r in o] == ["sent", "sent", "sent", "would_send", "held"])
cycle("cycle_app_running", "with Last.fm.app running Mac plays are closed, counts plays still go", CYCLE_CFG, True,
      CYCLE_ROWS, CYCLE_LF, lambda o: [r["status"] for r in o] == ["rejected", "sent", "sent", "would_send", "held"])


def hist(name, protects, now, fetches, previous, rows, app, error=None):
    db = sqlite3.connect(":memory:")
    db.executescript(history.SCHEMA)
    for at in previous:
        db.execute("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", (at,))
    for r in rows:
        db.execute("INSERT INTO lf VALUES(?,?,?,0,0,0)", (r["ts"], r["title"], r["artist"]))

    def fetch(since):
        if error:
            raise OSError(error)
        return [(f["ts"], f["title"], f["artist"]) for f in fetches]

    with mock.patch.object(history, "fetch", fetch), mock.patch.object(history.time, "time", return_value=now):
        res = history.update(db, app)
    if res and "error" in res:
        res = {"error": True}
    stored = [dict(zip(("ts", "title", "artist", "first_seen", "baseline", "late"), r))
              for r in db.execute("SELECT * FROM lf ORDER BY ts,title,artist")]
    case("send", name, protects, {"kind": "history_update", "now": now, "previous_successful_fetches": previous,
                                  "history_before": rows, "app_submissions_and_own_rows": app,
                                  "fetched": fetches, "fetch_fails": bool(error)},
         {"result": res, "history_after": stored})


F = lambda ts, title="Song": dict(ts=ts, title=title, artist="Band")
hist("history_baseline", "the first fetch is the baseline, nothing is late", T, [F(T - 100), F(T - 9000, "Two")],
     [], [], [])
hist("history_late_arrivals", "a scrobble dated before the previous fetch, unknown then and not ours, is late",
     T, [F(T - 8000, "Late"), F(T - 8000, "Ours"), F(T - 3600 - 500, "Recent"), F(T - 100, "New")], [T - 3600], [],
     [{"start": T - 8000, "title": "Ours"}])
hist("history_not_yet_time", "at most one fetch per 3000 s", T, [F(T - 100)], [T - 2999], [], [])
hist("history_fetch_error", "a failed fetch is recorded and stops nothing", T, [], [T - 4000], [], [], error="down")

# ----------------------------------------------------------------------------------------------------------------


def clean(x):
    """JSON has no infinity and no tuples."""
    if isinstance(x, dict):
        return {str(k): clean(v) for k, v in x.items()}
    if isinstance(x, (list, tuple)):
        return [clean(v) for v in x]
    if isinstance(x, float) and x in (float("inf"), float("-inf")):
        return None
    return x


names = [(f, n) for f, n, *_ in CASES]
assert len(names) == len(set(names)), "duplicate case name"
for folder in ("macplays", "counts", "ledger", "send"):
    (OUT / folder).mkdir(parents=True, exist_ok=True)
    for old in (OUT / folder).glob("*.json"):
        old.unlink()
for folder, name, protects, inp, expected in CASES:
    doc = {"name": name, "what_it_protects": protects, "input": clean(inp), "expected": clean(expected)}
    # one line per list item keeps large cases readable and small
    (OUT / folder / (name + ".json")).write_text(json.dumps(doc, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
with contextlib.suppress(BrokenPipeError):
    for folder in ("macplays", "counts", "ledger", "send"):
        print(folder, sum(f == folder for f, *_ in CASES))
    print("total", len(CASES))
