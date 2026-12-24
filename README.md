# MacBonk

Run the Windows Steam edition of [Megabonk](https://store.steampowered.com/app/3405340/Megabonk/) on Apple silicon using CrossArch and MetalSharp Wine. The launcher configures Steam and your local installation. CrossArch translates the shipped game code as it runs, so setup has no game compilation step.

## Requirements

- An Apple silicon Mac running macOS 27 or later.
- The **arm64** [MetalSharp Wine release](https://github.com/metalsharp/MetalSharp-Wine/releases), version 17.0 or later. Place `MetalSharp-Wine.app` in `/Applications` or `~/Applications`.
- A Steam account with access to the Windows edition of Megabonk. Steam installs and verifies the game on your Mac.

## Set up and launch

1. Clone this repository or download it from GitHub. In Terminal, change to the `MacBonk` directory.
2. Set up Windows Steam in MacBonk’s separate Wine prefix. Keep the Steam installer’s default install location.

   ```sh
   ./macbonk install-steam
   ./macbonk steam
   ```

3. Sign in to Steam, install **Megabonk** in the default library, and let Steam finish any updates. If you already have an installation in this prefix, use **Properties → Installed Files → Verify integrity of game files**.
4. Launch Megabonk.

   ```sh
   ./macbonk play
   ```

MacBonk uses Mullion and CrossArch with your in-game graphics settings. The launcher disables the Metal HUD and per-frame logging for ordinary play. You can choose full screen in Megabonk’s display settings. Existing MacBonk-managed launch settings switch to Mullion the next time you run `./macbonk play`.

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

The default prefix is `~/Library/Application Support/MacBonk/prefix`. Steam manages the game files under `drive_c/Program Files (x86)/Steam/steamapps/common/Megabonk` inside that prefix. Keep game data, saves, and runtime downloads outside the repository. Use `MACBONK_WINE_APP` to point to an app installed elsewhere, or `MACBONK_PREFIX` to use another dedicated prefix with Steam and Megabonk in the same layout.

## Troubleshooting

- **Game missing.** Open `./macbonk steam` and check that the Windows client has installed Megabonk in its default library. The standard macOS Steam client uses a separate library.
- **Steam installer missing.** Use the [Windows installer from Valve](https://store.steampowered.com/about/) and follow the [MetalSharp Wine Steam setup guide](https://github.com/metalsharp/MetalSharp-Wine/blob/main/docs/stores/steam.md) using the MacBonk prefix above.
- **Custom launch settings already exist.** Merge `METALSHARP_CROSSARCHITECTURE=1` and `GRAPHICS_BACKEND=dxmt` into the settings under the game's `.metalsharp` folder. `launch.local.env` takes precedence over `launch.env`. Then launch the game from `./macbonk steam`.
- **Checking CrossArch.** The runtime can fall back to FEX if CrossArch fails to load. Confirm the active translator in the runtime diagnostics before comparing performance. [MetalSharp Wine release notes](https://github.com/metalsharp/MetalSharp-Wine/releases)

MacBonk is an unofficial launcher. It contains only launcher code and documentation. Megabonk, Steam, and MetalSharp Wine are supplied separately by their respective publishers.
