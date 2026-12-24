# NX789J HakIOS iOS 26.6.2 (23G90) — External Developer Build & Dependency Guide

> This document supplements `out/oss-review-w21b/` with the exact toolchain versions, user-supplied proprietary prerequisites, and end-to-end build ordering verified against the live development environment. No proprietary Apple, Qualcomm, or Nubia assets are redistributed here.

## 1. Pinned Host Toolchain (Linux Cross-Build Environment)

| Tool | Verified Version | Purpose |
| --- | --- | --- |
| UniXNU Clang/LLVM | `clang 24.0.0git` (`/opt/unixnu-linux/llvm/bin`) | `arm64e-apple-ios26.0` kernel, userland & GPU cross-compilation |
| Darwin Linker / Tools | `ld64-956.6`, `LLD 17.0.6` (`/opt/unixnu-linux/CommandLineTools/usr/bin`) | Mach-O linking (`ld`), `ar`, `nm`, `otool`, `strip`, `migcom`, `xnu-host-cc` |
| `ldid` (Procursus) | `2.1.5-procursus7` | Real ad-hoc Mach-O code signing (`ldid -Cadhoc -Hsha256 -S`). Note: `UniXNU/scripts/linux/codesign` is an empty `exit 0` stub on Linux. |
| Rust toolchain | `rustc 1.102.0-nightly (a27f10be2 2026-12-13)` + `rust-src` | `native-metal-v2-ffi` (`-Zjson-target-spec -Zbuild-std=std,panic_unwind`) |
| Cargo | `cargo 1.102.0-nightly (7eba9fe95 2026-12-11)` | Workspace-only (`Cargo.lock` has 7 local crates, 0 external crates.io deps) |
| LLVM assembler (`llvm-as`) | `17.0.6` | Reproducible shader header generation (`patches/shaders/build_headers.py`) |
| Meson + Ninja | `meson 1.7.2` + `ninja` | Mesa freedreno/ir3/nir static library cross-build |
| Python | `3.11.6` | Build scripts, stub generation (`PyYAML`), offline test suites |
| Host C/C++ compiler | `gcc 12.3.1` (openEuler) / `clang++` | Host-side ASan/UBSan unit tests (`check_host.py`, `check_gpu.py`, `hfs_guard_mock.c`) |

## 2. User-Supplied Prerequisites (NOT Redistributed)

External developers must legally obtain and supply these inputs locally:

1. **Apple iOS 26.6.2 (23G90) IPSW / dyld_shared_cache / Apple `iPhoneOS.sdk`**
   - Kernel cross-build SDK (`iPhoneOS.xnu.sdk` + `Platforms/iPhoneOS.platform` + `libcc_kext.a`).
   - Userland/GPU `.tbd` SDK (tested with `iPhoneOS16.5.sdk` for `gen_syslibroot_stubs.py`).
2. **Stock Android Firmware Blobs (RedMagic 10 Pro / NX789J / SM8750)**
   - Extracted from your own device (modem, Wi-Fi/BT, audio/AW88261, Iris video, Adreno 830, AW22127 RGB, CamX `.so` + `sensormodule`).
3. **Pinned Upstream Source Checkouts**
   - Apple `xnu-12377.121.6`
   - Upstream HakIOS `v76` baseline (`2399474`)
   - `UniXNU/NativeMetal` at `9ab2d5afa41a32601cbdb9a6d870a22409c403e9`
   - `Mesa` at `85fda3b36405bcaea8bffc64aa4f2651dc90770d`
   - Upstream `hakios-arm64e-dada` `ath12k` dependencies (Linux `ath12k`/`mhi` dual `BSD-3-Clause-Clear`/`GPL-2.0` + `ath12kwifi` shim) — required only for rebuilding `ath12k.o` Stages 1–4.

## 3. Build Order

### 3.1 Partition Geometry Guard (Anti-Brick)
Never flash a 32 GiB `vendor_boot.img` onto a 256 GB (114 GiB `unixnu`) device, or vice versa.
Use `kernel/configure_unixnu_geometry.py` to atomically update all 5 source sites (`loader/loader.c`, `redwood_ufs.c`, `redwood_ufshc.h`, `redwood_ufshc.c`, `userland/init.c`):
- Upstream 512 GB / 32 GiB default: `start_lba=115482368`, `total_blocks=8388608`, `MAX_MEM_SIZE=0x1F0000000ULL` (8 GB).
- 256 GB / 114 GiB custom layout: `start_lba=31506176`, `total_blocks=29884416` (`14.0 GiB` APFS RO + `100.0 GiB` HFSX `/private/var`), `MAX_MEM_SIZE=0x340000000ULL` (12 GB+ class).

### 3.2 Kernel (`mach.development.bcm2837`)
1. Start from `xnu-12377.121.6` + `v76` base patches + `patches/xnu-12377/added/` overlays.
2. Apply non-security post-v76 core edits: `kernel/xnu-core-non-added-post-v76.patch` (`osfmk/arm/pmap/pmap.h` 36-page bootstrap table for >8 GB RAM, `bsd/conf/files` adding `redwood_edgeback.c` & `nx789j_rgb.c`, `bsd/netinet/tcp_usrreq.c` `redwood_usb_mux_is_owner_pid`, `osfmk/arm64/loader_return.c` `nx789j_rgb_quiesce`).
   - *Security note*: `miniamfi.c` TrustCache / `kern_minimac.c` AMFI devmode / `task_apply_nx_3p_ipc_policy` edits are intentionally excluded from this supplement and must NOT be assumed active in clean builds.
3. Build external static libraries (every object MUST pass `FP_ARITH=0`, `0 ___udivti3`):
   - `libNx789jUsbCdc.a`: apply `kernel/usbcdc-w5-w10-sync.patch` onto `usbcdc/`, then run `kernel/build_usbcdc_12377.py` (env: `NX789J_XNU`, `NX789J_USBCDC_SRC`, `NX789J_SDK`, `NX789J_OUT`).
   - `ath12k.o`: follow Stages 1–5 documented in `kernel/ath12k-w2-w4-summary.md` (apply `kernel/ath12k-w2-mcs-clamp.patch` at Stage 2).
   - `libNx789jAwdl.a`: compile `bsd/dev/awdl/*.c` + `iokit/Kernel/RedwoodAWDL.cpp` when enabling experimental AWDL.
4. Run initial XNU `make` (expect DriverKit IIG PAC mismatch on Linux LLVM).
5. Run `kernel/fix_iig_pac.sh` (env: `NX789J_XNU`, `NX789J_SDK`, `ATH12K_OBJ`, `USBCDC_LIB`, `NX789J_OUT`). This patches `SimpleMemberFunctionCast` across `>= 18` `.iig.cpp` files to `cfnty`-typed `ptrauth_auth_and_resign`, recompiles `*.iig.o`, relinks `mach.development.bcm2837`, and asserts `0xa2a5` / `blraaz` are absent from `IOService::_Dispatch`.

### 3.3 Userland Modules
- Selected candidate modules: `scripts/build_selected.py` (ensure `lipo`, `strip`, `strings`, and real `ldid` are on `PATH`; see handoff report for `build_cc_fan_module.py` and `build_{sensors,settings}_*.py` fixes).
- Supplemental self-developed modules in `userland/`:
  - `userland/mtlb-compat/build.sh` (`SDK=/path/to/iPhoneOS.sdk LDID=/path/to/ldid`)
  - `userland/poster-gallery-unlock/build_poster_gallery.sh` (`SDK=... LDID=...`)
  - `userland/switch-os/ios/build.sh` (`SDK=/path/to/iPhoneOS.xnu.sdk LDID=...` — requires `iPhoneOS.xnu.sdk` because stock `iPhoneOS16.5.sdk` lacks `sys/reboot.h`) & `userland/switch-os/android/build.sh` (optional `ANDROID_SDK_ROOT` for APK; `nx_clamp_slot_a` verifies `/sys/block/<disk>/device` ends with `/0:0:0:4`)
  - `userland/build_redwood_audio.sh` (`AUDIO_SRC=... ADDED_SYS=... SDK=... LDID=...`)
  - *Temp-dir safety*: all 4 userland build scripts treat `WORK` strictly as a non-destructive parent directory (`WORK_BASE="${WORK:-${TMPDIR:-/tmp}}"`) and create/clean only their own `mktemp -d` child directory.
- Signing gate: verify every Mach-O with `ldid -Cadhoc -Hsha256 -S` and `otool -L` (zero static `PrivateFrameworks`).

### 3.4 Adreno 830 Metal V2 (`NativeAdrenoMetal.bundle`)
Use `NativeMetal/tools/build_gpu_clean.sh`:
```bash
NATIVE_METAL_BASE=/path/to/NativeMetal \
MESA_BASE=/path/to/mesa \
NM_PATCHES_DIR=/path/to/candidate-NativeMetal/patches \
NX789J_SDK=/path/to/iPhoneOS16.5.sdk \
LDID=/path/to/ldid \
MESON_BIN=/path/to/meson \
CARGO_NET_OFFLINE=true \
  bash NativeMetal/tools/build_gpu_clean.sh
```
Notes:
- Sets `PYTHONHASHSEED=0` and `MESA_GIT_SHA1_OVERRIDE=85fda3b364` without relying on historical `out/w21b-gpu-order.json` or personal `-ffile-prefix-map` paths.
- **Current reproducibility & parity caveat**: an isolated Linux build from this script (after fixing `headers` pre-creation) produces the same byte size (`15,891,024 B`), exports (`3955`), imports (`575`), and linkage (`9` deps, `0` `PrivateFrameworks`) as the live copy, **but a different SHA-256** (`8fd8e619...` vs `a5864d58...`, and `strings` retains 5 lines containing the random temp build directory). Full deterministic hash parity and on-device functional equivalence are **not yet proven**.
- Uses `NativeMetal/tools/build_a830_ios_bundle.sh` (Linux iOS 26.6.2 builder), **NOT** the macOS-only iOS 27 `Sources/tools/build_ios_bundle.py`.
- `gen_syslibroot_stubs.py` synthesizes arm64e stub dylibs locally from your own Apple iPhoneOS SDK `.tbd` files; generated stubs must never be redistributed.
- Output bundle carries zero `PrivateFrameworks`, `vulkan`, `freedreno`, `turnip`, `gallium`, or `metal2vulkan` linkage.
