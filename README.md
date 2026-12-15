<p align="center">
  <img src="Resources/AppIcon.png" alt="MARC Logo" width="128" height="128" />
</p>

<h1 align="center">MARC — Multi Audio Routing Control</h1>

<p align="center">
  <strong>Control your Mac speakers, external DDC/CI display speakers (e.g. BenQ MA270U), and Multi-Output Device volume from your macOS Menu Bar, 2-key shortcuts, Magic Keyboard keys, Apple Shortcuts, and CLI.</strong>
</p>

<p align="center">
  <a href="https://github.com/sriloksagar/MARC/raw/main/dist/MARC.dmg">
    <img src="https://img.shields.io/badge/Download-MARC.dmg-0A84FF?style=for-the-badge&logo=apple&logoColor=white" alt="Download MARC.dmg" />
  </a>
</p>

> **Download:** [**MARC.dmg (Direct Download)**](https://github.com/sriloksagar/MARC/raw/main/dist/MARC.dmg) · [GitHub Releases](https://github.com/sriloksagar/MARC/releases) — Apple Silicon (`arm64`), macOS 14+

---

## Why MARC?

When you combine your built-in Mac speakers and an external monitor (such as a **BenQ MA270U**) into a macOS **Multi-Output Device**:
- macOS disables native volume keys (`🚫`) because Aggregate/Multi-Output devices and HDMI/USB-C/DisplayPort monitors do not expose CoreAudio volume controls.
- External monitors like the BenQ MA270U control speaker volume over hardware **DDC/CI** (`IOAVService`, VCP `0x62` & `0x8D`), not CoreAudio.

**MARC** bridges CoreAudio + Apple Silicon DDC/CI into one lightweight Menu Bar widget, CLI, and shortcut system.

---

## Features

- **Menu Bar Widget (`MARC.app`)** with interactive Control-Center-style volume bars:
  - **Combined** master volume bar + mute toggle
  - **Mac mini / Built-in Speakers** independent bar (CoreAudio)
  - **External Display (BenQ MA270U)** independent bar (coalesced DDC/CI over `IOAVService`)
  - **4 Sound Profiles**:
    - **Flat** — Equal `%` across active permitted outputs (`1:1`)
    - **Stereo-Mix** — Mac `75%` • Display `45%` (balanced stereo fullness, scales proportionally)
    - **Voice** — Mac `80%` • Display `20%` (centered vocal clarity)
    - **Custom** — Unlocks individual device sliders & mute buttons (locked in preset modes to prevent drift)
  - **"Detect Audio Outputs" & Auto Multi-Output**: Scans CoreAudio, `IOBluetooth`, and Apple Silicon DDC/CI (`VCP 0x62` / `0x8D`), excludes headphones (`3.5mm`, Bluetooth, USB headsets) with manual override support, automatically creates **`MARC Multi-Output`** if you haven't set up a Multi-Output Device in Audio MIDI Setup yet, and recalibrates profile ratios for your connected speakers
  - **Spatial Arrangement (`Automatic` & `Manual`)**: Arrange each speaker using **5 directional keys** (`Left`, `Up`, `Center`, `Down`, `Right`) and **Distance** (`Close`, `Normal`, `Far`)—or run **Automatic** acoustic sweeps across each speaker one-by-one using your microphone (`AVAudioEngine` + `Accelerate` DSP) to calibrate mix levels and Left/Right stereo balance automatically
  - Active audio output switcher & on-screen translucent Volume HUD
- **2-Key Global Shortcuts** (work immediately, no Accessibility permission required, fully customizable):
  - **Combined**: `⌃=` (Up) · `⌃-` (Down) · `⌃0` (Mute)
  - **Mac**: `⌃.` (Up) · `⌃,` (Down) · `⌃'` (Mute)
  - **Desktop / Monitor**: `⌃9` (Up) · `⌃8` (Down) · `⌃7` (Mute)
- **Magic Keyboard Volume Keys (`F10` / `F11` / `F12`)**:
  - Optional `CGEventTap` interception when the active output lacks native CoreAudio volume (leaves Bluetooth headphones untouched).
- **3 Apple Shortcuts** (`Shortcuts/`):
  - `Combined Volume.shortcut` · `Mac Volume.shortcut` · `Desktop Volume.shortcut`
- **CLI Tool (`marc`)**: Control profiles, levels, and mute from terminal or scripts.

---

## Installation

### Option 1: Install from `.dmg` (Recommended)
1. Download [**`MARC.dmg`**](https://github.com/sriloksagar/MARC/raw/main/dist/MARC.dmg) (or grab a tagged release from [GitHub Releases](https://github.com/sriloksagar/MARC/releases)).
2. Open `MARC.dmg` and drag **`MARC.app`** into **Applications**.
3. *(Optional)* Copy the bundled `marc` binary to `~/.local/bin/marc` (or `/usr/local/bin/marc`) if you want CLI & Apple Shortcuts support, and double-click the `.shortcut` files in `Shortcuts/` to import them into **Shortcuts.app**.
4. **First launch (unsigned/ad-hoc Gatekeeper note):** Since `MARC.app` is ad-hoc signed, macOS may block opening a browser-downloaded `.app`. Either go to **System Settings → Privacy & Security → Open Anyway**, or run:
   ```bash
   xattr -cr /Applications/MARC.app
   ```

### Option 2: Build from Source
Requirements: **Apple Silicon Mac**, **macOS 14+**, **Xcode** (or Command Line Tools with Swift 6).

```bash
git clone https://github.com/sriloksagar/MARC.git
cd MARC
chmod +x build.sh scripts/package_dmg.sh
./build.sh
```

To package a `.dmg` locally after building:
```bash
./scripts/package_dmg.sh
# Output: dist/MARC.dmg
```

---

## Optional Permissions

- **Magic Keyboard `F10` / `F11` / `F12` keys**: Grant **MARC** access under **System Settings → Privacy & Security → Accessibility**. *(Note: if you rebuild from source with ad-hoc signing, remove the old `MARC` entry with `–` and re-add it so macOS refreshes the code hash.)*
- **Apple Shortcuts (`Shortcuts/*.shortcut`)**: Enable **Shortcuts → Settings → Advanced → Allow Running Scripts**.

---

## CLI Usage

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

---

## Authors

- **Srilok Sagar** ([@sriloksagar](https://github.com/sriloksagar))
- **Antigravity** (AI Co-Author, Google DeepMind)

## License

[MIT](LICENSE)
