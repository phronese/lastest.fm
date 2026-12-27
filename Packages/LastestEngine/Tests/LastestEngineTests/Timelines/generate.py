"""Random days of listening, run step by step through the Python engine. The Swift engine must end up with the same
ledger after every step. Documentation: it needs a copy of the Python engine (lastest/), which is not in this repository.

  /usr/bin/python3 -B generate.py <folder with lastest/> <output folder> <first seed> <number of cases> [last]

With "last" only the final tables are kept, which makes small files.

All songs and times are made up."""
import contextlib
import json
import os
import random
import sqlite3
import sys
import tempfile
import types
import urllib.parse
from pathlib import Path
from unittest import mock

sys.path.insert(0, sys.argv[1])
from lastest import audit, history, ledger, send, shadow  # noqa: E402

T = 1_800_000_000
TABLES = {
    "scrobbles": "source,ts,title,artist,album,dur,pid,exact,status,reason,first_seen,sent_at",
    "lf": "ts,title,artist,first_seen,baseline,late", "lf_fetch": "at,rows,new,late",
    "lib": "pid,name,artist,cloud,count,played,album,dur", "lib_snap": "at,tracks,changed",
    "lib_change": "pid,played,seen_at,name,artist,cloud,count_before,count_after",
    "count_change": "pid,snap_at,prev_snap_at,name,artist,album,dur,cloud,count_before,count_after,played",
    "snap_done": "snap_at,prev_snap_at,done_at,basis,added,note", "mac_spent": "start,pid,snap_at"}
NAMES = ["Halo", "HALO!", "Dröm", "Drom", "Don’t Stop", "Don't Stop", "Straße", "Sixteen", "Low", "Low (Live)", "!!!", "が"]


def world(r, hours):
    """The library, the event lines with the time they were written, and what the phone did."""
    songs = []
    for i in range(r.randint(3, 9)):
        ms = r.choice([25_000, 95_000, 180_000, 200_400, 240_500, 610_000])
        songs.append(dict(pid="%016X" % (i + 1), name=r.choice(NAMES), artist=r.choice(["Band", "BAND", "Other"]), album="Record",
                          dur=r.choice([ms / 1000, ms / 1000, ms / 1000, None]), ms=ms, count=r.randint(0, 9),
                          played=r.choice([None, T - r.randint(1000, 20 * 86400)]), cloud="matched"))
    lines, lib = [], []  # (written at, line), (arrives at, pid, count increase, date or None)
    end = T + hours * 3600
    at = T - r.choice([-3000, 100, 2000, 5000, 5000, 5000])
    out = lambda t, d: lines.append((t, json.dumps(d, sort_keys=True)))
    track = lambda t, s, state, named=True: out(t, {
        "at": t, "state": state, "name": s["name"] if named else None, "artist": s["artist"] if named else None,
        "album": "Record", "total_ms": s["ms"], "pid": s["pid"] if named and r.random() < .95 else None})
    out(at, {"at": at, "event": "start", "last_alive": None, "boot": at - 60})
    at += 60
    while at < end:
        s, full = r.choice(songs), None
        dice = r.random()
        if dice < .30:
            at += r.uniform(1, 9000)
            continue
        if dice < .36:  # the recorder dies and returns
            alive = at + r.uniform(0, 30)
            back = alive + r.choice([5, 600, 7200])
            out(back, {"at": back, "event": "start", "last_alive": alive, "boot": r.choice([at - 9000, back - 20])})
            at = back + 1
            continue
        if dice < .39:
            lines.append((at, '{"at": 18000, "sta'))
            continue
        track(at, s, "Playing")
        length = s["ms"] / 1000
        kind = r.random()
        if kind < .6:  # to the end, sometimes straight into the next song
            at += length + r.uniform(-.5, .5)
            full = at
            track(at, s, "Stopped") if r.random() < .6 else None
        elif kind < .75:  # skipped
            at += length * r.random()
            track(at, s, "Stopped", r.random() < .8)
        elif kind < .9:  # paused, maybe long
            at += length * .5 + r.uniform(-30, 30)
            track(at, s, "Paused")
            at += r.choice([5, 60, 2500])
            track(at, s, "Playing")
            at += length * .5
            full = at if r.random() < .7 else None
            track(at, s, "Stopped")
        else:  # sleep in the middle
            at += length * .6
            out(at, {"at": at, "event": "sleep"})
            at += r.choice([30, 4000])
            out(at, {"at": at, "event": "wake"})
            if r.random() < .5:
                track(at + 1, s, "Paused")
        if full and r.random() < .95:
            lib.append((full + r.choice([0, 1, 1, 4000]), s["pid"], 1, full + r.uniform(-1, 1)))
        at += r.choice([.3, 3, 30, 900])
    at = T - 40_000
    while at < end:  # the phone, partly offline
        at += r.expovariate(1 / 5000)
        s = r.choice(songs)
        lib.append((at + r.choice([5, 60, 5000, 40_000]), s["pid"], 1, at if r.random() < .9 else None))
    for _ in range(r.choice([0, 0, 1])):  # a merge
        when = T + r.uniform(0, hours) * 3600
        for s in songs:
            lib.append((when, s["pid"], r.choice([0, 1, 7, 160]), r.choice([None, when - r.randint(100, 20 * 86400)])))
    return songs, sorted(lines, key=lambda x: x[0]), sorted((x for x in lib if x[0] > T - 30_000), key=lambda x: x[0]), end


def answer(r, form):
    n = sum(k.startswith("track[") for k in form)
    dice = r.random()
    if dice < .72:
        codes = ["0"] * n
    elif dice < .82:
        codes = [r.choice(["0", "0", "1", "3", "5"]) for _ in range(n)]
    elif dice < .88:
        return {"exception": True}
    elif dice < .92:
        return {"status": 500, "body": "oops"}
    elif dice < .96:
        return {"status": 200, "body": json.dumps({"error": 29, "message": "slow down"})}
    else:
        return {"status": 403, "body": json.dumps({"error": 9, "message": "x"})}
    ok = codes.count("0")
    return {"status": 200, "body": json.dumps({"scrobbles": {
        "scrobble": [{"ignoredMessage": {"code": c, "#text": "" if c == "0" else "no"}} for c in codes],
        "@attr": {"accepted": ok, "ignored": n - ok}}}), "codes": codes}


def case(seed):
    r = random.Random(seed)
    songs, lines, lib, end = world(r, r.choice([5, 12, 30, 80]))
    by_pid = {s["pid"]: s for s in songs}
    cfg = {"sending_enabled": r.random() < .9, "send_from": {"mac": T + r.choice([-9e6, 0, 7200]), "counts": T + r.choice([-9e6, 0, 7200])}}
    if r.random() < .2:
        cfg["promote_limit"] = r.choice([0, 1, 3])
    lastfm = [(int(T - r.uniform(0, 12 * 86400)), r.choice(songs)["name"], "Band") for _ in range(r.randint(0, 6))]
    steps, now, li, bi = [], T, 0, 0
    clock = [0.0]
    with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
        d = Path(tmp)
        events, beat, stopped = d / "mac-events.jsonl", d / "listener.alive", d / "STOPPED"
        (d / "keys.json").write_text(json.dumps({"api_key": "k", "shared_secret": "s"}))
        (d / "session.json").write_text(json.dumps({"key": "sk"}))
        events.write_bytes(b"")
        db = sqlite3.connect(":memory:")
        for target, name, value in ((send, "STATE", d), (send, "KEYS", d / "keys.json"), (audit.time, "time", lambda: clock[0])):
            stack.enter_context(mock.patch.object(target, name, value))
        while now < end:
            now += r.choice([600, 600, 600, 601.5, 1200, 3700, 3700, 30_000])
            clock[0] = float(now)
            step = {"now": float(now), "lines": [], "alive": None, "decide": [], "app_running": r.random() < .04}
            if stopped.exists() and r.random() < .7:
                stopped.unlink()
                step["clear_stop"] = True
            while li < len(lines) and lines[li][0] <= now:
                step["lines"].append(lines[li][1])
                li += 1
            with open(events, "a", encoding="utf-8") as fh:
                fh.writelines(x + "\n" for x in step["lines"])
            step["alive"] = float(now) - r.choice([3, 25, 25, 25, 5000]) if li else None
            if step["alive"]:
                beat.touch()
                os.utime(beat, (step["alive"], step["alive"]))
            while bi < len(lib) and lib[bi][0] <= now:
                _, pid, more, date = lib[bi]
                by_pid[pid]["count"] += more
                by_pid[pid]["played"] = date if date and r.random() < .97 else by_pid[pid]["played"]
                bi += 1
            tracks = [{k: s[k] for k in ("pid", "name", "artist", "album", "dur", "count", "played", "cloud")}
                      for s in songs if r.random() > .01]
            step["library"] = r.choices(["ok", "closed", "error"], [90, 6, 4])[0]
            step["tracks"] = tracks
            for _ in range(r.choice([0, 0, 0, 0, 1])):  # somebody else scrobbles, sometimes the same listen
                old = db.execute("SELECT ts,title,artist FROM scrobbles").fetchall() if steps else []
                ts, title, artist = r.choice(old) if old and r.random() < .7 else (now - r.uniform(0, 90_000), "Halo", "Band")
                lastfm.append((int(ts) + r.choice([0, 0, 3, 150, 400]), title, artist))
            step["history"] = [list(x) for x in lastfm]
            step["history_fails"] = r.random() < .05
            if steps and r.random() < .1:
                ids = [x[0] for x in db.execute("SELECT rowid FROM scrobbles WHERE status='held' ORDER BY rowid")]
                step["decide"] = [[i, r.random() < .7] for i in ids if r.random() < .5]
            step["answers"], step["posts"] = [], []

            def fetch(since):
                if step["history_fails"]:
                    raise OSError("down")
                return [tuple(x) for x in lastfm if x[0] >= int(since)]

            def run(args, **kw):
                if "pgrep" in args[0]:
                    return types.SimpleNamespace(returncode=int(step["library"] == "closed"))
                cols = {f: [t[f] for t in tracks] for f in audit.FIELDS}
                return types.SimpleNamespace(returncode=int(step["library"] == "error"), stderr="broken",
                                             stdout=json.dumps(dict(cols, same=True)))

            def transport(url, data, timeout):
                form = dict(urllib.parse.parse_qsl(data.decode("ascii"), keep_blank_values=True))
                a = answer(r, form)
                step["answers"].append({k: v for k, v in a.items() if k != "codes"})
                n = sum(k.startswith("track[") for k in form)
                step["posts"].append([[form["timestamp[%d]" % i], form["track[%d]" % i]] for i in range(n)])
                got = a.get("codes") or (["0"] * n if a.get("exception") and r.random() < .5 else ["1"] * n)
                for i in range(n):
                    if got[i] == "0":
                        lastfm.append((int(form["timestamp[%d]" % i]), form["track[%d]" % i], form["artist[%d]" % i]))
                if a.get("exception"):
                    raise OSError("sk")
                return a["status"], a["body"].encode()

            for i, approve in step["decide"]:
                ledger.decide(db, [i], approve, cfg["sending_enabled"])
            if not stopped.exists():  # the order of run.py --auto
                db.executescript(ledger.SCHEMA)
                own = [dict(start=x[0], title=x[1]) for x in
                       db.execute("SELECT ts,title FROM scrobbles WHERE status IN ('sending','sent','unknown')")]
                with mock.patch.object(history, "fetch", fetch):
                    history.update(db, own)
                with mock.patch.object(audit.subprocess, "run", run):
                    shadow.begin(db)
                    audit.snapshot(db)
                listener = shadow.Listener(events)
                shadow.add_mac(db, listener)
                shadow.add_counts(db, listener, [], None, None)
                send.resolve_unknown(db, db.execute("SELECT ts,title,artist FROM lf").fetchall())
                ledger.promote(db, cfg, step["app_running"])
                send.send_pending(db, cfg, transport=transport)
            step["stopped"] = stopped.exists()
            step["tables"] = {t: [list(x) for x in db.execute(f"SELECT {c} FROM {t} ORDER BY rowid")] for t, c in TABLES.items()
                              if db.execute("SELECT 1 FROM sqlite_master WHERE name=?", (t,)).fetchone()}
            steps.append(step)
    return {"name": f"timeline_{seed}", "what_it_protects": "the same decisions as Python over many runs",
            "input": {"kind": "timeline", "config": cfg}, "expected": {"steps": steps}}


if __name__ == "__main__":
    folder, first, count = Path(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
    folder.mkdir(parents=True, exist_ok=True)
    total = {}
    for seed in range(first, first + count):
        c = case(seed)
        if sys.argv[5:] == ["last"]:
            for step in c["expected"]["steps"][:-1]:
                del step["tables"]
        (folder / (c["name"] + ".json")).write_text(json.dumps(c, ensure_ascii=False), encoding="utf-8")
        for x in c["expected"]["steps"][-1]["tables"]["scrobbles"]:
            key = (x[0], x[8], (x[9] or "").split(":")[0])
            total[key] = total.get(key, 0) + 1
    for k, v in sorted(total.items(), key=lambda kv: -kv[1]):
        print(v, *k)
