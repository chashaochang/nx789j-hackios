# NX789J 开发与验证指南

[项目首页](README.md) · [风险说明](DISCLAIMER.md) · [文件来源](SOURCES.json) · [存储审查](docs/community/STORAGE.md)

供接手代码的 AI 助手和开发者使用。目标机型为红魔 10 Pro（NX789J，SM8750），系统版本为 iOS 26.6.2（23G90）。本仓是筛选后的源码快照，能在 Linux 上做离线检查和部分交叉编译。以下命令从本仓根目录运行。

## 1. 接手时先确认任务

1. 先运行下面的只读检查，记录提交和已有改动。保留用户未提交的文件。若拿到的是源码压缩包，跳过 Git 命令，记录来源和清单哈希。
2. 根据第 2 节选择最小测试，改前和改后各跑一次。每次只改一个可以独立验证的行为。若基线就失败，先记录第一条错误及工具版本。
3. 本指南只覆盖离线工作。不要从这里推导切槽、刷机、分区、挂载或自动修复命令。不要将本地 SDK、原厂库、固件、密钥、设备号和原始日志加入提交。

```sh
git status --short --branch
git rev-parse HEAD
cat NativeMetal.lock
python3 --version
python3 -B scripts/release/test_community_audit.py
```

最后一条只测试扫描器的识别能力。要检查文件内容，在未生成构建产物的干净副本中另跑 `python3 -B scripts/release/audit_opensource_safety.py --root . --strict-personal`。逐条检查警告。扫描通过不能证明再分发许可已获确认。保留 [LICENSE](LICENSE)、[NOTICE.md](NOTICE.md) 和文件头；根许可与说明中的许可表述仍需核对。

## 2. 按任务找实现与测试

表中最后一列是脚本路径，使用 `python3 -B 路径` 运行。面向设备的程序只读源码，不在宿主机直接执行。

| 问题 | 优先检查 | 最小离线测试 |
| --- | --- | --- |
| 性能档位、日常和游戏策略互相影响 | [策略](userland/redmagic_control/rw_control_core.h) 与 [命令入口](userland/redmagic_control/rw_gamectl.c) | [控制台](scripts/kernel/test_redmagic_control_host.py) |
| 游戏识别、浮层和布局 | [游戏配置](userland/redmagic_control/rw_gamespace_core.h) 与 [显示适配](userland/display_align/) | [游戏空间](scripts/kernel/test_gamespace_host.py) |
| 左右边缘返回、误触 | [系统端](userland/edgeback/RedwoodEdgeBack.m) 与 [应用端](userland/edgeback/RedwoodEdgeBackApp.m) | [侧滑](userland/edgeback/test_edgeback_host.py) |
| 风扇或灯效 | [风扇](userland/cc_fan/) 与 [灯效](userland/cc_rgb/) | [风扇](scripts/kernel/test_cc_fan_host.py) 或 [RGB](scripts/kernel/test_nx789j_rgb_host.py) |
| 旋转、距离传感器、背光 | [传感器桥接源码与构建器](scripts/userland/build_sensors_bridge_t114.py) | [传感器](scripts/kernel/test_sensors_host.py) |
| 录音采样率与切换 | [音频插件](userland/audio_plugin.c) | [多采样率](scripts/release/test_audio_multirate_host.py) |
| 功耗或图形卡顿 | [内核覆盖文件](patches/xnu-12377/added/) | [W21 功耗](scripts/kernel/test_w21_power_host.py) 或 [GPU 映射](scripts/kernel/test_gpu_anti_hitch_g8_host.py) |

例如排查游戏退出后档位错误，先跑控制台测试，再查游戏配置与退出逻辑。两项离线测试通过后，仍需在设备上比较进入游戏前、游戏中和退出后的实际档位。

相机目录只提供部分接口。缺少完整服务和原厂输入时，不要宣称已编译相机或验证画质。图形驱动另有独立仓，核对其 HEAD 与 [NativeMetal.lock](NativeMetal.lock)，再读该仓的 AI_GUIDE.md。

## 3. 扩大测试范围

推荐 Linux、Python 3.11、Git、Clang 17、GCC 12，安装对应的 ASan、UBSan 运行库。风扇并发测试另需 TSan。不要以 Python 优化模式运行依赖断言的测试。

```sh
python3 -B scripts/check_host.py
```

[测试入口](scripts/check_host.py)依次覆盖审查工具、控制台、游戏空间、RGB、输入、显示、功耗、侧滑、传感器和音频。语音只跑第 1、2、4、5 组。成功时最后输出 `Selected host tests passed. Installation remains BLOCKED.`。检查中间的 SKIP，尤其是缺少 XNU 对象目录时跳过的传感器编译。

如需检查内核改动，请把环境变量 `V76` 设为[上游 v76 指定提交](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6)的完整、未改动源码根目录。下面第一条运行扩展套件。仅排查 W21 时可单独运行第二条。

```sh
python3 -B scripts/check_host.py --fan --v76 "$V76"
python3 -B scripts/release/audit_w21.py --source-root "$V76"
```

设备源码基准为 `7ab8276`，测试与输入清单基准为 `92b5132`。这些是开发仓版本，独立快照无需包含其 Git 对象。[历史记录](docs/community/KERNEL.md)与本次核验分开解读。288 条同路径对照中 255 条相同，33 条有差异，脚本重放其中 30 条，另 3 条见[清单](scripts/release/w21-review.json)的 `excluded`。6 份功耗源码已含 W21 改动，脚本在临时目录反向再正向验证。不要重复打补丁。外部 ath12k 工程、完整内核链接及无线传输仍需单独验证。

## 4. 构建用户态组件

[构建入口](scripts/build_selected.py)需要 Python 3.11、file、UniXNU Linux 工具链、可执行的 ldid 和自备 iPhoneOS SDK。将 `NX789J_SDK` 和 `NX789J_LDID` 分别导出为 SDK 目录与签名程序的绝对路径。先核对工具和输入。

```sh
(
  set -eu
  test -d "${NX789J_SDK:?missing SDK}"
  test -x "${NX789J_LDID:?missing ldid}"
  command -v file
  test -x /opt/unixnu-linux/llvm/bin/clang
  test -x /usr/bin/ld64.lld
  for tool in ld nm otool lipo strip; do
    test -x "/opt/unixnu-linux/CommandLineTools/usr/bin/$tool"
  done
  command -v strings
)
```

选择一条命令。输出目录必须尚不存在，重试时换新目录。第一条构建传感器、设置、风扇、RGB、显示和侧滑。第二条再加入控制台和游戏工具，需要将 `ARTWORK` 指向包含以下 8 张自备 RGBA PNG 的目录。

```sh
python3 -B scripts/build_selected.py out/components
python3 -B scripts/build_selected.py out/with-app --assets "$ARTWORK"
```

| 文件名 | 像素尺寸 |
| --- | --- |
| AppIcon60x60@2x.png、AppIcon60x60@3x.png | 120 × 120、180 × 180 |
| rmc_chassis_back@3x.png | 360 × 753 |
| rmc_turbine_rotor@3x.png | 360 × 360 |
| rmc_mode_balanced@3x.png、rmc_mode_diablo@3x.png、rmc_mode_gaming@3x.png、rmc_mode_perf@3x.png | 各 144 × 144 |

核对输出目录内的 `build-check.json`。预期为 13 或 15 个 Mach-O 文件。RedwoodEdgeBackApp.dylib 有两个架构，完整构建共 16 条签名记录。构建器调用 ldid，随后核对签名命令、SHA-256 和动态依赖。只有风扇与 RGB 控制中心模块允许依赖 ControlCenterUIKit。签名记录无法证明设备会加载模块。

## 5. 常见失败与边界

| 现象 | 核查动作 |
| --- | --- |
| 链接器找不到 `-lasan` 或 `-lubsan` | 核对报错的编译器及对应运行库。Clang 可用时 GCC 仍可能缺库。补齐后重跑，保留检测选项。 |
| 设置或传感器找不到链接函数 | 保留 [build_store26_loh.py](scripts/userland/build_store26_loh.py)。两者复用其中的链接函数。优先走统一构建入口，避免单独运行时选到空的 codesign。 |
| 风扇暗屏时被判失败 | [旧现场校验器](userland/cc_fan/verify_cc_fan_live.py)仍要求 dark_pause 为假。先对照当前驱动和功耗策略。风扇宿主测试依赖该文件。 |
| RGB 缺参考数据或 gap10 缺清单 | 分别检查 `NX789J_RGB_REF_DIR` 和 `NX789J_GAP10_STAGE`。后者需要仓外生成的 manifest.json，默认套件不覆盖它。 |
| 存储模拟找不到 init.c | 确认 `V76` 指向上游源码。当前快照没有可启动的 init。 |

### 存储实验仅手动运行

```sh
python3 -B experimental/test_114g_guard.py --source-root "$V76"
python3 -B experimental/test_114g_guard.py --source-root "$V76" --cc gcc
```

[实验说明](experimental/README.md)针对 14 GiB 系统区与 100 GiB 数据区。上游 32 GiB 布局不能混用。两套编译器各有 40 个模拟场景。当前模拟把首尾块放在小型临时文件中，未覆盖真实介质、日志回放或断电恢复。历史启动路径存在误格式化风险，候选逻辑在拒绝挂载时可能停在启动阶段。

## 6. 交接时写清证据

列出提交号、涉及文件、最小复现步骤、实际命令、通过项、跳过项和第一条失败信息。构建产物记录哈希和依赖。涉及界面时单列真机画面与崩溃检查结果，未上机就注明未验证。不要把宿主测试通过写成整机可用。
