#!/system/bin/sh
set -e
# 1. Mark Slot A active via official Qualcomm IBootControl HAL (slot 0 = _a)
/system/bin/service call android.hardware.boot.IBootControl/default 9 i32 0 >/dev/null
# 2. Clamp boot_a retry count to 1 with full GPT CRC32 + Slot B SUCCESSFUL guard
/data/adb/nx_clamp_slot_a
# 3. Clean Android reboot -> boots directly into Slot A (iOS 26.6.2, zero menu!)
/system/bin/sync
/system/bin/svc power reboot
