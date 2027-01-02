# NX789J · 红魔 10 Pro iOS 26.6.2

![Device](https://img.shields.io/badge/Device-RedMagic%2010%20Pro%20(NX789J)-E11D48?style=flat-square)
![SoC](https://img.shields.io/badge/SoC-SM8750%20%7C%20Adreno%20830-0EA5E9?style=flat-square)
![iOS](https://img.shields.io/badge/iOS-26.6.2%20(23G90)-111827?style=flat-square)
![XNU](https://img.shields.io/badge/XNU-12377.121.6%20(arm64e)-4F46E5?style=flat-square)

红魔 10 Pro（`NX789J` / SM8750 / Adreno 830）上跑 iOS 26.6.2（`23G90`）的自用改动汇总。

[English](README_EN.md) · [更新说明](#更新说明) · [实机截图](#实机截图) · [相对上游改了什么](#相对上游改了什么) · [当前可用情况](#当前可用情况) · [存在的问题](#目前存在的问题) · [更新日志](CHANGELOG.md) · [离线测试](#离线测试和注意事项) · [上手指南](AI_GUIDE.md) · [上游和致谢](#上游和致谢) · [许可说明](NOTICE.md)

基于 [GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)（`v76`）继续往日常可用的方向改，GPU 部分单独放在 [chashaochang/NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830)（基于 [UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal) 和 Mesa Freedreno / IR3）。

本测试机是 **256 GB / 12 GiB 内存**版红魔 10 Pro，Slot B 跑的是**第三方移植的 Android 17 HyperOS 底包**（`NX789J_HyperOS_12.3` + KernelSU + DualBoot v10），**不是红魔官方原厂系统**；相机 `.so`（`0x66c` AWB ABI）、双向一键切系统和 Android 17 盘符漂移逻辑都只在这个三方底包上验证过，未在红魔官方 ROM 上测试。

这仓只放源码、补丁和离线测试脚本，不带 IPSW、SDK、固件、原厂相机 `.so` 或可以直接刷的镜像。上游作者和参考项目放在文末的[上游和致谢](#上游和致谢)里。

> **声明（先叠个甲）**：本仓新增和修改的代码、脚本几乎全部由 AI 辅助生成，作者本人对内核与底层原理并不懂，只是自己折腾着玩。编译或刷机前，**请务必自行审查代码安全性，或者交给 AI 通读确认没问题再动手**；涉及分区、内核和系统刷写随时有变砖、丢数据甚至烧硬件的风险，**一切后果自负**。另见 [`DISCLAIMER.md`](DISCLAIMER.md)。

## 更新说明

- **2027-01-02（上游巡检安全合入 — 纯源码，未重编真机二进制）**：合入 `GIT-LINCC/nx789j-hakios-ios26` `2361025ae5` 中 `userland/iris_vt_encoder.c` 规范化 Apple 硬件编码器 ID（`com.apple.videotoolbox.videoencoder.{h264,hevc}`，兼容旧 Redwood ID），并新增宿主静态门禁 `scripts/kernel/test_iris_enc_ids_host.py`。其余内核/GPU/真机改动（Wave-80/81/82/83/84/95c/96/97/98/99 与 `UniXNU/NativeMetal` PR `#98/#110/#118/#143`）均已归档待人工审批，未自动刷机或改真机。
- **2026-12-31（Wave 13.5：7 轮对抗审查缺陷全量修复 — 已部署验收）**：
  - **P0 修复（3 项）**：① `rw-gamectl` 进入自定义肩键游戏前自动快照全局 `hw.nx789j_triggers_map` 至 `/private/var/tmp/rw_gs_saved_trig_map.state`，切换至「跟随全局/关闭」或退出游戏时自动还原并清理快照（杜绝跨游戏污染）；② 移除 `RedMagicControl.m` 中 `_trigLX > 0` / `initLX > 0` 误判，确保屏幕底边合法坐标 `px = 0` 不被重置；③ `RedwoodCallRecorder.m` 优先采信共享内存原子状态 `manual_req`/`live_state`，新增仅前台活跃态运行的 1 s 计时器及停录后 4 s 轮询落盘，解决 `rw-callrecd` 默认 2 s 休眠窗口导致的手动录音表面失灵。
  - **P1 修复（9 项）**：扩大 `RedMagicControl.m` 列表签名缓冲 `4096 -> 8192` 并清零防未初始化读取；`rw-gamectl acl <0|1>` 同步维护 `/var/jb/.panel_acl_disabled` 冷启哨兵，并在 `RMCDataStore` 增加 `_aclSeq` 乐观状态防回弹；`perGameMode` 隐藏全局 `肩键启用`/`AOT 校准` 按钮；全部 4 个 Tab 补齐 `_visible` 守卫、缓存 `NSNumberFormatter`、移除冗余 `addSublayer`；`RedwoodCallRecorder.m` 改为串行 `_ioQueue`、无循环引用 `dispatch_source_t` 定时器、`AVAudioSessionCategoryPlayback` 与播完归零；`SwitchToAndroid/Info.plist` 移除硬编码 `Dark` 并将 `MinimumOSVersion` 升至 `26.0`（支持浅/深色自适应）。
  - **P2 修复与卫生清理**：拒绝 15+ 字段脏行并补齐 `test_gamespace_host.py` 满载 32 游戏与 `px=0` 对抗单测；`gs-status` 输出完整 14 字段；统一机甲风格直角按钮与涡轮状态标签、游戏列表摘要补充肩键状态；`RedwoodCallRecorder.m` 改走 `rw-callrecctl delete` + 错误弹窗 + 离线置灰 + 时长缓存；`SwitchToAndroid.m` 异常路径解锁 UI 并弹错；将 `.app` 包内 7 份历史 `.bak_*` 迁移至 `/var/jb/var/backups/w13_5/`。
- **2026-12-31（Wave 13：产品级 UI 双风格重构 + 单游戏 520 Hz 肩键映射 + OLED ACL 开关 — 已部署验收）**：
  - **系统类 App → 纯 Apple iOS 26 原生风格**（自动适配浅/深色、`UITableViewStyleInsetGrouped`、`prefersLargeTitles`、SF Symbols、零 `PrivateFrameworks`）：重写 `SwitchToAndroid.app`（`userland/switch-os/ios/SwitchToAndroid.m`）；将通话录音从 `RedMagicControl.app` 拆分为独立语音备忘录风 `RedwoodCallRecorder.app`（`userland/callrec/RedwoodCallRecorder.m` + `Info.plist` + 波形图标，底部播放条与分享导出，对齐 `rw-callrecctl` CLI 参数）。`RedwoodStoreSwitch.app` 保持原生 iOS 26 风格。
  - **红魔硬件/游戏 App → 纯红魔 OS 10 机甲电竞风格**（`RedMagicControl.app` 精简为 4 标签：`战控` / `涡轮` / `光效` / `游戏`）：移除模糊光晕与青蓝渐变，改用哑光战术黑曜石底色 `#050608` + 45° CNC 斜纹、45° 切角装甲卡片 `#0B0D12` + 钛灰描边 + `#E51D2B` 炽红切角标记、钛白/炽红双色表盘与硬朗竖条节标题。
  - **单游戏 520 Hz 肩键与 OLED 省电开关**：`rw_gamespace_core.h` / `rw_gamectl.c` / `RedMagicControl.m` 支持 9/14 字段兼容与每款游戏独立 `trig_mode`（跟随全局 / 关闭 / 自定义坐标，16 参 `gs-set`）并新增 `rw-gamectl acl <0|1>` 与战控页 `OLED 省电限流 (ACL)` 开关；清理设备陈旧备份 `RedMagicControl.app.bak_pre_gs` 并保留 `.bak_w12` 回滚。
- **2026-12-31（Wave 12：游戏空间可视化 520 Hz 双触控肩键映射 UI — 已部署验收）**：
  - 在 `userland/redmagic_control/rw_gamespace_core.h` 新增 `hw.nx789j_triggers_stats` 遥测解析（`rw_gs_parse_triggers_stats`）、横屏画布 ↔ 竖屏帧缓冲双向坐标投射（`rw_gs_trig_px_to_land` / `rw_gs_trig_land_to_px`）与 3 套预设（默认 / FPS 射瞄 / MOBA 技能），并在 `scripts/kernel/test_gamespace_host.py` 补充 clang/gcc ASan+UBSan 双向往返与越界钳位单测（全绿）。
  - 在 `RedMagicControl.m` 新增纯 UIKit/CoreGraphics 拖拽映射页 `RMCTriggerMapperViewController`（`2688:1216` 等比烟熏碳纤维画布、`L` 红 / `R` 青双准星拖拽、实时 `px`/`diff` 遥测、休眠/520 Hz 激活切换与一键 AOT 校准），同步接入竞技空间大厅抽屉（`520Hz 双肩键` 行）与「游戏空间」主页卡片（零 `PrivateFrameworks`，`-Wall -Wextra -Werror` 实签部署，保留 `.bak_w11` 回滚）。真机已完成 `triggers-map` 往返读写与全子系统健康校验（`dasd runs=24` 零重启、`0` `.ips` 崩溃）。
- **2026-12-31（Wave 11：续航与发热第一波实机优化 — 已真机验收，零刷机）**：
  - 基于 3 h 10 m 实机功耗与唤醒遥测，启用 6 项可一键回退（`/var/jb/.*` 哨兵）的省电控温策略并持久化至 `/private/var/hakios/wave40/boot_apply.sh`（同步 `/private/var/hakios/boot_apply.sh`）：
    - `hw.nx789j_gpu_active_floor=5`（`7 -> 5`，443 MHz SVS 取代 607 MHz NOM）与 `hw.nx789j_touch_hold_decay=1`；
    - `hw.nx789j_audio_lowlat=1`（`2 -> 1`，仅游戏活跃时开启低延迟音频）；
    - `hw.nx789j_panel_acl=1`（RM692H5 硬件低档白底限流 `0x13`）；
    - `hw.nx789j_nfc_ctl=0`（关闭闲置 ST21NFC 供电，`pwr=0 nci=0`）；
    - `launchctl disable user/501/com.apple.dasd` 并把 `com.apple.duetactivityscheduler` 与 `com.apple.dasd.end-prewarm` 接入 `com.redwood.xpc-sink.plist`（冷启生效，保留 `.bak_w11_power` 备份）。
  - 116 秒实测验收：`com.apple.dasd` **`runs = 24 -> 24`（零崩溃重启）**、`ReportCrash` `+0.00 s`、`launchd.ios` `+0.07 s`（0.06%）、`logd` `+0.02 s`、`coreauthd` `+0.00 s`、`itunesstored` `+0.01 s`，无新增 `.ips` 崩溃；`hw.nx789j_chg_bypass=2` / `hw.nx789j_game_pace=1` / `hw.nx789j_ipcc_irq=1` / `powerlogd` / 风扇 / 双肩键均保持正常。
- **2026-12-31（`w38`：红魔 520 Hz 双触控肩键 AW96205 内核驱动与游戏空间联动 — 已真机验收）**：
  - **内核驱动 `w38`**：新增 `patches/xnu-12377/added/bsd/dev/nx789j_triggers.c`、`patches/xnu-12377/added/bsd/sys/nx789j_triggers.h` 与接线补丁 [`patches/xnu-12377/w38-aw96205-triggers.patch`](patches/xnu-12377/w38-aw96205-triggers.patch)，驱动双路 Awinic **AW96205**（`sar0 @ 0x13` 挂 `qupv3_hub_i2c8` GPIO 206/207 + SM8750 eGPIO bit-12 所有权位 + IRQ GPIO 171；`sar1 @ 0x12` 挂 `qup2_se7` GPIO 28/29 + IRQ GPIO 182；共享 `ldob9` 3.0 V via RPMh）。严格采用 16 位大端寄存器 / 32 位大端数据格式、仅放行 4 个寄存器（`0xFF10`/`0x4408`/`0x1A00`/`0x4414`）的写白名单与零 MCU Flash 擦写；开机默认休眠（`0x4408=2`，零空载唤醒），激活后进入 520 Hz 轮询（`0x4408=1` + 自动 AOT 校准 `0x1A00 |= 0xFF00`），通过独立虚拟多点触控槽位 `10`/`11` 经 `redwood_touch_inject_stamped()` 注入按键，并在禁用、息屏及关机时强制释放与休眠防卡键。真机已验：`sar0=0x20226205 (ok=1, err=0)`、`sar1=0x20226205 (ok=1, err=0)`、`aot=1 (err=0)`，编译门禁 `FP_ARITH=0 / UDIVTI3=0 / PAC_BAD=0`。
  - **游戏空间 v2 与宿主测试**：`userland/redmagic_control/rw_gamectl.c` 在 `gs-enter` 自动启用肩键、`gs-exit` / 日常恢复自动休眠，并新增 `triggers-status` / `triggers-enable` / `triggers-map` / `triggers-aot` 子命令；新增宿主 ASan+UBSan 测试 `scripts/kernel/test_nx789j_triggers_host.py` 并接入 `scripts/check_host.py`（macOS 全绿）。
- **2026-12-31（Wave 10、`w37` IPCC、`w74b` DWC3、后台降耗与 macOS 宿主测试适配 — 已真机验收）**：
  - **NativeMetal Wave 10 + Mesa `85fda3b`**：伴生 GPU 仓更新至 [`5c42e84`](https://github.com/chashaochang/NativeMetal-Adreno830/commit/5c42e8420cf8c2bddab0c393d542532d43d4de28)（含 Wave 9 PR `#153/#154/#158/#159/#160/#162` + Wave 10 PR `#163` 结构体对齐传播/4B `memset` 向量化/fast-math 简化 + PR `#164` Bresenham 线条/UBWC mip 屏障/WebKit GPU 沙盒缓存/Mesh-Tile 返回错误/首切片视图/仅条带图元重启/sRGB MSAA 线性解析），`patches/NativeMetal.patch`、`patches/Mesa.patch` 与 `patches/inventory.json` 全量对齐并通过 `replay()` 校验。
  - **内核 `w37` + `w74b`**：合入 SM8750 IPCC 电平中断（INTID 261，[`patches/xnu-12377/w37-ipcc-irq.patch`](patches/xnu-12377/w37-ipcc-irq.patch)，经 `/private/var/hakios/wave40/boot_apply.sh` 冷启动自启，整夜 7.5 h 零异常处理 `45,754` 次中断 `empty=0 stray=0`）；移植 Wave 74b `Dwc3.{h,c}` 自愈防死锁修复（[`kernel/usbcdc-w74b-dwc3.patch`](kernel/usbcdc-w74b-dwc3.patch)，按 `ARM64E KER00` 内核 ABI 编译，`FP_ARITH=0 / 0 ___udivti3 / PAC_BAD=0`）。
  - **用户态稳定性与工具链**：在 `NativeAdrenoMetal` 生效时停泊旧 Turnip `com.redwood.metal-primer`（消除 `exit 11`）；确认 `PerfPowerServices_rw` 正常运行并持续写入 `CurrentPowerlog.PLSQL`（85/321 非空表）；`com.apple.dasd` 实测系用户态异常触发 `userabort`（`Abort trap: 6`）而非单纯 18 MB Jetsam 限制，已还原原厂 plist 避免无效修改；`scripts/check_host.py` 适配 macOS Apple Clang（跳过不支持的 `-fsanitize=leak` / `detect_leaks=1`），本机可全绿跑通。
- **2026-12-30（`w35`–`w36e_touchid_t3`：原生 Touch ID / Mesa 屏下光学指纹全链路打通 — 已真机验收）**：
  - **内核 `w35` → `w36e_touchid_t3`**：打通 SM8750 QTEE 5.2.0 兼容 TA 加载与 listener（FS / GPFS / UFS RPMB 严格白名单 / TIME）、Keymaster64 `GET_AUTH_TOKEN_KEY` / Gatekeeper（仅 `uid=501`）、Goodix GF95xx（Delmar）光学指纹全协议（含 `1001/0x18` finishEnroll、`1000/0x09` saveTemplates、`1001/0x1d` enrollEnd、`ENUMERATE` `+0x4c` `finger_ids[10]` 解析）、`MiniAppleKeyStore` / `MiniAppleCredentialManager` BioUnlock 与 Biometry 策略、`RW_FP_IOC_MESA_WAIT_HBM_OFF`（ioctl #40）精确 HBM-OFF 同步以及 `hakios_dada_panel_set_fp_hbm()` 单 VBlank 批处理（`0xfe 00` / `0x53 20` / `0x55 10` / `0x51 0fe0`）。严格拒绝 SEP / Apple Pay 硬件边界。源码与补丁见 [`patches/xnu-12377/w35-w36e-touchid-mesa.patch`](patches/xnu-12377/w35-w36e-touchid-mesa.patch) 与 `patches/xnu-12377/added/`。
  - **用户态 `userland/touchid/`**：`bkdm1_mesa.m`（`/usr/lib/libBKDM1.dylib` 只读 `MNT_UNION` bindfs 挂载，含 HBM-OFF 瞬时 HUD 同步）、`RedwoodFODHud.m` v3（`SBWindowScene` 安全层、`windowLevel=1000005`、RM692H5 全局 HBM Gamma 2.2 黑幕补偿层 + `r=112 px` 纯白光斑 + 1.8 s 防烧屏看门狗）、`com.apple.biometrickitui.plist`（隐藏实体 Home 键弹窗）、`rw-fptool.c`、`t4_bio_probe.m` 及 ASan+UBSan 宿主单测（`test_t2_host.c`、`test_t3_host.cpp`、`test_t4_policy_host.c` 全绿）。真机已验证一阶段 20/20、二阶段（调整握姿）及锁屏指纹解锁。
- **2026-12-29（`w28`–`w34o_awdl`：双向隔空投送 `awdl0`、自动 DDI/无线 CoreDevice、游戏空间 v2、通话录音、ST54J NFC、APNs 与 iCloud/短信激活修复 — 已真机验收）**：
  - **内核 `w28` → `w34o_awdl`**：同步 `awdl0` 双向隔空投送（SCC-STA `5220 MHz` 信道对齐、5 s 扫描礼让、热重启 `rddm_at` 清理）、`hw.nx789j_wifi_maxbw=160`、`hw.nx789j_haptic_perceptual=1`、ST54J/ST21NFC 按需唤醒与 `SCAN` 发现、Apple USB Mode 1 + `apple_ncm=1`、`nx789j_ir` 红外驱动及 `w28` 温控/UFS/Jetsam/Iris 改动。见 [`patches/xnu-12377/w28-w34o-awdl-nfc-usb-audio.patch`](patches/xnu-12377/w28-w34o-awdl-nfc-usb-audio.patch)、`patches/xnu-12377/added/` 与 `patches/xnu-12377/w28_ref/`。
  - **用户态生态**：`userland/awdl_fix/`（`librw_w2p.dylib` + `com.apple.wifip2pd.plist`）、`userland/lockdown_fix/`（`rw-ddi-activate` + `installcoordination_proxy` 自动解锁 `64` 项能力与 `installapp`）、`userland/redmagic_control/`（游戏空间 v2 + `rw-gs-switchd`）、`userland/callrec/`（自动通话录音 `rw-callrecd` + `audio_plugin.c`）、`userland/nfc_bridge/`、`userland/apns_phase_c/`（零 VM 本机 `redwood_nacd`）。
  - **Apple 账户 / iCloud / 弹窗治理**：`patches/userland/apple-auth-store-v1-md.patch`（`apple-auth v0.1.6`）、`patches/userland/store26-icloud-cn-and-ids-pnr-guard.patch`（基于上游 `64426ec` 补回 `.icloud.com.cn` 消除续期风暴，并新增仅限 `identityservicesd` 的 `ids_pnr_guard` 阻断 `ICLOUD_SMS_CONSENT` / iMessage / FaceTime / Add Number 短信激活弹窗而不自动同意付费短信）；伴生 GPU 仓同步至 [`6c8f7a4`](https://github.com/chashaochang/NativeMetal-Adreno830/commit/6c8f7a44f2ce5aeb095eef40a0d4970d1eb1d635)（Wave 7A–8：`061ff44`，新增 PR `#152` `NMV2AirMemCache` 与 PR `#149` `O(1)` pass hoist）。
- **2026-12-27（`w27_full` 原厂对齐合波 + Phase-3 Smart Auto 风扇 + `recent_qmi` 诊断 — 已真机验收）**：
  - 合入上游 `GIT-LINCC` Phase-3 Smart Auto 风扇（开机默认 `g_auto_mode=2`、15 s 冷启宽限、真高功率快充判别、息屏 40.0..44.0 °C 被动友好曲线与 ≥44.0 °C 即时拉满）、**Wave-62**（2S PD/PPS 温控 FCC 与旁路充电，严守 `pmic_wr=0`）、**Wave-63**（双 1115K SmartPA 与低延迟游戏音频）、**Wave-64**（AW86927 Boost/VBAT-comp 与 CoreHaptics 锐度）、**Wave-65**（RM692H5 动态降刷 `120→60→30 Hz`、HBM、平滑调光与 ACL）、**Wave-66 / Wave-69**（6 档平滑游戏温控斜坡、智能风扇防启停抖动与 `BG<=10` Prime 隔离 / 突发 `UT 11..20` 放行）、**Wave-70**（暗屏与锁屏前边缘误触防唤醒卡死）以及只读 `hw.nx789j_bb_recent_qmi` 元数据环诊断 sysctl（零 payload/PII）。
  - 补丁见 [`patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch`](patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch)（18 文件，`FP_ARITH=0 / UDIVTI3=0 / PAC_BAD=0`，全套宿主 ASan/UBSan/TSan 全绿）；冷启稳态（13 min）实测负载 `0.98`、SoC `44.9 °C` / 电池 `39.0 °C (L0)`、Smart Auto 风扇 `8,000 RPM`（`err=0 stall=0`）、5G SA 4 格、Wi-Fi 5 GHz `rddm=0`、`CrashReporter` 零 `.ips`。
- **2026-12-26（`w26_combo`、防揣兜睡死热修、电池页 W26、11 组用户态补齐与 `NativeMetal` Wave 6）**：
  - **已真机验证**：`inject26.c` / `libredwood26_bot34` 防揣兜息屏按不亮热修（见 [`patches/userland/inject26-pocket-wake-drop-0ms-lock.patch`](patches/userland/inject26-pocket-wake-drop-0ms-lock.patch)，息屏吸收触摸不再伪造 0-ms 锁屏键）；`RedwoodBatteryHealth` W26（无 Powerlog 快速兜底 + 原生充电图标）；伴生 GPU 仓同步至 [`ade3784`](https://github.com/chashaochang/NativeMetal-Adreno830/commit/ade3784d4f0a27e44691c2a6d1a1497faf2fdb44)（Wave 4–6 `4a61012`）；补齐 11 组已审计用户态源码与宿主单测（37 文件：`cc_usbmode`、`storage_fix`、`replay_fix`、`usb_apple_mux`、`spotlight_icons`、`pkr110_port`、`xcode_dev`、`gap10` CLI、`ios_hyper_port`、`display_align`/`lockdown_fix` 单测）。
  - **已刷入并完成 BT / 蜂窝 / 相机验收（仅卡槽 2 待插双卡实测）**：`w26_combo`（`w24_sched_wi` + `w25_smc_apfs_spi` + `w26-dualsim-slot2-uim-prov.patch` 卡槽 2 `GW_SEC=0x02` `QMI_UIM 0x0038` 按槽独立激活），冷启全硬件子系统绿灯、零崩溃、无 SMC/Powerlog 空转，卡 1 5G SA 驻网正常；卡槽 2 当前物理空槽待插双卡实测。
  - **纯离线审计（未刷机）**：新增 `w26-sleep-wake-diag-logtail.patch`（日志尾部拷贝 + DPU 唤醒环形面包屑诊断补丁）与对应宿主测试。
- **2026-12-25（`w25_smc_apfs_spi` 与 `NativeMetal` Wave 4 — 已随 `w26_combo` / `4a61012` 上机）**：`w25`（`RedwoodSMC` `#KEY`/`0xB8`、APFS 按偏移 O(log N) extent 查找、GICv3 SPI 默认路由 cluster-0 核、蓝牙 `LE_Set_Event_Mask` bit-40 适配）已合入 `w26_combo` 完成冷启初验；`NativeMetal` Wave 4 已随 Wave 5–6（`4a61012`）真机验证。
- **2026-12-25（`w23` + `w24` 上游同步、调度与风扇加固 — 已真机验证）**：合入 `w23_upstream`（`GIT-LINCC` Wave 56/57 后台 `CPUMON` 2-strike 守卫、App Store 原生环境对齐及 Wi-Fi/蜂窝/风扇/手电筒/马达加固，和 `pkr110` `BlastDo` 截断修复）；合入 `w24`（`cc_fan` 无毛刺切档与 `_pendingStallReset`、`w24_sched_wi` `sched_clutch` 交互性算术修复 + 合成器线程组保护 + `work_interval`/`persona` 接口对齐）。
- **2026-12-25（实机截图补充）**：新增 6 张实机截图（屏幕使用时间、114 GiB 储存空间、侧滑返回设置、原生壁纸画廊、主屏自定义样式、一键切回安卓 17），总计 27 张。
- **2026-12-25（`w22` 游戏模式与省电 + GPU 同步 `b0e5dfa` — 已真机验证）**：新增 `w22_gamemode` 原生游戏模式内核桥接与 GPU `active_floor` 封顶修复，音频插件新增游戏内自动暂停被动 16 kHz 嘿 Siri 监听、退游秒恢复；新增 `RedwoodSBHyper` 修主屏自定义天气图标空白；伴生 GPU 仓同步三波上游优化（`b0e5dfa`）。
- **2026-12-24（文档完善与合规整理）**：补齐徽章、AI 辅助生成与风险声明、完整功能/已知问题说明，去掉空白屏幕时间截图和 emoji，补全第三方开源许可文件。
- **2026-12-24（首次公开发布，基于 `v76` 累计至 `w21_power`）**：导出红魔战控、游戏空间 v13、风扇/三区 RGB、全局侧滑返回、Iris VP9/AV1 硬解、`M2Scaler` 录屏提速、`w16`/`w21` 功耗优化、`114 GiB` 动态分区配置器与离线宿主测试。

完整技术记录见 [`CHANGELOG.md`](CHANGELOG.md)。

## 实机截图

27 张都是从真机直接截的（`nm-grab-screen`），总大小约 1.64 MB，只把定位、游戏区服、昵称和头像打了个码。

### 桌面和控制中心

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/01_lockscreen.jpg" width="250" alt="锁屏"/><br/><sub>锁屏（充电、5G/Wi-Fi）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/02_homescreen_widgets.jpg" width="250" alt="主屏幕"/><br/><sub>主屏幕和小组件</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/03_control_center.jpg" width="250" alt="控制中心"/><br/><sub>控制中心（带灯效和 USB 开关）</sub></td>
  </tr>
</table>

### 红魔战控（性能 / 风扇 / RGB）

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/05_redmagic_control.jpg" width="250" alt="红魔战控"/><br/><sub>红魔战控 4 档模式</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/15_rmc_turbine_fan.jpg" width="250" alt="涡轮风扇"/><br/><sub>涡轮风扇（11,000 RPM）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/16_rmc_rgb_matrix.jpg" width="250" alt="三区 RGB"/><br/><sub>三区 RGB（AW22127）</sub></td>
  </tr>
</table>

### 灯效菜单和游戏空间配置

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/11_cc_rgb_menu.jpg" width="250" alt="控制中心灯效菜单"/><br/><sub>控制中心灯效展开菜单</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/06_gamespace_apps.jpg" width="250" alt="游戏空间列表"/><br/><sub>游戏空间（按应用自动切）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/07_gamespace_policy.jpg" width="250" alt="单游戏设置"/><br/><sub>单游戏设置（含禁灵动岛防误触）</sub></td>
  </tr>
</table>

### 游戏空间悬浮条、120 帧和横屏控制中心

<table>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/08_gamespace_hud.jpg" width="420" alt="游戏空间觉醒主题"/><br/><sub>双翼悬浮条（觉醒主题）</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/17_gamespace_hud_fan.jpg" width="420" alt="游戏空间手动风扇"/><br/><sub>均衡主题 + 右侧滑动调风扇</sub></td>
  </tr>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/09_gaming_120fps.jpg" width="420" alt="120 帧游戏"/><br/><sub>王者荣耀 120 帧（<code>FPS 120 / 10ms</code>）</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/18_cc_landscape.jpg" width="420" alt="横屏控制中心"/><br/><sub>横屏控制中心（已修串色和黑角）</sub></td>
  </tr>
</table>

### 搜索和提醒事项

<table>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/04_spotlight_siri.jpg" width="250" alt="Spotlight"/><br/><sub>Spotlight 和 Siri 建议</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/19_reminders.jpg" width="250" alt="提醒事项"/><br/><sub>提醒事项（remindd）</sub></td>
  </tr>
</table>

### App Store 和设置

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/21_appstore_today.jpg" width="250" alt="App Store"/><br/><sub>App Store Today</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/22_settings_general.jpg" width="250" alt="设置 通用"/><br/><sub>设置 → 通用</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/10_battery_health.jpg" width="250" alt="电池健康"/><br/><sub>电池健康（原生 UI，真实数值）</sub></td>
  </tr>
</table>

### 开发者模式和显示

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/12_developer_mode.jpg" width="250" alt="开发者模式"/><br/><sub>开发者模式开关</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/13_display_truetone.jpg" width="250" alt="原彩显示"/><br/><sub>显示与亮度（原彩显示开）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/14_night_shift.jpg" width="250" alt="夜览"/><br/><sub>夜览（DSPP PCC 矩阵）</sub></td>
  </tr>
</table>

### 屏幕时间、储存空间和侧滑返回

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/23_screentime_usage.jpg" width="250" alt="屏幕使用时间"/><br/><sub>屏幕使用时间（多日统计图）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/24_storage_116gb.jpg" width="250" alt="iPhone 储存空间"/><br/><sub>储存空间（114 GiB 扩容卷）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/25_edgeback_settings.jpg" width="250" alt="侧滑返回设置"/><br/><sub>侧滑返回（设置项与防误触）</sub></td>
  </tr>
</table>

### 壁纸画廊、图标自定义和一键切系统

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/26_wallpaper_gallery.jpg" width="250" alt="原生壁纸画廊"/><br/><sub>原生壁纸画廊（添加新墙纸）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/27_customize_icons.jpg" width="250" alt="主屏自定义样式"/><br/><sub>主屏自定义样式（四枚天气预览）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/28_switch_to_android.jpg" width="250" alt="切回安卓 17"/><br/><sub>一键切回安卓 17</sub></td>
  </tr>
</table>

Siri 对话和亮光场景相机取景器截图后续陆续补齐。

## 相对上游改了什么

基线是 `GIT-LINCC/nx789j-hakios-ios26` `v76`、`UniXNU/NativeMetal` `9ab2d5a`、`Mesa` `85fda3b`。逐条记录在 [`CHANGELOG.md`](CHANGELOG.md)。

| 部分 | 主要改动 | 源码 |
| --- | --- | --- |
| 图形 / Metal V2 | A830 Phase C、Compute YCbCr、横屏控制中心串色（`mean_diff 23.34 -> 0.46`）和相册视频角标白块修复、Ring-1 瓦片上限（抢占降 58%）、`IOSurface` 免锁导入（切最近任务 `88.4 -> 110.2 fps`）、GMEM 双命中晋升、PR #80/#81/#84/#87/#88 通用修复、**Wave 10 上游同步（`5c42e84` / `6810d82`：PR `#114..#164`，含 Bresenham/UBWC mip/WebKit 缓存/sRGB MSAA 线性解析，已真机验收）**、`RedwoodMtlbCompat` 旧版 Metal AIR（LLVM 3.5 / MTLB v2.1–v2.2）内存实时升级层（修红果短剧等旧引擎 App 黑屏有声） | [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) · [`userland/mtlb-compat/`](userland/mtlb-compat/) · [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) |
| Siri、听写与系统服务 | Siri 全链路打通（`RedwoodSiriAuth` 修 SAP v200 空数据签名过 `guzzoni` 认证、放行 `sirittsd` 语音合成与首选语音回复、补齐 `SiriSignals` CoreML 模型修播音乐闪退、打通「嘿 Siri」唤醒与系统语音听写、多采样率麦克风 HAL `16/24/48 kHz` 且修被动监听误切通话模式、**`w22` 游戏内自动暂停被动 16 kHz 嘿 Siri 监听并退游秒恢复**）；`gamepolicyd` `32/24 MB` Jetsam 修复；Spotlight Siri 建议图标修复；接入 `remindd`（提醒事项）、`ScreenTimeAgent`（屏幕时间）、`spotlight.IndexAgent`、`livetranscriptionui`（实时字幕，仅按需注册、未做 UI 实测）与 `biomed`/`coreduetd`/`duetexpertd`；补全 `HarmonyOS_PingFangUI_v2` 解决系统中文繁体/生僻字方块缺字 | [`userland/audio_plugin.c`](userland/audio_plugin.c) |
| 战控、风扇、RGB、肩键、录音与壁纸 | **纯红魔 OS 10 机甲电竞风格 `RedMagicControl.app`**（精简为 4 标签：`战控`/`涡轮`/`光效`/`游戏`、切角装甲面板与直角按钮、OLED ACL 省电开关与 Wave-73 稳帧温控）、**520 Hz AW96205 双触控肩键驱动（`w38`）与可视化/单游戏映射（含全局键位自动快照与还原、底边 `px=0` 边界修复）**、**独立纯 Apple iOS 26 风格 `RedwoodCallRecorder.app`**（语音备忘录风双向通话录音，修复 2 s 休眠竞态/并发队列/播完归零）、**Phase-3 Smart Auto 风扇 + `w24` 无毛刺切档与 `_pendingStallReset`**、游戏空间 v2（侧边红键 + 1:1 悬浮窗 + 灵动岛防误触）、`AW22127` 三区 RGB 驱动、控制中心 4 模块、`RedwoodButtonBezel`、`RedwoodPosterGallery`（12 套/79 项壁纸）、`DisplayAlign`（14 pt 圆角）与 `rw-patch-mg-screenclass` | [`userland/redmagic_control/`](userland/redmagic_control/) · [`userland/callrec/`](userland/callrec/) · [`userland/display_align/`](userland/display_align/) · [`userland/cc_fan/`](userland/cc_fan/) · [`userland/cc_rgb/`](userland/cc_rgb/) · [`plugins/cc-perf/`](plugins/cc-perf/) · [`plugins/btn-bezel/`](plugins/btn-bezel/) · [`userland/poster-gallery-unlock/`](userland/poster-gallery-unlock/) |
| 侧滑、原生设置、账号与生态 | 全局通配侧滑返回（`kern.exec_inject_wildcard=1`，修微信首页防灰块闪现/误点、微信登录页 `WKWebView` 闪退、相册侧滑不切图）；`RedwoodSBHyper` 修复主屏「自定义」样式弹窗四枚天气图标空白预览；原生 UI 电池健康 / 开发者模式 / `114 GiB` 储存空间 v2；`RedwoodAppStoreCornerFix` 修 App Store 方形图标连续圆角；企业证书免重启信任；Apple 账户冷启防回退 `adid` 弹窗、国区 `*.icloud.com.cn` 与 `ProtectedCloudStorage` 401 风暴修复、`ids_pnr_guard` 阻断未同意付费短信激活弹窗、Phase C 无虚拟机本机 APNs（`redwood_nacd`）、Apple Music/TV/播客/图书连接恢复、多账号/外区切区清缓存（`RedwoodStoreSwitch.app`）、短信横幅修复；Safari HFSX 下载修复、微信键盘 Jetsam 限额、相册保存权限守护、Choicy/ElleKit 排序 | [`userland/edgeback/`](userland/edgeback/) · [`userland/gap10/`](userland/gap10/) · [`userland/apns_phase_c/`](userland/apns_phase_c/) · [`userland/ios_hyper_port/RedwoodSBHyper.m`](userland/ios_hyper_port/RedwoodSBHyper.m) · [`plugins/appstore-corner-fix/`](plugins/appstore-corner-fix/) · [`scripts/userland/build_settings_fix_t113.py`](scripts/userland/build_settings_fix_t113.py) |
| 显示、触控、指纹与内存 | 12 GiB 机型可用内存解锁（`7.75 -> 9.00 GiB`）+ 第三方容器 `PINNED_SOFT`/`EXC_GUARD` 豁免；**原生 Touch ID / Mesa 屏下光学指纹（`w35`–`w36e`：Goodix GF95xx + QTEE 5.2.0 兼容 + 单 VBlank HBM-OFF 同步 + `RedwoodFODHud` v3，已真机验收）**；`w12` 暗屏唤醒交接、`w17` `MiniIOSurface` 分页（突破 1.04–1.16 GB 限制，修 App Store 动图灰块和深滑黑屏）+ 1D 大宽表面；Wave-65 RM692H5 动态降刷（`120→60→30 Hz`）与低档 ACL、原彩显示 ALS 色温、SM8750 DPU 12.0 DSPP PCC 夜览矩阵；游戏触控三修（横屏边缘防误截、GT9916 4–6 ms 防吞轻点、`bot34` 125 Hz 静止按住保活心跳） | [`patches/xnu-12377/`](patches/xnu-12377/) · [`userland/touchid/`](userland/touchid/) · [`patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch`](patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch) |
| 视频、录屏与相机 | Iris VPU v3.5 **VP9 P0/P2** 和 **AV1 Main**（8/10-bit P010、Film Grain、`av1C`）硬解、多层 HEVC-Alpha 回退软解；`w18_m2fast` `MiniM2Scaler` 整数快路径（提速 5.38x，修录屏卡 `14.6 fps`）；`w18_asyncq` 动态 32->512 槽队列（修视频导出/发录屏卡 0% 死锁）+ `RENAME_SECLUDE` 录屏入相册兜底；相机走原厂 `.so` 主链（1x / 0.5x / 前置 UDC、`rewinddir` 恢复 MFNR、AWB `0x66c` 自动探测、8-bit `'420v'` 录像色域防卡死）与 `AudioRemixSubscriber` 防崩 | [`userland/iris_vt_decoder.c`](userland/iris_vt_decoder.c) · [`userland/cam3ad/`](userland/cam3ad/) · [`patches/xnu-12377/added/iokit/Kernel/MiniM2Scaler.cpp`](patches/xnu-12377/added/iokit/Kernel/MiniM2Scaler.cpp) |
| 无线、蜂窝、蓝牙与传感器 | Wi-Fi 7（4096-QAM / VHT 限幅、`802.1X` 企业网、SoftAP 热点、QRTR 256 槽、160 MHz 解析、2.4G/BLE 共存）；**双向 `awdl0` 隔空投送（SCC-STA `5220 MHz` 对齐 + `librw_w2p.dylib`，已真机验收）**；SIM 卡热插拔 UIM `0x0038` 自动激活（含 `w26` 卡槽 2 按槽激活）、`bb_block_resets=1` 5G-A 信号格防掉空与 `hw.nx789j_bb_recent_qmi` 诊断环；BT `0xFE29 -> 0x2042` 扫描转译、`w25`/`w26_combo` GICv3 cluster-0 SPI 路由与 WCN7860 `LE_Set_Event_Mask` bit-40（已实机验证）、`BTServer`（AVRCP/LE/MAP/PBAP）、AirPods 弹窗、Wave-64 感知马达；计步器、**ST54J/ST21NFC 驱动（含 Wave 11 闲置断电开关）**、`nx789j_ir` 红外驱动、GNSS 息屏静默、`airplayd` 局域网探测 | [`patches/xnu-12377/added/`](patches/xnu-12377/added/) · [`userland/awdl_fix/`](userland/awdl_fix/) · [`userland/nfc_bridge/`](userland/nfc_bridge/) · [`patches/xnu-12377/w28-w34o-awdl-nfc-usb-audio.patch`](patches/xnu-12377/w28-w34o-awdl-nfc-usb-audio.patch) |
| 双系统切换、USB、存储与功耗 | 双向一键切系统 App（仅在 Android 17 HyperOS 三方底包 + KernelSU + DualBoot v10 上验证：安卓 `SwitchToIos.apk` + 下拉磁贴按 `/0:0:0:4` 锁 LUN 4 直进 iOS、**纯 Apple iOS 26 风格 `SwitchToAndroid.app`**，浅/深色自适应且失败可解锁重试）；Apple USB Mode 1/NCM/usbmuxd/`BoardId 0x0C`/无线 CoreDevice 与 `rw-ddi-activate` 自动 DDI/`en1` IPv6 与 **`w74b` DWC3 USB 自愈防死锁**；`MinimalAppleACM` 对齐；256 GB 对半扩容 `114 GiB` 动态配置器与防变砖守卫；**现役 `w38` 内核（累计 `w16`/`w21`–`w38`）**：**`w37` IPCC 电平中断**、**Wave-62..73 温控/旁路充/稳帧**、**Wave 11 续航与发热治理**（GPU `active_floor=5`、`touch_hold_decay=1`、按需低延迟音频、RM692H5 低档 ACL、NFC 闲置断电、停泊 `dasd` 消除每分钟 `Abort trap: 6` 重启） | [`userland/switch-os/`](userland/switch-os/) · [`userland/lockdown_fix/`](userland/lockdown_fix/) · [`kernel/configure_unixnu_geometry.py`](kernel/configure_unixnu_geometry.py) · [`kernel/usbcdc-w74b-dwc3.patch`](kernel/usbcdc-w74b-dwc3.patch) · [`patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch`](patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch) · [`patches/xnu-12377/w37-ipcc-irq.patch`](patches/xnu-12377/w37-ipcc-irq.patch) · [`patches/xnu-12377/w38-aw96205-triggers.patch`](patches/xnu-12377/w38-aw96205-triggers.patch) · [`docs/community/STORAGE.md`](docs/community/STORAGE.md) |

源码收录范围说明（以 `SOURCES.json` 为准）：

- **本仓已收录源码**：GPU 伴生仓入口、纯红魔机甲风格 `RedMagicControl.app` 与游戏空间 v2（含 `rw_gamectl.c` 单游戏肩键/ACL）、**`userland/callrec/`**（独立 iOS 26 风格 `RedwoodCallRecorder.app` + `rw-callrecd` + `rw-callrecctl`）、**`userland/touchid/`**（`bkdm1_mesa` + `RedwoodFODHud` v3）、**`userland/awdl_fix/`**、**`userland/nfc_bridge/`**、**`userland/apns_phase_c/`**、控制中心（风扇［含 `w24` 加固］ / RGB / 性能 / USB 模式）、侧滑返回、实体按键动效、原生壁纸画廊、App Store 图标圆角、`DisplayAlign`、`mg-screenclass`、`MTLB` 兼容层、`RedwoodSBHyper`、`RedwoodStorageFix`、`replay_fix`、`redwood_usbmuxd`、`RedwoodSpotlightIcons`、`pkr110_port`、`xcode_dev`、双向一键切系统（含纯 iOS 26 风格 `SwitchToAndroid.m`）、Iris 视频编解码、`M2Scaler`、`cam3ad`、音频插件（含 `w22` 游戏内嘿 Siri 门控）、`gap10`（电池健康 W26 与预检/NFC/OTG/传感器 CLI）、`inject26.c` 息屏防睡死补丁及内核补丁（含 `w22`–`w38` 补丁、`w74b` DWC3 与 `test_nx789j_triggers_host.py` 等全套宿主测试）。
- **仅真机验证、源码暂未导出到本仓**：`RedwoodSiriAuth`、`boot_apply.sh`、`inject_store26`、`RedwoodEnterpriseTrust`、`redwood_gnssd` 及部分 `cam3ad` 原厂胶水文件，待复核后再逐步补导。

## 当前可用情况

| 状态 | 模块 |
| --- | --- |
| 正常使用 | 启动和双向一键切系统（HyperOS 三方底包，纯 iOS 26 风格 `SwitchToAndroid.app`）、9 GiB 可用内存解锁、Adreno 830 Metal V2（Wave 10 `5c42e84`，`AIR -> NIR/IR3 -> PM4`）和旧版 MTLB 兼容、120 Hz 显示/唤醒交接/原彩和夜览开关（未做色度计校色）、原生 Touch ID / Mesa 屏下光学指纹（Goodix GF95xx）、双向隔空投送（`awdl0`）、**520 Hz 双触控肩键（AW96205 + 可视化/单游戏映射与全局自动还原）**、**纯红魔 OS 10 机甲风格 `RedMagicControl.app`（4 标签 + OLED ACL 开关 + 稳帧温控）**、**独立纯 iOS 26 风格通话录音（`RedwoodCallRecorder.app`）**、游戏空间 v2/风扇/三区 RGB/控制中心 4 模块/侧键边缘动效/原生壁纸画廊、App Store 图标圆角、全局侧滑返回、Iris H.264/HEVC/VP9/AV1 硬解和 M2Scaler 录屏、原厂库相机主链（1x / 0.5x / 前置 UDC，主测室内）、Wi-Fi 7（4096-QAM/802.1X/SoftAP/160 MHz）、蓝牙扫描和 AirPods 弹窗、单卡 5G-A/VoLTE 和 SIM 热插拔、`w37` IPCC 电平中断与 `w74b` DWC3 USB 自愈、Siri 全链路/「嘿 Siri」/语音听写、传感器/计步/GNSS、电池健康/电池用量（`PerfPowerServices_rw`）/开发者模式/114 GiB 储存空间、提醒事项/屏幕时间/Spotlight、局域网 `airplayd` 探测 |
| 实验 / 占位 / 未全验 | 双卡 5G SA / 动态 DDS（`modem_dsds=0`）、USB Mode 1 接 Mac Xcode（Mode 0 与无线 CoreDevice/DDI 已通）、局域网 AirPlay 接电视投屏、实时字幕 UI 端到端、CarPlay 实车、NFC 仅待机占位桥（`readingAvailable=false`，不支持读卡/门禁/Apple Pay）、UFS 原生 32 槽 DMA（`ufs_native=0`）；iMessage / FaceTime（后台 `identityservicesd`/`apsd`/`redwood_nacd` 在线，待长周期双向收发实测）、户外定位精度与长时通话未做全面实测 |
| 硬件不支持 | 红魔原厂高压私有快充（`pmic_wr=0`，仅基础安全充电）、iCloud 高级数据保护（ADP）、Apple Intelligence、Face ID / Apple Pay / Secure Element / UWB / Thread / ANE |

## 目前存在的问题

- **揣兜 / 息屏后偶发无法点亮屏幕（用户态已热修，内核加固待合）**：已抓取实机堆栈与统一日志定位到 `libredwood26_bot34`（`inject26.c`）在锁屏后 `0..500 ms` 窗口把误触合成为时间戳相同的 `0 ms` 锁屏键 DOWN+UP 对，在 SpringBoard `NSSortDescriptor("timestamp")` 排序反转后导致 `SBLockHardwareButton` 永久锁死 `buttonActiveAssertion`、拦截后续所有真实电源键。用户态已热修并真机验收（连续 5 次物理键亮灭屏正常，见 [`patches/userland/inject26-pocket-wake-drop-0ms-lock.patch`](patches/userland/inject26-pocket-wake-drop-0ms-lock.patch)）；离线诊断补丁 `w26-sleep-wake-diag-logtail.patch` 与触控暗屏休眠上限内核加固待后续合入。
- **大型 3D 游戏耗电偏高 & 日常待机偏费电**：实测《王者荣耀》120 帧玩 10–12 分钟最初掉电约 10%（高负载整机约 4–5+ W），合入 `NativeMetal` 三波上游优化（`b0e5dfa`）后降至约 **7%**。现已进一步落地 **Wave 10 GPU 优化、`dadagpu_ifpc=1`、Wave-73 稳帧温控与 Wave 11 功耗治理**（GPU `active_floor=5`、`touch_hold_decay=1`、按需低延迟音频、RM692H5 低档 ACL、NFC 闲置断电、停泊 `dasd` 消除 60 s 崩溃重启），日常待机明显收敛；但受开源图形栈/调度与原厂驱动能效差距，以及日常开启「嘿 Siri」无 Apple AOP 协处理器需周期唤醒主处理器/ADSP 影响，长续航仍不如原厂安卓。
- **非红魔官方底包**：本机 Slot B 跑的是第三方移植的 Android 17 HyperOS 底包（`NX789J_HyperOS_12.3` + KernelSU + DualBoot v10），不是红魔官方系统；相机 `.so`（含 `0x66c` AWB ABI）、双向一键切系统与 Android 17 LUN 4 盘符漂移均未在红魔官方 ROM 上测试，原厂 ROM 用户可能遇到不同行为。
- **「电池用量」已恢复数据采集**：`PerfPowerServices_rw` 现已正常运行并写入 `CurrentPowerlog.PLSQL`（85/321 非空表，含 `PLBatteryAgent_EventBackward_Battery`、`PLAccountingOperator_EventInterval_EnergyEstimateEvents`、`PLAppTimeService_Aggregate_AppRunTime` 与 `PLBatteryAgent_EventBackward_BatteryUI`），`PLAccountingOperator_Aggregate_RootNodeEnergy` 仍为 0 行，长期稳定性持续观察中。
- **代码已合入但真机未全验或仅占位的项目**：双卡 5G SA / 动态 DDS（未插双卡实测）；USB Mode 1 接 Mac Xcode（无线 CoreDevice/自动 DDI 已通，有线 `devicectl` 联调待跑通，日常调试保持 `hw.nx789j_usb_mode=0`）；局域网 AirPlay（仅发探测包，未接真实电视投屏）；实时字幕 UI 与 CarPlay 实车未测；NFC 仅为待机占位桥（不支持读卡/门禁/Apple Pay）；iMessage / FaceTime、户外长时间定位精度与长时通话未全面实测；UFS 原生 32 槽 DMA（`ufs_native=0`，风险较高暂缓）。
- **其他已知细节与硬件边界**：
  - 相机主摄 1x / 0.5x / 前置 UDC 均走原厂 `.so` 出图（主测室内/暗室），但前置屏下摄像头（UDC）受硬件透光和算法未完全对齐影响画质偏糊；微距 `s0`、户外强光/逆光/夜景同 RAW 逐段对账、`pLTMStats` 与 OIS/M4 细调尚未收口。
  - 原彩显示 / 夜览已打通 DSPP PCC 矩阵开关且息/亮屏不崩，但未用校色仪校准物理 OLED 色温曲线。
  - Iris 视频硬解最多同时 4 路会话（`IRIS_MAX_SESSIONS=4`），App Store 等页面同时拉起第 5 路视频预览会撞上限报错，高分多视频流发热仍明显。
  - 《王者荣耀》横屏大厅左右留白来自游戏包体对刘海屏的硬编码（系统已下发 `(0,0,0,0)` 全屏安全区），不改游戏包体无法抹平。
  - `backboardd` 外部表面异步提交默认关闭（`extSurfaceEnabled=false`），等补齐 `finishExternalUpdate` drain 钩子后再评估开启。
  - Linux 净环境编译的 `NativeAdrenoMetal` 与现役二进制符号/依赖完全一致，但因内含构建路径字符串导致哈希不同，真机等价性待补测。
  - 硬件与生态硬边界：不支持红魔原厂高压私有快充（`pmic_wr=0`，仅走基础安全充电）、Face ID / Apple Pay / Secure Element / UWB / Thread / ANE、iCloud 高级数据保护（ADP）与 Apple Intelligence；无 Apple 硬件 FairPlay 密钥根，不能像真 iPhone 那样开箱直接从商店下载运行加密应用（上游 `v76` 方案依赖用户自备个人凭证，本仓不提供任何凭证或绕过工具）。

## 离线测试和注意事项

macOS（Apple Clang）或 Linux（Clang/GCC + ASan/LSan/UBSan）下有 Python 3 就能跑全套核心逻辑测试，不需要手机或 SDK：

```sh
python3 scripts/check_host.py
# 或单独运行单项测试：
python3 -B scripts/kernel/test_redmagic_control_host.py
python3 -B scripts/kernel/test_gamespace_host.py
python3 -B scripts/kernel/test_nx789j_triggers_host.py
python3 -B userland/edgeback/test_edgeback_host.py
```

写代码和真机排查前先看 [`AI_GUIDE.md`](AI_GUIDE.md)。

动手改分区或刷机前注意三件事：

1. 上游 `v76` 是 512 GB / `32 GiB`（14 + 18 GiB），我这台 256 GB 改成了 `114 GiB`（14 + 100 GiB）。两种布局的 `vendor_boot.img` 不能混刷，详见 [`docs/community/STORAGE.md`](docs/community/STORAGE.md)。
2. 刷写只动 LUN 4，不要碰 `boot_b`、`vendor_boot_b`、`LUN 5` 和安卓 `userdata`；盘符可能漂移，找 LUN 4 须看 `/sys/block/<disk>/device -> /0:0:0:4`。
3. 仓库里不带 Apple IPSW/SDK、高通或红魔固件、原厂相机 `.so` 和预编镜像。用户态 Mach-O 需要 `ldid -S` 实签且不静态链 `PrivateFrameworks`；内核对象须保持 `FP_ARITH=0`、`0 ___udivti3`、`-Werror`。

相关文档：

- [`CHANGELOG.md`](CHANGELOG.md) — 逐条改动记录
- [`AI_GUIDE.md`](AI_GUIDE.md) — 离线测试和排错
- [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) — GPU / [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) / Mesa 复现说明
- [`docs/community/KERNEL.md`](docs/community/KERNEL.md) — XNU 12377 补丁重放
- [`docs/community/STORAGE.md`](docs/community/STORAGE.md) — 32 GiB / 114 GiB 分区差异和数据卷检查
- [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6) — 上游 `v76` 归档文档
- [`NOTICE.md`](NOTICE.md) · [`DISCLAIMER.md`](DISCLAIMER.md) · [`LICENSE`](LICENSE) — 许可和免责声明

## 上游和致谢

底层移植主要来自 [GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)（`v76`），图形栈来自 [UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal) 和 [Mesa](https://gitlab.freedesktop.org/mesa/mesa)，也借鉴了下面这些仓库里的思路和代码。

| 项目 / 作者 | 参考了什么 |
| --- | --- |
| **[GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)**（LINCC） | 主基线 `v76`（`2399474`）：裸机 XNU `12377`、DualBoot v10、四层 LBA 写锁、VoLTE、WCN7860 Wi-Fi 7、QCC2072 蓝牙、相机原厂库框架、Iris 基础和 HFSX FPFS。另见 [skyward-nx789j](https://github.com/GIT-LINCC/skyward-nx789j)。 |
| **[UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal)**（`breezeczz`、`filipnavara` 等） | GPU 基线 `9ab2d5a`（PR #71–#75），另摘取 PR #80/#81/#84/#87/#88 的通用修复。配套仓：[chashaochang/NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830)。 |
| **[Mesa Freedreno / IR3](https://gitlab.freedesktop.org/mesa/mesa)** | NIR / IR3 编译器基线 `85fda3b` 和 A8xx 寄存器定义（`NativeMetal V2` 直出 PM4，不经过 Vulkan/Turnip 运行时）。 |
| **[Fcaing/hakios-pkr110-ios26](https://github.com/Fcaing/hakios-pkr110-ios26)** | AirPods 纯 BLE 弹窗和 RSSI、`nuh_layer_id` / `PREFIX_SEI 0xa5` 多层 HEVC 过滤、`AudioRemixSubscriber` 防重入、`f2fs_shrink.c`、`fast_aea_decrypt.py`、动态 GPT 和发布检查脚本。 |
| **[melvincarroz/ios-hyper](https://github.com/melvincarroz/ios-hyper)** | BT `0xFE29 -> 0x2042` 扫描转译、低电量通知联动、蓝牙冷启绑定、`RENAME_SECLUDE` 录屏兜底、DSPP PCC 夜览矩阵、`light_colour.h` 原彩显示、Choicy/ElleKit 排序、双卡 5G SA / 动态 DDS QMI、AWDL 集成。 |
| **[iola1999 / HakiOS 社区](https://github.com/iola1999/hackios-redmi-k90-annibale)**、`superboyyy`、`oosexgang` | `hackios-redmi-k90-annibale`、`hackios-xnu-kernel`、`hakios-arm64e-dada` 的 SM8750 驱动、Linux 交叉编译包装和蜂窝/Wi-Fi 参考。 |
| **[akshaynexus/OneiOS](https://github.com/akshaynexus/OneiOS)** & **[ios-on-switch-lmao](https://github.com/brunostjohn/ios-on-switch-lmao)** | `strength^0.65` 马达曲线、音高识别思路和可移植 AWDL 协议栈。 |
| **[UniXNU](https://github.com/UniXNU/UniXNU)** & **[Mu-Silicium](https://github.com/Project-Silicium/Mu-Silicium)** | XNU 移植工具链、SM8750 UEFI 构建框架和 `SiliciumPkg`。 |
| **Apple OSS（`xnu` / `hfs`）** | `xnu 12377.121.6` 和 `hfs 715.120.4` 基线源码（`APSL-2.0`）。 |
| **Linux（`ath12k` / `mhi`）和常用工具** | `libssc`/`libqmi`、**opa334**（`Choicy` / `ElleKit`）、**ProcursusTeam**（`ldid` / `Sileo`）、`apple-auth`、`Mbed TLS`、`DrWhax/unfairplay`（用户自备）。 |

许可原文和排除资产见 [`NOTICE.md`](NOTICE.md) 和 [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6)。
