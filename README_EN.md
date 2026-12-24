<div align="center">

# NX789J · iOS 26.6.2 on RedMagic 10 Pro

**Running and refining iOS 26.6.2 (`23G90`) on Nubia RedMagic 10 Pro (`NX789J` / Snapdragon 8 Elite `SM8750` / Adreno 830)**

[中文](README.md) · [Screenshots](#-real-device-showcase) · [Credits](#-standing-on-the-shoulders-of-giants) · [Changes vs Upstream](#-what-we-changed-from-upstream) · [Changelog](CHANGELOG.md) · [Quick Start](#-quick-start--docs) · [Notice](NOTICE.md)

![Platform](https://img.shields.io/badge/Device-RedMagic%2010%20Pro%20(NX789J)-E11D48?style=flat-square)
![SoC](https://img.shields.io/badge/SoC-SM8750%20%7C%20Adreno%20830-0EA5E9?style=flat-square)
![iOS](https://img.shields.io/badge/iOS-26.6.2%20(23G90)-111827?style=flat-square)
![XNU](https://img.shields.io/badge/XNU-12377.121.6%20(arm64e)-4F46E5?style=flat-square)

</div>

> Selected sources for offline study. Screenshots show the development device. No flashable image is included. Redistribution review is pending. [AI guide](AI_GUIDE.md) · [Safety](DISCLAIMER.md)

---

An open community port and polish branch for the RedMagic 10 Pro. Built on the shoulders of [**GIT-LINCC**](https://github.com/GIT-LINCC/nx789j-hakios-ios26), [**UniXNU**](https://github.com/UniXNU), and the broader HakIOS / SM8750 ecosystem, this project adds and refines **Adreno 830 Metal V2 performance, RedMagic Control & 1:1 dual-wing Game Space HUD, 3-zone RGB lighting, wildcard edge-back gestures, Iris VP9/AV1 hardware decoding, native Battery Health / Developer Mode / 114 GiB Storage UI, True Tone & Night Shift, Wi-Fi 7 160 MHz, Bluetooth/AirPods pairing prompts, Apple USB Mode 1 alignment, and deep power/thermal tuning**.

## 🙏 Standing on the Shoulders of Giants

Bare-metal XNU bring-up, dual-boot, cellular/Wi-Fi/BT/sensor/camera baselines, and Metal V2 exist thanks to remarkable open-source work from across the community:

| Project / Author | Contributions & What We Built Upon |
| :--- | :--- |
| **[GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)** (**LINCC**) | **Primary upstream baseline (`v76` / `2399474`)**: bare-metal XNU `12377` on `NX789J`, DualBoot v10, 4-layer LBA write locks, VoLTE cellular, WCN7860 Wi-Fi 7, QCC2072 Bluetooth, stock-camera integration framework, Iris VPU foundation, and HFSX FPFS. See also [skyward-nx789j](https://github.com/GIT-LINCC/skyward-nx789j). |
| **[UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal)** (`breezeczz`, `filipnavara`, et al.) | **GPU companion upstream (`9ab2d5a` / PR #71–#75)**: Adreno Metal V2, WindowServer async submission, GMEM/UBWC4, and shader pipeline; plus cherry-picked Gen-agnostic fixes from PR #80/#81/#84/#87/#88. Companion repo: [chashaochang/NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830). |
| **[Mesa Turnip / Freedreno](https://gitlab.freedesktop.org/mesa/mesa)** | **Vulkan / IR3 baseline (`85fda3b`)**: Adreno Vulkan backend, IR3 compiler, and register definitions alongside [`metal2vulkan`](https://github.com/steelbrain/metal2vulkan). |
| **[Fcaing/hakios-pkr110-ios26](https://github.com/Fcaing/hakios-pkr110-ios26)** | SM8750 sibling learnings: pure-BLE AirPods `sharingd` popups & RSSI tuning, Iris multilayer HEVC-with-Alpha filtering, `AudioRemixSubscriber` re-entrancy guard, `f2fs_shrink.c`, `fast_aea_decrypt.py`, dynamic GPT tooling, and open-release audit templates. |
| **[melvincarroz/ios-hyper](https://github.com/melvincarroz/ios-hyper)** | SM8850 learnings: BT `0xFE29 -> 0x2042` scan translation, Low Power Mode hooks, cold-boot BT bind, `RENAME_SECLUDE` screen-recording fallback, DSPP PCC Night Shift & `light_colour.h` True Tone, Choicy/ElleKit ordering, dual-SIM 5G SA / dynamic DDS QMI, and AWDL integration. |
| **[HakiOS community](https://github.com/iola1999/hackios-redmi-k90-annibale)**, `superboyyy`, `oosexgang` | `hackios-redmi-k90-annibale`, `hackios-xnu-kernel`, and `hakios-arm64e-dada` SM8750 driver architecture, Linux cross-build wrappers, and modem/Wi-Fi references. |
| **[akshaynexus/OneiOS](https://github.com/akshaynexus/OneiOS)** & **[ios-on-switch-lmao](https://github.com/brunostjohn/ios-on-switch-lmao)** | Perceptual haptic curve (`strength^0.65`), pitch detection ideas, and portable `AWDL` protocol stack (`awdl_core.c`, etc.). |
| **[UniXNU](https://github.com/UniXNU/UniXNU)** & **[Mu-Silicium](https://github.com/Project-Silicium/Mu-Silicium)** | XNU porting toolchain, SM8750 UEFI build framework, and `SiliciumPkg`. |
| **Apple OSS (`xnu` / `hfs`)** | Darwin `xnu 12377.121.6` and `hfs 715.120.4` base sources (`APSL-2.0`). |
| **Linux (`ath12k`/`mhi`) & Toolchain** | `libssc`/`libqmi` conventions, **opa334** (`Choicy` / `ElleKit`), **ProcursusTeam** (`ldid` / `Sileo`), `apple-auth`, `Mbed TLS`, and `DrWhax/unfairplay` (user-supplied). |

> Full licensing details and proprietary boundaries: [`NOTICE.md`](NOTICE.md) and [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6).

---

## 📸 Real-Device Showcase

All **22 screenshots** below were captured directly from the live NX789J (`nm-grab-screen`). Only personal location, game server, player nickname, and account avatar are frosted/masked with EXIF metadata stripped (public carrier status stays visible). Images are optimized to **~1.27 MB total** for crisp, fast loading.

### 1. Daily Desktop & Liquid Glass Control Center

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/01_lockscreen.jpg" width="250" alt="Lock screen"/><br/><sub><b>Lock Screen &amp; Glass Clock</b><br/>Charging status, smooth wake handover, 5G/Wi-Fi</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/02_homescreen_widgets.jpg" width="250" alt="Home screen and widgets"/><br/><sub><b>Home Screen &amp; Widgets</b><br/>Weather/Calendar widgets, 14 pt corner alignment</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/03_control_center.jpg" width="250" alt="Control Center"/><br/><sub><b>Liquid Glass Control Center</b><br/>Native RGB lighting &amp; USB mode toggle modules</sub></td>
  </tr>
</table>

### 2. RedMagic Control Hardware Suite (Profiles / Fan / 3-Zone RGB)

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/05_redmagic_control.jpg" width="250" alt="RedMagic Control"/><br/><sub><b>RedMagicControl App</b><br/>Live SM8750 gauges &amp; 4 official profiles</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/15_rmc_turbine_fan.jpg" width="250" alt="RedMagic Control turbine fan tab"/><br/><sub><b>Turbine Cooling Fan</b><br/>11,000 RPM live tachometer &amp; manual curves</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/16_rmc_rgb_matrix.jpg" width="250" alt="RedMagic Control RGB matrix tab"/><br/><sub><b>RGB Lighting Matrix (AW22127)</b><br/>Shoulder, fan ring &amp; logo independent zones</sub></td>
  </tr>
</table>

### 3. RGB Control Center & Game Space Config

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/11_cc_rgb_menu.jpg" width="250" alt="Control Center RGB lighting menu"/><br/><sub><b>Control Center RGB Menu</b><br/>Liquid Glass sheet, effects &amp; zero-error state</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/06_gamespace_apps.jpg" width="250" alt="Game Space managed apps"/><br/><sub><b>Game Space Manager</b><br/>Per-app auto-switch; restores daily profile on exit</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/07_gamespace_policy.jpg" width="250" alt="Per-game policy modal"/><br/><sub><b>Per-Game Policy Sheet</b><br/>Profile, fan, RGB &amp; Dynamic Island touch guard</sub></td>
  </tr>
</table>

### 4. Dual-Wing Game Space HUD, 120 FPS & Landscape Liquid Glass

<table align="center">
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/08_gamespace_hud.jpg" width="420" alt="1:1 dual-wing Game Space HUD Rise theme"/><br/><sub><b>1:1 Dual-Wing HUD (Rise Theme)</b><br/>2 Hz live CPU/GPU arcs, thermals &amp; quick tiles</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/17_gamespace_hud_fan.jpg" width="420" alt="Game Space HUD Balanced theme with manual fan slider"/><br/><sub><b>Game Space HUD (Balanced + 75% Fan)</b><br/>Swipe right strip for fan RPM; tap fan for volume</sub></td>
  </tr>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/09_gaming_120fps.jpg" width="420" alt="120 FPS live gameplay"/><br/><sub><b>Adreno 830 at 120 FPS</b><br/><code>FPS 120 / 10ms</code> top-right with touch floor hold</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/18_cc_landscape.jpg" width="420" alt="Landscape Liquid Glass Control Center"/><br/><sub><b>Landscape Liquid Glass CC</b><br/>Rotated <code>IOSurface</code> tint-bleed fix (P2-8)</sub></td>
  </tr>
</table>

### 5. Native Core Apps & Background Services

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/04_spotlight_siri.jpg" width="250" alt="Spotlight and Siri suggestions"/><br/><sub><b>Spotlight &amp; Siri Suggestions</b><br/>On-demand local index &amp; voice input</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/19_reminders.jpg" width="250" alt="Native Reminders app"/><br/><sub><b>Reminders (remindd)</b><br/>Persistent daemon &amp; local notifications</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/20_screentime.jpg" width="250" alt="Native Screen Time"/><br/><sub><b>Screen Time (ScreenTimeAgent)</b><br/>Downtime, App Limits &amp; Communication Safety</sub></td>
  </tr>
</table>

### 6. App Store & Native System Settings

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/21_appstore_today.jpg" width="250" alt="App Store Today tab"/><br/><sub><b>App Store (Today)</b><br/>SEP-free account flow &amp; pageable <code>MiniIOSurface</code></sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/22_settings_general.jpg" width="250" alt="Settings General"/><br/><sub><b>Settings → General</b><br/>AirDrop, AirPlay, CarPlay &amp; Screen Capture entries</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/10_battery_health.jpg" width="250" alt="Native Battery Health UI"/><br/><sub><b>Native Battery Health</b><br/>Stock Apple UI fed with real capacity &amp; cycles</sub></td>
  </tr>
</table>

### 7. Developer Mode & Display Calibration

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/12_developer_mode.jpg" width="250" alt="Native Developer Mode"/><br/><sub><b>Native Developer Mode</b><br/>Kernel AMFI sysctl, clean toggle &amp; status</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/13_display_truetone.jpg" width="250" alt="Display & Brightness with True Tone"/><br/><sub><b>Display &amp; True Tone</b><br/>Liquid Glass appearance &amp; ALS color engine</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/14_night_shift.jpg" width="250" alt="Night Shift color temperature"/><br/><sub><b>Night Shift</b><br/>SM8750 DPU 12.0 DSPP PCC hardware matrix</sub></td>
  </tr>
</table>

---

## 🛠 What We Changed From Upstream

Relative to `GIT-LINCC/nx789j-hakios-ios26` **`v76`**, `UniXNU/NativeMetal` **`9ab2d5a`**, and `Mesa` **`85fda3b`** (item-by-item log in [`CHANGELOG.md`](CHANGELOG.md)):

| Subsystem | Highlights | Source Entry |
| :--- | :--- | :--- |
| **Graphics / Metal V2** | A830 Phase C, Compute YCbCr, fixed landscape Control Center tint bleed (`mean_diff 23.34 -> 0.46`) & Photos video badge white blocks, Ring-1 tile cap (`-58%` preemption), lock-free `IOSurface` import (`88.4 -> 110.2 fps`), GMEM dual-hit promotion v2, PR #80/#81/#84/#87/#88 backports. | [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) · [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) |
| **Control, Fan & RGB** | `RedMagicControl.app` + 4 official profiles, v13 dual-wing Game Space HUD, Dynamic Island touch guard, `AW22127` 3-zone RGB kernel driver & Control Center module, automatic fan linkage, `DisplayAlign` `14.0 pt` corner config. | [`userland/redmagic_control/`](userland/redmagic_control/) · [`userland/display_align/`](userland/display_align/) · [`userland/cc_fan/`](userland/cc_fan/) · [`userland/cc_rgb/`](userland/cc_rgb/) |
| **Gestures & Native UI** | Wildcard Android-style edge-back (`kern.exec_inject_wildcard=1`), stock Apple Battery Health / Developer Mode / Storage v2 UI, restart-free enterprise cert trust, Reminders / Screen Time / Spotlight IndexAgent, cross-region account cache fix & Choicy/ElleKit order. | [`userland/edgeback/`](userland/edgeback/) · [`userland/gap10/`](userland/gap10/) · [`scripts/userland/build_settings_fix_t113.py`](scripts/userland/build_settings_fix_t113.py) |
| **Display & Wake** | `w12` dark wake handover, `w17` pageable `MiniIOSurface` (`>=256 KiB`), `itemH6` CIE XYZ/Kelvin True Tone ALS, `itemH7` SM8750 DPU 12.0 DSPP PCC Night Shift matrix. | [`patches/xnu-12377/`](patches/xnu-12377/) · [`patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch`](patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch) |
| **Video & Camera** | Iris VPU v3.5 **VP9 P0/P2** & **AV1 Main** (8/10-bit P010, Film Grain, `av1C`) HW decode, multilayer HEVC-Alpha software fallback, `MiniM2Scaler` integer fast path (`5.38x`), Stock-First camera chain & `AudioRemixSubscriber` crash guard. | [`userland/iris_vt_decoder.c`](userland/iris_vt_decoder.c) · [`userland/cam3ad/`](userland/cam3ad/) |
| **Wireless, Audio & Sensors** | Wi-Fi 7 QRTR 256-slot & 160 MHz resolver, BT `0xFE29 -> 0x2042` scan fix, BLE AirPods popup, `AW86927` perceptual haptics, `w21b` passive Hey Siri audio fix, pedometer, NFC standby bridge, GNSS idle backoff, opt-in `awdl0` / dual-SIM 5G candidates. | [`userland/audio_plugin.c`](userland/audio_plugin.c) · [`patches/xnu-12377/added/`](patches/xnu-12377/added/) |
| **USB, Storage & Safety** | Apple USB Mode 1/NCM/usbmuxd alignment, `rw-ddi-mounter` & `en1` IPv6 link-local, dynamic geometry configurator (`32 GiB` / `114 GiB`), dynamic `LUN 4` checks against SCSI drift, 100 GiB guard tests & `audit_opensource_safety.py`. | [`scripts/kernel/`](scripts/kernel/) · [`kernel/configure_unixnu_geometry.py`](kernel/configure_unixnu_geometry.py) · [`docs/community/STORAGE.md`](docs/community/STORAGE.md) |
| **Power & Thermals** | `w16_power` (ADSP `OP_READ` backoff, silent `feeder()` sleep, Wi-Fi beacon quiet accel) + `w21_power` (touch floor hold decay, `<=60 Hz` QSH resampling, screen-off fan pause), keeping `pmic_wr=0`, Hey Siri, and 120 FPS. | [`patches/xnu-12377/added/bsd/dev/hakios_dada_cpu.c`](patches/xnu-12377/added/bsd/dev/hakios_dada_cpu.c) |

---

## 📊 Feature & Hardware Status

| Status | Subsystems |
| :--- | :--- |
| ✅ **Verified on Device** | Boot & dual-boot switch, Adreno 830 Metal V2, 120 Hz display / True Tone / Night Shift / wake handover, RedMagic Control / Game Space v13 / fan / 3-zone RGB, global edge-back, Iris H.264/HEVC/VP9/AV1 HW decode & M2Scaler, Stock-First camera chain, Wi-Fi 7 (4096-QAM/802.1X/SoftAP/160 MHz), BT scan & AirPods popups, single-SIM 5G/VoLTE, audio & Hey Siri, sensors / pedometer / GNSS / NFC standby bridge, native Battery Health / Developer Mode / 114 GiB Storage, Reminders / Screen Time / Spotlight, LAN `airplayd` probe |
| 🧪 **Experimental / Opt-in** | `awdl0` / AirDrop (`awdl=0` verified, `awdl=1` pending live test), dual-SIM 5G SA / dynamic DDS (`modem_dsds=0`), end-to-end USB Mode 1 Mac Xcode test (Mode 0 verified), native 32-slot UFS DMA (`ufs_native=0`), Battery Usage `PerfPowerServices` (parked pending controlled diagnosis) |
| ⛔ **Hardware / Platform Limits** | Under-display optical fingerprint (TrustZone + no SEP), Face ID / Apple Pay / Secure Element / UWB / Thread / ANE, PMIC `0x1ee` fast-charge register writes (strictly kept `pmic_wr=0`) |

---

## 🚀 Quick Start & Docs

### 1. Run Offline Host Tests (No Phone Required)

On Linux with Python 3 and Clang/GCC + ASan/LSan/UBSan:

```sh
python3 -B scripts/kernel/test_redmagic_control_host.py
python3 -B scripts/kernel/test_gamespace_host.py
python3 -B userland/edgeback/test_edgeback_host.py
```

See [`AI_GUIDE.md`](AI_GUIDE.md) for isolated archive testing and troubleshooting.

### 2. Three Safety Rules Before Flashing or Building

1. **Match your partition geometry**: upstream `v76` uses 512 GB / `32 GiB` (`14 + 18 GiB`); our 256 GB device uses custom `114 GiB` (`14 + 100 GiB`). **Never flash a mismatched `vendor_boot.img`** — see [`docs/community/STORAGE.md`](docs/community/STORAGE.md).
2. **Protect rescue slots & dual GPT**: write only `LUN 4` (`boot_b`, `vendor_boot_b`, `LUN 5`, and Android `userdata` stay untouched) and resolve disks via `/sys/block/<disk>/device -> /0:0:0:4`.
3. **Bring your own assets**: this repo excludes Apple IPSW/SDK, Qualcomm/Nubia firmware, stock camera `.so` libraries, and prebuilt images. Sign userland Mach-Os with `ldid -S` (`0` static `PrivateFrameworks`), and keep kernel objects `FP_ARITH=0`, `0 ___udivti3`, `-Werror`.

### 3. Documentation Map

- [`CHANGELOG.md`](CHANGELOG.md) — Detailed item-by-item fixes, refinements, and wave log
- [`AI_GUIDE.md`](AI_GUIDE.md) — Offline tests and troubleshooting
- [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) — Adreno 830 / [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) / Mesa replay notes
- [`docs/community/KERNEL.md`](docs/community/KERNEL.md) — XNU 12377 patch replay and delta notes
- [`docs/community/STORAGE.md`](docs/community/STORAGE.md) — 32 GiB vs 114 GiB layout & volume guards
- [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6) — Archived upstream `v76` documentation
- [`NOTICE.md`](NOTICE.md) · [`DISCLAIMER.md`](DISCLAIMER.md) · [`LICENSE`](LICENSE) — Attribution, licensing, and disclaimer

---

<div align="center">
<sub>Huge thanks again to GIT-LINCC, UniXNU, Fcaing, melvincarroz, OneiOS, Mesa, and every contributor bringing bare-metal Darwin to mobile silicon.</sub>
</div>
