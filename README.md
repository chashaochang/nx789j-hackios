<div align="center">

# NX789J · 红魔 10 Pro iOS 26.6.2

**在努比亚红魔 10 Pro（`NX789J` / Snapdragon 8 Elite `SM8750` / Adreno 830）上运行与打磨 iOS 26.6.2（`23G90`）**

[English](README_EN.md) · [真机实拍展示](#-真机实拍展示) · [致谢上游](#-站在巨人的肩膀上) · [相比上游改动](#-相比上游做了哪些改动) · [更新日志](CHANGELOG.md) · [快速上手](#-快速上手与文档) · [许可与声明](NOTICE.md)

![Platform](https://img.shields.io/badge/Device-RedMagic%2010%20Pro%20(NX789J)-E11D48?style=flat-square)
![SoC](https://img.shields.io/badge/SoC-SM8750%20%7C%20Adreno%20830-0EA5E9?style=flat-square)
![iOS](https://img.shields.io/badge/iOS-26.6.2%20(23G90)-111827?style=flat-square)
![XNU](https://img.shields.io/badge/XNU-12377.121.6%20(arm64e)-4F46E5?style=flat-square)

</div>

> 这里收录供离线研究的部分源码。截图来自开发设备，仓库不提供可刷写镜像。再分发许可仍在核对。[AI 协作指南](AI_GUIDE.md) · [使用风险](DISCLAIMER.md)

---

这是一个面向红魔 10 Pro 的开源社区移植与体验增强工程。它站在 [**GIT-LINCC**](https://github.com/GIT-LINCC/nx789j-hakios-ios26)、[**UniXNU**](https://github.com/UniXNU) 及整个 HakIOS / SM8750 开源生态的肩膀上，重点补齐并打磨了 **Adreno 830 Metal V2 渲染与性能、红魔战控与 1:1 双翼游戏空间、机身三区 RGB 灯效、全局侧滑返回、VP9/AV1 视频硬解、原生电池健康/开发者模式/114 GiB 储存空间、原彩显示/夜览、Wi-Fi 7 160 MHz、蓝牙/AirPods 弹窗、USB Apple 模式与深层功耗温控**。

## 🙏 站在巨人的肩膀上

底层裸机 XNU 启动、双系统引导、基带/Wi-Fi/蓝牙/传感器/相机框架与 Metal V2 核心均离不开开源社区前辈的开创性工作。**由衷感谢以下项目与作者的慷慨开源与付出：**

| 项目 / 作者 | 核心贡献与本项目借鉴内容 |
| :--- | :--- |
| **[GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)**（**LINCC**） | **本项目主上游基线（`v76` / `2399474`）**：率先在 `NX789J` 上打通裸机 XNU `12377`、DualBoot v10、四层 LBA 写锁、蜂窝 VoLTE、WCN7860 Wi-Fi 7、QCC2072 蓝牙、四摄原厂库框架、Iris 硬解基础与 HFSX FPFS。另见 [skyward-nx789j](https://github.com/GIT-LINCC/skyward-nx789j)。 |
| **[UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal)**（`breezeczz`、`filipnavara` 等） | **GPU 伴生上游（`9ab2d5a` / PR #71–#75）**：Adreno Metal V2、WindowServer 异步提交、GMEM/UBWC4 与着色器管线；本项目还精选摘取 PR #80/#81/#84/#87/#88 的 Gen 无关修复。配套仓：[chashaochang/NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830)。 |
| **[Mesa Turnip / Freedreno](https://gitlab.freedesktop.org/mesa/mesa)** | **Vulkan / IR3 基线（`85fda3b`）**：Adreno 底层 Vulkan 驱动、IR3 编译器与寄存器定义，配合 [`metal2vulkan`](https://github.com/steelbrain/metal2vulkan) 生态。 |
| **[Fcaing/hakios-pkr110-ios26](https://github.com/Fcaing/hakios-pkr110-ios26)** | 同平台 SM8750 借鉴：`sharingd` 纯 BLE AirPods 弹窗与 RSSI 放宽、Iris 多层 HEVC-with-Alpha 过滤、`AudioRemixSubscriber` 防重入、`f2fs_shrink.c`、`fast_aea_decrypt.py`、动态 GPT 与开源合规模板。 |
| **[melvincarroz/ios-hyper](https://github.com/melvincarroz/ios-hyper)** | SM8850 借鉴：BT `0xFE29 -> 0x2042` 扫描转译与广播时序、低电量联动、蓝牙冷启绑定、`RENAME_SECLUDE` 录屏兜底、DSPP PCC 夜览矩阵与 `light_colour.h` 原彩显示、Choicy/ElleKit 排序语义、双卡 5G SA / 动态 DDS QMI 与 AWDL 集成。 |
| **[iola1999 / HakiOS 社区](https://github.com/iola1999/hackios-redmi-k90-annibale)**、`superboyyy`、`oosexgang` | `hackios-redmi-k90-annibale`、`hackios-xnu-kernel` 与 `hakios-arm64e-dada` 的 SM8750 驱动架构、Linux 交叉编译工具链包装与蜂窝/Wi-Fi 参考。 |
| **[akshaynexus/OneiOS](https://github.com/akshaynexus/OneiOS)** & **[ios-on-switch-lmao](https://github.com/brunostjohn/ios-on-switch-lmao)** | `strength^0.65` 感知马达曲线、单半波音高识别思路及可移植 `AWDL` 协议栈（`awdl_core.c` 等）。 |
| **[UniXNU](https://github.com/UniXNU/UniXNU)** & **[Mu-Silicium](https://github.com/Project-Silicium/Mu-Silicium)** | XNU 移植工具链、SM8750 UEFI 构建框架与 `SiliciumPkg`。 |
| **Apple OSS (`xnu` / `hfs`)** | Darwin 内核 `xnu 12377.121.6` 与 `hfs 715.120.4` 基线源码（`APSL-2.0`）。 |
| **Linux (`ath12k`/`mhi`) & 开源工具链** | `libssc`/`libqmi` 思路、**opa334**（`Choicy` / `ElleKit`）、**ProcursusTeam**（`ldid` / `Sileo`）、`apple-auth`、`Mbed TLS` 与 `DrWhax/unfairplay`（用户自备）。 |

> 完整协议与专有资产边界见 [`NOTICE.md`](NOTICE.md) 和 [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6)。

---

## 📸 真机实拍展示

以下 **22 张截图** 均采集自本机 NX789J 真机真实界面（`nm-grab-screen`），仅对个人定位、游戏区服、角色昵称与账号头像做磨砂打码并剥离 EXIF（保留公共运营商等正常系统显示）；全图缩放优化至合计 **~1.27 MB**，兼顾加载速度与文字锐度。

### 1. 日常桌面与 Liquid Glass 控制中心

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/01_lockscreen.jpg" width="250" alt="锁屏界面"/><br/><sub><b>锁屏与液态玻璃时钟</b><br/>充电状态、暗屏平滑交接、5G/Wi-Fi 图标</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/02_homescreen_widgets.jpg" width="250" alt="主屏幕与小组件"/><br/><sub><b>主屏幕与小组件</b><br/>天气/日历实时渲染、14 pt 圆角对齐</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/03_control_center.jpg" width="250" alt="控制中心"/><br/><sub><b>Liquid Glass 控制中心</b><br/>原生 RGB 灯效与 USB 模式切换模块</sub></td>
  </tr>
</table>

### 2. 红魔战控硬件套件（性能 / 涡轮风扇 / 三区 RGB）

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/05_redmagic_control.jpg" width="250" alt="红魔战控主界面"/><br/><sub><b>红魔战控（RedMagicControl）</b><br/>SM8750 实时双表盘、官方 4 档策略</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/15_rmc_turbine_fan.jpg" width="250" alt="红魔战控涡轮散热页"/><br/><sub><b>涡轮散热控制</b><br/>11,000 RPM 实时转速、温控与手动调速</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/16_rmc_rgb_matrix.jpg" width="250" alt="红魔战控光效矩阵页"/><br/><sub><b>光效矩阵（AW22127）</b><br/>肩键 / 风扇灯环 / 铭牌三区独立控制</sub></td>
  </tr>
</table>

### 3. 控制中心灯效与游戏空间配置

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/11_cc_rgb_menu.jpg" width="250" alt="控制中心氛围灯效展开菜单"/><br/><sub><b>控制中心氛围灯效菜单</b><br/>液态玻璃展开菜单、多灯效与零错误状态</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/06_gamespace_apps.jpg" width="250" alt="游戏空间托管列表"/><br/><sub><b>游戏空间（Game Space）</b><br/>前台自动切换，退出/锁屏自动恢复日常</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/07_gamespace_policy.jpg" width="250" alt="单游戏策略配置"/><br/><sub><b>独立游戏策略面板</b><br/>性能/风扇/灯效与灵动岛防误触</sub></td>
  </tr>
</table>

### 4. 游戏空间双翼 HUD、120 帧实战与横屏液态玻璃

<table align="center">
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/08_gamespace_hud.jpg" width="420" alt="1:1 双翼游戏空间悬浮 HUD 觉醒主题"/><br/><sub><b>1:1 双翼悬浮 HUD（觉醒主题）</b><br/>2 Hz 实时频率刻度、温控胶囊、快捷控制格</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/17_gamespace_hud_fan.jpg" width="420" alt="游戏空间均衡主题与手动风扇调速"/><br/><sub><b>游戏空间 HUD（均衡 + 手动 75% 风扇）</b><br/>右侧滑动直调涡轮转速，再点切回媒体音量</sub></td>
  </tr>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/showcase/09_gaming_120fps.jpg" width="420" alt="120 帧游戏实战"/><br/><sub><b>Adreno 830 120 帧实战</b><br/>右上角 <code>FPS 120 / 10ms</code>，触控稳频与散热联动</sub></td>
    <td align="center" width="50%"><img src="docs/assets/showcase/18_cc_landscape.jpg" width="420" alt="横屏 Liquid Glass 控制中心"/><br/><sub><b>横屏 Liquid Glass 控制中心</b><br/>修复旋转 <code>IOSurface</code> 采样串色与黑角（P2-8）</sub></td>
  </tr>
</table>

### 5. 原生核心应用与后台服务

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/04_spotlight_siri.jpg" width="250" alt="Spotlight 搜索与 Siri 建议"/><br/><sub><b>Spotlight 与 Siri 建议</b><br/>低开销本地索引、语音输入联动</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/19_reminders.jpg" width="250" alt="原生提醒事项"/><br/><sub><b>提醒事项（remindd）</b><br/>持久化后台代理与本地通知</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/20_screentime.jpg" width="250" alt="原生屏幕时间"/><br/><sub><b>屏幕时间（ScreenTimeAgent）</b><br/>停用时间 / App 限额 / 通信安全原生页</sub></td>
  </tr>
</table>

### 6. App Store 与原生系统设置

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/21_appstore_today.jpg" width="250" alt="App Store Today 首页"/><br/><sub><b>App Store（Today）</b><br/>免 SEP 账号生态与 <code>MiniIOSurface</code> 分页</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/22_settings_general.jpg" width="250" alt="设置 通用"/><br/><sub><b>设置 → 通用</b><br/>隔空投送 / 隔空播放 / CarPlay / 屏幕捕捉入口</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/10_battery_health.jpg" width="250" alt="原生电池健康页面"/><br/><sub><b>原生「电池健康」</b><br/>驱动原厂 UI 喂入真实容量与循环数</sub></td>
  </tr>
</table>

### 7. 开发者生态与屏幕显示调校

<table align="center">
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/12_developer_mode.jpg" width="250" alt="原生开发者模式"/><br/><sub><b>原生「开发者模式」</b><br/>内核导出 AMFI sysctl，零崩溃切换</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/13_display_truetone.jpg" width="250" alt="显示与亮度及原彩显示"/><br/><sub><b>显示与亮度 &amp; 原彩显示</b><br/>Liquid Glass 外观与 True Tone ALS 引擎</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/14_night_shift.jpg" width="250" alt="夜览色温调节"/><br/><sub><b>夜览（Night Shift）</b><br/>SM8750 DPU 12.0 DSPP PCC 硬件矩阵</sub></td>
  </tr>
</table>

---

## 🛠 相比上游做了哪些改动

基于 `GIT-LINCC/nx789j-hakios-ios26` **`v76`**、`UniXNU/NativeMetal` **`9ab2d5a`** 与 `Mesa` **`85fda3b`**，主要增量如下（完整条目见 [`CHANGELOG.md`](CHANGELOG.md)）：

| 子系统 | 关键改动与亮点 | 源码入口 |
| :--- | :--- | :--- |
| **图形 / Metal V2** | A830 Phase C、Compute YCbCr、修复横屏控制中心串色（`mean_diff 23.34 -> 0.46`）与相册视频角标白块、Ring-1 瓦片上限（抢占 `-58%`）、`IOSurface` 免锁快路径（切任务 `88.4 -> 110.2 fps`）、GMEM 双命中晋升 v2、精选移植 PR #80/#81/#84/#87/#88。 | [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) · [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) |
| **红魔战控 & 散热灯效** | `RedMagicControl.app` + 官方 4 档调度、v13 双翼游戏空间悬浮 HUD、灵动岛防误触侧边条、`AW22127` 三区 RGB 矩阵灯内核驱动与控制中心模块、涡轮风扇自动联动、`DisplayAlign` `14.0 pt` 圆角热改。 | [`userland/redmagic_control/`](userland/redmagic_control/) · [`userland/display_align/`](userland/display_align/) · [`userland/cc_fan/`](userland/cc_fan/) · [`userland/cc_rgb/`](userland/cc_rgb/) |
| **手势 & 原生系统页** | 全局通配类安卓侧滑返回（`kern.exec_inject_wildcard=1` + 首页防误触）、原生「电池健康」/「开发者模式」/「iPhone 储存空间 v2」、免重启企业证书信任、提醒事项/屏幕使用时间/Spotlight 索引、跨区账号缓存修复与 Choicy/ElleKit 排序对齐。 | [`userland/edgeback/`](userland/edgeback/) · [`userland/gap10/`](userland/gap10/) · [`scripts/userland/build_settings_fix_t113.py`](scripts/userland/build_settings_fix_t113.py) |
| **显示与护眼** | `w12` 暗屏唤醒交接、`w17` `MiniIOSurface` `>=256 KiB` 可分页、`itemH6` CIE XYZ/Kelvin 原彩显示、`itemH7` SM8750 DPU 12.0 DSPP PCC 夜览硬件矩阵。 | [`patches/xnu-12377/`](patches/xnu-12377/) · [`patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch`](patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch) |
| **视频 & 相机** | Iris VPU v3.5 **VP9 P0/P2** 与 **AV1 Main**（8/10-bit P010、Film Grain、`av1C`）硬解、多层 HEVC-Alpha 软解回退、`MiniM2Scaler` 纯整数快路径（`5.38x`）、相机 Stock-First 主链与 `AudioRemixSubscriber` 防重入。 | [`userland/iris_vt_decoder.c`](userland/iris_vt_decoder.c) · [`userland/cam3ad/`](userland/cam3ad/) |
| **连接、音频 & 传感器** | Wi-Fi 7 QRTR 256 槽与 160 MHz 宽度解析、BT `0xFE29 -> 0x2042` 扫描转译、BLE AirPods 弹窗、`AW86927` 感知马达、`w21b` 音频被动嘿 Siri 防误切通话模式、计步器、NFC 待机桥、GNSS 息屏静默及可选 `awdl0`/双卡 5G 候选。 | [`userland/audio_plugin.c`](userland/audio_plugin.c) · [`patches/xnu-12377/added/`](patches/xnu-12377/added/) |
| **USB、存储与防变砖** | Apple USB Mode 1/NCM/usbmuxd 对齐、`rw-ddi-mounter` 与 `en1` IPv6 链路本地、任意容量动态分区几何配置器（`32 GiB` / `114 GiB`）、动态 `LUN 4` 校验防盘符漂移、100 GiB 守卫测试与 `audit_opensource_safety.py`。 | [`scripts/kernel/`](scripts/kernel/) · [`kernel/configure_unixnu_geometry.py`](kernel/configure_unixnu_geometry.py) · [`docs/community/STORAGE.md`](docs/community/STORAGE.md) |
| **功耗与温控** | `w16_power`（ADSP `OP_READ` 退避、静默 `feeder()` 休眠、Wi-Fi beacon 静默加速）+ `w21_power`（触控稳频衰减、`<=60 Hz` QSH 重采样、息屏停扇），严守 `pmic_wr=0`、保留「嘿 Siri」与 120 帧流畅度。 | [`patches/xnu-12377/added/bsd/dev/hakios_dada_cpu.c`](patches/xnu-12377/added/bsd/dev/hakios_dada_cpu.c) |

---

## 📊 功能与硬件状态速览

| 状态 | 子系统 |
| :--- | :--- |
| ✅ **真机已验证** | 启动与双系统切换、Adreno 830 Metal V2、120 Hz 显示/原彩/夜览/暗屏交接、红魔战控/游戏空间 v13/风扇/三区 RGB、全局侧滑返回、Iris H.264/HEVC/VP9/AV1 硬解与 M2Scaler、Stock-First 相机主链、Wi-Fi 7（4096-QAM/802.1X/SoftAP/160 MHz）、蓝牙扫描与 AirPods 弹窗、单卡 5G/VoLTE、音频与嘿 Siri、传感器/计步/GNSS/NFC 待机桥、原生电池健康/开发者模式/114 GiB 储存空间、提醒事项/屏幕使用时间/Spotlight、局域网 `airplayd` 探测 |
| 🧪 **实验 / 默认关闭** | `awdl0` / AirDrop 协议栈（`awdl=0` 零回归已验，`awdl=1` 待实测）、双卡 5G SA / 动态 DDS（`modem_dsds=0`）、USB Mode 1 Mac Xcode 端到端实测（Mode 0 链路已全绿）、UFS 原生 32 槽 DMA（`ufs_native=0`）、电池用量 `PerfPowerServices`（当前停泊待受控诊断） |
| ⛔ **硬件或架构限制** | 屏下光学指纹（TrustZone 独占 + 无 SEP）、Face ID / Apple Pay / Secure Element / UWB / Thread / ANE、写 PMIC `0x1ee` 快充寄存器（严格保持 `pmic_wr=0`） |

---

## 🚀 快速上手与文档

### 1. 无需手机，30 秒运行离线宿主单测

在 Linux（Python 3 + Clang/GCC + ASan/LSan/UBSan）下可直接验证核心控制逻辑，无需 SDK、固件或连接手机：

```sh
python3 -B scripts/kernel/test_redmagic_control_host.py
python3 -B scripts/kernel/test_gamespace_host.py
python3 -B userland/edgeback/test_edgeback_host.py
```

详细步骤与独立空目录复测命令见 [`AI_GUIDE.md`](AI_GUIDE.md)。

### 2. 三条刷机与构建安全底线

1. **先核对分区几何**：上游 `v76` 为 512 GB / `32 GiB`（14 + 18 GiB），本机 256 GB 为定制 `114 GiB`（14 + 100 GiB）。**严禁跨布局混刷 `vendor_boot.img`**，改动前请先阅读 [`docs/community/STORAGE.md`](docs/community/STORAGE.md)。
2. **仅同步写 `LUN 4` 双 GPT、严禁触碰救援槽**：保护 `boot_b`、`vendor_boot_b`、`LUN 5` 与 Android `userdata`；通过 `/sys/block/<disk>/device -> /0:0:0:4` 动态定位设备，避免盘符漂移。
3. **编译与资产自备**：本仓不包含 Apple IPSW/SDK、高通/红魔固件、原厂相机 `.so` 或预编译系统镜像。用户态 Mach-O 需用 `ldid -S` 实签且零 `PrivateFrameworks` 静态链接；内核对象保持 `FP_ARITH=0`、`0 ___udivti3`、`-Werror`。

### 3. 文档导航

- [`CHANGELOG.md`](CHANGELOG.md) — 分模块、分波次的详细修复与功能日志
- [`AI_GUIDE.md`](AI_GUIDE.md) — 离线测试与常见排错
- [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) — Adreno 830 / [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) / Mesa 复现说明与已知差异
- [`docs/community/KERNEL.md`](docs/community/KERNEL.md) — XNU 12377 补丁重放与差异核对
- [`docs/community/STORAGE.md`](docs/community/STORAGE.md) — 32 GiB / 114 GiB 分区差异与数据卷守卫验证
- [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6) — 上游 `v76` 完整归档说明
- [`NOTICE.md`](NOTICE.md) · [`DISCLAIMER.md`](DISCLAIMER.md) · [`LICENSE`](LICENSE) — 上游致谢、许可协议与免责声明

---

<div align="center">
<sub>再次感谢 GIT-LINCC、UniXNU、Fcaing、melvincarroz、OneiOS、Mesa 以及所有让裸机 Darwin 在移动端成为可能的开源贡献者。</sub>
</div>
