# Lastest.fm

Lastest.fm is a Mac menu bar app that scrobbles Apple Music to [Last.fm](https://www.last.fm). It records what you play on your Mac as you play it. It also works out what you played on your iPhone and iPad from the play counts in your Music library.

**Status: v0.1 beta.** It has been used on one Mac so far, so expect rough edges. If something looks wrong, please [open an issue](https://github.com/phronese/lastest.fm/issues).

![The popover: what is scrobbling now, the scrobbles of today and this week, and recent tracks](docs/screens/popover.png)

## What makes it different

- Mac plays are recorded live.
- iPhone and iPad plays are derived from play counts that went up in your Music library. You need no app on those devices.
- Both are compared with your Last.fm history before they are sent, by song and time. This keeps most doubles out, but it cannot catch every one.
- A play that looks doubtful is held until you approve or skip it. So is a play on iPhone or iPad whose time is only an estimate.

## How it works

1. While the app runs, the Music app on your Mac tells it when a track starts, pauses or stops.
2. Now and then it reads the play counts in your Music library. A count that went up, and that your Mac did not cause, is a play on another device.
3. It compares each play with your Last.fm history and with its own record.
4. Plays that pass are sent to Last.fm. Doubtful ones wait for you.

## Features

- Menu bar popover that shows what is scrobbling now
- Scrobbles today and this week
- Recent tracks, with cover art from Music and Apple
- Review of held plays
- Sign in with Last.fm in your browser
- Your own API key, optional in the download
- Pause
- Launch at login
- A message when there is a new version

## Requirements

- A Mac with Apple silicon and macOS 14 or later. Only macOS 27 has been tested.
- Apple Music.
- For iPhone and iPad plays: Sync Library turned on.
- The Music app open on the Mac now and then, so that play counts from your other devices arrive.
- A Last.fm account.

## If you also use the Last.fm app

The official Last.fm app for Mac scrobbles what you play on your Mac too. While it is running, Lastest.fm leaves those plays to it, so that they are not scrobbled twice. They show "Left to Last.fm app" in the list and are not sent later. iPhone and iPad plays are still scrobbled by Lastest.fm.

To let Lastest.fm scrobble your Mac plays, quit the Last.fm app and make sure that it does not start again when you log in.

## Limits

- iPhone and iPad plays can arrive up to a day late.
- Only tracks in your library are seen on iPhone and iPad.
- Skipped songs are not seen.
- If a track was played more than once on iPhone or iPad, only the time of the last play is known. The times of the others are estimates, so those wait for your approval.
- Use it on one Mac per Last.fm account.
- Turn off other scrobblers for Apple Music, or plays may be counted twice.

## Install

### Download

1. Get the zip from the [newest release](https://github.com/phronese/lastest.fm/releases/latest) and open it.
2. Move Lastest.fm to your Applications folder and open it.
3. Follow the steps in the window. Nothing you played before this is sent.

The app is signed and notarised by Apple.

### Build from source

You need Xcode (developed with Xcode 27) and your own Last.fm API key.

```sh
./App/build.sh
```

The app is written to `build/Lastest.fm.app`. This build is signed for your own Mac only.

When you connect to Last.fm, enter your own API key and shared secret in the app. Never commit them.

## API key

- The download uses a shared key. Last.fm limits it to 50,000 requests a month for all users together.
- If you have Last.fm Pro, please use your own key.
- Building from source needs your own key. Under Last.fm's current rules, getting one needs Pro.

You can apply for a key on the [Last.fm API account page](https://www.last.fm/api/account/create).

## Permissions

| Permission | Why |
| --- | --- |
| Control Music (Automation) | To read play counts and cover art from your library. |
| Keychain | To store your Last.fm sign-in and, if you add one, your own API key. |
| Login item (optional) | To start the app when you log in. |
| Notifications (optional) | To tell you about problems and about plays that wait for you. macOS asks at the first one. |

## Privacy

Your library and listening record stay on your Mac. What leaves it:

- **Last.fm:** sign-in, requests for your history and profile, and the plays you scrobble.
- **Apple (optional):** when Music has no cover for a track, the artist and the album or title are sent to Apple's search to find one. You can turn this off.
- **GitHub (optional):** once a day the app asks for the newest version. You can turn this off.

There are no analytics and no tracking.

## Screenshots

The songs and artists are made up.

| Review of held plays | Account settings |
| --- | --- |
| ![Plays that wait for a decision, each with Scrobble and Skip](docs/screens/review.png) | ![Account, API key and requests this month](docs/screens/account.png) |

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).

## Disclaimer

Independent project, not affiliated with or endorsed by Last.fm. Last.fm is a trademark of Last.fm Limited.

Scrobbling and listening history are provided by [Last.fm](https://www.last.fm).

## Licence

[MIT](LICENSE)
