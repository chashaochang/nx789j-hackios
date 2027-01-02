# NX789J · iOS 26.6.2 on RedMagic 10 Pro

![Device](https://img.shields.io/badge/Device-RedMagic%2010%20Pro%20(NX789J)-E11D48?style=flat-square)
![SoC](https://img.shields.io/badge/SoC-SM8750%20%7C%20Adreno%20830-0EA5E9?style=flat-square)
![iOS](https://img.shields.io/badge/iOS-26.6.2%20(23G90)-111827?style=flat-square)
![XNU](https://img.shields.io/badge/XNU-12377.121.6%20(arm64e)-4F46E5?style=flat-square)

Personal tweaks and fixes for running iOS 26.6.2 (`23G90`) on Nubia RedMagic 10 Pro (`NX789J` / SM8750 / Adreno 830).

[中文](README.md) · [Recent Updates](#recent-updates) · [Screenshots](#screenshots) · [Changes From Upstream](#changes-from-upstream) · [Status](#status) · [Known Issues](#known-issues) · [Changelog](CHANGELOG.md) · [Offline Tests](#offline-tests--notes) · [Guide](AI_GUIDE.md) · [Upstream & Credits](#upstream--credits) · [Notice](NOTICE.md)

Built on top of [GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26) (`v76`). GPU patches and build tooling live separately in [chashaochang/NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) (based on [UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal) and Mesa Freedreno / IR3).

This test phone is a **256 GB / 12 GiB RAM** RedMagic 10 Pro running a **third-party Android 17 HyperOS port** (`NX789J_HyperOS_12.3` + KernelSU + DualBoot v10) in Slot B — **not stock RedMagic firmware**. Camera `.so` behavior (`0x66c` AWB ABI), the two-way OS switcher, and Android 17 LUN 4 drift handling were only tested on that third-party base, never on stock RedMagic OS.

Only source code, patches, and offline host tests are kept here — no IPSW, SDK, firmware, stock camera `.so` blobs, or flashable images. Full upstream list is at the bottom under [Upstream & Credits](#upstream--credits).

> **Disclaimer**: Almost all code, patches, and scripts added in this fork were generated with AI assistance — I am not a kernel or Apple internals developer, just tinkering on my own phone. **Audit the code yourself (or have an AI review it thoroughly) before building or flashing anything.** Partitioning, kernel patches, and flashing carry real risks of bricking your device or losing data — **proceed strictly at your own risk**. See also [`DISCLAIMER.md`](DISCLAIMER.md).

## Recent Updates

- **2027-01-02 (Upstream sync — source only, no device binary rebuild/flash)**: Ported canonical Apple hardware encoder IDs (`com.apple.videotoolbox.videoencoder.{h264,hevc}` with legacy Redwood ID compatibility) into `userland/iris_vt_encoder.c` from `GIT-LINCC/nx789j-hakios-ios26` `2361025ae5`, plus `scripts/kernel/test_iris_enc_ids_host.py` wired into `scripts/check_host.py`. All kernel/GPU/device-facing items (Waves 80/81/82/83/84/95c/96/97/98/99 and `UniXNU/NativeMetal` PRs `#98/#110/#118/#143`) remain staged for manual review.
- **2026-12-31 (Wave 13.5: all P0/P1/P2 fixes from 7-round adversarial review — live-verified)**:
  - **P0 fixes (3)**: `rw-gamectl` snapshots global `hw.nx789j_triggers_map` to `/private/var/tmp/rw_gs_saved_trig_map.state` before entering a custom-trigger game and restores/cleans it on exit or switch to follow/off; fixed `px=0` bottom-edge coordinate reset in `RedMagicControl.m`; fixed `RedwoodCallRecorder.m` manual-record 2 s daemon sleep race by prioritizing SHM atomics (`manual_req`/`live_state`) with a foreground-only 1 s elapsed timer and 4 s post-stop flush polling.
  - **P1 fixes (9)**: enlarged signature buffer `4096 -> 8192` zero-initialized; `rw-gamectl acl <0|1>` maintains `/var/jb/.panel_acl_disabled` cold-boot sentinel with `_aclSeq` optimistic guard; `perGameMode` hides global trigger enable/AOT buttons; added `_visible` redraw guards across all 4 tabs, cached `NSNumberFormatter`, removed redundant `addSublayer`; switched `RedwoodCallRecorder.m` to serial `_ioQueue`, weak `dispatch_source_t` timers, `AVAudioSessionCategoryPlayback` & end-reset; removed hardcoded `Dark` from `SwitchToAndroid/Info.plist` and bumped `MinimumOSVersion` to `26.0`.
  - **P2 hygiene**: strict 15+ field rejection & 32-game/px=0 tests in `test_gamespace_host.py`; 14-field `gs-status`; unified mecha buttons/pills and trigger summary tags; `rw-callrecctl delete` + error alerts + offline guard + duration cache; `SwitchToAndroid.m` failure unlock/alert; migrated 11 `.bak_*` binaries out of `.app` bundles to `/var/jb/var/backups/w13_5/`.
- **2026-12-31 (Wave 13: Mecha RedMagicControl UI, iOS 26 system apps, per-game 520 Hz triggers & OLED ACL — live-verified)**:
  - **System apps → pure Apple iOS 26 native style** (Light/Dark adaptive, `UITableViewStyleInsetGrouped`, `prefersLargeTitles`, SF Symbols, zero `PrivateFrameworks`): rewrote `SwitchToAndroid.app` (`userland/switch-os/ios/SwitchToAndroid.m`) and split Call Recorder out of `RedMagicControl.app` into standalone Voice-Memos-style `RedwoodCallRecorder.app` (`userland/callrec/RedwoodCallRecorder.m` + `Info.plist`).
  - **RedMagic hardware/gaming → pure RedMagic OS 10 Mecha style** (`RedMagicControl.app`, 4 tabs only: Perf / Fan / RGB / Game): matte obsidian `#050608` + 45° CNC diagonal pattern, chamfered armor panels `#0B0D12` + titanium hairline + `#E51D2B` crimson notch, 2-color titanium/crimson gauges, per-game 520 Hz trigger mapping (9/14-field compat, 16-arg `gs-set`), and `OLED ACL` toggle (`rw-gamectl acl <0|1>`).
- **2026-12-31 (Wave 12: visual 520 Hz AW96205 shoulder-trigger mapper UI — live-verified)**:
  - Added `hw.nx789j_triggers_stats` parsing, landscape ↔ portrait coordinate projection, and 3 presets in `rw_gamespace_core.h` plus host ASan+UBSan tests in `test_gamespace_host.py`.
  - Added drag-to-map `RMCTriggerMapperViewController` in `RedMagicControl.m` wired into both the Game Space lobby drawer and main Game tab (zero `PrivateFrameworks`), live-verified `triggers-map` round-trip.
- **2026-12-31 (Wave 11: live power & thermal optimization — zero flash, reversible)**:
  - Persisted in `/private/var/hakios/wave40/boot_apply.sh`: `hw.nx789j_gpu_active_floor=5` (443 MHz SVS), `hw.nx789j_touch_hold_decay=1`, `hw.nx789j_audio_lowlat=1` (game-only), `hw.nx789j_panel_acl=1` (RM692H5 low ACL `0x13`), `hw.nx789j_nfc_ctl=0` (idle ST21NFC off), and `launchctl disable user/501/com.apple.dasd` + `xpc-sink` absorption (stopping 60 s `Abort trap: 6` crash-loop). 116 s live check: `dasd runs=24->24`, `ReportCrash +0.00 s`, zero `.ips` crashes.
- **2026-12-31 (`w38`: 520 Hz dual touch shoulder triggers AW96205 driver & Game Space link — live-verified)**:
  - Added `nx789j_triggers.{c,h}` & [`w38-aw96205-triggers.patch`](patches/xnu-12377/w38-aw96205-triggers.patch) for dual AW96205 (`sar0 @ 0x13` GPIO 206/207 + SM8750 eGPIO bit-12 + IRQ 171; `sar1 @ 0x12` GPIO 28/29 + IRQ 182; shared `ldob9` 3.0 V via RPMh), strict 4-register write allowlist, Sleep default, 520 Hz active poll + AOT, slots `10`/`11` touch injection, and `rw-gamectl` integration + `test_nx789j_triggers_host.py`. Live check: `sar0=0x20226205 (ok=1, err=0)`, `sar1=0x20226205 (ok=1, err=0)`, `aot=1 (err=0)`.
- **2026-12-31 (Wave 10, `w37` IPCC IRQ, `w74b` DWC3 & macOS host-test support — live-verified)**:
  - Companion GPU repo updated to [`5c42e84`](https://github.com/chashaochang/NativeMetal-Adreno830/commit/5c42e8420cf8c2bddab0c393d542532d43d4de28) (Waves 9–10: PR `#153/#154/#158/#159/#160/#162/#163/#164`); integrated SM8750 IPCC level IRQ (`w37-ipcc-irq.patch`, `45,754` IRQs over 7.5 h with `empty=0 stray=0`) and Wave 74b `Dwc3.{h,c}` recovery (`kernel/usbcdc-w74b-dwc3.patch`, `ARM64E KER00`). Confirmed `PerfPowerServices_rw` populating `CurrentPowerlog.PLSQL` (85/321 non-empty tables). Adapted `scripts/check_host.py` for macOS Apple Clang.
- **2026-12-30 (`w35`–`w36e_touchid_t3`: Native Touch ID / Mesa optical under-display fingerprint end-to-end — live-verified)**:
  - **Kernel `w35` → `w36e_touchid_t3`**: Added SM8750 QTEE 5.2.0 compat TA loader & listeners (FS / GPFS / strict-whitelist UFS RPMB / TIME), Keymaster64 `GET_AUTH_TOKEN_KEY` / Gatekeeper (`uid=501` only), Goodix GF95xx (Delmar) enrollment/auth protocol (`1001/0x18` finishEnroll, `1000/0x09` saveTemplates, `1001/0x1d` enrollEnd, `ENUMERATE` `+0x4c` `finger_ids[10]` parsing), `MiniAppleKeyStore` / `MiniAppleCredentialManager` BioUnlock & Biometry policies, `RW_FP_IOC_MESA_WAIT_HBM_OFF` (ioctl #40) HBM-OFF wakeup, and single-VBlank batched `hakios_dada_panel_set_fp_hbm()`. SEP / Apple Pay hardware boundaries remain strictly rejected. See [`patches/xnu-12377/w35-w36e-touchid-mesa.patch`](patches/xnu-12377/w35-w36e-touchid-mesa.patch) and `patches/xnu-12377/added/`.
  - **Userland `userland/touchid/`**: `bkdm1_mesa.m` (`/usr/lib/libBKDM1.dylib` via read-only `MNT_UNION` bindfs with instant HBM-OFF HUD sync), `RedwoodFODHud.m` v3 (`SBWindowScene` secure overlay, `windowLevel=1000005`, RM692H5 global-HBM gamma-2.2 dim compensation layer behind `r=112 px` `#FFFFFF` illumination circle, 1.8 s anti-burn-in watchdog), `com.apple.biometrickitui.plist` (hides Home-button tap alert), `rw-fptool.c`, `t4_bio_probe.m`, and ASan+UBSan host tests (`test_t2_host.c`, `test_t3_host.cpp`, `test_t4_policy_host.c` all green). Live-verified Phase 1, Phase 2, and Lock Screen unlock.
- **2026-12-29 (`w28`–`w34o_awdl`: bidirectional AirDrop `awdl0`, auto DDI/wireless CoreDevice, Game Space v2, Call Recorder, ST54J NFC, Phase C APNs, iCloud CN & IDS PNR guard — live-verified)**:
  - **Kernel `w28` → `w34o_awdl`**: Added bidirectional `awdl0` AirDrop (SCC-STA `5220 MHz` chanctx sharing, bounded 5 s scan defer, `rddm_at` recovery clear), `hw.nx789j_wifi_maxbw=160`, `hw.nx789j_haptic_perceptual=1`, ST54J/ST21NFC wake & `SCAN` support, Apple USB Mode 1 + `apple_ncm=1`, `nx789j_ir`, and `w28` thermal/UFS/Jetsam/Iris updates. See [`patches/xnu-12377/w28-w34o-awdl-nfc-usb-audio.patch`](patches/xnu-12377/w28-w34o-awdl-nfc-usb-audio.patch), `patches/xnu-12377/added/`, and `patches/xnu-12377/w28_ref/`.
  - **Userland**: `userland/awdl_fix/` (`librw_w2p.dylib` + `com.apple.wifip2pd.plist`), `userland/lockdown_fix/` (`rw-ddi-activate` + `installcoordination_proxy`, 64 capabilities + `installapp`), `userland/redmagic_control/` (Game Space v2 + `rw-gs-switchd`), `userland/callrec/` (`rw-callrecd` + `audio_plugin.c`), `userland/nfc_bridge/`, and `userland/apns_phase_c/` (zero-VM `redwood_nacd`).
  - **Apple Account / iCloud / Popups**: `patches/userland/apple-auth-store-v1-md.patch` (`apple-auth v0.1.6`), `patches/userland/store26-icloud-cn-and-ids-pnr-guard.patch` (restores `.icloud.com.cn` matching on top of upstream `64426ec` and adds an `identityservicesd`-only `ids_pnr_guard` suppressing `ICLOUD_SMS_CONSENT` / iMessage / FaceTime / Add Number SMS alerts without auto-consenting to paid SMS). Companion GPU repo updated to [`6c8f7a4`](https://github.com/chashaochang/NativeMetal-Adreno830/commit/6c8f7a44f2ce5aeb095eef40a0d4970d1eb1d635) (Wave 7A–8: `061ff44`, adding PR `#152` `NMV2AirMemCache` & PR `#149` `O(1)` pass hoist).
- **2026-12-27 (`w27_full` stock-parity wave + Phase-3 Smart Auto Fan + `recent_qmi` diagnostics — live-verified)**:
  - Integrated upstream `GIT-LINCC` Phase-3 Smart Auto Fan (`g_auto_mode=2` boot default, 15 s grace, true high-power fast-charge detection, passive-friendly 40.0..44.0 °C dark curve with instant ≥44.0 °C override), **Wave-62** (2S PD/PPS thermal FCC & bypass charging, strict `pmic_wr=0`), **Wave-63** (dual-1115K SmartPA parity & low-latency game audio), **Wave-64** (AW86927 Boost/VBAT-comp & CoreHaptics sharpness), **Wave-65** (RM692H5 dynamic `120→60→30 Hz` drop, HBM, smooth dimming & ACL), **Wave-66 / Wave-69** (6-tier smooth gaming thermal slew, fan anti-thrash hold & `BG<=10` Prime isolation with active-burst `UT 11..20` allowance), **Wave-70** (pre-lock & dark-screen edge-touch wake-stall guard), plus read-only `hw.nx789j_bb_recent_qmi` metadata ring sysctl (zero payload/PII).
  - Patch: [`patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch`](patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch) (18 files, `FP_ARITH=0 / UDIVTI3=0 / PAC_BAD=0`, all host ASan/UBSan/TSan suites PASS). Settled live check (13 min uptime): Load `0.98`, SoC `44.9 °C` / batt `39.0 °C (L0)`, Smart Auto fan `8,000 RPM` (`err=0 stall=0`), 5G SA 4 bars, Wi-Fi 5 GHz `rddm=0`, zero `.ips` crashes.
- **2026-12-26 (`w26_combo`, pocket sleep-of-death hotfix, Battery W26, 11 userland groups & `NativeMetal` Wave 6)**:
  - **Live-verified**: `inject26.c` / `libredwood26_bot34` pocket sleep-of-death hotfix ([`patches/userland/inject26-pocket-wake-drop-0ms-lock.patch`](patches/userland/inject26-pocket-wake-drop-0ms-lock.patch), drops screen-off touches instead of synthesizing 0-ms Lock presses); `RedwoodBatteryHealth` W26 (fast no-Powerlog fallback + native charging icon); companion GPU repo synced to [`ade3784`](https://github.com/chashaochang/NativeMetal-Adreno830/commit/ade3784d4f0a27e44691c2a6d1a1497faf2fdb44) (Waves 4–6 `4a61012`); 11 audited userland groups & host tests added (37 files: `cc_usbmode`, `storage_fix`, `replay_fix`, `usb_apple_mux`, `spotlight_icons`, `pkr110_port`, `xcode_dev`, `gap10` CLIs, `ios_hyper_port`, `display_align`/`lockdown_fix` tests).
  - **Flashed & verified (BT / Cellular / Camera; 2nd-SIM physical insert check pending)**: `w26_combo` (`w24_sched_wi` + `w25_smc_apfs_spi` + `w26-dualsim-slot2-uim-prov.patch` Slot 2 `GW_SEC=0x02` `QMI_UIM 0x0038` provisioning); all hardware subsystems green, zero crashes, no SMC/Powerlog spin, SIM 1 on 5G SA (Slot 2 currently physically empty).
  - **Offline-audited only (not flashed)**: `w26-sleep-wake-diag-logtail.patch` (log tail copy + DPU wake ring breadcrumbs) and host tests.
- **2026-12-25 (`w25_smc_apfs_spi` & `NativeMetal` Wave 4 — now folded into `w26_combo` / `4a61012`)**: `w25` (`RedwoodSMC` `#KEY`/`0xB8`, O(log N) APFS extent seek, GICv3 default SPI routing to cluster-0 cores, WCN7860 BT `LE_Set_Event_Mask` bit-40 adaptation) is now cold-booted inside `w26_combo`; `NativeMetal` Wave 4 is live-verified via Waves 5–6 (`4a61012`).
- **2026-12-25 (`w23` + `w24` upstream sync, scheduler & fan hardening — live-verified)**: Merged `w23_upstream` (`GIT-LINCC` Wave 56/57 background `CPUMON` 2-strike guard, App Store stock-parity tweaks, Wi-Fi/cellular/fan/torch/haptic hardening, and `pkr110` `BlastDo` truncation fix); merged `w24` (`cc_fan` glitch-free mode switch & `_pendingStallReset`, `w24_sched_wi` `sched_clutch` interactivity arithmetic fix + compositor thread-group floor + `work_interval`/`persona` alignment).
- **2026-12-25 (More live screenshots)**: Added 6 live captures (Screen Time weekly chart, 114 GiB Storage, Edge-Back settings, native wallpaper gallery, Customize sheet, one-tap Switch to Android 17), bringing the total to 27.
- **2026-12-25 (`w22` Game Mode, power & GPU `b0e5dfa` — live-verified)**: Added `w22_gamemode` native Game Mode kernel bridge and GPU `active_floor` cap fix, in-game passive 16 kHz Hey Siri mic auto-suspend with instant resume on exit, `RedwoodSBHyper` Customize-sheet weather icon fix, and synced companion GPU repo through Waves 1–3 (`b0e5dfa`).
- **2026-12-24 (Docs & compliance pass)**: Added badges, AI-generated code disclaimer, full feature/known-issue summaries, removed blank Screen Time capture and emojis, and completed third-party license texts.
- **2026-12-24 (Initial public release, `v76` through `w21_power`)**: Exported RedMagic Control, Game Space v13, fan / 3-zone RGB, global edge-back, Iris VP9/AV1 HW decode, `M2Scaler` recording speedup, `w16`/`w21` power savings, dynamic `114 GiB` geometry configurator, and offline host tests.

Full technical log: [`CHANGELOG.md`](CHANGELOG.md).

## Screenshots

27 captures directly from the live phone (`nm-grab-screen`, ~1.64 MB total). Location, game server, nickname, and account avatar are masked.

### Desktop & Control Center

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/01_lockscreen.jpg" width="250" alt="Lock screen"/><br/><sub>Lock screen (charging, 5G/Wi-Fi)</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/02_homescreen_widgets.jpg" width="250" alt="Home screen"/><br/><sub>Home screen &amp; widgets</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/03_control_center.jpg" width="250" alt="Control Center"/><br/><sub>Control Center (RGB &amp; USB toggles)</sub></td>
  </tr>
</table>

### RedMagic Control (Profiles / Fan / RGB)

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/05_redmagic_control.jpg" width="250" alt="RedMagic Control"/><br/><sub>4 performance profiles</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/15_rmc_turbine_fan.jpg" width="250" alt="Turbine fan"/><br/><sub>Turbine fan (11,000 RPM)</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/16_rmc_rgb_matrix.jpg" width="250" alt="RGB matrix"/><br/><sub>3-zone RGB (AW22127)</sub></td>
  </tr>
</table>

### RGB Sheet & Game Space Config

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/11_cc_rgb_menu.jpg" width="250" alt="RGB menu"/><br/><sub>Control Center RGB sheet</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/06_gamespace_apps.jpg" width="250" alt="Game Space apps"/><br/><sub>Game Space (per-app switch)</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/07_gamespace_policy.jpg" width="250" alt="Game policy"/><br/><sub>Per-game settings &amp; Island guard</sub></td>
  </tr>
</table>

### Game Space Overlay, 120 FPS & Landscape CC

<table>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/08_gamespace_hud.jpg" width="420" alt="Game Space Rise HUD"/><br/><sub>Dual-wing overlay (Rise theme)</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/17_gamespace_hud_fan.jpg" width="420" alt="Game Space fan slider"/><br/><sub>Balanced theme + right-strip fan slider</sub></td>
  </tr>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/09_gaming_120fps.jpg" width="420" alt="120 FPS gameplay"/><br/><sub>120 FPS gameplay (<code>FPS 120 / 10ms</code>)</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/18_cc_landscape.jpg" width="420" alt="Landscape CC"/><br/><sub>Landscape CC (tint bleed fixed)</sub></td>
  </tr>
</table>

### Search & Reminders

<table>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/04_spotlight_siri.jpg" width="250" alt="Spotlight"/><br/><sub>Spotlight &amp; Siri suggestions</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/19_reminders.jpg" width="250" alt="Reminders"/><br/><sub>Reminders (remindd)</sub></td>
  </tr>
</table>

### App Store & Settings

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/21_appstore_today.jpg" width="250" alt="App Store"/><br/><sub>App Store Today</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/22_settings_general.jpg" width="250" alt="Settings General"/><br/><sub>Settings → General</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/10_battery_health.jpg" width="250" alt="Battery Health"/><br/><sub>Battery Health (stock UI, real values)</sub></td>
  </tr>
</table>

### Developer Mode & Display

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/12_developer_mode.jpg" width="250" alt="Developer Mode"/><br/><sub>Developer Mode toggle</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/13_display_truetone.jpg" width="250" alt="True Tone"/><br/><sub>Display &amp; Brightness (True Tone on)</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/14_night_shift.jpg" width="250" alt="Night Shift"/><br/><sub>Night Shift (DSPP PCC matrix)</sub></td>
  </tr>
</table>

### Screen Time, Storage & Edge-Back

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/23_screentime_usage.jpg" width="250" alt="Screen Time"/><br/><sub>Screen Time (populated weekly chart)</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/24_storage_116gb.jpg" width="250" alt="iPhone Storage"/><br/><sub>Storage (114 GiB expanded volume)</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/25_edgeback_settings.jpg" width="250" alt="Edge-Back settings"/><br/><sub>Edge-Back settings &amp; guards</sub></td>
  </tr>
</table>

### Wallpaper Gallery, Icon Styles & OS Switcher

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/26_wallpaper_gallery.jpg" width="250" alt="Wallpaper Gallery"/><br/><sub>Native wallpaper gallery</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/27_customize_icons.jpg" width="250" alt="Customize sheet"/><br/><sub>Customize sheet (4 weather previews)</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/28_switch_to_android.jpg" width="250" alt="Switch to Android 17"/><br/><sub>One-tap switch to Android 17</sub></td>
  </tr>
</table>

Additional captures (Siri dialog and lit Camera viewfinder) will be added later.

## Changes From Upstream

Baselines: `GIT-LINCC/nx789j-hakios-ios26` `v76`, `UniXNU/NativeMetal` `9ab2d5a`, `Mesa` `85fda3b`. Full log in [`CHANGELOG.md`](CHANGELOG.md).

| Area | Main changes | Source |
| --- | --- | --- |
| Graphics / Metal V2 | A830 Phase C, compute YCbCr, landscape CC tint-bleed fix (`mean_diff 23.34 -> 0.46`), Photos video badge white-block fix, Ring-1 tile cap (`-58%` preemption), lock-free `IOSurface` import (`88.4 -> 110.2 fps`), GMEM 2-hit promotion, PR #80/#81/#84/#87/#88 backports, **Wave 10 upstream sync (`5c42e84` / `6810d82`: PR `#114..#164`, incl. Bresenham/UBWC mip/WebKit cache/sRGB MSAA linear resolve, live-verified)**, and `RedwoodMtlbCompat` live in-memory LLVM 3.5 / MTLB v2.1–v2.2 AIR upgrader | [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) · [`userland/mtlb-compat/`](userland/mtlb-compat/) · [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) |
| Siri, Dictation & Services | Full Siri stack (`RedwoodSiriAuth` SAP v200 empty-data signature fix for `guzzoni`, `sirittsd` TTS & preferred voice reply, restored `SiriSignals` CoreML models fixing music-request crash, Hey Siri & dictation, `16/24/48 kHz` mic HAL fixing false voice-mode switch, **`w22` in-game passive 16 kHz Hey Siri mic auto-suspend with instant resume on exit**); `gamepolicyd` `32/24 MB` Jetsam fix; Spotlight Siri suggestion icons; `remindd`, `ScreenTimeAgent`, `spotlight.IndexAgent`, `livetranscriptionui` (registered on demand only, UI untested), and `biomed`/`coreduetd`/`duetexpertd`; `HarmonyOS_PingFangUI_v2` fixing missing-glyph boxes in CJK text | [`userland/audio_plugin.c`](userland/audio_plugin.c) |
| Control, Fan, RGB, Triggers, CallRec & Wallpapers | **Pure RedMagic OS 10 Mecha `RedMagicControl.app`** (4 tabs: Perf / Fan / RGB / Game, chamfered armor panels & sharp buttons, OLED ACL toggle & Wave-73 frame-pacing), **520 Hz AW96205 dual touch shoulder triggers (`w38`) with visual/per-game mapping & automatic global restore**, **standalone pure iOS 26 `RedwoodCallRecorder.app`** (Voice-Memos-style dual-channel call recorder with SHM-first status & serial queue), **Phase-3 Smart Auto fan + `w24` glitch-free switch & `_pendingStallReset`**, Game Space v2 (side red key + 1:1 overlay + Dynamic Island guard), `AW22127` 3-zone RGB driver, 4 CC modules, `RedwoodButtonBezel`, `RedwoodPosterGallery` (12 galleries / 79 items), `DisplayAlign` (14 pt corner config), and `rw-patch-mg-screenclass` | [`userland/redmagic_control/`](userland/redmagic_control/) · [`userland/callrec/`](userland/callrec/) · [`userland/display_align/`](userland/display_align/) · [`userland/cc_fan/`](userland/cc_fan/) · [`userland/cc_rgb/`](userland/cc_rgb/) · [`plugins/cc-perf/`](plugins/cc-perf/) · [`plugins/btn-bezel/`](plugins/btn-bezel/) · [`userland/poster-gallery-unlock/`](userland/poster-gallery-unlock/) |
| Gestures, Stock UI & Accounts | Wildcard edge-back (`kern.exec_inject_wildcard=1`, WeChat root highlight/mis-tap & `WKWebView` login crash fixes, Photos edge-back without paging); `RedwoodSBHyper` Customize-sheet blank weather icon fallback fix; stock Battery Health / Developer Mode / `114 GiB` Storage v2 UI; `RedwoodAppStoreCornerFix` continuous icon corners; restart-free enterprise trust; Apple Account cold-boot `adid` prompt fix, `*.icloud.com.cn` & `ProtectedCloudStorage` 401-storm fix, `ids_pnr_guard` SMS consent guard, zero-VM Phase C APNs (`redwood_nacd`), Music/TV/Podcasts/Books connectivity, cross-region cache reset (`RedwoodStoreSwitch.app`), SMS banner fix; Safari HFSX downloads, keyboard Jetsam limits, Photos save permissions, Choicy/ElleKit ordering | [`userland/edgeback/`](userland/edgeback/) · [`userland/gap10/`](userland/gap10/) · [`userland/apns_phase_c/`](userland/apns_phase_c/) · [`userland/ios_hyper_port/RedwoodSBHyper.m`](userland/ios_hyper_port/RedwoodSBHyper.m) · [`plugins/appstore-corner-fix/`](plugins/appstore-corner-fix/) · [`scripts/userland/build_settings_fix_t113.py`](scripts/userland/build_settings_fix_t113.py) |
| Display, Touch, Touch ID & Memory | 12 GiB RAM unlock (`7.75 -> 9.00 GiB`) + 3rd-party container `PINNED_SOFT`/`EXC_GUARD` exemption; **native Touch ID / Mesa optical fingerprint (`w35`–`w36e`: Goodix GF95xx + QTEE 5.2.0 compat + single-VBlank HBM-OFF sync + `RedwoodFODHud` v3, live-verified)**; `w12` dark wake handover, `w17` pageable `MiniIOSurface` (breaks 1.04–1.16 GB limit) + 1D wide surfaces; Wave-65 RM692H5 `120→60→30 Hz` drop & low ACL, True Tone ALS color engine, SM8750 DPU 12.0 DSPP PCC Night Shift matrix; game touch triple-fix (narrow edge thresholds, GT9916 4–6 ms tap scan, `bot34` 125 Hz hold heartbeat) | [`patches/xnu-12377/`](patches/xnu-12377/) · [`userland/touchid/`](userland/touchid/) · [`patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch`](patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch) |
| Video, Recording & Camera | Iris VPU v3.5 **VP9 P0/P2** and **AV1 Main** (8/10-bit P010, Film Grain, `av1C`) HW decode, multilayer HEVC-Alpha SW fallback; `w18_m2fast` `MiniM2Scaler` integer fast path (`5.38x`, fixes `14.6 fps` screen recording); `w18_asyncq` growable `32 -> 512` queue (fixes export/video-send 0% deadlock) + `RENAME_SECLUDE` screen-record fallback; Stock-First camera chain (1x / 0.5x / UDC, `rewinddir` MFNR, AWB `0x66c` auto-probe, 8-bit `'420v'` BT.709 color-space fix) & `AudioRemixSubscriber` guard | [`userland/iris_vt_decoder.c`](userland/iris_vt_decoder.c) · [`userland/cam3ad/`](userland/cam3ad/) · [`patches/xnu-12377/added/iokit/Kernel/MiniM2Scaler.cpp`](patches/xnu-12377/added/iokit/Kernel/MiniM2Scaler.cpp) |
| Wireless, Cellular, BT & Sensors | Wi-Fi 7 (4096-QAM / VHT clamps, `802.1X` Enterprise, SoftAP hotspot, QRTR 256-slot, 160 MHz resolver, 2.4G/BLE coexistence); **bidirectional `awdl0` AirDrop (SCC-STA `5220 MHz` + `librw_w2p.dylib`, live-verified)**; SIM hot-plug UIM `0x0038` provisioning (incl. `w26` Slot 2) & `bb_block_resets=1` 5G-A bar retention + `hw.nx789j_bb_recent_qmi`; BT `0xFE29 -> 0x2042` scan fix, `w25`/`w26_combo` GICv3 cluster-0 SPI routing & WCN7860 `LE_Set_Event_Mask` bit-40 (live-verified), `BTServer` (AVRCP/LE/MAP/PBAP), AirPods popups, Wave-64 perceptual haptics; pedometer, **ST54J/ST21NFC driver (with Wave 11 idle power-off)**, `nx789j_ir`, GNSS idle backoff, LAN `airplayd` probe | [`patches/xnu-12377/added/`](patches/xnu-12377/added/) · [`userland/awdl_fix/`](userland/awdl_fix/) · [`userland/nfc_bridge/`](userland/nfc_bridge/) · [`patches/xnu-12377/w28-w34o-awdl-nfc-usb-audio.patch`](patches/xnu-12377/w28-w34o-awdl-nfc-usb-audio.patch) |
| OS Switcher, USB, Storage & Power | Two-way one-tap OS switcher (tested only on third-party Android 17 HyperOS + KernelSU + DualBoot v10: Android `SwitchToIos.apk` + QS tile locking LUN 4 via `/0:0:0:4`, **pure iOS 26 `SwitchToAndroid.app`** with Light/Dark support & error unlock); Apple USB Mode 1/NCM/usbmuxd/`BoardId 0x0C`/wireless CoreDevice & auto DDI/`en1` IPv6 & **`w74b` DWC3 USB recovery**; `MinimalAppleACM` alignment; dynamic `114 GiB` geometry configurator & anti-brick guards; **active `w38` kernel (`w16`/`w21`–`w38`)**: **`w37` IPCC IRQ**, **Wave-62..73 thermal/bypass/pacing**, **Wave 11 power tuning** (GPU `active_floor=5`, `touch_hold_decay=1`, game-only lowlat audio, RM692H5 low ACL, NFC off, `dasd` disabled) | [`userland/switch-os/`](userland/switch-os/) · [`userland/lockdown_fix/`](userland/lockdown_fix/) · [`kernel/configure_unixnu_geometry.py`](kernel/configure_unixnu_geometry.py) · [`kernel/usbcdc-w74b-dwc3.patch`](kernel/usbcdc-w74b-dwc3.patch) · [`patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch`](patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch) · [`patches/xnu-12377/w37-ipcc-irq.patch`](patches/xnu-12377/w37-ipcc-irq.patch) · [`patches/xnu-12377/w38-aw96205-triggers.patch`](patches/xnu-12377/w38-aw96205-triggers.patch) · [`docs/community/STORAGE.md`](docs/community/STORAGE.md) |

Source scope (exact list in `SOURCES.json`):

- **Included in this repo**: GPU companion entrypoints, pure Mecha `RedMagicControl.app` & Game Space v2 (`rw_gamectl.c` per-game triggers/ACL), **`userland/callrec/`** (standalone iOS 26 `RedwoodCallRecorder.app`, `rw-callrecd`, `rw-callrecctl`), **`userland/touchid/`** (`bkdm1_mesa`, `RedwoodFODHud` v3), **`userland/awdl_fix/`**, **`userland/nfc_bridge/`**, **`userland/apns_phase_c/`**, Control Center (fan [incl. `w24` hardening] / RGB / performance / USB mode), edge-back, side-button animations, native wallpaper gallery, App Store icon corners, `DisplayAlign`, `mg-screenclass`, `MTLB` compat upgrader, `RedwoodSBHyper`, `RedwoodStorageFix`, `replay_fix`, `redwood_usbmuxd`, `RedwoodSpotlightIcons`, `pkr110_port`, `xcode_dev`, two-way OS switcher (pure iOS 26 `SwitchToAndroid.m`), Iris video, `M2Scaler`, `cam3ad`, audio plugin (incl. `w22` in-game Hey Siri gate), `gap10` (Battery Health W26 plus preflight/NFC/OTG/sensor CLIs), `inject26.c` pocket-wake patch, and kernel patches (`w22`–`w38`, `w74b` DWC3 & host tests incl. `test_nx789j_triggers_host.py`).
- **Verified on device, not yet exported here**: `RedwoodSiriAuth`, `boot_apply.sh`, `inject_store26`, `RedwoodEnterpriseTrust`, `redwood_gnssd`, and select `cam3ad` vendor glue files.

## Status

| State | Subsystems |
| --- | --- |
| Working | Boot & two-way OS switcher (third-party HyperOS base, pure iOS 26 `SwitchToAndroid.app`), 9 GiB usable RAM unlock, Adreno 830 Metal V2 (Wave 10 `5c42e84`, `AIR -> NIR/IR3 -> PM4`) & legacy MTLB compat, 120 Hz / wake handover / True Tone & Night Shift toggles (not colorimeter-calibrated), native Touch ID / Mesa optical fingerprint (Goodix GF95xx), bidirectional AirDrop (`awdl0`), **520 Hz dual touch shoulder triggers (AW96205 + visual/per-game mapper & auto global restore)**, **pure Mecha `RedMagicControl.app` (4 tabs + OLED ACL + frame-pacing)**, **standalone pure iOS 26 `RedwoodCallRecorder.app`**, Game Space v2 / fan / 3-zone RGB / 4 CC modules / side-button animations / native wallpaper gallery, App Store icon corners, global edge-back, Iris H.264/HEVC/VP9/AV1 HW decode & M2Scaler recording, Stock-First camera chain (1x / 0.5x / front UDC, mostly indoors), Wi-Fi 7 (4096-QAM/802.1X/SoftAP/160 MHz), BT scan & AirPods popups, single-SIM 5G-A/VoLTE & SIM hot-plug, `w37` IPCC IRQ & `w74b` DWC3 USB recovery, full Siri / Hey Siri / dictation, sensors / pedometer / GNSS, Battery Health / Battery Usage (`PerfPowerServices_rw`) / Developer Mode / 114 GiB Storage, Reminders / Screen Time / Spotlight, LAN `airplayd` probe |
| Experimental / Placeholder / Untested | Dual-SIM 5G SA / dynamic DDS (`modem_dsds=0`), USB Mode 1 with Mac Xcode (Mode 0 & wireless CoreDevice/DDI verified), LAN AirPlay TV casting, Live Captions UI end-to-end, CarPlay on a real head unit, NFC standby placeholder bridge (`readingAvailable=false`, no card read / Apple Pay), native 32-slot UFS DMA (`ufs_native=0`); iMessage / FaceTime (daemons & `redwood_nacd` online, long-cycle two-way tests pending), outdoor GNSS accuracy & long voice calls not thoroughly tested |
| Unsupported | Stock high-voltage proprietary fast charge (`pmic_wr=0`, basic safe charging only), iCloud Advanced Data Protection (ADP), Apple Intelligence, Face ID / Apple Pay / Secure Element / UWB / Thread / ANE |

## Known Issues

- **Intermittent pocket / screen-off sleep-of-death (userland hotfix live, kernel hardening pending)**: Live `spindump`/unified-log forensics traced this to `libredwood26_bot34` (`inject26.c`) synthesizing 0-ms Lock DOWN+UP pairs for touches arriving during the 0..500 ms post-lock window; equal timestamps invert inside SpringBoard `NSSortDescriptor("timestamp")`, dropping UP and permanently wedging `SBLockHardwareButton.buttonActiveAssertion`. The userland hotfix ([`patches/userland/inject26-pocket-wake-drop-0ms-lock.patch`](patches/userland/inject26-pocket-wake-drop-0ms-lock.patch)) is live-verified (5 consecutive real power-button toggles clean); `w26-sleep-wake-diag-logtail.patch` and touch dark-sleep deferral bounds remain pending for a future kernel wave.
- **Heavy 3D gaming drain & higher idle drain**: *Honor of Kings* at 120 FPS initially drained roughly **10% battery in 10–12 minutes** (~4–5+ W under load), dropping to roughly **7%** after `NativeMetal` upstream waves (`b0e5dfa`). **Wave 10 GPU optimizations, `dadagpu_ifpc=1`, Wave-73 frame-pacing, and Wave 11 power tuning** (GPU `active_floor=5`, `touch_hold_decay=1`, game-only low-latency audio, RM692H5 low ACL, idle NFC off, `dasd` disabled) further reduced idle drain; open-source GPU/scheduler efficiency gaps and periodic Hey Siri wakeups (no Apple AOP coprocessor) still leave battery life behind stock Android.
- **Third-party HyperOS base (not stock RedMagic OS)**: Slot B runs a third-party Android 17 HyperOS port (`NX789J_HyperOS_12.3` + KernelSU + DualBoot v10), not stock RedMagic firmware. Camera `.so` behavior (`0x66c` AWB ABI), the two-way OS switcher, and Android 17 LUN 4 drift were never tested on stock RedMagic OS, so stock-ROM devices may behave differently.
- **Battery Usage data collection restored**: `PerfPowerServices_rw` is now running and populating `CurrentPowerlog.PLSQL` (85/321 non-empty tables, including `PLBatteryAgent_EventBackward_Battery`, `PLAccountingOperator_EventInterval_EnergyEstimateEvents`, `PLAppTimeService_Aggregate_AppRunTime`, and `PLBatteryAgent_EventBackward_BatteryUI`). `PLAccountingOperator_Aggregate_RootNodeEnergy` remains 0 rows; long-term stability continues to be monitored.
- **Merged but not fully verified or placeholder-only**: dual-SIM 5G SA / dynamic DDS (untested with two SIMs); USB Mode 1 Mac Xcode debugging (wireless CoreDevice/auto DDI verified, wired `devicectl` pending; keep `hw.nx789j_usb_mode=0`); LAN AirPlay (probes only, real TV casting untested); Live Captions UI and real CarPlay head units untested; NFC is a standby placeholder bridge (no card read / transit / Apple Pay); iMessage / FaceTime, outdoor GNSS accuracy, and long voice calls not thoroughly tested; native 32-slot UFS DMA (`ufs_native=0`, deferred due to risk).
- **Other caveats & hardware boundaries**:
  - Rear 1x, 0.5x, and front UDC capture via stock `.so` libraries (mostly tested indoors / dim rooms), but the under-display front camera (UDC) looks soft due to display transmittance and incomplete tuning; macro mode `s0`, bright-scene/outdoor/HDR/night same-RAW 5-stage diffs, `pLTMStats`, and OIS/M4 tuning remain unfinished.
  - True Tone / Night Shift wire up the DSPP PCC matrix toggles without crashing across sleep/wake cycles, but physical OLED color temperature has not been verified with a colorimeter.
  - Iris hardware decoding allows at most 4 concurrent sessions (`IRIS_MAX_SESSIONS=4`); opening a 5th preview stream (e.g. in App Store) hits the cap, and heavy multi-video feeds still run warm.
  - Horizontal side margins in the *Honor of Kings* lobby come from the game's hardcoded notch safe-area config (iOS already reports `(0,0,0,0)` full-screen insets) and cannot be forced away without modifying the game binary.
  - `backboardd` external-surface async commit stays off (`extSurfaceEnabled=false`) until a `finishExternalUpdate` drain hook is added.
  - Clean Linux cross-builds of `NativeAdrenoMetal` match exported/imported symbols and dependencies of the live binary, but embedded build-directory strings cause different hashes; live parity testing is still pending.
  - Hardware and ecosystem boundaries: no stock high-voltage proprietary fast charge (`pmic_wr=0`, basic safe charging only), Face ID / Apple Pay / Secure Element / UWB / Thread / ANE, iCloud ADP, or Apple Intelligence; with no Apple hardware FairPlay key root, encrypted App Store apps cannot run out of the box (upstream `v76` relied on user-supplied personal credentials; this repo includes no credentials or bypass tools).

## Offline Tests & Notes

On macOS (Apple Clang) or Linux (Clang/GCC + ASan/LSan/UBSan) with Python 3 (no phone or SDK needed):

```sh
python3 scripts/check_host.py
# Or run individual host suites:
python3 -B scripts/kernel/test_redmagic_control_host.py
python3 -B scripts/kernel/test_gamespace_host.py
python3 -B scripts/kernel/test_nx789j_triggers_host.py
python3 -B userland/edgeback/test_edgeback_host.py
```

See [`AI_GUIDE.md`](AI_GUIDE.md) for running tests and troubleshooting.

Three things to check before flashing or building:

1. Upstream `v76` assumes 512 GB / `32 GiB` (`14 + 18 GiB`); this 256 GB phone uses `114 GiB` (`14 + 100 GiB`). Don't mix `vendor_boot.img` across layouts — see [`docs/community/STORAGE.md`](docs/community/STORAGE.md).
2. Write only to LUN 4 and leave `boot_b`, `vendor_boot_b`, `LUN 5`, and Android `userdata` alone. Match LUN 4 via `/sys/block/<disk>/device -> /0:0:0:4`.
3. Bring your own Apple IPSW/SDK, Qualcomm/Nubia firmware, stock camera `.so` libs, and prebuilt images. Sign userland Mach-Os with `ldid -S` (no static `PrivateFrameworks`), and keep kernel objects `FP_ARITH=0`, `0 ___udivti3`, `-Werror`.

Docs:

- [`CHANGELOG.md`](CHANGELOG.md) — Detailed wave-by-wave log
- [`AI_GUIDE.md`](AI_GUIDE.md) — Offline tests & troubleshooting
- [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) — GPU / [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) / Mesa notes
- [`docs/community/KERNEL.md`](docs/community/KERNEL.md) — XNU 12377 patch replay
- [`docs/community/STORAGE.md`](docs/community/STORAGE.md) — 32 GiB vs 114 GiB geometry & guards
- [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6) — Archived upstream `v76` docs
- [`NOTICE.md`](NOTICE.md) · [`DISCLAIMER.md`](DISCLAIMER.md) · [`LICENSE`](LICENSE) — Licenses & disclaimer

## Upstream & Credits

Core bring-up comes from [GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26) (`v76`), graphics from [UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal) and [Mesa](https://gitlab.freedesktop.org/mesa/mesa), plus patches and ideas from the projects below.

| Project / Author | What we used |
| --- | --- |
| **[GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)** (LINCC) | Main baseline `v76` (`2399474`): bare-metal XNU `12377`, DualBoot v10, 4-layer LBA locks, VoLTE, WCN7860 Wi-Fi 7, QCC2072 BT, camera framework, Iris base, HFSX FPFS. See also [skyward-nx789j](https://github.com/GIT-LINCC/skyward-nx789j). |
| **[UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal)** (`breezeczz`, `filipnavara`, et al.) | GPU baseline `9ab2d5a` (PR #71–#75), plus Gen-agnostic fixes from PR #80/#81/#84/#87/#88. Companion repo: [chashaochang/NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830). |
| **[Mesa Freedreno / IR3](https://gitlab.freedesktop.org/mesa/mesa)** | NIR / IR3 compiler baseline `85fda3b` and A8xx register headers (`NativeMetal V2` emits PM4 directly without a Vulkan/Turnip runtime). |
| **[Fcaing/hakios-pkr110-ios26](https://github.com/Fcaing/hakios-pkr110-ios26)** | Pure-BLE AirPods popups & RSSI, `nuh_layer_id` / `PREFIX_SEI 0xa5` HEVC filtering, `AudioRemixSubscriber` guard, `f2fs_shrink.c`, `fast_aea_decrypt.py`, dynamic GPT & release audit scripts. |
| **[melvincarroz/ios-hyper](https://github.com/melvincarroz/ios-hyper)** | BT `0xFE29 -> 0x2042` scan translation, Low Power Mode hooks, cold-boot BT bind, `RENAME_SECLUDE` fallback, DSPP PCC Night Shift, `light_colour.h` True Tone, Choicy/ElleKit ordering, dual-SIM 5G SA / dynamic DDS QMI, AWDL integration. |
| **[iola1999 / HakiOS community](https://github.com/iola1999/hackios-redmi-k90-annibale)**, `superboyyy`, `oosexgang` | `hackios-redmi-k90-annibale`, `hackios-xnu-kernel`, `hakios-arm64e-dada` SM8750 drivers, Linux build wrappers, modem/Wi-Fi references. |
| **[akshaynexus/OneiOS](https://github.com/akshaynexus/OneiOS)** & **[ios-on-switch-lmao](https://github.com/brunostjohn/ios-on-switch-lmao)** | `strength^0.65` haptic curve, pitch detection notes, portable AWDL stack. |
| **[UniXNU](https://github.com/UniXNU/UniXNU)** & **[Mu-Silicium](https://github.com/Project-Silicium/Mu-Silicium)** | XNU porting toolchain, SM8750 UEFI framework, `SiliciumPkg`. |
| **Apple OSS (`xnu` / `hfs`)** | `xnu 12377.121.6` and `hfs 715.120.4` base sources (`APSL-2.0`). |
| **Linux (`ath12k` / `mhi`) & tools** | `libssc`/`libqmi`, **opa334** (`Choicy` / `ElleKit`), **ProcursusTeam** (`ldid` / `Sileo`), `apple-auth`, `Mbed TLS`, `DrWhax/unfairplay` (user-supplied). |

Full license texts and excluded assets: [`NOTICE.md`](NOTICE.md) and [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6).
