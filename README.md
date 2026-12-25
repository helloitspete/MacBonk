# MacBonk

Run the Windows Steam edition of [Megabonk](https://store.steampowered.com/app/3405340/Megabonk/) on Apple silicon using CrossArch and MetalSharp Wine. The launcher configures Steam and your local installation. CrossArch translates the shipped game code as it runs, so setup has no game compilation step.

## Requirements

- Apple silicon and macOS 27 or later.
- Online setup and a Steam account with access to the Windows edition of Megabonk.

## Set up and launch

Download [MacBonk v0.2.0](https://github.com/helloitspete/MacBonk/releases/tag/v0.2.0), extract the ZIP, and open `MacBonk.app`. It locates MetalSharp Wine 17.0 or downloads and verifies the pinned arm64 release automatically. It also downloads Valve's Windows Steam installer and sets it up privately.

> [!IMPORTANT]
> **First launch on macOS.** The v0.2.0 release is ad-hoc signed and unnotarized, so macOS may block it the first time. If you downloaded MacBonk from the GitHub release above and see this warning:
>
> 1. Double-click `MacBonk.app` once and dismiss the warning.
> 2. Open **System Settings → Privacy & Security** and scroll down to **Security**.
> 3. Next to the message about MacBonk, click **Open Anyway** and confirm. macOS may ask you to authenticate.
>
> You can also [build the app locally](#build-the-app). [Apple’s first-launch instructions](https://support.apple.com/en-us/102445)

1. Sign in inside the Steam window. Steam handles the request to install Megabonk. Click **Install** if the request needs to be reopened.
2. If Steam requires a purchase, use **Steam Store**, then click **Refresh Library** to reopen the game's Steam library page and refresh installation status. Steam makes the access decision.
3. Choose a display setting and click **Play**. MacBonk requests CrossArch and uses Mullion. Leave **Display** on **Game settings** to use the game's own settings. The optional Metal HUD displays performance without enabling per-frame logging.
4. Quit the game before ending the Steam session so Steam has time to sync any cloud saves.

### Steam privacy

MacBonk leaves authentication to Valve's client. It does not read login fields, Steam IDs, passwords, or tokens. The Windows prefix and Steam client live on an encrypted temporary volume whose key is generated per session. MacBonk detaches the volume when the session ends or the app exits, and removes the encrypted image. Sign in again to start a new session. Steam may keep activity and cloud data on its servers.

The cached runtime, installed game files, pending game downloads, and MacBonk graphics preferences remain. Local game saves in the disposable prefix end with the session, so use Steam Cloud for progress you want to keep.

### Download size

The launcher ZIP is small. The first automatic Wine download is about 1.63 GB, and the installed runtime uses about 3.6 GiB. Steam and Megabonk are downloaded separately. MetalSharp's official arm64 app includes extra compatibility components, including a Linux engine. FEX is a CPU translator used within compatibility runtimes, and still needs Wine to run Windows Steam. [MetalSharp Wine](https://github.com/metalsharp/MetalSharp-Wine) · [FEX](https://fex-emu.com/)

### Build the app

On Apple silicon with Xcode and a macOS 27 SDK:

```sh
./scripts/package-app 0.2.0
ditto -x -k dist/MacBonk-v0.2.0-arm64.zip dist
open dist/MacBonk.app
```

The build writes the app ZIP and SHA-256 checksum to `dist/`. The local build is ad-hoc signed. To package with a local copy of the original signed arm64 runtime, set `MACBONK_BUNDLE_WINE_APP` to its app path. The resulting `-bundled.zip` includes Wine and skips the first-run Wine download.

### Sign and notarize a release

Import an Apple **Developer ID Application** certificate and its matching private key into Keychain. Store notarization credentials in a local `notarytool` Keychain profile. [Apple's notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution/)

```sh
MACBONK_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
MACBONK_NOTARY_PROFILE='MacBonk' \
./scripts/package-app 0.2.0
```

The script signs with hardened runtime and a secure timestamp, submits the app to Apple, and staples the accepted ticket. It verifies the extracted release ZIP before writing the distribution files.

## Warmed benchmark

On an Apple M5 Pro running macOS 27.2.1 and MetalSharp Wine 17.0, Mullion averaged about 27% more FPS than D3DMetal and had fewer long frames. Both runs used CrossArch, Direct3D 11, a 1280 × 720 window, identical higher graphics settings, V-Sync off, and a 300 FPS limit. The table covers seconds 45–75 after the gameplay scene loaded in one manually played round per backend.

| Metric | D3DMetal reference | Mullion |
| --- | ---: | ---: |
| Average FPS | 205.1 | 259.6 |
| 99th-percentile frame interval | 8.33 ms | 7.02 ms |
| Frames over 16.7 ms | 11 | 3 |
| Frames over 25 ms | 2 | 1 |
| Longest frame interval | 33.33 ms | 34.51 ms |

At the original graphics settings, warmed Mullion averaged 120.0 FPS with zero frames over 25 ms, compared with 113.6 FPS and five in the earlier baseline. The higher-graphics comparison uses a different FPS limit and V-Sync setting, so those results cannot isolate the effect of warm-up.

## Where the files live

MacBonk caches the runtime and Steam-managed game data under `~/Library/Application Support/MacBonk`. Temporary Steam sessions use their own encrypted volume. The app leaves existing Steam installations and legacy MacBonk prefixes in place.

## Troubleshooting

- **Game missing.** Click **Open Steam** and check its Windows library. If the client already has the game files from another MacBonk session, click **Install** to let Steam discover and verify them.
- **Setup fails.** Check your connection and disk space, then click **Start Steam Session**. The download can be reused after Wine is installed.
- **Full screen or resolution.** Choose **Game settings** if you want Megabonk's own video configuration to control the display.
- **Checking CrossArch.** The runtime can fall back to FEX if CrossArch fails to load. Confirm the active translator in the runtime diagnostics before comparing performance. [MetalSharp Wine release notes](https://github.com/metalsharp/MetalSharp-Wine/releases)

MacBonk is an unofficial launcher. It contains only launcher code and documentation. Megabonk, Steam, and MetalSharp Wine are supplied separately by their respective publishers.
