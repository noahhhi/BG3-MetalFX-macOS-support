# BG3 MetalFX for macOS · v1.1.0

[简体中文](README.zh-CN.md) · [Download v1.1.0](https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/tag/v1.1.0) · [Measurements and build instructions](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/docs/validation.md)

Use **Options → Video → Upscaling → MetalFX** in the native macOS Steam version of *Baldur’s Gate 3*. Adjust the render scale from **34% to 100%** in one-point increments on supported configurations. At **100%**, MetalFX Temporal runs with equal input and output sizes for native-resolution anti-aliasing.

### Before installing

- Apple Silicon, macOS 26 or newer, Metal 4 temporal scaling support and an HDR-capable display. The launcher requests HDR. Only HDR was tested.
- Native Steam game **4.1.1.7854485** (App ID 1086940), with one matching game installation and a single eligible Steam account. The launcher checks the original executable’s SHA-256 and version. Other game builds, Windows, CrossOver and GOG are unsupported.
- Launch the original game once. Set CAS and upscaling sharpness to zero, disable sharpening and select **Borderless Window**. Keep display sync on with triple buffering when testing adaptive presentation. Quit both the game and Steam completely.
- Moving from the older .pkg or .pak version? Use its own uninstaller first. Keep a copy of any custom launch options. This installer accepts an empty or missing option, `-NoLauncher YES`, or `-NoLauncher YES -continueGame`. It refuses other wrappers, an old BG3MetalFX.pak and unmanaged installs.
- This unofficial build is ad-hoc signed and has no Apple notarization. Review scripts before running them. Use a normal user account. No sudo, Python or Xcode is needed to install.

### Install

```sh
curl -qfsSL https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0/install.sh | /bin/sh
```

The script verifies the pinned ZIP digest before extracting it and checks the package files and code signatures. Start Steam and click **Play** in your library. The mod skips the Larian launcher and retains the supported continue-game option if it was already present. To check the download without installing, replace `/bin/sh` after the pipe with `/bin/sh -s -- --verify`.

**Manual installation.** From the [Release](https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/tag/v1.1.0), save `BG3-MetalFX-v1.1.0-arm64.zip` and `SHA256SUMS.txt` together. Open Terminal in that directory and run these steps. Stop if verification fails.

```sh
grep '  BG3-MetalFX-v1.1.0-arm64.zip$' SHA256SUMS.txt | shasum -a 256 -c - &&
ditto -x -k BG3-MetalFX-v1.1.0-arm64.zip . &&
cd BG3-MetalFX-v1.1.0-arm64 &&
/bin/sh ./install.sh
```

### Playing

| Setting | Input per axis | Behavior |
| --- | ---: | --- |
| Ultra Quality | 76.9% | 1.30× |
| Quality | 66.7% | 1.50× |
| Balanced | 58.8% | 1.70× |
| Performance | 50% | 2.00× |
| Custom | 34–100% | Integer slider. The minimum depends on device limits and dimensions. |

The slider rounds preset labels. Quality shows 67 while keeping the preset’s exact 1.50× scale. Lower scales trade detail for speed. **⌥⌘M** toggles an optional panel with the percentage and actual render dimensions. **⌥⌘[ / ⌥⌘]** change the scale by one point. The additional panel uses Chinese text. The in-game controls include English and Simplified Chinese strings.

MetalFX uses and locks the engine’s TAA path. Selecting **Off** returns control to the previous AA option. Custom ratios and AA history are session-local. Normal in-game settings can still be saved by BG3. The renderer corrects texture sampling for the actual input ratio, handles hair coverage in temporal history, and suppresses extra sharpening. It leaves the user’s frame limit alone.

**Display fit.** At startup, the mod checks the chosen display’s safe area and modes. On a notched built-in display it chooses a full-width area below the camera and aligns the Metal view and input coordinates. Other displays use their current full dimensions, including ultrawide and portrait modes. No desktop display mode or refresh rate is changed. Restart after moving to a different display. Close overlays while testing Direct to Display.

### Results and limits

On an M4 Pro MacBook Pro with the 3456 × 2234 internal display, the game used **3456 × 2160** below the camera. The Steam Quality test averaged **42.76 FPS** with a **2.03 ms** frame-interval standard deviation. In a separate Instruments trace, all **303** attributed surfaces went direct to display and all **306** swaps aligned with VSync. Performance averaged **56.04 and 57.37 FPS** in two windows. These are single-scene results. No universal frame rate, native-quality equivalence or absence of tearing is guaranteed. No high-speed camera or optical measurements were used. MacBook Air and external displays still need physical validation. [Full method and exceptions](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/docs/validation.md)

### Uninstall or repair

Quit the game and Steam first. Use the following command, or run `/bin/sh ./uninstall.sh` inside the extracted ZIP.

```sh
curl -qfsSL https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0/uninstall.sh | /bin/sh
```

The installer keeps a SHA-256-verified private backup of Steam’s local configuration in `~/Library/Application Support/BG3MetalFX/SteamBackups`. Keep these files private. It changes only BG3’s launch option and installs the native runtime in the adjacent `SteamPlayer` folder. Uninstall restores the managed launch option and removes the managed runtime, leaving backups, unrelated Steam settings, the game bundle and saves intact. It does not undo changes made inside the game.

- **Game updated or Play does nothing.** Run `./bg3-installer status` from the extracted package. For startup diagnostics run `./runtime/bg3-metalfx --dry-run`. Re-run install to repair a missing managed file or reset option on a supported build. For a new executable hash, uninstall and wait for a matching release.
- **Sharpening check failed.** Use the original game to set sharpening and upscaling sharpness to zero and disable CAS. The launcher expects zero CASEnabled and CASSharpness in graphicSettings.lsx. UpscaleSharpness may be absent or zero.
- **Steam option conflict.** Back up current options and resolve the conflict before retrying. Avoid replacing the entire Steam configuration with an old snapshot.
- **macOS blocks the download.** Check the hash and provenance. Follow Apple’s guidance on [opening apps safely](https://support.apple.com/en-us/102445). Do not disable system protections.

### Why a native package?

A .pak can carry game data and localization. MetalFX requires access to render targets, motion, depth and jitter, plus native control of Metal presentation. A data package alone cannot provide those hooks. This release ships a native launcher and dynamic library, including menu changes and translations. It needs no Mod Manager entry or game binary patch on disk. Steam Overlay and other injection tools are not validated together.

The [project license](LICENSE) is MITNC-1.0. Portions of the native code are derived from [AndrewTriesToCode/bg3mfx](https://github.com/AndrewTriesToCode/bg3mfx) under its [MIT license](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/runtime-src/upstream/LICENSE). This independent mod contains no game assets. *Baldur’s Gate 3* belongs to Larian Studios. MetalFX is Apple technology.
