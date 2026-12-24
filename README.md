# NX789J · 红魔 10 Pro iOS 26.6.2

红魔 10 Pro（`NX789J` / SM8750 / Adreno 830）上跑 iOS 26.6.2（`23G90`）的自用改动汇总。

[English](README_EN.md) · [实机截图](#实机截图) · [相对上游改了什么](#相对上游改了什么) · [当前可用情况](#当前可用情况) · [更新日志](CHANGELOG.md) · [离线测试](#离线测试和注意事项) · [上手指南](AI_GUIDE.md) · [上游和致谢](#上游和致谢) · [许可说明](NOTICE.md)

基于 [GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)（`v76`）继续往日常可用的方向改，GPU 部分单独放在 [chashaochang/NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830)（基于 [UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal) 和 Mesa）。

这仓只放源码、补丁和离线测试脚本，不带 IPSW、SDK、固件、原厂相机 `.so` 或可以直接刷的镜像。上游作者和参考项目放在文末的[上游和致谢](#上游和致谢)里。

## 实机截图

22 张都是从真机直接截的（`nm-grab-screen`），总大小约 1.27 MB，只把定位、游戏区服、昵称和头像打了个码。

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

### 搜索、提醒事项和屏幕时间

<table>
  <tr>
    <td align="center" width="33%"><img src="docs/assets/showcase/04_spotlight_siri.jpg" width="250" alt="Spotlight"/><br/><sub>Spotlight 和 Siri 建议</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/19_reminders.jpg" width="250" alt="提醒事项"/><br/><sub>提醒事项（remindd）</sub></td>
    <td align="center" width="33%"><img src="docs/assets/showcase/20_screentime.jpg" width="250" alt="屏幕时间"/><br/><sub>屏幕时间（ScreenTimeAgent）</sub></td>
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

## 相对上游改了什么

基线是 `GIT-LINCC/nx789j-hakios-ios26` `v76`、`UniXNU/NativeMetal` `9ab2d5a`、`Mesa` `85fda3b`。逐条记录在 [`CHANGELOG.md`](CHANGELOG.md)。

| 部分 | 主要改动 | 源码 |
| --- | --- | --- |
| 图形 / Metal V2 | A830 Phase C、Compute YCbCr；修横屏控制中心串色（`mean_diff 23.34 -> 0.46`）和相册视频角标白块；Ring-1 瓦片上限（抢占降 58%）；`IOSurface` 免锁导入（切最近任务 `88.4 -> 110.2 fps`）；GMEM 双命中晋升；合入 PR #80/#81/#84/#87/#88 的通用修复 | [`docs/BUILD_AND_DEPENDENCIES.md`](docs/BUILD_AND_DEPENDENCIES.md) · [NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830) |
| 战控、风扇、RGB | `RedMagicControl.app` 4 档模式、v13 双翼游戏空间悬浮条、灵动岛防误触、`AW22127` 三区 RGB 驱动与控制中心模块、风扇联动、`DisplayAlign` 14 pt 圆角 | [`userland/redmagic_control/`](userland/redmagic_control/) · [`userland/display_align/`](userland/display_align/) · [`userland/cc_fan/`](userland/cc_fan/) · [`userland/cc_rgb/`](userland/cc_rgb/) |
| 侧滑和原生设置 | 全局通配侧滑返回（`kern.exec_inject_wildcard=1`）、原生电池健康/开发者模式/储存空间 v2、企业证书免重启信任、提醒事项/屏幕时间/Spotlight、切外区账号清缓存、Choicy/ElleKit 排序 | [`userland/edgeback/`](userland/edgeback/) · [`userland/gap10/`](userland/gap10/) · [`scripts/userland/build_settings_fix_t113.py`](scripts/userland/build_settings_fix_t113.py) |
| 显示和护眼 | `w12` 暗屏唤醒交接、`w17` `MiniIOSurface` 大图分页、原彩显示 ALS 色温、SM8750 DPU 12.0 DSPP PCC 夜览矩阵 | [`patches/xnu-12377/`](patches/xnu-12377/) · [`patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch`](patches/xnu-12377/ios-hyper-nightshift-sm8750-pcc-cand.patch) |
| 视频和相机 | Iris VPU v3.5 **VP9 P0/P2** 和 **AV1 Main**（8/10-bit P010、Film Grain、`av1C`）硬解、多层 HEVC-Alpha 回退软解、`MiniM2Scaler` 整数快路径（提速 5.38x）、相机走原厂 `.so` 主链、`AudioRemixSubscriber` 防崩 | [`userland/iris_vt_decoder.c`](userland/iris_vt_decoder.c) · [`userland/cam3ad/`](userland/cam3ad/) |
| 无线、音频、传感器 | Wi-Fi 7 QRTR 256 槽和 160 MHz 解析、BT `0xFE29 -> 0x2042` 扫描转译、AirPods 弹窗、感知马达、修被动「嘿 Siri」误切通话模式、计步器、NFC 待机桥、GNSS 息屏静默，另有默认关闭的 `awdl0` 和双卡 5G 候选 | [`userland/audio_plugin.c`](userland/audio_plugin.c) · [`patches/xnu-12377/added/`](patches/xnu-12377/added/) |
| USB、存储和防刷错 | Apple USB Mode 1/NCM/usbmuxd 对齐、`rw-ddi-mounter`、`en1` IPv6 链路本地、任意容量分区配置器（32 GiB / 114 GiB）、按 `/0:0:0:4` 动态找 LUN 4、100 GiB 守卫模拟和开源扫描脚本 | [`scripts/kernel/`](scripts/kernel/) · [`kernel/configure_unixnu_geometry.py`](kernel/configure_unixnu_geometry.py) · [`docs/community/STORAGE.md`](docs/community/STORAGE.md) |
| 功耗和温控 | `w16_power`（ADSP 退避、静默 `feeder()` 休眠、Wi-Fi beacon 静默加速）和 `w21_power`（触控稳频衰减、`<=60 Hz` QSH 重采样、息屏停扇），保持 `pmic_wr=0`、嘿 Siri 和 120 帧 | [`patches/xnu-12377/added/bsd/dev/hakios_dada_cpu.c`](patches/xnu-12377/added/bsd/dev/hakios_dada_cpu.c) |

## 当前可用情况

| 状态 | 模块 |
| --- | --- |
| 正常使用 | 启动和双系统切换、Adreno 830 Metal V2、120 Hz 显示/原彩/夜览/唤醒交接、红魔战控/游戏空间 v13/风扇/三区 RGB、全局侧滑返回、Iris H.264/HEVC/VP9/AV1 硬解和 M2Scaler、原厂库相机主链、Wi-Fi 7（4096-QAM/802.1X/SoftAP/160 MHz）、蓝牙扫描和 AirPods 弹窗、单卡 5G/VoLTE、音频和嘿 Siri、传感器/计步/GNSS/NFC 待机桥、电池健康/开发者模式/114 GiB 储存空间、提醒事项/屏幕时间/Spotlight、局域网 `airplayd` 探测 |
| 实验功能（默认关） | `awdl0` / AirDrop（`awdl=0` 已验无回归，`awdl=1` 未测）、双卡 5G SA / 动态 DDS（`modem_dsds=0`）、USB Mode 1 接 Mac Xcode（Mode 0 已通）、UFS 原生 32 槽 DMA（`ufs_native=0`）、电池用量 `PerfPowerServices`（当前停用待查） |
| 硬件不支持 | 屏下光学指纹（TrustZone 独占、无 SEP）、Face ID / Apple Pay / Secure Element / UWB / Thread / ANE、写 PMIC `0x1ee` 快充寄存器（始终 `pmic_wr=0`） |

## 离线测试和注意事项

Linux 下有 Python 3 和带 ASan/LSan/UBSan 的 Clang 或 GCC 就能跑核心逻辑测试，不需要手机或 SDK：

```sh
python3 -B scripts/kernel/test_redmagic_control_host.py
python3 -B scripts/kernel/test_gamespace_host.py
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

<details>
<summary>展开查看参考过的上游项目</summary>

<br/>

| 项目 / 作者 | 参考了什么 |
| --- | --- |
| **[GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)**（LINCC） | 主基线 `v76`（`2399474`）：裸机 XNU `12377`、DualBoot v10、四层 LBA 写锁、VoLTE、WCN7860 Wi-Fi 7、QCC2072 蓝牙、相机原厂库框架、Iris 基础和 HFSX FPFS。另见 [skyward-nx789j](https://github.com/GIT-LINCC/skyward-nx789j)。 |
| **[UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal)**（`breezeczz`、`filipnavara` 等） | GPU 基线 `9ab2d5a`（PR #71–#75），另摘取 PR #80/#81/#84/#87/#88 的通用修复。配套仓：[chashaochang/NativeMetal-Adreno830](https://github.com/chashaochang/NativeMetal-Adreno830)。 |
| **[Mesa Turnip / Freedreno](https://gitlab.freedesktop.org/mesa/mesa)** | Vulkan / IR3 基线 `85fda3b` 和寄存器定义，配合 [`metal2vulkan`](https://github.com/steelbrain/metal2vulkan)。 |
| **[Fcaing/hakios-pkr110-ios26](https://github.com/Fcaing/hakios-pkr110-ios26)** | AirPods 纯 BLE 弹窗和 RSSI、`nuh_layer_id` / `PREFIX_SEI 0xa5` 多层 HEVC 过滤、`AudioRemixSubscriber` 防重入、`f2fs_shrink.c`、`fast_aea_decrypt.py`、动态 GPT 和发布检查脚本。 |
| **[melvincarroz/ios-hyper](https://github.com/melvincarroz/ios-hyper)** | BT `0xFE29 -> 0x2042` 扫描转译、低电量通知联动、蓝牙冷启绑定、`RENAME_SECLUDE` 录屏兜底、DSPP PCC 夜览矩阵、`light_colour.h` 原彩显示、Choicy/ElleKit 排序、双卡 5G SA / 动态 DDS QMI、AWDL 集成。 |
| **[iola1999 / HakiOS 社区](https://github.com/iola1999/hackios-redmi-k90-annibale)**、`superboyyy`、`oosexgang` | `hackios-redmi-k90-annibale`、`hackios-xnu-kernel`、`hakios-arm64e-dada` 的 SM8750 驱动、Linux 交叉编译包装和蜂窝/Wi-Fi 参考。 |
| **[akshaynexus/OneiOS](https://github.com/akshaynexus/OneiOS)** & **[ios-on-switch-lmao](https://github.com/brunostjohn/ios-on-switch-lmao)** | `strength^0.65` 马达曲线、音高识别思路和可移植 AWDL 协议栈。 |
| **[UniXNU](https://github.com/UniXNU/UniXNU)** & **[Mu-Silicium](https://github.com/Project-Silicium/Mu-Silicium)** | XNU 移植工具链、SM8750 UEFI 构建框架和 `SiliciumPkg`。 |
| **Apple OSS（`xnu` / `hfs`）** | `xnu 12377.121.6` 和 `hfs 715.120.4` 基线源码（`APSL-2.0`）。 |
| **Linux（`ath12k` / `mhi`）和常用工具** | `libssc`/`libqmi`、**opa334**（`Choicy` / `ElleKit`）、**ProcursusTeam**（`ldid` / `Sileo`）、`apple-auth`、`Mbed TLS`、`DrWhax/unfairplay`（用户自备）。 |

许可原文和排除资产见 [`NOTICE.md`](NOTICE.md) 和 [v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6)。

</details>
