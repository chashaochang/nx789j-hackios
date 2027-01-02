# 更新日志（CHANGELOG）

> 本文件按子系统与迭代波次，逐条记录本项目相比上游基线新增的功能、性能修复、稳定性改进与开源合规工作。
>
> - **核心上游基线**：[`GIT-LINCC/nx789j-hakios-ios26`](https://github.com/GIT-LINCC/nx789j-hakios-ios26) **`v76`**（`2399474bf91ca7bde0b535b628e609440dfd3cf6`）
> - **图形伴生基线**：[`UniXNU/NativeMetal`](https://github.com/UniXNU/NativeMetal) **`9ab2d5a`**（`9ab2d5afa41a32601cbdb9a6d870a22409c403e9`，伴生仓 [`NativeMetal-Adreno830`](https://github.com/chashaochang/NativeMetal-Adreno830) 现已同步至 Wave 10 `5c42e84` / `6810d82`，含 PR `#153/#154/#158/#159/#160/#162/#163/#164`）
> - **Mesa NIR / IR3 与寄存器基线**：[`Mesa` Freedreno / IR3](https://gitlab.freedesktop.org/mesa/mesa) **`85fda3b`**（`85fda3b36405bcaea8bffc64aa4f2651dc90770d`，27 个跟踪文件改动，含 `a8xx_vs_dual_wave` 与 PR `#154` `ir3-opt`）
> - **目标系统与内核**：iOS 26.6.2（`23G90`）/ XNU `12377.121.6`（`arm64e`）/ 努比亚红魔 10 Pro（`NX789J`，SM8750，Adreno 830；测试机：256 GB / 12 GiB，Slot B 为第三方移植 Android 17 HyperOS 底包，非红魔官方 ROM）

---

## 一、图形渲染与 Metal V2（Adreno 830 / NativeMetal + Mesa）

> 相关源码与重放说明见 [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md)。

- **[新增] Adreno 830 Phase C 硬件管线**：落地 Gen8 HW-VSC / AppEx、PC-1..4b WFI / 异步 / CB / UBO / UBWC4 支持，修复 A8XX B2T VA、`u8` buffer 描述符、计数器寄存器与 `PC-1` WAW/M2M 屏障（修复《金铲铲之战》等游戏文字异常）。
- **[新增] GPU Compute YCbCr 与旋转表面处理**：为双平面 `420v` / `420f` / `x420` / `xf20` `IOSurface` 增加 GPU 计算着色器转换路径；将 `rotate_surface` 升级为 `16x17` LDS 合并转置，消除跨 CB 旋转表面冗余 `isLoad:YES`。
- **[修复] 横屏下拉控制中心液态玻璃串色与黑角（P2-8）**：定位并修复 `rot=3` 旋转 `IOSurface` 在着色器采样时错绑 `logicalBuf` 且未刷回 `physBuf` 的缺陷；物理帧缓冲 `sid=2` 相对 `rot=0` 的 `mean_diff` 由 **`23.34` 降至 `0.46`**，14 个玻璃按钮及第 3 页连接面板均零串色零黑角。
- **[修复] 相册视频时长角标白块**：在渲染过程切入 compute 转换 YCbCr 时强制 `STORE` 活跃颜色/深度/模板附件，消除移动屏幕时从视频右下角时长角标向下延伸的白块；同步为 `/tmp/nm_prof_trigger` 增加按 `mtime` 单次触发防护。
- **[优化] 锁屏上滑卡顿（P0-2）**：`pm4-a740(a830)` Ring-1 大尺寸 GMEM 瓦片面积限制（`NM_A830_RING1_MAX_TILE_PX=262144`，`<=12` 条带，`backboardd`/`WindowServer` 豁免），GPU 抢占均值 **`1785–2016 -> 778–844 us`（`-58%`）**，峰值 **`5607–6209 -> 2491 us`（`-60%`）**，迟到 swap **`17.9% -> 4.1%–6.2%`**。
- **[优化] 应用切最近任务掉帧首轮（P0-3 Step 1）**：已映射 `IOSurface` 直读基址避免无谓 `IOSurfaceLock` + `13.07 MiB` `dc civac` 刷缓存，将 `>=4 MiB` LRU 绕过收窄至 GPU 可写交换链。`哔哩哔哩` → 最近任务 `newTexIOS` **`1087.6 -> 97.1 us/f`（`-91.1%`）**，`est_fps` **`88.4 -> 110.2 fps`**，`<10 ms` 帧占比 **`79.6% -> 92.7%`**，迟到 swap **`17.4%–18.0% -> 5.6%`**。
- **[优化] 自适应 GMEM 晋升收紧 v2（P0-3 Step 2）**：A830 采用 `(1050.0 us, ttl=240, min_hits=2)` 双命中迟滞确认、`draws >= 4` 与 scissor 并集面积 `>= 1,500,000 px` 门槛及 3 档 draw 分桶，消除局部小区域误晋升（`BIG DUMP 1` `6.53 -> 6.00 ms`，`BIG DUMP 2` `3.57 -> 3.32 ms`）。
- **[修复] `backboardd` 异步提交闪屏**：收紧 iOS `backboardd` 异步 offload 默认为仅离屏表面（`offscreenEnabled=true, extSurfaceEnabled=false`），消除缺 `finishExternalUpdate` drain 钩子时的过期帧竞态闪屏（`P0-3 Step 3` 仅在补齐 drain 钩子与 YCbCr 竞态后评估重新开启）。
- **[移植] 上游 `UniXNU/NativeMetal` PR #80/#81/#84/#87/#88 Gen 无关修复**：摘取 open pass 提交保护、`ResourceLeaseSet::recent` `16 -> 64` 槽快速缓存、CoreImage HDR 超长函数名（`>255 B`）与 `-[NMV2Texture gpuHandle]` Tier-2 bindless 槽位等 8 文件修复。
- **[优化] `NativeAdrenoMetal` 四波上游合入（`57963b1..bad4c04`）**：Wave 1（PR `#114/#115/#96/#95`：移除 3 并发编译上限、单飞合并、跳过 `F_FULLFSYNC`、Rust `lto = "fat"`、单采样跳过 MSAA 预清）；Wave 2（PR `#100/#84/#92/#97`：`batch_builder` 256 槽 L1 缓存、`ib_writer` 内联、空颜色附件丢弃防 SMMU 缺页、消除逐 draw 栈清零）；Wave 3（PR `#108` + `#78/#84`：计算内核虚拟 32 通道 SIMD-group 与物理波宽修正、IR3 `idiv_const`/LSR/4x 展开/`imul24`/SFU 下沉/零溢出回滚、`2500` 指令超大着色器保护，修订号 `v116`/`v39`，已真机验证）；Wave 4（`bad4c04`，PR `#121/#122/#128`：iOS 按 euid 隔离 `/var/tmp` 着色器缓存与 `com.apple.metalfe` 命名、IR3 循环强度削减标量通道 0 累乘、`mark_nonuniform_bindless_accesses` `nir_progress` 及计算 barrier 驻留检查去 `exit(1)`，修订号 `v40`，**已完成离线编译与签名审计，暂未真机验证**）。
- **[优化] 大厅发烫与旋转负载（纯用户态）**：结合 `NativeMetal` 旋转表面优化与红魔四档功耗上限，《王者荣耀》大厅功耗 **`5.55–5.88 W -> 4.33–4.62 W`（风扇关）**，SoC **`71°C -> 54.2°C`**，`backboardd` dispatch **`122 -> 60/s`（`-50%`）**。
- **[新增] GPU 补丁离线重放与净环境构建核验**：支持从锁定基线与补丁重放 46 个 NativeMetal 文件、22 个 Mesa 改动与 2 个由 LLVM IR 生成的着色器头（历史路径重放 403/403 对象与现役二进制逐字节一致；无历史映射的空白脚本构建 `8fd8e619...` 与现役 `a5864d58...` 导出/导入/依赖一致，字节哈希差异与真机等价性仍在核对中）。
- **[新增] 旧版 Metal AIR 位码实时升级层（`RedwoodMtlbCompat`）**：经 `LC_LOAD_WEAK_DYLIB` 自动挂载至 `RedwoodMetal`，在内存中把旧版 LLVM 3.5 / MTLB v2.1–v2.2 位码无损升级为 LLVM 5.0+ 并重算 `MDSZ`/`OFFT`/SHA-256 `HASH`，解决红果短剧等旧引擎 App 黑屏有声问题，零修改第三方 App。源码见 [`userland/mtlb-compat/`](userland/mtlb-compat/)。

---

## 二、红魔战控、游戏空间、散热风扇、三区 RGB 与触控对齐

> 相关源码见 [`userland/redmagic_control/`](userland/redmagic_control/)、[`userland/display_align/`](userland/display_align/)、[`userland/cc_fan/`](userland/cc_fan/)、[`userland/cc_rgb/`](userland/cc_rgb/)、[`patches/xnu-12377/added/bsd/dev/nx789j_rgb.c`](patches/xnu-12377/added/bsd/dev/nx789j_rgb.c) 与 [`patches/xnu-12377/added/bsd/dev/nx789j_triggers.c`](patches/xnu-12377/added/bsd/dev/nx789j_triggers.c)。

- **[修复] Wave 13.5（7 轮对抗审查 P0/P1/P2 全量修复）**：
  - 修复自定义肩键覆盖全局 `hw.nx789j_triggers_map`（新增快照与还原 `rw_gs_saved_trig_map.state`）、底边 `px=0` 坐标被重置、及 `rw-callrecd` 2 s 休眠竞态导致手动录音表面失灵等 3 项 P0 缺陷。
  - 修复 `buf[4096]` 截断、`rw-gamectl acl` 冷启哨兵丢失与 UI 回弹、`perGameMode` 误显全局开关、隐藏 Tab 1.5 s 重绘/冗余 `addSublayer`/`NSNumberFormatter` 反复分配、`RedwoodCallRecorder` 并发写 `_cfg`/`NSTimer` 泄漏/静音播放无声、及 `SwitchToAndroid/Info.plist` 硬编码深色模式。
  - 严格拒绝 15+ 字段脏配置行并扩充 `test_gamespace_host.py`；统一机甲风格按钮/标签；录音删除改走 `rw-callrecctl delete` 并加时长缓存与离线保护；`SwitchToAndroid` 失败可解锁重试；将 `.app` 内历史 `.bak_*` 迁至 `/var/jb/var/backups/w13_5/`。
- **[新增] Wave 13 产品级 UI 双风格重构、单游戏 520 Hz 肩键与 OLED ACL 开关**：
  - 系统类 App 统一为纯 Apple iOS 26 原生风格（浅/深色自适应、`UITableViewStyleInsetGrouped`、SF Symbols、零 `PrivateFrameworks`）：重写 `SwitchToAndroid.app`；将通话录音从 `RedMagicControl.app` 拆分为独立 `RedwoodCallRecorder.app`（`userland/callrec/RedwoodCallRecorder.m` + `Info.plist`，修复 `rw_callrec_shm` 字段与 `rw-callrecctl` 子命令匹配）。
  - `RedMagicControl.app` 精简为 4 标签（`战控`/`涡轮`/`光效`/`游戏`）并重构为纯红魔 OS 10 机甲电竞风（哑光黑曜石 `#050608` + 45° CNC 斜纹、切角装甲面板 `#0B0D12` + `#E51D2B` 炽红切角标记、钛白/炽红双色表盘）。
  - `rw_gamespace_core.h`、`rw_gamectl.c`、`RedMagicControl.m` 与 `test_gamespace_host.py` 扩展单游戏 520 Hz 肩键映射（9/14 字段兼容、16 参 `gs-set`、`RMCTriggerMapperViewController` 回调模式）及 `rw-gamectl acl <0|1>` / `OLED 省电限流 (ACL)` 开关；清理设备陈旧 `RedMagicControl.app.bak_pre_gs` 并保留 `.bak_w12` 回滚。
- **[新增] Wave 12 游戏空间可视化双肩键映射 UI**：在 `rw_gamespace_core.h` 新增 AW96205 遥测解析与横/竖屏双向坐标映射数学（含 3 套预设），在 `RedMagicControl.m` 新增 `RMCTriggerMapperViewController` 可拖拽准星映射界面并接入大厅抽屉与游戏空间主页（零 `PrivateFrameworks`，已实签部署并完成 `triggers-map` 真机往返校验）；`test_gamespace_host.py` 补充 clang/gcc ASan+UBSan 往返与钳位单测。
- **[优化] Wave 11 续航与发热第一波实机优化（零刷机、全可逆）**：基于 3 h 10 m 遥测持久化 `hw.nx789j_gpu_active_floor=5`（443 MHz SVS）、`hw.nx789j_touch_hold_decay=1`、`hw.nx789j_audio_lowlat=1`（按需低延迟）、`hw.nx789j_panel_acl=1`（RM692H5 低档 ACL `0x13`）、`hw.nx789j_nfc_ctl=0`（闲置断电），并通过 `launchctl disable user/501/com.apple.dasd` + `xpc-sink` 接管彻底终止 `dasd` 每分钟 `Abort trap: 6` 唤醒；116 秒实测 `dasd` `runs=24->24`、`ReportCrash` `+0.00 s`、`launchd` `+0.07 s`、`logd` `+0.02 s`，无回归。
- **[新增] 520 Hz 双触控肩键内核驱动与游戏空间联动（`w38` / AW96205）**：新增 `nx789j_triggers.{c,h}` 及 [`w38-aw96205-triggers.patch`](patches/xnu-12377/w38-aw96205-triggers.patch)，驱动双路 Awinic AW96205（`sar0 @ 0x13` GPIO 206/207 + SM8750 eGPIO bit-12 + IRQ GPIO 171；`sar1 @ 0x12` GPIO 28/29 + IRQ GPIO 182；共享 `ldob9` 3.0 V via RPMh），严格 4 寄存器写白名单、默认休眠零唤醒、520 Hz 激活轮询 + 自动 AOT 校准、独立虚拟槽位 `10`/`11` 注入多点触控及息屏/禁用/关机自动释放；同步接入 `rw-gamectl`（`gs-enter`/`gs-exit` 自动联动 + `triggers-status`/`enable`/`map`/`aot`）与 ASan+UBSan 宿主单测 `scripts/kernel/test_nx789j_triggers_host.py`。真机冷启验收 `sar0=0x20226205 (ok=1, err=0)`、`sar1=0x20226205 (ok=1, err=0)`、`aot=1 (err=0)`。

- **[新增] `RedMagicControl.app` + `rw-gamectl`**：iOS 26 液态玻璃深色原生 UI，完整对齐红魔官方 4 档策略（**省电 / 均衡 / 觉醒 / 破坏神**）及 CPU Prime / Adreno 830 实时频率表盘，统一联动涡轮风扇、三区矩阵灯效与开机安全恢复。
- **[新增] 游戏空间（Game Space v13）**：
  - 事件驱动按前台 App 匹配独立配置，进游戏临时切换、退后台/锁屏/息屏自动恢复日常配置，绝不污染日常 `balanced` 与 `fan_policy=0`。
  - **1:1 双翼悬浮 HUD**：展开时 2 Hz 采样，左右各 17 格线性换算 Prime（1.02–4.32 GHz）与 GPU（160–1100 MHz）；支持内外弧反向旋转、数字独立上卷、顶部温度/电量/转速胶囊、左侧 4 档切换、右侧风扇/数据面板/媒体静音/流光/去前摄/防误触/计时/退出空间快捷格与亮度/媒体音量条。
  - **灵动岛防误触侧边条**：Apple 原生灰→白加宽增亮把手（零定时器、零游戏进程注入）；支持游戏内屏蔽灵动岛误触（实测《王者荣耀》大厅对称左右留白来自游戏包体硬编码 `fSafeAreaConfig`，系统安全区已下发 `(0,0,0,0)`）。
  - 修复 `gamespace_ui.conf` 属主（`mobile:wheel 0644`），保障 SpringBoard UID 501 正常读写防误触开关。
- **[新增] 机身三区 RGB 矩阵灯内核驱动（w15_rgb）**：驱动 Awinic **`AW22127 @ qupv3_hub_i2c3/0x6a`**（`chip=0x27 rev=0x76`，`GPIO 173` eGPIO 复位，严禁触碰 `GPIO 7` `CAM_RESET4`），通过 `redwood_i2c3_lock` 与双 `AW88261` 功放互斥共享总线；提供 Flash ROM 寄存器写白名单、6 种灯效、3 分区掩码、默认待机关闭、息屏自动暂停及关机安全拉低；配套 `RedwoodRGBModule` 控制中心模块与 `rw-rgb` / `rw-rgbctl`。
- **[新增] 涡轮风扇控制中心模块与联动**：`cc_fan` 原生控制中心插件（手动调速、智能温控、开关联动）、`w21_power` 息屏自动停转节能支持，以及 **`w24` 无毛刺切档加固**（Auto↔Manual 优先写非零目标避免瞬态 `(auto=0, duty=0)` 与 500 ms 抖动保护、原子 `_pendingStallReset`，已真机验证）。
- **[新增] 控制中心性能模式与 USB 模式模块**：`RedwoodPerfModule`（性能档位切换，源码见 [`plugins/cc-perf/`](plugins/cc-perf/)）与 `RedwoodUSBModeModule`（Apple USB Mode 0/1 切换），均零 `PrivateFrameworks` 静态链接、零空载轮询。
- **[新增] 红魔实体按键边缘动效与右侧音量 HUD（`RedwoodButtonBezel`）**：将右侧音量键和圆形电源键的屏幕边缘按压动画精准对齐红魔 10 Pro 机身位置（电源键液滴由 `140 pt` 缩至 `46 pt`），并把竖屏音量条 HUD 镜像移到右侧，支持配置文件热重载。源码见 [`plugins/btn-bezel/`](plugins/btn-bezel/)。
- **[新增] 原生锁屏壁纸画廊解锁（`RedwoodPosterGallery`）**：解锁 12 个系统壁纸扩展（79 项画廊缓存），补全 `ExtragalacticPoster` 注入配置。源码见 [`userland/poster-gallery-unlock/`](userland/poster-gallery-unlock/)。
- **[优化] 显示圆角对齐（DisplayAlign）**：`display_align.conf` 支持启动热改，源码与现役默认圆角统一为 **`14.0 pt`**，修复 `MobileGestalt` 屏幕类别识别。
- **[修复] 游戏触控三修与 120 帧流畅度**：收窄横屏边缘手势判定阈值（`34->16 pt` / `16->8 pt` / `16->10 pt`）防左侧拖拽撞墙；`GT9916` 亮屏空闲轮询压至 `4–6 ms`（`0` leeway）防吞轻点；`libredwood26_bot34.dylib` 补 125 Hz 静止按住保活心跳并联合 `w11`（GPU `intid 332` fence IRQ 唤醒 + `120 ms` 触控预热）与 `w21_power`（`redwood_touch_boost_last` + `hw.nx789j_touch_hold_decay=1`、`dadagpu_active_floor=5` 可写 `__DATA` 活跃档位），消除高帧移动操作时的一顿一顿感；《王者荣耀》实测 `FPS 120 / 10ms` 稳定。

---

## 三、全局侧滑返回、原生系统页与日常生态

> 相关源码见 [`userland/edgeback/`](userland/edgeback/)、[`userland/gap10/`](userland/gap10/)、[`scripts/userland/build_settings_fix_t113.py`](scripts/userland/build_settings_fix_t113.py)、[`patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch`](patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch)。

- **[新增] 全局类安卓侧滑返回（EdgeBack）**：
  - 内核触控拦截状态机（`redwood_edgeback.c` / `redwood_edgeback_core.h`，含 480 Hz 波形与 100k 配对 Fuzz）。
  - SpringBoard 液态玻璃边缘指示器（`RedwoodEdgeBack.m`）及「设置 → 侧滑返回」可视化调参面板。
  - **全应用通配注入**（`w19_final` 新增 `kern.exec_inject_wildcard=1`，支持 `@app:<prefix>` 与 `!pattern`）：无需逐个应用手动添加，智能区分首页/子页（首页直接丢弃 `-[UIWindow sendEvent:]` 与延时识别器合成触摸，防微信首页列表行灰块高亮闪现和误点进子页；子页保留原生右滑），修复 `WKWebView` `_page == NULL`（`405.333 pt -> 406 pt`）初始化空指针闪退与相册侧滑切换图片问题。
- **[新增] Siri 全链路打通与语音听写**：`RedwoodSiriAuth` 反汇编确认 23G90 V1 会话对空数据签名后改为 `rw_sap_v200_sign(..., NULL, 0u, ...)`，稳定通过 `guzzoni.apple.com` 认证；剥离 `xpc-sink` 放行 `com.apple.sirittsd` 完成语音合成与首选语音回复；补齐 23G90 原厂 `SiriSignals` CoreML 模型（`AudioMegamodel.mlmodelc` / `AudioMegamodelHA.mlmodelc`）修复播音乐闪退；保持「嘿 Siri」与系统听写可用，配合 `Spotlight` Siri 建议图标修复和 `biomed`/`coreduetd`/`duetexpertd` 接入。
- **[新增] 12 GiB 机型可用内存解锁与第三方容器豁免**：Loader `MAX_MEM_SIZE` 与 XNU `BOOTSTRAP_TABLE_SIZE`（`20 -> 36` 页）将实机可用内存由 `7.75 GiB` 提升至 `9.00 GiB`；为第三方 App 容器豁免 `PINNED_SOFT` / `EXC_GUARD` 端口崩退（`IPC_POLICY_ENHANCED_V1`）。
- **[修复] App Store 图标圆角与屏幕分类**：`RedwoodAppStoreCornerFix` 修复 `AppStoreKit.ArtworkView` 不裁剪方形 `.heic` 图标导致的直角溢出（源码见 [`plugins/appstore-corner-fix/`](plugins/appstore-corner-fix/)）；`rw-patch-mg-screenclass` 将 `main-screen-class` 由 `-1` 修补为 `+36` 改善 `OnBoardingKit` 排版（源码见 [`plugins/mg-screenclass-fix/`](plugins/mg-screenclass-fix/)）。
- **[修复] Apple 账户冷启弹窗、国区 iCloud PCS 401 风暴与媒体应用连接**：`com.redwood.anisetted.plist` 改 `RunAtLoad=true`、扩展 loopback 重试并禁止回退禁用原生 `adid`（消除「更新 Apple 账户设置」弹窗），补齐 `*.icloud.com.cn` 与 `com.apple.sbd` / `ProtectedCloudKeySyncing` 对齐根治每 50 秒 401 风暴，恢复 Apple Music / TV / 播客 / 图书连接；补全 `HarmonyOS_PingFangUI_v2` 字体解决系统中文繁体/生僻字方块缺字。
- **[修复] 100% 原生 Apple 系统内置页面**：
  - **电池健康**（`RedwoodBatteryHealth.dylib`）：完全保留苹果原厂 `BatteryUIResourceClass` UI 与本地化文案，仅喂入真实硬件数值（健康度、最大容量、循环计数），零自编行、零开发者术语页脚。
  - **开发者模式**（`libredwood26_settings.dylib` + `w20a` `itemX5`）：内核原生导出 `security.mac.amfi.developer_mode_{status,resolved}=1`，设置层改挂 `-[UIDevice sf_isDeveloperModeEnabled]`，修复 arm64e PAC 双签与 `dyld` 锁死锁，详情页与外层状态一致。
  - **iPhone 储存空间 v2**（`RedwoodStorageFix.dylib`）：基于 `114 GiB` 扩容卷真实显示总容量（如 `116 GB` 十进制），禁用 `com.apple.spaceattributiond` `10.08 s` 崩溃死循环并保留 POSIX 回退，增加日志门控、App Group 去重与 30 s 扫描缓存。
  - **企业/开发者证书信任**（`RedwoodEnterpriseTrust.m`）：免重启信任按钮桥接，纯 `dlopen` 运行时调用，零 `PrivateFrameworks` 静态依赖。
- **[新增] 精选原厂后台服务与桌面体验（P1-5）**：持久化接入 `com.apple.remindd`（提醒事项）、`com.apple.ScreenTimeAgent`（屏幕使用时间）、`com.apple.spotlight.IndexAgent`（本地文件索引，低开销按需运行）与 `com.apple.livetranscriptionui`（实时字幕 LaunchAngel，仅按需注册，尚未做无障碍 UI 端到端实测）；按需注册 `syncdefaultsd`、`backupd`、`gamed`、`mediaanalysisd` 等服务。修复 `P1-5` 离线生成器精确服务名过滤（避免子串误删）。
- **[修复] Safari 下载、键盘 Jetsam、壁纸与跨区账号**：
  - 修复 Safari HFSX 下载问题；将 `wxkb_plugin` Jetsam 限额调优至 `384/256 MiB`。
  - 修复 `inject_store26.m` 多账号/跨区切换（DSID 变化同步清空 12 项陈旧 storefront/buy 缓存，兼容外区账号与 `*.icloud.com.cn`），补充 `kIMDPersistenceLastBuild` 修复短信横幅。
  - 移植 `melvincarroz/ios-hyper`：`RedwoodSBHyper` 低电量通知联动与蓝牙冷启绑定、`inject_replay26.c` `RENAME_SECLUDE -> rename` 录屏入相册兜底、双架构 `libredwood-tweaks.dylib` 对齐 `ElleKit` 跨目录排序与 `Choicy` 规则。
  - 局域网 `airplayd`（P3-10 阶段 1）：经 `/private/var/hakios/live_hal` 叠加原厂 `AirPlayHalogen.driver`（仓内不分发），`audiomxd` 按需直连真实 `airplayd` 发起 TCP 7000 探测。
- **[待定] 电池用量（`PerfPowerServices` / `item02`）**：已升级 `inject_powerlog26.m` 补齐 `PLCoreOperator` 与 79 子类 / 105 重写拦截，并在 `boot_apply.sh` 修复注入顺序守卫；但 `launchctl kickstart` 仍偶发断连，当前安全停泊（`/var/jb/.powerlog_disabled`），待受控诊断后启用。

---

## 四、显示 120 Hz、原彩显示、夜览与暗屏交接

> 相关源码见 [`patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch`](patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch)。

- **[新增] 原彩显示（True Tone）ALS 色彩引擎（`itemH6`）**：为 `libredwood26_sensors.dylib` 增加 `"ALSSensorType"=9` / `"crgb"=1` 与 CIE XYZ / Kelvin `0xc0006..0xc000b` 环境光事件。
- **[新增] SM8750 DPU 12.0 DSPP PCC 夜览与色温（`w20b` / `itemH7`）**：对照主线 Linux `dpu_12_0_sm8750.h`（`DSPP_0=0x55000` / `DSPP_1=0x57000`、`PCC=0x1700`、列主序 Q32.32→Q1.15 矩阵、`CTL_DSPP_FLUSH` bit 4、`kFBMethodSetMatrix=55`），提供 `hw.nx789j_display_colour` 运行时开关（源码默认 `0`，真机 `boot_apply.sh` 持久化开启 `1`）。
- **[修复] 唤醒亮屏闪亮暗交接（w12）**：新增暗屏交接与 `350 ms` 兜底定时器，200 Hz 单调平滑上升（`err=0`）。
- **[优化] 零拷贝扫描输出与 `MiniIOSurface` 分页（w17）**：`>=256 KiB` 像素缓冲迁至 `kIOMemoryPageable`（`surf_pageable=1`），消除 `App Store` 深滑 `1,284 MB` 表面时的 `MiniIOSurface: no memory` / `0xe00002bd` 崩溃；配套 `w19_final` 完成 `memory->complete()` 配对与 `bzero(&job)`。

---

## 五、Iris VPU v3.5 视频硬解、M2Scaler 与 Stock-First 相机

> 相关源码见 [`userland/iris_vt_decoder.c`](userland/iris_vt_decoder.c)、[`userland/iris_vt_encoder.c`](userland/iris_vt_encoder.c)、[`patches/xnu-12377/added/iokit/Kernel/MiniM2Scaler.cpp`](patches/xnu-12377/added/iokit/Kernel/MiniM2Scaler.cpp)、[`userland/cam3ad/`](userland/cam3ad/)。

- **[新增] VP9 Profile 0 / 2 硬件解码（w13_vp9）**：对齐主线 `qcom/iris` VPU3x 参数，支持 8-bit `420v` 与 10-bit P010 `x420`；经 `VTRegisterSupplementalVideoDecoderIfAvailable('vp09')` 打通原生 VideoToolbox，真机 `82/82` 帧平均 `~1.0 ms/f`，`faults=0`。
- **[新增] AV1 Main 硬件解码（w14_av1）**：补齐 `iris_hfi_dec_session_open()` AV1 默认参数（解决 Level 2.0 枚举值 `0` 跳过 `HFI_CMD_SETTINGS_CHANGE` 死等缺陷），支持 **8-bit / 10-bit P010 / Film Grain / MP4 `av1C`**，**免 supplemental 注册**（`VTIsHardwareDecodeSupported('av01')=1`），真机 `1.127–1.133 ms/f`，`faults=0`，H.264/HEVC 5/5 零回归。
- **[修复] 多层 HEVC-with-Alpha 过滤（`itemL2`）**：借鉴 `Fcaing/hakios-pkr110-ios26`，在 `iris_dec_hvcc_format_supported()` 中拒绝 `nuh_layer_id != 0` 与 `PREFIX_SEI 0xa5` 并回退苹果软解 `HEVCBridge`，防止硬解报错。
- **[同步] 上游 `GIT-LINCC` `2361025ae5` 规范化 Apple 硬件编码器 ID（`2027-01-02`）**：在 `userland/iris_vt_encoder.c` 将 `EncoderID` 与 `CMClassImplementationID` 对齐为 `com.apple.videotoolbox.videoencoder.{h264,hevc}`（保留旧 `com.redwood.videotoolbox.videoencoder.iris.{avc,hevc}` 兼容接受），并新增 `scripts/kernel/test_iris_enc_ids_host.py` 接入 `scripts/check_host.py`（纯源码同步，待重编 `libredwood-vt.dylib` 部署生效）。
- **[优化] `MiniM2Scaler` 纯整数快路径（w18_m2fast）**：新增零逐像素虚调用的纯整数 `BGRA/RGBA -> 420f/420v` 快路径（覆盖 1:1 / 缩放 / 8 向 D4 旋转翻转）与 `MiniIOSurfaceFlushMappedPixels()` 复用映射 VA；132 组测试逐像素零差异，宿主 ASan+UBSan `1216×2688 -> 1218×2688` 提速 **`5.38x`**（`102.14 -> 18.98 ms`），修复录屏卡在 `~14.6 fps`。
- **[修复] 录屏/视频导出卡 0% 死锁（w18_asyncq）**：`iris_vt_decoder.c` 将固定 32 槽异步队列扩为动态 `32 -> 512` 槽且失败必发 emit 防止 `inFlightFrames` 永久死锁；修正 `libredwood-torch26.dylib` 指向 `/var/jb/usr/lib/libredwood-vt.dylib`，不再被只读旧库遮蔽。
- **[修复] 8-bit SDR `'420v'` 录像色域钳位**：原生 `'420f'` 拍照继续保留 `Display P3`，降级为 `'420v'` 的 8-bit 录像改为钳位 `BT.709/sRGB`，修复 `BWPreviewStitcherNode` 报 `-12780` 导致录像卡死。
- **[修复] 相机 Stock-First 主链与录音防崩（P3-11 / `itemL3`）**：坚持原厂 `.so` 优先原则（仓内不分发红魔原厂 `.so` 闭源库），修复 `cam3ad` `rewinddir`（恢复原厂 MFNR）、AWB `0x66c` ABI 自检测与 `ov50e40_eeprom_lsc.bin` 缓存重试，`Camera.app` 1x / 0.5x / 前置 UDC 全通；新增 `RedwoodAudioRemixFix` 防护 `VoiceMemos` / `Camera` `AudioRemixSubscriber` `activate` 重入崩溃。

---

## 六、无线网络、蓝牙/AirPods、蜂窝 5G、音频与传感器

- **[新增] Wi-Fi 7（WCN7860 / `ath12k`）增强**：基于上游 `v76` 4096-QAM / VHT MCS 10–13 限幅、`802.1X` WPA2/WPA3 企业网、SoftAP 热点、2.4G Wi-Fi / BLE 扫描共存降频，合入 `w20a` QRTR `64 -> 256` 槽扩容（`itemL4`）与 `w20c-2`/`w20d` **160 MHz 信道宽度解析修复**（`hw.nx789j_wifi_maxbw`，默认 `80`，支持运行时切 `160`）。
- **[新增] SIM 卡热插拔与 5G-A 信号格防掉空**：新增 `bb_uim_prov=1`（拔卡复位、热插自动发 `UIM 0x0038` 激活为 `READY`）与 `bb_block_resets=1` 拦截 `CommCenter` 误重置导致的 `pdp_ip0` 掉线和信号格归零。
- **[新增] 多采样率麦克风 HAL（`16/24/48 kHz`）**：`userland/audio_plugin.c` 为 `OBJECT_CODEC` / `OBJECT_CODEC_INPUT` 开放 `16000 / 24000 / 48000 Hz` 定点降采样与时戳缩放（扬声器/听筒严格保持 `48 kHz`），支撑系统听写与「嘿 Siri」。
- **[实验] `awdl0` / AirDrop 协议栈（`w20c-3` + `w20d`）**：移植 `OneiOS` / `ios-on-switch-lmao` / `ios-hyper` AWDL 引擎（9 份 C + `RedwoodAWDL.cpp`），经 `REDWOOD_OBJECTS -Wl,-force_load` 入链（零改 `conf/files`）；`w20d` 补入 `ath12k.o` 强导出 `_nw_wifi_awdl_{enable,tx,set_events}`。默认 `awdl=0` 零回归已验，待专项实测 `awdl=1`；**注**：相关 2 份 `nw_awdl` 候选输入目前在开发仓保留为未跟踪文件，已按哈希锁定于审查候选仓。
- **[新增] 蓝牙扫描转译、AirPods 弹窗与感知马达（`w20b` / `itemL1` / `w20d`）**：
  - `hw.nx789j_bt_le_scan_vsc`（源码默认 `0`，真机持久化 `1`）：BT HCI `0xFE29 -> 0x2042` 扫描转译与广播地址时序修复（`rx 16565->19636 / lost=0 / hwe=0`）。
  - `libredwood26_sharing.dylib`（`itemL1`）：`sharingd` 纯 BLE AirPods 近场弹窗特性开关与 RSSI 门限放宽（零 `PrivateFrameworks`）。
  - `hw.nx789j_haptic_perceptual`（默认 `0`，可运行时切 `1`）：`AW86927` 线性马达 `strength^0.65` 感知曲线。
- **[新增] 双卡 5G SA / 动态 DDS 候选支持（`w20c-1` / `itemH9`）**：合入 `hakios_bb_qmux.c` / `hakios_nx789j_modem.c` / `hakios_dada_audio.c` 双卡 QMI `NAS 0x0033`、`DSD 0x0046/0x0047`、`VOICE 0x0044` 扩展（默认 `modem_dsds=0` / `modem_dual_5g_sa=0` / `modem_voice_id_remap=0`，单卡已验无回归，双卡待插双卡复核）。
- **[修复] `gamepolicyd` 6 MB Jetsam 死循环与 `RedwoodSBHyper` 图标空白预览**：将 `com.apple.gamepolicyd` Jetsam 上限由 `6 MB` 提升至 `32/24 MB` 止住反复重启；在 `userland/ios_hyper_port/RedwoodSBHyper.m` 补齐 `CGImage` 回退渲染，修复主屏「自定义」样式弹窗四枚天气图标空白。
- **[修复] 音频与「嘿 Siri」误触发通话模式（w21b）及游戏内自动暂停（w22）**：修复 `userland/audio_plugin.c` 在被动监听 16 kHz 单客户端「嘿 Siri」时误置 `voice_mode=1` 导致 `audiomxd` 高负载的问题并跳过静音 24 块 `actuator_write()`；`w22` 进一步在游戏激活且仅被动 16 kHz 嘿 Siri 单客户端时自动关闭 `/dev/redwood-mic`（实测 `mic_periods` `+103/2s -> +0/2s`），退游/开麦/24–48 kHz 自动秒恢复，支持 `/var/jb/.audio_keep_siri_in_game` 保留。
- **[优化] 传感器、计步器、NFC 待机占位桥与 GNSS**：新增 `RedwoodPedometer` 与 `rw-sensorctl`；`redwood_nfcd_bridge`（`RunAtLoad=true` 仅待机占位桥，`readingAvailable=false`，待机 `0.0% CPU`，零 GPIO/I2C 写，不支持读卡与 Apple Pay）；`redwood_gnssd` 息屏 0 Hz 静默与指数退避。

---

## 七、USB Apple 模式、分区几何、防变砖与双系统工具链

- **[新增] 双向一键系统切换 App（Android 17 <-> iOS 26.6.2）**：仅在第三方 Android 17 HyperOS 底包 + KernelSU + DualBoot v10 上验证；安卓侧 `SwitchToIos.apk`（桌面入口 + 下拉快捷磁贴）与 `nx_clamp_slot_a` 强制校验 `/sys/block/<disk>/device -> /0:0:0:4` 锁 LUN 4 后直进 iOS；iOS 侧 `SwitchToAndroid.app` + `nx-reboot-android` 一键回落 `boot_b` DualBoot v10。源码见 [`userland/switch-os/`](userland/switch-os/)。
- **[新增] Apple USB Mode 1 / NCM / CoreDevice 对齐（`itemX1`–`itemX5`）**：同步 `usbcdc/`（`0x05AC:0x12A8` 与 Apple NCM）和 `RedwoodUSBMux.cpp` / `redwood_usbmuxd.c`（线级重同步、过滤 `O_EVTONLY` 防 `EBUSY` 抢占）及 USB 自动软重连（`usb_auto_reattach=1`）；`libredwood26_lockdown.dylib` 支持多守护分流与 `BoardId 0x0C`（`iPhone18,1 / V53AP`）对齐；`rw-ddi-mounter` 支持流式 UDIF `.dmg` + 只读 APFS/decmpfs 解包；`rw-usb-ncm-ipv6` 挂载 `en1` 链路本地 IPv6；`rw-otgctl` 与 `rw-e2e-preflight` 提供预检工具；补齐 `MinimalAppleACM` 对齐（`GET_ENV(69)` / `dataType=13/14` / v2 `HKDF-SHA256` + `AES-256-GCM`）。
- **[新增] 动态分区几何配置器（`configure_unixnu_geometry.py`）**：支持 `512 GB`（`32 GiB`）/`256 GB`（`114 GiB`）/`1 TB` 等任意合法 `start_lba`、`size_gib` 与 `unique_guid`（含可选 `--ram-gib {8,12}`），原子同步修改 5 处位置并带越界/对齐/SCSI10 校验。**默认跟踪源码仍保留上游 32 GiB 布局**，数据卷风险与 `100 GiB` 守卫模拟见 [`docs/community/STORAGE.md`](docs/community/STORAGE.md)。
- **[加固] 防变砖刷机脚本**：动态校验物理 `LUN 4`（`/sys/block/<disk>/device -> /0:0:0:4`）防护 Android 17 `sde`/`sdf` 异步漂移，严禁写入 `LUN 5` 与 `boot_b`/`vendor_boot_b`；移除上游硬编码哈希回退，强制用户 `--backup-dir`；新增 `flash_hkfont01.py` 跨 `20 GiB` 重叠保护与 `tools/open_release/` 动态 GPT/合规扫描工具链。
- **[修复] 开源安全与可复现审查（W21b）**：完成全量源码与 `NativeMetal` 分仓审查工具、100 GiB 稀疏文件偏移/短读守卫测试（GCC/Clang 各 40/40）、用户态构建脚本环境变量参数化、`ldid -S` 实签校验与 `otool -L` 零 `PrivateFrameworks` 审计。

---

## 八、功耗、温控与近期上游内核同步（`w16`–`w25`，严守 `pmic_wr=0`）

- **`w16_power`（保留「嘿 Siri」）**：`redwood_adsp.c` 将 `link_thread` 退避扩展至 20 ms `OP_READ`/`OP_READ_DONE`（亮屏 `4 ms` / 息屏 `6 ms`，`leeway=0 us`），`short=0 bad=0`（12,132 周期）；`hakios_dada_audio.c` 允许麦克风监听且 `!aec_active` 时安全休眠静默播放 `feeder()`；`hakios_dada_wifi.c` 纯 beacon 帧不重置闲置计数并加速退避。亮屏静止 `busy0` **`49% -> 35%–36%`**、`psci_c4` **`2,643 -> 1,655/s`**。
- **`w21_power`**：新增 `redwood_touch_boost_last` + `hw.nx789j_touch_hold_decay=1`（日常回调 `0`）、可写 `__DATA` `gpu_active_floor_rt`（`hw.nx789j_gpu_active_floor=5`，日常回调 `7` / `607 MHz`）、`<=60 Hz` QSH 重采样 + `100 ms` 批量上报与息屏自动风扇暂停；配套 `libredwood26_sensors.dylib` 低频加速度计 `40 ms` 批量排空与 90% 周期抽稀。真机《王者荣耀》同场景 3 秒按住摇杆 A/B：`perf_khz` `1,785.6 -> 748.8 MHz`（`-58%`）、`prime_khz` `2,246.4 -> 1,017.6 MHz`（`-55%`）、`gpu_mhz` `660–734 -> 443 MHz`（`-33%`）、`wfiskip` `+12,978 -> +8,211`（`-36.7%`）、`psci_c4` `+15,166 -> +18,971`（`+25.1%`）、净功耗增量 `+561 -> +158 mW`。
- **`w22_gamemode`（已真机验证）**：桥接原生 Apple `TF_GAME_MODE` 至 Oryon Prime 线程调度与 CPU/GPU/CL5/IFPC DVFS（`hw.nx789j_game_mode_bridge=1` 可读写、`_active`/`_tasks`、`gm=` 统计），新增 `dada_gpu_cap_active_floor_w22()` 修复自动 `active_floor` 穿透 `hw.nx789j_gpu_max_mhz`（实测均衡档稳定封顶 `660 MHz`）；游戏空间 `com.tencent.smoba` 同步调为 `fan_policy=1`（静音）+ `rgb_mode=0`（关灯）。
- **`w23_upstream`（已真机验证）**：合入 `GIT-LINCC` Wave 56/57（2-strike 后台 `CPUMON` 守卫、App Store 原生环境对齐与防误报 JB 隐藏默认关闭、`hakios_bb_qmux.c`/`hakios_ipa_v55.c`/`redwood_rm_fan.c`/`redwood_torch.c`/`hakios_dada_dpu.c`/`redwood_haptic.c`/Wi-Fi 扫描与 DHCP 加固）与 `pkr110` `"BlastDoo" -> "BlastDo"` 16 字节进程名截断修复。补丁见 `w23-upstream-w56-w57-blastdoor.patch`、`cpumon-bg-fatal-w56.patch`、`app-stock-parity-w57{c,d}.patch` 与 `vfs-hide-jb-apps.patch`。
- **`w24_sched_wi`（现役内核，已真机验证）**：合入 `sched_clutch_interactivity.h`（`blocked==0` 防坍塌、`min_window`、`UINT8_MAX` 饱和与 `advance_pending_ts`）及合成器线程组 `CRITICAL` 下限保护，并对齐 `PERSONA_OP_PIDINFO_AUDIT_TOKEN = 10` 与 `work_interval` `START`/`UPDATE`/`FINISH` 接口（补丁见 `w24-sched-clutch-wi-persona.patch` 与 `test_w24_sched_wi_host.py`）。
- **`w25_smc_apfs_spi`（已并入 `w26_combo` 完成冷启初验）**：`w25-smc-apfs-spi-bt.patch` 与 `test_w25_smc_apfs_spi_bt_host.py`，涵盖 `RedwoodSMC`（`kSMCGetKeyFromIndex -> 0xB8`、`#KEY -> 0` `'ui32'` `0x80`，避免 `PowerlogLiteOperators` 死循环）、APFS 按偏移 O(log N) extent 定位、GICv3 `gic_spi_default_route()` 路由至在线 cluster-0 核，以及 WCN7860 蓝牙 `LE_Set_Event_Mask (0x2001)` bit-40 -> bit-9 适配（`g_h4_lock` 保护）。
- **`w26_combo`（已真机完成 BT / 蜂窝 / 相机验收，仅卡槽 2 待插双卡实测）**：基于 `w24_sched_wi` 合并 `w25-smc-apfs-spi-bt.patch` 与 `w26-dualsim-slot2-uim-prov.patch`（卡槽 2 `GW_SEC=0x02` `QMI_UIM 0x0038` 按槽独立激活、原子位掩码回调、热插拔重武装与 4 份 AID 清零）。`IIG_HITS=0`、`TOUCHED_WARN_HITS=0`、6 个对象全部 `FP_ARITH=0 udivti3=0`。冷启后 BT/GPU/Wi-Fi/传感器/背光/Iris/风扇/RGB 全正常，卡 1 5G SA 驻网正常，零崩溃，无 SMC/Powerlog 空转（卡槽 2 当前物理空槽待插双卡实测）。
- **`w27_full`（现役内核，2026-12-27 已刷入并真机稳态验收通过）**：基于 `w26_combo` 原生合入 [`patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch`](patches/xnu-12377/w27-stock-parity-w62-w70-fan3.patch)（18 文件），涵盖上游 Phase-3 Smart Auto 风扇（开机默认 `g_auto_mode=2`、15 s 冷启宽限、高功率快充判别、息屏 40.0..44.0 °C 曲线与 ≥44.0 °C 即时拉满）、Wave-62（2S PD/PPS 温控 FCC 与旁路充电，严守 `pmic_wr=0`）、Wave-63（双 1115K SmartPA 与低延迟游戏音频）、Wave-64（AW86927 Boost/VBAT-comp 与 CoreHaptics 锐度）、Wave-65（RM692H5 动态 `120→60→30 Hz`、HBM、平滑调光与 ACL）、Wave-66 / Wave-69（6 档平滑游戏温控斜坡、风扇防启停抖动与 `BG<=10` Prime 隔离 / 突发 `UT 11..20` 放行）、Wave-70（暗屏与锁屏前边缘误触防唤醒卡死）以及只读 `hw.nx789j_bb_recent_qmi` 元数据环诊断 sysctl（零 payload/PII）。所有变动对象 `FP_ARITH=0 / UDIVTI3=0 / PAC_BAD=0`，全套宿主 ASan/UBSan/TSan 通过；稳态（13 min）实测负载 `0.98`、SoC `44.9 °C` / 电池 `39.0 °C (L0)`、Smart Auto 风扇 `8,000 RPM`（`err=0 stall=0`）、5G SA 4 格、Wi-Fi 5 GHz `rddm=0`、`CrashReporter` 零 `.ips`。
- **[已真机验证] 防揣兜息屏按不亮热修（`inject26.c` / `libredwood26_bot34`）**：定位锁屏后 `0..500 ms` 误触触发 `TOUCH_MODE_WAKE (0xfe)` 合成等时间戳 `0 ms` 锁屏键 DOWN+UP 对，在 SpringBoard `NSSortDescriptor("timestamp")` 排序反转后令 `SBLockHardwareButton` 永久锁死 `buttonActiveAssertion`。补丁 [`patches/userland/inject26-pocket-wake-drop-0ms-lock.patch`](patches/userland/inject26-pocket-wake-drop-0ms-lock.patch) 直接吸收 `0xfe`/`0xff` 触摸不再伪造锁屏键，真机连续 5 次物理电源键亮灭屏正常；另附离线诊断补丁 `w26-sleep-wake-diag-logtail.patch`（未刷机）。
- **[已真机验证] `RedwoodBatteryHealth` W26 与 11 组用户态源码补齐**：电池健康补入无 Powerlog 快速兜底与原生充电图标（100% 原厂 UI，真机实拍通过）；补齐 11 组 37 份已审计用户态文件（`cc_usbmode`、`storage_fix`、`replay_fix`、`usb_apple_mux`、`spotlight_icons`、`pkr110_port`、`xcode_dev`、`gap10` CLI、`ios_hyper_port`、`display_align`/`lockdown_fix` 宿主测试）；伴生 GPU 仓推进至 `ade3784`（`4a61012` Waves 5–6，真机验收通过）。
- **[已知问题] 大型 3D 游戏耗电偏高**：实测《王者荣耀》120 帧玩 10–12 分钟最初掉电约 10%（高负载约 4–5+ W），合入 `NativeMetal` 三波优化后已降至约 **7%**；受缺少高通闭源 IFPC 帧间断电、开源图形栈/调度与原厂驱动能效差距以及日常「嘿 Siri」无 AOP 协处理器唤醒影响，仍待继续优化。
- **`w28`–`w34o_awdl`（2026-12-27..29，现役内核与用户态，已真机验收）**：
  - **双向隔空投送（`awdl0`）**：`librw_w2p.dylib`（仅 `wifip2pd` 内放行 `sandbox_check`）、`w34o_awdl` SCC-STA 信道共享与 5 s 扫描礼让 + 热重启清理 `rddm_at`/`wlan_fw_faulted`；纯冷启实测 `awdl0` 与 `en0` 并发 0% 丢包、双向 2 MiB TCP/IPv6 校验一致、`ZERO_IPS`。
  - **无线 CoreDevice + 自动 DDI 挂载 + `installapp`**：更新 `rw-ddi-activate`、`inject_lockdown26.m` 与 `com.apple.installcoordination_proxy.plist`，冷启自动挂载 `27B52`、暴露 `64` 项能力与 `installapp`。
  - **游戏空间 v2 / 自动通话录音 / ST54J NFC / Phase C APNs**：同步 `userland/redmagic_control/`、`userland/callrec/` + `audio_plugin.c`、`userland/nfc_bridge/`、`userland/apns_phase_c/` 与 `nx789j_ir.{c,h}`。
  - **Apple 账户 / iCloud / 弹窗治理**：同步 `apple-auth-store-v1-md.patch` 与 `store26-icloud-cn-and-ids-pnr-guard.patch`（`.icloud.com.cn` 对齐消除续期风暴；`identityservicesd` `ids_pnr_guard` 阻断全部 48 项 `alloy.*` 触发的 `ICLOUD_SMS_CONSENT`/iMessage/FaceTime 弹窗）；伴生 GPU 仓更新至 `6c8f7a4`（Wave 7A–8 `061ff44`，含 PR `#152` `NMV2AirMemCache` 与 PR `#149` `O(1)` pass hoist，真机 `STAGE3_OVERALL=PASS`）。
- **`w35`–`w36e_touchid_t3`（2026-12-30，现役内核与用户态，已真机验收原生 Touch ID）**：
  - **QTEE 5.2.0 + RPMB/FS/GPFS + Keymaster64/Gatekeeper**：新增 `redwood_qtee*.inc`、`redwood_ufshc_rpmb.inc`、`redwood_fp_km.inc`、`redwood_fp_ids.inc` 与 `redwood_fingerprint.{h,c}`，严守 zero-write Android `/data/vendor/goodix/` 与 `/mnt/vendor/persist/`、严禁 `0x21004 (GK_DELETE_ALL_USERS)` 与 `QTEE_SMC_SHM_ENABLE`。
  - **Goodix GF95xx (Delmar) 完整协议与 BiometricKit 桥接**：修复 `1001/0x18` (`algo_finish_enroll`)、`1000/0x09` (`saveTemplates`)、`1001/0x1d` (`enrollEnd`) 与 `ENUMERATE` (`+0x4c` `finger_ids[10]`) 解析偏移，以及 `RW_FP_IOC_MESA_CANCEL` 锁重入；完善 `MiniAppleKeyStore` / `MiniAppleCredentialManager` BioUnlock 与 Biometry 策略（严禁 SEP / Apple Pay）。
  - **全局 HBM 补偿与单 VBlank 同步**：`hakios_dada_panel_set_fp_hbm()` 合并单次 VBlank 批处理（`0x55=0x10`），新增 `RW_FP_IOC_MESA_WAIT_HBM_OFF`（ioctl #40）精确同步 `RedwoodFODHud.dylib` v3（Gamma 2.2 全屏黑幕补偿 + `r=112 px` 纯白光斑 + 1.8 s 看门狗）；`userland/touchid/` 含 `bkdm1_mesa.m`、`RedwoodFODHud.m`、`rw-fptool.c`、`t4_bio_probe.m` 及全套 ASan+UBSan 宿主单测。
  - **真机结果**：一阶段 20/20、二阶段（调整握姿）及锁屏指纹解锁全部通过（`IPS_COUNT=0`、`UFS_VAR_ERRS=0`、`FP_ARITH=0`、`UDIVTI3=0`、`PAC_BAD=0`）。
- **`w39_w84_w96`（2027-01-02，现役内核与音频 HAL，已真机冷启初验）**：
  - **Wave-84（微信扫一扫 `SIGILL` / `smstart` 修复）**：`bsd/kern/kern_mib.c` 将上报的 `CPUFAMILY_ARM_TILOS` 对齐为无 SME 的 **`CPUFAMILY_ARM_COLL`（`0x2876f5b5`，A17 Pro）**（SM8750 无 `FEAT_SME`），同步更新 `patches/xnu-12377/app-stock-parity-w57d.patch` 与 `w23-upstream-w56-w57-blastdoor.patch`；待机主手测微信扫码端到端确认。
  - **Wave-96（每环自愈 GPU hang 追踪器）**：移植上游 `GIT-LINCC/nx789j-hakios-ios26@f55c231c67`，以每环 `REDWOOD_GPU_HANG_CORE` 与只读 `hw.nx789j_gpu_hang_stats` 替代永久全局 `gGPUReported` 锁存（更新 `hakios_dada_gpu.c`、`MiniIOMobileFramebuffer.cpp`、`RedwoodGPU.cpp`），新增 ASan+UBSan 并发压力单测 `scripts/kernel/test_gpu_hang_selfheal_host.py` 并接入 `scripts/check_host.py`；冷启实测 `r0(hung=0 state=0 latch=0 heal=0 busy=0 snap=0 stuck=0 done=1522) r1(hung=0 state=0 latch=0 heal=0 busy=0 snap=0 stuck=0 done=1525) reports=0`。
  - **语音输入法 1ch 单声道修复（`RedwoodAudio.driver`）**：针对 `VirtualAudio` 在 `ProductIDOverride=9` 下空 DSPChain 透传 4 通道 PCM 导致豆包/微信输入法 ASR 返回空结果的问题，在 `userland/audio_plugin.c` 将 `OBJECT_CODEC_INPUT` 默认改为 **1ch 单声道**（保留 `/var/jb/.audio_codec_4ch` 恢复 4ch），`userland/callrec/rw_callrec_ring.h` 新增 `rw_callrec_tap_tx_codec(..., stride_ch, hw_ch, decim)` 并同步更新宿主单测；真机冷启 `tracev3` 已证实 `Built-In Microphone` 绑定为 `1 ch`（`32/16000/1=8`、`32/48000/1=16`、`4ch=0`），待机主实测语音听写端到端识别。
  - **日常风扇策略复位**：真机 `/private/var/hakios/redmagic_control.conf` 恢复默认 `fan_policy=0`，冷启实测 `auto=0 duty=0 rpm=0 slumber=1 bus=0 busy0=1% busy1=0%`。
  - **通话录音误录微信输入法语音修复（`rw-callrecd` / `rw-callrecctl`，免重启热部署）**：实测 5 段误录 `.m4a` 均表现为 `L(TX)` 有声而 `R(RX)` 100% 数字静音（`rms=0.0, peak=0, nz=0`），系 `PlayAndRecord` 触发 `RW_VOICE_EARPIECE` 时状态机未校验全双工 `rx_running > 0 && tx_running > 0` 所致。收紧 [rw_callrec_core.h](userland/callrec/rw_callrec_core.h)（非 CallKit 必须同时满足全双工 `rx+tx` 与 `earp/speaker/rx_ref/BT_HFP`、扩充 `rw_callrec_is_passive_siri()` 至听筒模式、`WeChat` 改为精确匹配），并在 [rw_callrecd.m](userland/callrec/rw_callrecd.m) 为非 CallKit VoIP 录音增加下行 RX 有声门控（`>=0.50 s` 接收且 `>=0.25 s` 非静音，手动录音与 CallKit 不受影响）；ASan/UBSan + TSan 全绿并已零重启热部署验收。
- **`w40_fp_hbm_sync`（2027-01-03，现役内核与 `libBKDM1.dylib`，已真机冷启验收）**：
  - **指纹解锁闪烁修复（双向 VBlank 同步）**：在 `redwood_goodix_ta.inc` `rw_gf_hbm_pulse_stop()` 中改为**先**执行 `hakios_dada_panel_set_fp_hbm(false, 0u)`（VBlank 恢复常规 `0x51` 亮度）**再** `wakeup(&g_gf_hbm_chan)` 通知 `RedwoodFODHud` 收起 `_dimView`，消除采集结束瞬间的全屏刺眼白闪；在 `userland/touchid/bkdm1_mesa.m` 将 `kRedwoodFODHudPressed` 后的 `usleep(20000)` 缩至 `usleep(4000)`（~0.5 帧 @ 120 Hz）并将内核 `delay(75000u)` 调至 `delay(85000u)`，消除 HBM 开启前 ~25 ms 的全屏发暗闪烁并提升光学采集稳定性（注：RM692H5 无硬件 LHBM，全局 HBM 物理亮度切换的轻微色阶过渡属面板客观限制）。
  - **日常滑动流畅度恢复（移除两项 Wave-11 激进省电标记）**：清理 `/var/jb/.w21_touch_hold_decay_enable` 与 `/var/jb/.w21_gpu_floor_5_enable`，冷启自动恢复 `hw.nx789j_touch_hold_decay=0`（解除连续触控 >600 ms / 快速连滑 <150 ms 间隔的升频截断）与 `hw.nx789j_gpu_active_floor=7`（活跃渲染起跳由 `443 MHz` 恢复至 `607 MHz` SVS；息屏/静置仍正常 `slumber=1` / `160 MHz`）。
- **硬件安全底线**：全波次严守 `pmic_wr=0`（零写入 PMIC `0x1ee`/`s7i`），所有新增/修改内核对象均为 `FP_ARITH=0`、`0 ___udivti3`、`-Werror` 零警告。
