# ath12k.o 5-Stage Lineage & Rebuild Dependency Summary

> **Status**: Documented for completeness & license review. Upstream Linux `ath12k` / `mhi` sources are NOT redistributed inside this supplement pack; only the self-developed W2 MCS clamp diff (`ath12k-w2-mcs-clamp.patch`) and source hashes are recorded.

## Why Candidate `out/oss-review-w21b` Cannot Rebuild `ath12k.o` Alone

The candidate repo ships only **Stage 5** (`pkr110-wifi160-ath12k-cand.patch`, `nw_awdl.c`, and `ios-hyper-awdl-ath12k-cand.patch`). The live `ath12k.o` (`a2fd3137217880f1875e52adf57922a42d9dd0ed1feb43b24451879f076f6603`) is produced across **5 sequential stages**:

| Stage | Description | Required Inputs | Present in `out/oss-review-w21b`? |
| --- | --- | --- | --- |
| **Stage 1** | Base NX789J `ath12k` build (`v76`) | Upstream `hakios-arm64e-dada/base/xnu-deps/build/ath12k` (`ath12kwifi` + Linux `ath12k`/`mhi` dual `BSD-3-Clause-Clear`/`GPL-2.0`) + dev repo `scripts/kernel/build_ath12k_nx789j.sh` | **NO** |
| **Stage 2** | W2 4096-QAM / VHT MCS 10–11 / HE MCS 12–13 clamp | `ath12k-w2-mcs-clamp.patch` (included in this directory; patches `dp_rx.c`, `dp_htt.c`, `wifi7/dp_tx.c`) | **NO** (previously only in Linux cross-build working tree) |
| **Stage 3** | W3 802.1X Enterprise EAP | `nw_crypto.{c,h}`, `nw_sta.c` generated via `patch_nw_crypto.py` + `patch_nw_sta.py` + `build_ath12k_w3.sh` | **NO** (only in private `wifi-8021x/` + Linux cross-build working tree) |
| **Stage 4** | W4 SoftAP / Hotspot (`nw_ap.c`) | `nw_ap.{c,h}`, `nw_mac80211.h`, `nw_sta.h` + `patch_ath12k_w4.py` + `build_ath12k_w4.sh` | **NO** (only in private `wifi-hotspot/` + Linux cross-build working tree) |
| **Stage 5** | 160 MHz + AWDL silent-AP bridge (`w20d`) | `pkr110-wifi160-ath12k-cand.patch` (`nw_sta.c`) + `nw_awdl.c` + `ios-hyper-awdl-ath12k-cand.patch` (`nw_wifi.c`, `nw_mac80211.c`, `nw_ap.c`) | **Partial** (160 MHz in `main`; AWDL in dev untracked / candidate `main`) |

Note: Without **Stage 4** (`nw_ap.c`), **Stage 5** (`ios-hyper-awdl-ath12k-cand.patch`) cannot find its patch target `gen/src/nw_ap.c`.

## Live Source SHA-256 Reference (Non-Redistributed Working Tree Hashes)

| Component / File | SHA-256 |
| --- | --- |
| `wifi-8021x/patch_nw_crypto.py` | `20fbf686612f4eb3927eae38fb2913eb3058ef7635739c259799c0471b57c01a` |
| `wifi-8021x/patch_nw_sta.py` | `991d5319c5c1838ebd5bc433027374d4143f6515f3ca2de672790bf5a0d6acce` |
| `wifi-8021x/build_ath12k_w3.sh` | `eabde473310f86d6d23ad18203bfecdb9016e785a0bbbdb142c31bb1201fe040` |
| `wifi-hotspot/patch_ath12k_w4.py` | `191b1d4c226f9c8ac4b64a06cca0f5afab61ee37d57d05044555d03c5ad0b100` |
| `wifi-hotspot/build_ath12k_w4.sh` | `c2ecadb108906348666e601423d9e9344f210d731c0f884b19a5d3c932e0b277` |
| `wifi-hotspot/src_ath12k/nw_ap.c` (pre-w20d) | `6596a4cefca04fcada3d8c09ba27e5d8abeadd094b6a8e2e35378009afb723e1` |
| `wifi-hotspot/src_ath12k/nw_ap.h` | `7606e68599c98fb27e771371cac14c10cdbfe9ef7a6bbf8a37b3c0b816c53784` |
| `wifi-hotspot/src_ath12k/nw_mac80211.h` | `9ba049c3e0a32d9d4ca6731aa4907713dd43bf701abbe042f64ab51d2ab407c2` |
| `wifi-hotspot/src_ath12k/nw_sta.h` | `3713c91edd70216c00854a917ffab48c39f6d3682347baf1c44bd35cb354f64a` |
| Live `gen/src/nw_crypto.c` | `358b328c190558fc117a138630caa3b61199ffba28ade8191ec6e7458b7479e4` |
| Live `gen/src/nw_crypto.h` | `030503ff9d5029e7b1590e7347627b6e849ab8588a0c933d3d21fbdb1adaafc4` |
| Live `gen/src/nw_sta.c` (post-w20c) | `f356c1b58a1d9a12c8855ba8a2a3ff6214bdf9293353a3e3b6ce6305b8ba19b0` |
| Live `gen/src/nw_ap.c` (post-w20d) | `abe334d9ef7cd9c7afbfbc506d11cbd47554f627f7c409b511531f9fc7048b9d` |
| Live `gen/src/nw_wifi.c` (post-w20d) | `6393e60540c40420ae4825339c11d7c585cecac0684c26b48faf99cbd316c23a` |
| Live `gen/src/nw_mac80211.c` (post-w20d) | `399fa81ed9c18c05f5951e3f82bb228b0168ada11aae685ef29079c2498c34e3` |
| Live `gen/src/nw_awdl.c` | `0c65b5c29bde7665a21ea8769f47accfc66a47b42fb53331f705ef8971adf27b` |
| Live `out/ath12k.o` | `a2fd3137217880f1875e52adf57922a42d9dd0ed1feb43b24451879f076f6603` |

## Licensing Action Required Before Redistributing Stages 1, 3, 4

- Upstream Linux `ath12k`/`mhi` headers & C files are dual-licensed `BSD-3-Clause-Clear OR GPL-2.0`; any open-source release MUST explicitly elect and document `BSD-3-Clause-Clear` (and include its full text + copyright notices).
- `nw_ap.c`, `nw_crypto.{c,h}`, `nw_mac80211.h`, `nw_sta.h`, and the `ath12k` patch scripts derived from `hakios-arm64e-dada` require upstream rights verification (`oss-rights-92b5132.csv`) and SPDX headers before publishing.
