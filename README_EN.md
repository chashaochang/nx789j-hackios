# iOS 26.6.2 on the RedMagic 10 Pro

[中文](README.md) · [AI guide in Chinese](AI_GUIDE.md) · [Safety](DISCLAIMER.md) · [Credits](NOTICE.md)

This research snapshot explores how iOS interacts with the RedMagic 10 Pro (NX789J). Follow a fan adjustment from the game controls to the hardware, or see how edge gestures work alongside an app’s own navigation.

**Can I install it?** No. This repository contains selected sources and offline tests. It lacks a complete system, firmware and a flashable image. The historical startup code can erase an existing volume. Do not use it for installation or recovery.

## Explore the source

- [Game controls](userland/redmagic_control/), [overlay](userland/display_align/), [fan](userland/cc_fan/) and [lighting](userland/cc_rgb/)
- [Edge gestures](userland/edgeback/), [drivers](patches/xnu-12377/added/) and [audio](userland/audio_plugin.c)
- [Camera interfaces](userland/cam3ad/) and [video decoding](userland/iris_vt_decoder.c). Camera sources are partial. Vendor libraries and calibration data are excluded.

Adreno 830 graphics changes live in a separate NativeMetal repository. [NativeMetal.lock](NativeMetal.lock) identifies the matching revision.

## Get involved

No phone is needed for offline tests. Ask your coding assistant to read [AI_GUIDE.md](AI_GUIDE.md), find the relevant files, run the smallest matching test and identify what still needs hardware verification.

When reporting a problem, include the model, capacity, revision, steps and observed behavior. Remove personal data and device identifiers. Review of [source provenance](SOURCES.json) and redistribution rights is pending.
