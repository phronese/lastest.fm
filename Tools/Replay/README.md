# Replay

Checks whether the Swift engine decides the same as the old Python engine, on a recording of real use. It is a tool for developers, not part of the app.

It starts the Swift engine on an empty data folder and steps through every run the Python engine made. Before each run it gives the engine what Python had at that moment: the clock, the events of the Mac listener, the library snapshot and the Last.fm history. Then it compares both ledgers row by row.

Nothing is sent. Last.fm is a stand-in inside the tool, the keys are made up, and the recording is only read.

## Make a recording

Work on copies, outside this repository. They hold your listening history.

```sh
mkdir recording
sqlite3 -readonly "$OLD/state/lastest.db" ".backup recording/lastest.db"
cp "$OLD/state/mac-events.jsonl" "$OLD/state/shadow.log" "$OLD/config.json" recording/
```

`$OLD` is the folder of the Python engine. Two optional files describe what the ledger does not record:

- `schedule.json`: when sending was on, as `[{"from": 1800000000, "sending": true, "promoteLimit": 1}]`. Without it sending is on from the first scrobble that was sent, with no limit.
- `hand.json`: held plays that a person approved or dismissed, as `[{"before": 1800000000, "source": "counts", "ts": 1799990000, "title": "Song", "artist": "Band", "approve": true}]`. `before` is the end of the first run after the decision. Used with `--hand`.

## Run

Always build for release. A debug build of the engine never sends, also not to the stand-in.

```sh
cd Tools/Replay
swift build -c release
REPLAY="$(swift build -c release --show-bin-path)/Replay"
"$REPLAY" run recording output-1                                              # as Python did it
"$REPLAY" run recording output-2 --hand                                       # with the decisions made by hand
"$REPLAY" run recording output-3 --hand --refresh-history --prune --hold-estimates --closed-loop  # with the settings of the app
"$REPLAY" run recording output-4 --start python.db --from 1800000000          # take over a ledger halfway
```

Each output folder must be new. The last line gives the number of rows that differ and the number of runs that went differently. `Replay` without arguments lists all options.

With the settings of the app, differences are expected: `--hold-estimates` holds iPhone and iPad plays with an estimated time, which Python sends.

`Replay read-library library.json copy-of-lastest.db` reads the real Music library once, with the reader of the app, and compares it with the `lib` table of the copy. Make the copy right before or after. It never writes to Music.

## What it cannot show

- Whether the Last.fm desktop app was running. It is taken to be closed.
- Dates of a track from before its first recorded change. They are only known to be older.
- The exact time of a run in which nothing happened, and the listener's heartbeat. They are taken from the log line, to within some seconds.
- The recorder. The events come from the file that the Python project's listener wrote.
- Network errors while sending, and answers in which Last.fm refuses a play.
