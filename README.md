# NX789J · 红魔 10 Pro 社区源码

[English](README_EN.md) · [来源与哈希](SOURCES.json) · [许可与致谢](NOTICE.md) · [风险说明](DISCLAIMER.md)

面向 SM8750 的 iOS 26.6.2 移植研究。这里收录可单独阅读或在 Linux 上测试的模块。当前为本地审查候选，逐文件再分发授权尚未确认。不要用本仓生成刷机包。

| 方向 | 从哪里开始 | 适用范围 |
| --- | --- | --- |
| 红魔控制台与游戏空间 | [控制台](userland/redmagic_control/) · [游戏空间](userland/display_align/) | 状态、控件和布局，不含 App 图标和美术资源 |
| 风扇、灯效和侧滑 | [风扇](userland/cc_fan/) · [RGB](userland/cc_rgb/) · [侧滑](userland/edgeback/) | 内核接口、用户态实现和宿主模拟 |
| 触控、背光、音频、网络、蓝牙、USB | [驱动源码](patches/xnu-12377/added/) · [历史差异重放](docs/community/KERNEL.md) | 选定文件和补丁，需要另备 v76 才能重放 |
| 影像与视频 | [3A 接口](userland/cam3ad/) · [Iris](userland/iris_vt_decoder.c) | 原厂算法库、标定表、测试照片及完整 ISP 依赖不随仓提供 |
| 加载器与存储 | [加载器源码](loader/) · [布局审查](docs/community/STORAGE.md) | 上游布局仅作对照，未收录固件生成的 identity.h 或可启动 init |
| Adreno 830 | [NativeMetal 固定版本](NativeMetal.lock) | 单独的源码补丁仓。用该仓的 git rev-parse HEAD 核对提交号 |

## 本次快照

设备源码基准为 7ab8276，测试与依赖锁定于 92b5132。新增 [w21 功耗测试](scripts/kernel/test_w21_power_host.py)、[w21b 音频](userland/audio_plugin.c)、[电池健康与功耗记录](userland/gap10/)和 [W20d 无线接口](patches/xnu-12377/added/build-ath12k/nw_awdl.c)。无线接口来自单独核对的源码，依赖外部 ath12k 工程，尚未验证跨设备传输。未收录现场启动脚本。

[历史重放](docs/community/KERNEL.md)对应旧版。定版的 288 份同路径文件中，255 份与独立编译树一致，33 份不同。[定版核验](scripts/release/audit_w21.py)覆盖其中 30 份，另 3 份列在[清单](scripts/release/w21-review.json)的 excluded 字段。六份 W21 功耗源码已经包含补丁，不要再次应用。语音测试仅运行不依赖原厂固件和完整 SDK 的第 1、2、4、5 组。

## 在 Linux 上运行

准备 Python 3.11、Clang 17 和 ASan、UBSan。风扇测试另需 GCC 及两套编译器的 TSan。所有命令从仓库根目录执行。

```sh
python3 -B scripts/check_host.py
python3 -B scripts/check_host.py --fan --v76 "$V76"
```

第二条需要把 V76 指向 [上游源码](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6) 的本地根目录。RGB 参考数据可通过 NX789J_RGB_REF_DIR 指向自备文件。缺少参考数据时，只有模拟部分能通过。宿主测试无法验收硬件和 App 界面。

## 离线实验和贡献

- main 保留历史故障复现。存储审查返回 BLOCKED 是预期结果，详见[风险说明](DISCLAIMER.md)。
- [experimental/](experimental/README.md) 收录 114 GiB 防误格式化模拟，仅供手动离线测试，不参与默认构建。挂载失败可能导致启动停滞，禁止直接部署。
- 提交问题请附版本、机型、存储容量、复现步骤和最小脱敏日志。提交补丁请说明来源、许可、测试条件和未覆盖场景。请勿附带固件、密钥、个人路径、设备标识或系统卷。

构建脚本供检查接口和依赖。完整 App 另需资源、SDK 和签名工具，显示适配的 MobileGestalt 辅助源码与性能控制、按键动画和圆角插件收在 [plugins](plugins/)。原厂组件须自行合法取得并留在仓外。

## 在 Linux 上编译用户态组件

使用 Python 3.11、file、UniXNU Linux 工具链（Clang 位于 `/opt/unixnu-linux/llvm/bin`，ld、nm 和 otool 位于 `/opt/unixnu-linux/CommandLineTools/usr/bin`）、`/usr/bin/ld64.lld`、自备的 iPhoneOS SDK 和可执行的 ldid。设置 NX789J_SDK 和 NX789J_LDID 为实际绝对路径。输出目录必须尚不存在。两条命令任选其一。

```sh
python3 -B scripts/build_selected.py out/components
python3 -B scripts/build_selected.py out/with-app --assets "$ARTWORK"
```

第一条构建传感器、设置、风扇、RGB、显示与侧滑六组组件。第二条额外生成控制台和游戏控制工具。构建器调用 ldid 实签，并用 otool 核对每个架构的签名记录和私有框架依赖，结果写入 build-check.json。风扇和 RGB 两个控制中心模块需要系统的 ControlCenterUIKit。构建脚本不安装任何文件到设备。

ARTWORK 指向自备的 RGBA PNG 目录，按下表直接放置 8 张图片。原图未分发，可使用自己有权使用的同规格素材。

| 文件名 | 宽 × 高（像素） |
| --- | --- |
| AppIcon60x60@2x.png 和 AppIcon60x60@3x.png | 120 × 120 和 180 × 180 |
| rmc_chassis_back@3x.png | 360 × 753 |
| rmc_turbine_rotor@3x.png | 360 × 360 |
| rmc_mode_balanced@3x.png、rmc_mode_diablo@3x.png、rmc_mode_gaming@3x.png、rmc_mode_perf@3x.png | 各 144 × 144 |
