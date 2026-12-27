# Fixtures: behaviour of the Python engine

Each JSON file is one case recorded from the real Python functions:

```json
{"name": "...", "what_it_protects": "...", "input": {...}, "expected": {...}}
```

`name` equals the file name. `input.kind` says which function to call. All data is synthetic.

`generate.py` wrote these files. It is documentation: it needs a copy of the Python engine (`lastest/`), which is not in this repository. `python3 -B generate.py /path/to/copy [output]`.

## Conventions

- Times are Unix seconds (UTC), integer or fraction. `now` is always explicit.
- Compare fractional numbers with a tolerance of 0.001.
- `null` stands for Python `None`. In the ledger, `exact`, `baseline` and `late` are 0 or 1.
- `pid` is Music's persistent id, 16 hex digits (some cases use short stand-ins such as `"A"`).
- Text of `reason`, `warning` and `stopped` is the Python text. Swift may word it differently; the status and which guard fired must match. Python exception type names inside reasons (`request failed (TimeoutError)`) need not match.

## Name normalisation

Used for every match on title and artist (Mac play keys, counts subtraction, doubles, `resolve_unknown`):

1. Unicode NFKD decomposition (missing text counts as `""`).
2. Full case folding (Python `str.casefold`, not just lowercasing: `ß` becomes `ss`).
3. Keep only characters for which Python `str.isalnum()` is true: letters (categories L*) and numbers. Everything else is dropped: spaces, punctuation, symbols, emoji and all combining marks (M*).

The order matters: decompose first, then fold, then filter. The album is never compared. All cases are in `ledger/name_normalisation.json` (Python 3.9, Unicode 13).

| Input | Key | Note |
|---|---|---|
| `SONG!` | `song` | case and punctuation |
| `Séance` (composed or decomposed) | `seance` | accents dropped |
| `Don’t Stop`, `Don't Stop` | `dontstop` | both apostrophes |
| `Straße`, `STRASSE` | `strasse` | case folding |
| `Ø`, `Œuvre` | `ø`, `œuvre` | no decomposition, so kept |
| `ﬁre`, `Ⅻ`, `Ａｂｃ１２３` | `fire`, `xii`, `abc123` | compatibility forms |
| `x²`, `½` | `x2`, `12` | the fraction slash is dropped |
| `が` | `か` | the voicing mark is a combining mark |
| `हिन्दी` | `हनद` | vowel signs are combining marks |
| `한` | three conjoining jamo | stays decomposed |
| `!!!`, empty | `""` | an empty key title never matches a double or resolves an unknown |

In Swift: `decomposedStringWithCompatibilityMapping`, then case folding, then filter on Unicode general category (L*, N*). `lowercased()` alone is wrong (`ß`, final sigma).

## macplays/

### `kind: "build"` (`macplays.build`)

Input: `now`, and `events` in file order.

| Event field | Meaning |
|---|---|
| `at` | time the listener wrote the line |
| `event` | system event: `start`, `sleep`, `wake`, `damaged`. Absent on track events |
| `last_alive` | on `start`: last heartbeat of the previous listener, or null |
| `boot` | on `start`: boot time of the Mac (used by `gaps`, not by `build`) |
| `state` | `Playing`, `Paused` or `Stopped` |
| `name`, `artist`, `album`, `pid` | track, any may be null |
| `total_ms` | duration in milliseconds, may be null or 0 |

The heartbeat is not an event: it is the modification time of the file `listener.alive`.

Expected `plays`, oldest first:

| Field | Meaning |
|---|---|
| `start` | first `Playing` of this play; the scrobble timestamp (truncated to an integer) |
| `end` | when it ended; for an open play, now, capped at interval start + time left + 1 |
| `until` | latest moment it may have ended; later than `end` if the end was not seen |
| `title`, `artist`, `album`, `pid` | `artist` and `album` are `""` when null |
| `dur` | seconds, or null |
| `listened` | seconds, capped at `dur + 1` |
| `ok` | passes the Last.fm rule and no earlier piece of the same run-through already did |
| `hold` | null, or why a human must look (passes only thanks to a missed end) |
| `finished` | natural end: Music will have raised the play count |
| `open` | still playing at `now`; open plays are not written to the ledger |
| `key` | `[norm(title), norm(artist)]` |
| `run` | `start` of the first play of the run-through; pieces with one `run` are one listen |

### `kind: "read"` (`macplays.read`)

`content_base64` is the raw bytes of the event file (may contain invalid UTF-8). Lines are split on `\n` only and blank lines ignored. Expected: `events`.

### `kind: "periods"` (`shadow.periods`, `shadow.gaps`)

Input `events`, `alive` (heartbeat time or null). Expected `periods` = `[from, to]` in which the listener ran, `gaps` = `[from, to]` in which events may have been missed.

## counts/

A count change is one track whose play count rose between two library snapshots: `pid`, `snap_at`, `prev_snap_at`, `name`, `artist`, `album`, `dur` (seconds), `cloud`, `count_before` (null for a track not seen before), `count_after`, `played` (library last-played date, the end of the last play, or null), and optional `moved` (did the last-played date move forward in this snapshot). Without `moved`, a date counts as new only if it is after `prev_snap_at - SLACK`.

A Mac play (input of derive) has `start`, `end`, `title`, `artist`, `album`, `dur`, `listened`, `pid`, `ok`, `finished`, `open`, `key`, and optional `hold` and `run` (`run` defaults to `start`).

### `kind: "derive"` (`counts.derive`, `total_guard`, `late_guard`)

Input: `now`, `since` (Mac plays ending at or before this are never subtracted), `spent` (`[{start, pid}]`, Mac plays already subtracted), `changes`, `mac_plays`, optional `late_pids`.

Expected:

- `plays`, sorted by `(ts, title)`: `ts` (start), `title`, `artist`, `album`, `dur`, `pid`, `exact` (timestamp comes from the library date), `status` (`would_send` or `held`), `reason`, `snap_at`.
- `spent_after`: the spent map afterwards, sorted by `start`.
- `total_guard`: null, or the reason to hold the whole snapshot. The caller applies it.
- `late_guard`: only with `late_pids`: null, or the reason to hold those plays.

Order of reasons in derive (first wins): more than 5 per track, count rose without new date, same moment, new track, too old.

### `kind: "derive_sequence"`

`steps`, each like derive input; the `spent` map carries over. Expected `steps[i]` has `plays` and `spent_after`.

### `kind: "snapshot_diff"` (`audit.snapshot`)

`steps` run in order on one empty store. Step input: `at`, `tracks` (`pid`, `name`, `artist`, `album`, `dur`, `count`, `played`, `cloud`), optional `music_running: false`, `same: false` (the library changed during the read), `error`. Step expected: `result` (null = less than an hour since the last good snapshot; `skipped`; `error`; or `tracks`, `changed`, `raised`, `baseline`), `count_changes` rows written at this time, `moved_pids`.

Rules: the first snapshot is a baseline; moved means new track with a date, or date more than 1 s later than stored; a rise is `count > stored count` (null counts are 0); tracks that disappear keep their stored values; an error snapshot is recorded but is never the previous snapshot.

### `kind: "pipeline"` (`shadow.add_mac` then `shadow.add_counts`)

One whole pass. Input:

| Field | Meaning |
|---|---|
| `now`, `events` | listener events as parsed |
| `listener_alive` | heartbeat mtime, or null |
| `snapshots` | times of good library snapshots |
| `count_changes` | as above, with `moved` |
| `lastfm_history` | `{ts, title, artist}` already on Last.fm |
| `begin_at` | existing "counting starts here" marker, or null (then the smallest `prev_snap_at`, else the newest snapshot, is used) |
| `ledger_before` | rows already in the ledger |

Expected: `mac_added`; `result` (`added`, `waiting` = snapshots not yet processable, `warn`); `rows` (ledger sorted by `source, ts, title, pid`: `source`, `ts`, `title`, `artist`, `album`, `dur`, `pid`, `exact`, `status`, `reason`); `snap_done` (`snap_at`, `prev_snap_at`, `basis` = `begin`, `empty`, `listener` or `no log`, `added`, `note`); `mac_spent` (`start`, `pid`, `snap_at`).

The Python engine can also take Mac plays from a system log (`basis` `log`). That is not ported; these cases run without it, so `no log` means "the listener does not cover this period" and everything is held.

What the pass does, per snapshot, oldest first, each committed with its marker:

1. Wait if `now < snap + 120`.
2. Listener covers it if `prev >= first listener start + 900`. It then waits (up to 24 h after the snapshot) for a heartbeat or event at or after `snap`.
3. Over 2000 new plays: add nothing, warn.
4. `derive` with `since` = newest `snap_at` with basis `begin`/`log`/`no log`, minus 120.
5. Hold doubtful Mac overlaps (same track playing on the Mac, Mac play with an unclear end, other title ending at the same moment).
6. Hold doubles of Last.fm history or ledger rows (all rows except held Mac rows), then plays that overlap a listener blind spot. A play whose date is at or before `prev - 120` that survives gets the reason "reached this library late through iCloud" while staying `would_send`.
7. Late guard, then total guard.

For an exact play the blind-spot interval is `(ts, played)`, otherwise `(prev, snap)`. Blind spots: before the first period, the gaps, and after the last period if it ends before `snap`.

## ledger/

### `kind: "sequence"`

`ops` run in order on an empty ledger. `expected.results[i]` is the return of op i; `expected.rows` is the final table, `id` = insertion number (only successful inserts get one): `id`, `source`, `ts`, `title`, `artist`, `album`, `dur`, `pid`, `exact`, `status`, `reason`, `first_seen`, `sent_at`.

| `op` | Fields | Result |
|---|---|---|
| `add` | `source` (`mac`, `counts`), `play`, `status`, `reason`, `now` | true if inserted |
| `promote` | `config`, `app_running` | `{promoted, warning}` |
| `decide` | `ids`, `approve`, `sending` | number of rows changed |
| `open_held` | `now` | ids of held rows that can still be sent, oldest first |
| `counts` | | rows per status |
| `history` | `ts`, `title`, `artist` | null |

`play` has `ts` (counts) or `start` (Mac). The key is `(source, ts, title, artist)` on the raw text; `ts` is truncated, `dur` is rounded half to even (200.5 becomes 200), 0 becomes null. Statuses: `would_send`, `held`, `pending`, `sending`, `sent`, `rejected`, `unknown`.

`config`: `sending_enabled` (must be boolean true), `send_from` `{mac, counts}` (inclusive; a missing or non-numeric value means nothing for that source), `promote_limit` (integer, rows per run over both sources, mac first).

`decide` approve gives `pending` if sending is on, else `would_send`, reason `approved by hand`; refused when the listen is a double of history or a ledger row that is not held or rejected. Dismiss gives `rejected`, `dismissed by hand`.

### `kind: "find_double"` (`ledger.Known`)

Input `history`, `ledger_rows`, `counted_statuses`, `probes` (`ts`, `title`, `artist`, `dur`). Expected `found[i]`: null, `already on Last.fm` or `already in the ledger` (history is looked at first). Double: same key and `|t - ts| < 0.9 * dur`, or `< 60` without duration.

### `kind: "normalise"`

`strings` in, `normalised` out.

## send/

`srow` entries in `ledger_rows`: `source`, `ts`, `title`, `artist`, `album`, `dur`, `status`, `reason`, `sent_at`. A compact entry `{bulk: n, title, ago, status, sent_at}` means n rows, for i in 0..<n: `ts = 1800000000 - ago - n + i`, title `"<title> <i>"`, artist `Band`, album `Record`, duration 200.4. Rows get `id` 1, 2, ... in order.

### `kind: "send"` (`send.send_pending`)

Input: `config`, `keys` (fake; null = unreadable), `stopped_file`, `lock_busy`, `history_fetched_at` (last successful history fetch, or null), `history_fetch_failed_at`, `history`, `ledger_rows`, `responses` (used in turn, then everything is accepted), `runs` (`now`, optional new `history_fetched_at`). Ledger and stop flag persist between runs.

Response types: `accept_all`; `http` (`status`, `body`); `exception` (`kind` `timeout` or `connection`); `crash` (process dies during the request).

Expected per run: `result` (`sent`, `rejected`, `unknown`, `held`, `warning`, `stopped`, or `{crashed: true}`), `requests`, `stopped_file_exists`, and `rows`. Large cases have `status_counts` instead of `rows`, and requests with only `url`, `timeout`, `count`, `first_track`, `last_track`.

A request is a POST with an `application/x-www-form-urlencoded` body. `params` is the decoded body without `api_key`, `sk` and `api_sig`: `method=track.scrobble`, `format=json`, and per item i `artist[i]`, `track[i]`, `timestamp[i]`, `chosenByUser[i]=1`, `album[i]` (only if not empty), `duration[i]` (only if set). Parameter order does not matter.

Signature: sort all parameters except `format`, `callback` and `api_sig` by key (plain code point order, so `artist[10]` before `artist[2]`), concatenate key then value with no separators, append the shared secret, MD5 the UTF-8 bytes, lowercase hex. `signature_base` shows the string with `{secret}` in place of the secret; `api_sig` is computed with the fake secret.

Order inside a run: nothing if disabled or stopped; take the lock; `sending` rows become `unknown`; pending rows that are too old, in the future or without title or artist become `held`; stop if nothing pending; require a fresh history; hold doubles (known = history plus `sending`, `sent`, `unknown` rows; pending rows checked Mac first, then by `ts`, each accepted one joins the known set); load keys; post batches oldest first. Rows are committed as `sending` with `sent_at = now` before each request.

| Outcome | Rows | Run |
|---|---|---|
| exception, HTTP 5xx, unreadable body, error other than below, non-200, incomplete or reordered answer | `unknown`, never resent | stops |
| error 4, 9, 10, 13, 26 (status below 500) | back to `pending`, `sent_at` null, stop flag set | stops |
| error 29 | back to `pending`, `sent_at` null | stops |
| item code 0 | `sent` | continues |
| item code other | `rejected`, `Last.fm ignored it, code N: text` | continues; code 5 stops |

An answer is complete if it has one item per row, `accepted + ignored` equals the batch size, any item `timestamp` matches its row, and the number of code 0 items equals `accepted`.

### `kind: "sign"`

`params`, `secret` in; `signature_base`, `api_sig` out.

### `kind: "resolve_unknown"`

`unknown` rows with the same integer `ts` and normalised title as a history row become `sent`, reason `found in the Last.fm history`, `sent_at` kept or set to `ts`. The artist is not compared.

### `kind: "cycle"`

One scheduled run: `resolve_unknown` over the whole history, `promote`, `send_pending`. `app_running` means Last.fm.app is running.

### `kind: "history_update"` (`history.update`)

Input: `now`, `previous_successful_fetches`, `history_before`, `app_submissions_and_own_rows` (`{start, title}`), `fetched`, `fetch_fails`. Expected: `result` (null if less than 3000 s since the last good fetch; `{error: true}`; or `rows`, `new`, `late`, `baseline`) and `history_after`. Late: not the first fetch, `ts < previous fetch - 600`, not known before, and `(ts, title)` not among our own. It only warns. The request itself (`user.getrecenttracks`, `limit=200`, `page`, `from = now - 14 days`, all pages) has no case here.

## Constants

| Name | Value | Meaning | Source |
|---|---|---|---|
| `DUPLICATE` | 1.0 s | same notification again is noise | macplays.py |
| `LATE_STOP` | 2.0 s | previous track's stop arriving late (strictly less) | macplays.py |
| `REPLAY` | 0.9 | `Playing` again after this share of the track is a new play | macplays.py |
| `END_SLACK` | 3.0 s | short of full duration that still counts as the natural end | macplays.py |
| `STUCK` | 60.0 s | playing this far past the end: a notification was missed | macplays.py |
| `LONG_PAUSE` | 1800 s | a longer pause starts a new piece (strictly more) | plays.py |
| threshold | `min(dur / 2, 240)` s | listened needed (inclusive), `dur > 30` | plays.py |
| `SLACK` | 120 s | library clock against Mac play times | counts.py |
| `MOMENT` | 10 s | "the same moment"; also dating an unfinished Mac play | counts.py |
| `MAX_PER_TRACK` | 5 | more plays of one track in a snapshot are held | counts.py |
| `MAX_LATE_TRACKS` | 50 | more late-dated tracks in a snapshot are held | counts.py |
| `MAX_PER_SNAPSHOT` | 150 | more plays in a snapshot: all held | counts.py |
| `MAX_AGE` | 13 days | older is held | counts.py, send.py, ledger.py (`open_held`) |
| min track length | 30 s | `dur <= 30` is skipped | counts.py, plays.py |
| estimate spacing | `floor(at - dur - 1)` | start of each estimated earlier play | counts.py |
| `SLACK`, `WARMUP` | 120 s, 900 s | wait after a snapshot; listener must run this long before `prev` | shadow.py |
| `MAX_WAIT` | 86400 s | stop waiting for the listener | shadow.py |
| `TOO_MANY` | 2000 | new plays in a snapshot: add none | shadow.py |
| near-double window | `0.9 * dur`, else 60 s | two real plays are further apart | ledger.py |
| `API` | `https://ws.audioscrobbler.com/2.0/` | endpoint | send.py |
| `BATCH`, `MAX_BATCHES` | 50, 4 | per request, per run | send.py |
| `RUN_CAP`, `DAY_CAP` | 200, 600 | rows posted per run, per rolling 24 h (`sent_at > now - 86400`) | send.py |
| `HISTORY_AGE` | 7200 s | history older than this: send nothing | send.py |
| `TIMEOUT` | 30 s | request timeout | send.py |
| `AUTH_ERRORS`, `RATE_LIMIT` | 4, 9, 10, 13, 26; 29 | see table above | send.py |
| `DAYS` | 14 | history window fetched | history.py |
| `min_gap` | 3000 s | between history fetches | history.py |
| late margin | 600 s | see `history_update` | history.py |
| `min_gap` | 3600 s | between library snapshots | audit.py |
| date moved | more than 1 s | last-played date moved forward | audit.py |
| heartbeat | 30 s | `listener.alive` is touched | scrobbler/main.swift |
| `LISTENER_SILENT` | 600 s | warn that the listener is silent | run.py |
| `SNAPSHOT_LATE` | 3 h | warn that snapshots stopped | run.py |
| `EXPIRES` | 11 days | announce held plays about to expire | run.py |

Last.fm.app running is detected with `pgrep -f /Last.fm.app/Contents/MacOS/` (run.py).
