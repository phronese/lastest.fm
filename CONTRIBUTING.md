# Contributing

## Build

You need a Mac with Apple silicon and Xcode (developed with Xcode 27). There are no third-party dependencies.

```sh
./App/build.sh
```

## Test

```sh
for dir in App Packages/LastestPlays Packages/LastestCounts Packages/LastfmClient Packages/LastestEngine; do
  swift build --package-path "$dir" && swift test --package-path "$dir" || break
done
./scripts/check-personal-data.sh
```

Tests must never call Last.fm. Use the fake transport.

## Data and keys

- Fixtures are synthetic only. Make up artists, tracks and ids. Never copy from a real library or history.
- No personal data: no home-folder paths, usernames, email addresses, device ids, keys or secrets.
- Generated keys go in a file named `Secrets.generated.swift`. Git ignores it everywhere (`**/Secrets.generated.swift`). Local settings go in `*.xcconfig.local` or `.env`, also ignored.

## Code style

- Simple Swift: value types first, structured concurrency, Swift Testing, and match the code around your change.
- Text people read is plain English in sentence case, without em dashes.
