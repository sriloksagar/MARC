<p align="center">
  <img src="assets/Resources/AppIcon.png" alt="MARC Logo" width="128" height="128" />
</p>

<h1 align="center">MARC — Multi Audio Routing Control</h1>

<p align="center">
  <strong>Control your Mac speakers, external monitors, and Bluetooth speakers together from one macOS Menu Bar widget, your keyboard volume keys, and a clean spatial desk grid.</strong>
</p>

<p align="center">
  <a href="https://github.com/sriloksagar/MARC/releases/latest/download/MARC.dmg">
    <img src="https://img.shields.io/badge/Download-MARC.dmg-0A84FF?style=for-the-badge&logo=apple&logoColor=white" alt="Download MARC.dmg" />
  </a>
</p>

<p align="center">
  <strong><a href="https://github.com/sriloksagar/MARC/releases/latest/download/MARC.dmg">Direct Download (Latest MARC.dmg)</a></strong> · <a href="https://github.com/sriloksagar/MARC/releases">GitHub Releases</a> · Apple Silicon (<code>arm64</code>), macOS 14+
</p>

---

## Install in 3 Steps

**Or via Homebrew:**
```bash
brew install --cask sriloksagar/marc/marc
xattr -cr /Applications/MARC.app
```
> *MARC is ad-hoc signed; `xattr -cr /Applications/MARC.app` clears the Gatekeeper quarantine flag (or pass `--no-quarantine`).*

1. **Download [`MARC.dmg`](https://github.com/sriloksagar/MARC/releases/latest/download/MARC.dmg)** *(or browse all builds under [GitHub Releases](https://github.com/sriloksagar/MARC/releases)).*
2. **Open `MARC.dmg` and drag `MARC.app` into `Applications`.**
   > **First Launch (Gatekeeper):** Because MARC is ad-hoc signed, right-click `MARC.app` → **Open** *(or allow it under **System Settings → Privacy & Security → Open Anyway**, or run `xattr -cr /Applications/MARC.app`)*.
3. **Open MARC from your Menu Bar** and click **Detect Audio Outputs** — MARC automatically groups your Mac speakers, monitor, and speakers and balances them right away.

> **HDMI & Monitor Volume Note:** External display volume control uses hardware **DDC/CI** (`IOAVService`). Enable **DDC/CI** in your monitor's on-screen menu, and note that **M1 Macs, the entry-level M2 Mac mini, and the 2018 Intel Mac mini** block DDC over their built-in HDMI port — connect your monitor via **USB-C / DisplayPort** instead (a USB-C to HDMI adapter usually works).

*(Optional: Drag `marc` from the DMG to `~/.local/bin/marc` for CLI control, and double-click the files in `Shortcuts/` inside the DMG to add Apple Shortcuts.)*

---

## Why MARC?

macOS disables native volume keys (`🚫`) whenever you play audio across multiple outputs (such as your **Mac mini + external monitor**, or desk + **Bluetooth speakers**), and external displays rely on hardware **DDC/CI** rather than macOS audio sliders.

**MARC fixes that in one lightweight Menu Bar app:**

- **One Master Control + Individual Faders**: Adjust Combined Volume from the Menu Bar, your Magic Keyboard (`F10`/`F11`/`F12`), global shortcuts, or the translucent on-screen Volume HUD — with hardware-style LED dots, power toggle, and Trackpad/Mouse haptics.
- **4 Sound Modes**:
  - **Flat** — Balanced loudness across speakers.
  - **Stereo-Mix** — Full stereo blend (for example `75%` near-field Mac + `45%` monitor, with automatic headroom for high-wattage Bluetooth speakers like Marshall & JBL).
  - **Voice** — Crisp vocal clarity anchored on your near-field speaker.
  - **Custom** — Unlock per-speaker sliders and individual mutes with your own saved mix per mode.
- **3×3 Spatial Arrangement & Delay Sync**: Drag speaker tiles across a 3×3 room layout in **Manual** mode or run **Automatic** microphone calibration to align Left/Right stereo separation and keep wired + Bluetooth speakers in sync.
- **Headphone-Safe & Automatic Multi-Output**: Keeps wired/Bluetooth headphones untouched so multi-speaker routing never plays through your earbuds, and creates **MARC Multi-Output** automatically if you haven't set one up in Audio MIDI Setup.

---

<br/>

## Technical Details & Architecture

### How It Works Under the Hood

- **CoreAudio + Apple Silicon DDC/CI (`IOAVService`)**: Direct scalar volume/mute control for CoreAudio devices paired with coalesced DDC/CI (`VCP 0x62` volume, `VCP 0x8D` mute, and cached DDC reads) for external HDMI / USB-C / DisplayPort monitors.
- **Modular Wattage & Acoustic Mixing (`SpeakerAcousticClassifier` + `VolumeMixStrategy`)**: Classifies connected speakers by physical tier (`compactNearField`, `desktopDisplay`, `portableHighWatt`, `roomHighWatt`) and applies headroom scaling when mixing high-output speakers (e.g., Marshall Acton, JBL Charge) alongside desk speakers.
- **Virtual Spatial Audio DSP Driver (`MARCAudio.driver`)**: An optional CoreAudio HAL loopback plug-in (`AudioServerPlugin`) paired with a lock-minimal interleaved Float32 AUHAL ring buffer (`SpatialDSPRouter`) that activates *only* when L/R channel splitting, crossfeed, Bluetooth latency alignment (~150 ms), or software gain scaling is needed — bypassing to bit-exact native Multi-Output otherwise (`no DSP needed • mic off`), and entering standby on silence so macOS's mic indicator stays off when idle.
- **Privacy-First Acoustic Calibration (`AcousticLocator`)**: Temporarily opens a physical microphone only during **Automatic** calibration sweeps (wideband multi-band sweeps + dedicated Left/Right hardware channel checks), ignores virtual loopback devices, computes 3×3 placements, and shuts down capture immediately afterward.

### Default Keyboard Shortcuts

Work globally out of the box without Accessibility permission (fully customizable in the **Shortcuts** tab):

| Target | Volume Up | Volume Down | Mute Toggle |
| :--- | :--- | :--- | :--- |
| **Combined Volume** | `⌃=` | `⌃-` | `⌃0` |
| **Mac Built-in** | `⌃.` | `⌃,` | `⌃'` |
| **External Display** | `⌃9` | `⌃8` | `⌃7` |

- **Magic Keyboard (`F10` / `F11` / `F12`)**: Optional `CGEventTap` interception when the active output lacks native CoreAudio volume (leaves headphones untouched).
- **Apple Shortcuts (`assets/Shortcuts/`)**: `Combined Volume.shortcut`, `Mac Volume.shortcut`, and `Desktop Volume.shortcut`.

### Optional Permissions

- **Accessibility** *(optional)*: Required only if you enable **Magic Keyboard Keys (`F10`/`F11`/`F12`)** in the **Shortcuts** tab. *(If rebuilding ad-hoc from source, remove any stale `MARC` entry with `–` and re-add it so macOS refreshes the code signature.)*
- **Microphone** *(optional)*: Requested only when running **Automatic** Spatial calibration; capture is torn down immediately when calibration finishes.
- **Shortcuts**: Enable **Shortcuts → Settings → Advanced → Allow Running Scripts** to run the included `.shortcut` files.

### Build from Source

Requires **Apple Silicon Mac**, **macOS 14+**, and **Xcode** (or Command Line Tools with Swift 6).

```bash
git clone https://github.com/sriloksagar/MARC.git
cd MARC
chmod +x build.sh app/scripts/package_dmg.sh
./build.sh
```

Run tests and package `.dmg` *(running `swift test` requires full **Xcode**, since `XCTest` is not included in standalone Command Line Tools)*:

```bash
swift test --disable-sandbox
./app/scripts/package_dmg.sh   # Output: dist/MARC.dmg
```

### CLI Usage (`marc`)

```bash
marc list
marc detect
marc status
marc mode stereo-mix      # flat | stereo-mix | voice | custom
marc combined up 10
marc mac set 75
marc desktop down 5
marc device "BenQ" 45
marc combined toggle-mute
```

### Repository Layout

- `app/` — Swift package sources (`MARCCore`, `MARCApp`, `MARCCLI`), HAL plug-in driver (`Driver/MARCAudio`), unit tests (`Tests/MARCCoreTests`), and build/packaging scripts (`scripts/`).
- `assets/` — App icons, bundled `Montserrat-BoldItalic` font (`Resources/`), and signed Apple Shortcuts (`Shortcuts/`).
- `.github/` — GitHub Actions release workflow (`release.yml`).

---

## Authors & License

- **Srilok Sagar** ([@sriloksagar](https://github.com/sriloksagar))
- **Antigravity** (AI Co-Author, Google DeepMind)

Licensed under the [MIT License](LICENSE).
