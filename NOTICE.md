# 致谢与许可声明（NOTICE）

本项目为面向 **努比亚红魔 10 Pro（`NX789J` / 高通 SM8750 / Adreno 830）** 的 iOS 26.6.2（`23G90` / XNU `12377.121.6`）移植研究与增强工程。

---

## 一、开源上游依赖与致谢

下表也列出开发阶段参考的项目和需另行取得的工具。实际收录范围见[来源清单](SOURCES.json)，适用许可见第三节。

衷心感谢以下开源项目与作者的卓越工作：

| 项目 / 作者 | 贡献与借鉴内容 | 许可协议 |
| :--- | :--- | :--- |
| **[GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)** | 红魔 10 Pro (`NX789J`) SM8750 XNU 移植、DualBoot v10、四层 LBA 写锁、相机/基带/传感器驱动基线 | 见仓内 [LICENSE](LICENSE) |
| **[UniXNU](https://github.com/UniXNU)**（`uefi-sheng` / `AdrenoMetal` / `NativeMetal`） | XNU 移植工具链、UEFI 引导与 Adreno 830 NativeMetal V2 运行时基础 | 见各上游仓库协议 |
| **[HakiOS / `iola1999`](https://github.com/iola1999/hackios-redmi-k90-annibale)** & **`superboyyy/hakios-arm64e-dada`** | SM8750 `annibale` / `dada` XNU 驱动架构、Linux 交叉编译工具链包装与蜂窝/Wi-Fi 适配参考 | 见各上游仓库协议 |
| **[Fcaing/hakios-pkr110-ios26](https://github.com/Fcaing/hakios-pkr110-ios26)** | 同平台 SM8750（一加 Ace 5 Pro）工程借鉴：`sharingd` 纯 BLE AirPods 弹窗与 RSSI 放宽思路、Iris 多层 HEVC-with-Alpha (`nuh_layer_id` / `PREFIX_SEI 0xa5`) 过滤、`AudioRemixSubscriber` 重入防护、`f2fs_shrink.c`（`BSD-2-Clause-Patent`）、`fast_aea_decrypt.py`、`nx789j_gpt_tool.py` 动态 GPT 规划与开源合规/FairPlay 自助工具包模板 | `BSD-2-Clause-Patent` / 见原仓协议 |
| **[melvincarroz/ios-hyper](https://github.com/melvincarroz/ios-hyper)** | SM8850（Xiaomi 17 Pro Max）工程借鉴：BT HCI `0xFE29 -> 0x2042` 扫描开关转译与 `0x2035`/`0x2036` 广播地址时序、`com.apple.system.lowpowermode` 低电量通知联动、控制中心蓝牙冷启绑定与 `RENAME_SECLUDE -> rename` 录屏入相册兜底、DSPP PCC `colour_core` 伽马矩阵换算与 SM8750 DPU 12.0 `kFBMethodSetMatrix=55`、Choicy/ElleKit 跨目录排序与 `IsTweakManager`、True Tone `light_colour.h` CIE XYZ/Kelvin、AWDL `awdl0` / `RedwoodAWDL.cpp`（源自 OneiOS / `ios-on-switch-lmao`）以及 Dual-SIM 5G SA / Dynamic DDS QMI 助手 | `BSD-2-Clause-Patent` / `BSD-2-Clause` / 见原仓协议 |
| **[akshaynexus/OneiOS](https://github.com/akshaynexus/OneiOS)** & **`brunostjohn/ios-on-switch-lmao`** | 感知马达曲线（`strength^0.65`）与单半波过零音高识别思路参考；AWDL 可移植协议引擎（`awdl_core.c`、`awdl_wire.c`、`awdl_tx.c`、`awdl_data.c`、`awdl_schedule.c`、`awdl_services.c`、`awdl_radio.c`、`awdl_apple80211.c`） | AWDL 按具体文件区分，见第三节 |
| **opa334 `Choicy` & `ElleKit`** | `rw_choicy_core.h`（`appSettings`/`daemonSettings`/`globalDeniedTweaks`/`CHOICY_*_OVERRIDE` 语义）与 `rw_tweak_order_core.h`（`strcmp` 合并排序与 `IsTweakManager` 延迟打开语义） | MIT |
| **[Project-Silicium/Mu-Silicium](https://github.com/Project-Silicium/Mu-Silicium)** | SM8750 UEFI 构建框架与 `SiliciumPkg` | BSD-2-Clause-Patent / MIT |
| **Mesa Turnip & `steelbrain/metal2vulkan`** | Adreno Vulkan 驱动与早期 AIR → SPIR-V 着色器兼容栈 | MIT |
| **[apple-auth](https://github.com/apple-auth/apple-auth) & [Mbed TLS](https://github.com/Mbed-TLS/mbedtls)** | 开源 Anisette 与 SAP/Mescal 加密协议支持 | MIT / Apache-2.0 |
| **[DrWhax/unfairplay](https://github.com/DrWhax/unfairplay)** | 用户个人本机 FairPlay enrollment 提取工具（须由用户自行从官方仓库获取编译） | 见上游仓库协议 |
| **[ProcursusTeam/ldid](https://github.com/ProcursusTeam/ldid)** | 跨平台 Mach-O 代码签名工具 | 见上游仓库协议 |
| **Apple OSS (`xnu` `12377.121.6`, `hfs` `715.120.4`)** | Darwin 内核与 HFSX 源码基线 | APSL-2.0 |

---

## 二、严禁随 Git 分发的专有 / 个人资产清单

在发布到 GitHub 前，必须使用 [scripts/release/audit_opensource_safety.py](scripts/release/audit_opensource_safety.py) 执行全量合规扫描。本仓库**不随附**以下内容：

1. **Apple 专有系统文件**：`*.ipsw`、`*.apfs`（如 `system-full-t119.apfs`）、`*.dmg`、`hkfont01.bin`、从 macOS/iOS 提取的 `CoreFP` / `fairplayd` 二进制。
2. **高通 / 努比亚 / 小米专有固件与闭源库**：`*.mbn`、`*.elf`、`cam3a.tar`（140 个红魔原厂相机/3A/OFE/IPE `.so` 库）、原厂 `uefi` DXE `.efi` 文件、私有设备树 blob。这些输入须自行合法取得，提取工具未收录。
3. **个人敏感信息与凭证**：FairPlay `*.cred`、`enrollment.snapshot`、`SC Info.sidb`、个人 ADB 序列号、Apple ID / DSID、`*.p12`、`*.mobileprovision`、SSH 私钥、含区服/账号信息的实机截图。

---

## 三、各部分适用的许可

[根许可 MPL-2.0](LICENSE) 沿用 [v76 的许可划分](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6)，适用于该上游按 MPL 发布的原创文件及其受覆盖的修改。第三方代码保留各自的许可和版权声明。研究用途说明不限制已有许可授予的权利。

| 涉及内容 | 许可和原始声明 |
| --- | --- |
| `kernel/usbcdc-w5-w10-sync.patch` | v76 的 [usbcdc](LICENSES/usbcdc.MIT) 和其引用的 [Asahi Linux m1n1](LICENSES/m1n1.MIT) 采用 MIT。其他标注 MIT 的 USB 源文件见 [MIT 条款](LICENSES/MIT)。 |
| `userland/mtlb-compat/`、`userland/switch-os/` | 来自 nx789j-hakios-plus 的 `a3a0576`，见[原仓 MIT 声明](LICENSES/nx789j-hakios-plus.MIT)。两份构建脚本调整了 SDK 路径和临时目录。 |
| `kernel/ath12k-w2-mcs-clamp.patch` | 核对的 `dp_rx.c`、`dp_htt.c`、`wifi7/dp_tx.c` 均标 [BSD-3-Clause-Clear](LICENSES/BSD-3-Clause-Clear)。其余外部驱动依赖须逐文件查看。 |
| `bsd/dev/awdl/`、`iokit/Kernel/RedwoodAWDL.cpp` | [ios-hyper 的声明](https://github.com/melvincarroz/ios-hyper/blob/f227861d9440b432859699166c50d3e42c196724/NOTICE.md) 追溯到 [OneiOS](https://github.com/akshaynexus/OneiOS/tree/8e4f942efdbedd21ca0b25b6224dae0656f706f8/drivers/net/awdl) 和 Bruno St John 的 Switch 移植。保留 [BSD-2-Clause-Patent 原始声明](LICENSES/other/BSD-2-Clause-Patent)。`awdl_watch.h` 明示 [BSD-2-Clause](LICENSES/BSD-2-Clause)。`awdl_link.h` 和 `awdl_send.h` 与 ios-hyper 同名文件相同，未单列 SPDX，按上游范围继续复核。 |
| `kernel/xnu-core-non-added-post-v76.patch` | Apple 覆盖部分适用 [APSL-2.0](LICENSES/APSL-2.0)。另见 [Apple、加州大学和 CMU 原始文件头](LICENSES/XNU-notices.txt)与[修改范围](LICENSES/XNU-changes.md)。 |

## 四、再分发范围仍在核对

上表记录已找到的上游依据。发布前还需核对新增贡献的授权、厂商数据表和驱动的实际复用范围，以及截图、游戏画面和图标的展示权。图片脱敏不授予使用权。具体风险见[使用边界](DISCLAIMER.md)。

开源组件的授权不涵盖 Apple 专有系统或厂商固件。[iOS 26 软件许可第 2(a) 节](https://www.apple.com/legal/sla/docs/iOS26_iPadOS26.pdf) 中的一般使用授权限 Apple 品牌设备。请遵守各项适用的许可条件。
