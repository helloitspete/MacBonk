# MacBonk

Run the Windows edition of [Megabonk](https://store.steampowered.com/app/3405340/Megabonk/) on Apple silicon using CrossArch and Mullion. Macbonk uses DepotDownloader to fetch the game from Steam, then launches it directly through MetalSharp Wine.

## Requirements

- Apple silicon and macOS 27 or later.
- An internet connection for setup, a Steam account that owns Megabonk, and the Steam mobile app to scan the sign-in code.

## Set up and launch

Download [Macbonk.zip](https://github.com/helloitspete/MacBonk/releases/latest/download/Macbonk.zip), extract it, and replace your existing `Macbonk.app` to update.

Macbonk checks GitHub for launcher updates when it opens. **Check for Updates** also checks Steam for a newer Megabonk build when the game is installed. Choose **Update and Relaunch** for a launcher update or **Update Megabonk** to download the latest game files using your saved Steam sign-in, or scan a QR code if needed. Older installs may need one game update to start tracking the Steam depot version.

> [!IMPORTANT]
> **First launch on macOS.** The app is ad-hoc signed and unnotarized. If macOS blocks the app on first launch:
>
> 1. Double-click the app and dismiss the warning.
> 2. Open **System Settings → Privacy & Security** and scroll down to **Security**.
> 3. Next to the message about Macbonk, click **Open Anyway** and confirm. [Apple’s first-launch instructions](https://support.apple.com/en-us/102445)

1. Click **Download Megabonk**. Macbonk reuses your saved Steam sign-in. If a QR code appears, scan it with the Steam mobile app and approve the sign-in. Steam checks access to the Windows game files. If Steam denies access, use **Steam Store** to buy Megabonk or try again with the account that owns it.
2. Open the settings cog. Under **Setup**, use **Locate…** to select an existing arm64 MetalSharp Wine app or **Download MetalSharp Wine** to install it. Macbonk also checks standard locations.
3. Choose the resolution and display mode, then click **Play Megabonk**. **Game settings** leaves that setting to Megabonk. The optional Metal HUD is available in Settings.

### Privacy and saves

When you’re signed in, Macbonk passes the saved Steam session to DepotDownloader through a private pipe. The saved session is kept in macOS Keychain. DepotDownloader’s working directory and temporary files live on a disposable encrypted volume that Macbonk removes after completion or cancellation. If there is no saved session or Steam rejects it, Valve handles QR approval in the Steam mobile app.

Macbonk keeps the game files, Wine runtime, graphics preferences, and a separate Wine prefix for gameplay. The direct launch uses local saves. Steam achievements and the Steam overlay require a compatible Steamworks client session.

### Report a problem

Downloads reuse the Steam sign-in shown in the launcher. If Steam asks you to scan a QR code, approve it in the Steam mobile app using the account that owns Megabonk.

Open the settings cog and choose **Report a Bug**. Select **Include diagnostics** to add any recorded issues to the GitHub draft. Diagnostics cover Steam sign-in, Steam Cloud sync, Megabonk downloads, update checks and installs, MetalSharp Wine setup, and game launch. Reports contain predefined stages and error categories. Macbonk excludes account and device details, paths, credentials, and raw logs. For a QR issue, describe whether the code appeared and whether the mobile app confirmed approval.

See the [diagnostic code reference](docs/diagnostics.md) for the meaning of each code.

### Steam Cloud

Opt in with **Sign In with Steam** and scan the QR code with the Steam mobile app. Macbonk stores the reusable Steam Cloud session in macOS Keychain and shows the signed-in username and last confirmed sync time in your local time. **Log Out** removes the saved session from this Mac. Game downloads and updates can reuse this same sign-in.

Macbonk syncs before play and after a normal game exit. **Re-sync** checks both copies on demand. If only one copy changed since the last confirmed sync, Macbonk transfers that copy. If both changed or there is no common baseline, it shows both timestamps and asks which to keep. If Steam Cloud is empty, only choose **Upload Mac Save** if the local progress belongs to the signed-in account. Cancel leaves both copies alone. Each transfer backs up the save it replaces beside the `CloudDir` folder. Steam Cloud uploads are checked against the saved server revision before and after transfer. [SteamKit source](https://github.com/SteamRE/SteamKit/tree/3.5.0) · [QRCoder source](https://github.com/Shane32/QRCoder/tree/v1.6.0)

### Download size

The app ZIP includes the Apple silicon builds of DepotDownloader and the Steam Cloud helper. The Windows game download is about 171 MiB. If Macbonk needs to fetch MetalSharp Wine during setup, that download is about 1.63 GB and uses about 3.6 GiB installed. [DepotDownloader source and Macbonk patch](third-party/) · [Megabonk Windows depot](https://steamdb.info/depot/3405342/) · [MetalSharp Wine](https://github.com/metalsharp/MetalSharp-Wine)

### Build the app

On Apple silicon with Xcode, a macOS 27 SDK, the .NET 10 SDK and MinGW-w64 (for the Wine display query):

```sh
macbonk_version=$(git describe --tags --abbrev=0 --match 'v[0-9]*')
./scripts/package-app "${macbonk_version#v}"
ditto -x -k dist/Macbonk.zip dist
open dist/Macbonk.app
```

The build writes `Macbonk.zip` and its SHA-256 checksum to `dist/`. The version appears in the app’s metadata. The local build is ad-hoc signed. To package with a local copy of the original signed arm64 runtime, set `MACBONK_BUNDLE_WINE_APP` to its app path. The resulting `Macbonk-bundled.zip` includes Wine and skips the first-run Wine download.

### Sign and notarize a release

Import an Apple **Developer ID Application** certificate and its matching private key into Keychain. Store notarization credentials in a local `notarytool` Keychain profile. [Apple's notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution/)

```sh
macbonk_version=$(git describe --tags --abbrev=0 --match 'v[0-9]*')
MACBONK_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
MACBONK_NOTARY_PROFILE='MacBonk' \
./scripts/package-app "${macbonk_version#v}"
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

Macbonk keeps the runtime, downloaded game, and gameplay prefix under `~/Library/Application Support/MacBonk`. The normal download goes to `GameFiles/Megabonk`. The launcher also recognizes complete game files previously installed under `GameFiles/common/Megabonk`.

## Known issues

- **In-game leaderboards** can stay on the loading spinner. Macbonk does not load Global or Friends rankings in the client-free game session.
- **Steam achievements** are unavailable in Macbonk. In-game unlocks still carry over with Megabonk’s save files.
- **Steam Cloud uploads** with changed progress still need broader testing. A live import and the pre- and post-game checks were verified with a Steam account.

## Troubleshooting

- **QR code expires.** Wait for the refreshed code or cancel the download and try again.
- **Steam denies access.** Check that the account approving the QR sign-in owns Megabonk.
- **Full screen or resolution.** Display changes in Macbonk apply on the next launch. Choose **Full screen** for borderless play at the full display size, or **Game settings** to let Megabonk choose the mode. Windowed play retains your preferred resolution. Macbonk aligns the game’s local video preferences on the primary display and keeps the original configuration beside it as `config.json.macbonk-original`. Choose **Game settings** to leave those preferences alone.
- **Checking CrossArch.** MetalSharp can fall back to FEX if CrossArch fails to load. Confirm the active translator before comparing performance. [MetalSharp Wine release notes](https://github.com/metalsharp/MetalSharp-Wine/releases)

Macbonk is an unofficial launcher. Megabonk and MetalSharp Wine are supplied separately by their respective publishers.
