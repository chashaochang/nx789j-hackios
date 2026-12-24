# 为什么直接对比 added/ 会多出差异

从 [GIT-LINCC v76](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6) 或本分支复现时，先区分原始源码、构建期间应用的补丁、开发机额外修改。直接复制编译树可能丢掉本分支改动，也可能导致重复应用补丁。

按 `e9d1b61` 的文件清单，288 个 `added/` 文件中，245 个与独立编译树同路径文件一致，21 个未找到对应路径，22 个内容不同。扣除[单独核对的 3 份 UFS 文件](STORAGE.md)，还剩 19 个。下表记录的是这次对照的源码，无法由此确认某个正在运行的内核包含哪些目标文件。

| 结果 | 文件 | 复现结论 |
| --- | --- | --- |
| MATCH · 2 | redwood_input.h、MiniAppleARMBacklight.cpp | 先保留本分支的触控时间戳声明和背光状态接口，再分别应用 periph-t111-hooks 和 sensors-hook-t111 对应片段 |
| MATCH · 2 | GenericARMPE.cpp、MiniDrivers.h | hid-resource-t117 中的启动调用和声明可以解释全部差异 |
| MATCH · 1 | hakios_nx789j_modem.c | v76 已调用 redwood_gps_init。额外差异来自历史 SIM 热插拔补丁，涉及拔卡后重新准备和状态请求间隔 |
| MATCH · 1 | hakios_nx789j_touch.c | 整文件匹配，含固件识别、任务表选择、触控帧校验、诊断输出和计时 |
| MATCH · 3 | redwood_usb_data.c、RedwoodBT.cpp、qcom_usb_debug.h | W5 接入 USBMux，W10 补充 NCM 声明。RedwoodBT.cpp 只增加 USBMux 源文件引用 |
| MATCH · 7 | hakios_dada_wlan.c、redwood_apple80211.c、RedwoodWLAN.cpp、redwood_net.c/.h、redwood_sta.c/.h | 分阶段复现无线共存、企业网络、热点接口，逐次检查中间文件 |
| MATCH · 2 | redwood_bt.c、redwood_usb_drd.c | W1 的 2.4 GHz 共存限制与 USB 软重连 |
| MATCH · 1 | MiniAppleCredentialManagerCore.h | W2 的凭证管理接口变化 |

## 本地复测

在 Linux 上准备 Python 3.11、Git、Clang/Clang++ 17 和 ASan、UBSan 运行库。完整开发仓可直接执行下列命令。在独立审查样本中，给前两条命令追加 `--source-root "$V76"`，其中 `V76` 为本机上游 v76 源码根目录。脚本读取上表的 19 个源码文件和 3 份上游补丁，在临时目录中操作，不改写任一源码目录。

```sh
python3 -B scripts/release/audit_kernel_overlays.py
python3 -B scripts/release/test_kernel_overlays.py
python3 -B scripts/kernel/test_hid_host.py
```

- 第一条预期显示 `19 full matches, 2 companion files`。返回 0 只表示选定范围与历史记录一致。返回 2 时先核对路径、版本、换行和 Git 错误。不要跳过哈希检查。
- 第二条运行 8 项测试，包含两版各 13 个计时场景及[模拟 SPI 测试](../../scripts/kernel/test_nx789j_touch_host.c)。源码、补丁、中间状态、清单、触控整文件哈希或报告不一致时应拒绝通过。
- 第三条独立检查 HID 接线和主机端解析，覆盖键盘、消费控制键、鼠标、手柄等。无需上游目录。通过后仍需单独验证真机配对、输入和断连。

## 触控的 6 毫秒是怎么来的

下表固定基础轮询为 2 毫秒、亮屏、当前手指已抬起、边沿锁存开启且有上次触控记录。数值来自函数返回值，单位为毫秒，括号内是允许的调度余量。

| 距上次触控 | v76 | 历史定制版 |
| --- | --- | --- |
| 2 秒 | 2（0） | 2（0） |
| 5 秒 | 6（0） | 2（0） |
| 超过 5 秒、未超过 15 秒 | 6（0） | 4（0） |
| 超过 15 秒、未超过 30 秒 | 12（2） | 4（0） |
| 超过 30 秒 | 20（4） | 6（0） |

**6 毫秒不是硬上限。** 历史函数在最后一行取基础轮询间隔与 6 毫秒中的较大值。把测试输入改成 9 毫秒时，返回 9 毫秒。更短的休眠间隔可能带来更多唤醒，真实功耗、首触延迟和漏触率仍需同条件实测。

## 触控协议模拟覆盖了什么

测试通过驱动的 `HOST_TOUCH_TEST` 入口编译，所有 SPI 读写均在内存中完成。两版各跑 5 组手势与重试测试、7 个帧头场景和 8 个固件与任务表场景。测试只检查历史行为，不代表硬件允许写表。

- **触控帧**。v76 要求标记为 `02 07` 且长度为 1990。历史版在帧头校验和正确时接受 1172 至 1990 字节，最短长度由 20 字节偏移加 16 × 36 个双字节采样点得出。更改标记的样本也被接受。模拟始终提供完整的 1990 字节缓冲区，没有验证短传输。
- **任务表**。历史版对 `07.00.02.25` 先核对预读值，读失败或表项不符时跳过写入，回读不一致时不会标记切换成功。未知版本样本也跳过写入。**对 `a0.ff.02.1f`，预读失败仍尝试写入**。这个分支需单独审查。模拟 IC 信息未配置命令端口，不验证控制器命令或真实触控效果。

## 维护者如何核对来源

[审查差异](../../scripts/release/kernel-review.patch)从 v76 出发，包含两个仓内文件改动，以及历史 `modem_hotplug_uim_prov.patch` 和下列触控与 USB 变换。已去掉原始宿主路径并按 v76 重新定位。这份零上下文差异仅供脚本在校验输入后按文件重放，不能直接套到编译树。脚本会识别已包含仓内改动的两份源码，避免重复应用。重放后再次校验整文件哈希，触控另核对三个计时函数所在片段。

- 触控按 `fix_touch_68c13bf0.sh`、`fix_touch_native_07000225.sh`、`build_touch_fix.sh` 的顺序提取文本变换。第二步与计时修改前备份一致（SHA-256 前缀 `dff280a7c928abd6`），最后与编译树整文件一致。
- USB 以三份与 v76 一致的 W5 前备份为起点。按 `patch_xnu_w5.py` 加入头文件、初始化、源码引用及声明，所得调试头与 W10 前备份一致（`098397b1d2c482c5`）。按 `build_114g_v76_w10_apple_usb.sh` 增加两个 NCM 声明。以上脚本仅列作来源，复测无需执行。样本提供 `RedwoodUSBMux.cpp`，仍缺完整 USB 构建环境，不能由此判断枚举、配对或通信是否正常。

### W1 至 W4 来源与复验范围

[清单](../../scripts/release/kernel-review.json)记录四份差异及每阶段输出的 SHA-256。10 个新增审查对象的最早备份均与 v76 一致。按文件依次重放，跨阶段的同名文件只计一次。

| 阶段 | 文件数 | 核对依据 |
| --- | ---: | --- |
| [W1](../../scripts/release/kernel-w1.patch) | 3 | 无线驱动从 W1 前备份对到 802.1X 前备份，蓝牙和 DRD 对到编译树。蓝牙注释注明参考 QcaBluetooth PR #7，需核对许可 |
| [W2](../../scripts/release/kernel-w2.patch) | 1 | 凭证管理头文件从 W2 前备份对到编译树。只包含源码差异，不含设备凭证 |
| [W3](../../scripts/release/kernel-w3.patch) | 5 | 在临时目录复跑历史 patch_xnu_8021x.py。三个后续有修改的文件与 W4 前备份一致，其余两个与编译树一致 |
| [W4](../../scripts/release/kernel-w4.patch) | 5 | 在临时目录复跑历史 patch_xnu_w4.py，五个输出与编译树一致 |

W1、W2 根据前后快照还原，无法由此证明中间所有编辑的来源。复测只使用样本中的差异文件。配套的 [redwood_ap.h](../../scripts/release/kernel-inputs/bsd/sys/redwood_ap.h) 和 [RedwoodUSBMux.cpp](../../scripts/release/kernel-inputs/iokit/Kernel/RedwoodUSBMux.cpp) 分别与历史热点和 USB 项目副本、独立编译树一致，未计入上述 19 项。后者包含基于 23G90 服务行为的接口实现。完整仓的 USBMux 头还包含 W19 的事件打开限制，不能用仓外旧头替换。

持有独立编译树的维护者可用 `compare_build_sources.py --rev e9d1b61` 生成对照报告，再给第一条命令追加 `--comparison 报告路径`。这一步逐项核对 19 个文件的路径和两端哈希。未提供报告时，脚本不会读取独立编译树。清单未覆盖其他 XNU 路径、额外新增文件、补丁注册、编译缓存或实际链接结果。
