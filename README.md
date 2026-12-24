# 红魔 10 Pro 上的 iOS 26.6.2

[English](README_EN.md) · [AI 协作指南](AI_GUIDE.md) · [使用风险](DISCLAIMER.md) · [来源与致谢](NOTICE.md)

这是一份面向红魔 10 Pro（NX789J）的社区移植研究源码。你可以从游戏空间里的一次风扇调速、屏幕边缘的一次返回手势入手，看看 iOS 界面怎样与这台手机的硬件配合。

**能直接装到手机上吗？** 目前不能。这里提供部分源码和离线测试，缺少完整系统、固件和可刷写镜像。历史启动代码有误格式化风险，请勿用它刷机或恢复数据。

## 从你感兴趣的功能开始

| 想了解什么 | 从哪里看 |
| --- | --- |
| 游戏时怎样调节性能、风扇和灯效 | [红魔控制台](userland/redmagic_control/) · [游戏空间](userland/display_align/) · [风扇](userland/cc_fan/) · [RGB](userland/cc_rgb/) |
| 侧滑返回怎样与应用内手势配合 | [侧滑返回](userland/edgeback/) |
| 屏幕、触控和声音怎样工作 | [硬件驱动](patches/xnu-12377/added/) · [音频](userland/audio_plugin.c) |
| 相机和视频移植到了哪一层 | [相机接口](userland/cam3ad/) · [视频解码](userland/iris_vt_decoder.c)。相机仅含部分代码，原厂算法和标定数据需另备。 |

Adreno 830 图形代码单独维护在 **NativeMetal** 仓库。[配套版本](NativeMetal.lock)记录了与本仓匹配的提交。

## 想参与？

阅读源码和运行离线测试都不需要连接手机。把这句话交给你的 AI 助手即可开始。

> 先读 [AI_GUIDE.md](AI_GUIDE.md)，找到我关心的功能，说明它涉及哪些文件，运行对应的离线测试，并告诉我还有哪些结论需要真机验证。

反馈问题时请写明机型、容量、版本、复现步骤和实际现象。请先删去日志里的设备标识和个人信息。当前仍在核对[逐文件来源](SOURCES.json)与再分发许可。
