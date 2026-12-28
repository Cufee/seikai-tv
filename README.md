# Seikai TV

Browse anime, organize your watchlist and resume an episode on Apple TV or Mac. Seikai TV is a client for the Seikai v1 API. You can try the whole app locally without an account or a media library.

![Continue Watching on the tvOS simulator](docs/home.jpg)

## Try the demo

Use Xcode 27.2 with the tvOS 27 simulator or a Mac running macOS 26 or later. The demo also needs Python 3.10+ and FFmpeg with `libx264`. Xcode downloads the public Swift packages on the first build.

1. Run `python3 Scripts/demo.py` from the project root. Wait for **Demo ready**. The first run generates artwork and two three-minute clips with multiple audio tracks and subtitles.
2. Open `Seikai.xcodeproj`. Run **Seikai** on a tvOS simulator or **SeikaiMac** on your Mac.
3. After about ten seconds, choose **Continue** for **Replay Viewer**. Try **Resume**, press Down for episodes, or press Up to change the release or audio track.

The demo listens only on loopback. It shares one fictional library across clients. Restart the script to reset progress. The simulator always uses the demo address, even with a server configured.

To try skips, play **Cloudline Express** episode 3 from the beginning. Press Select at the opening (0:05), recap (0:25) or ending (2:25). Episode 4 uses mixed opening and ending markers. Other demo episodes have no markers.

| Choose an episode | Check the active release |
| --- | --- |
| ![Episode 3 selected on Apple TV](docs/episodes.jpg) | ![Player controls and video details](docs/player.jpg) |

On Mac, use the arrow keys, Return, Escape and Space for navigation, selection, Back and play/pause. Hold Return or Select for a show's menu.

## Connect to a server

You need an account on a compatible **Seikai v1** service with playback enabled. This repository contains the client and a [working API example](Scripts/demo.py), not a hosted service, production server or media catalog.

1. Copy `Local.xcconfig.example` to `Local.xcconfig` beside the project. Git ignores this file. Set `SEIKAI_HOST` to the HTTPS hostname, optionally with a port. Leave out the scheme, path and credentials. Use a trusted server that serves the API at `/v1` and pairing at `/#pair`.
2. Set `DEVELOPMENT_TEAM` and your own `SEIKAI_TV_BUNDLE_ID` or `SEIKAI_MAC_BUNDLE_ID`. Run on a physical Apple TV or Mac. An empty host selects the demo on Mac and disables connections on a physical TV.
3. Open the displayed address on your phone, sign in with a passkey and enter the code. Check the account on your TV or Mac before choosing **Continue**.

The host is part of the built app. Never put a password or token in a build setting. The app keeps its device grant in Keychain on Apple TV and in a file only your account can read on Mac, scoped to the bundle and server. **Settings → Sign Out** removes the local grant. Your library and progress stay on the server.

**Settings → Openings and Endings** lets you show a skip button, skip automatically or turn skipping off. After playback starts, the app asks your server for opening, recap and ending times. If you turn skipping off, it makes no request. If the server has no timings or doesn’t support skips, playback continues normally.

**Settings → Playback → Level Volume** plays every episode at a similar volume: one fixed gain towards −20 LUFS, without compression. A quiet episode is raised only until its peaks reach −1 dBTP, so some stay a little quieter. The app measures an episode while it plays by reading short excerpts from the rest of the file, usually a tenth to a sixth of it, and at least a third if it may be raised. It starts an excerpt only with 20 seconds of playback buffered, stops reading below 10, and remembers the result for the next time and the next episode.

On Mac, a launcher can listen for `<bundle-id>.ready` and post `<bundle-id>.quit` using Darwin notifications. To share Continue Watching with a launcher, set `SEIKAI_SHELF_FOLDER` to a dedicated folder relative to Application Support. This writes viewing history and artwork to disk. Sign out before changing the folder, server or bundle ID to remove the export. Leave the folder blank to disable sharing.

## Build and test

The project is checked in. Run `xcodegen generate` only after changing `project.yml` or adding files. To build without device signing:

```sh
xcodebuild -project Seikai.xcodeproj -scheme Seikai -configuration Release -destination 'generic/platform=tvOS Simulator' build
xcodebuild -project Seikai.xcodeproj -scheme SeikaiMac -configuration Release -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
```

For optimized unit tests, set `SIMULATOR_ID` to a disposable tvOS simulator's UDID from `xcrun simctl list devices` and run `Scripts/test_release.sh`. It generates its own playback fixtures. For remote tests, pair that simulator with a freshly started demo first, then run:

```sh
TEST_RUNNER_SEIKAI_REPLAY_UDID="$SIMULATOR_ID" xcodebuild test -project Seikai.xcodeproj \
  -scheme SeikaiUITests -destination "id=$SIMULATOR_ID" -parallel-testing-enabled NO \
  -skip-testing:SeikaiUITests/RemoteDriver
```

## License and credits

[MIT](LICENSE) covers the client, original artwork and demo. Swift Package Manager fetches [TV Kit 0.3.26](https://github.com/Cufee/tv-kit/tree/0.3.26) (MIT) and the non-GPL [MPVKit 1.1.0-n9.0.2](https://github.com/mpvkit/MPVKit/tree/1.1.0-n9.0.2) product (LGPLv3). Their licenses still apply. Before distributing a binary, check notices, corresponding source and relinking requirements for MPVKit and its dependencies, including mpv and FFmpeg.

Servers may supply episode images from [TVmaze](https://www.tvmaze.com/) under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). No third-party shows, images or media files are included.
