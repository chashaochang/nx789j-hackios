#!/usr/bin/env python3
"""Generate SM8750 19.2 MHz EventTimingProfiles (Wave-79 from upstream GIT-LINCC 7bd278c).

Stock iPhone 16 Pro (V53, 24 MHz) V53.Touch.plist uses Period=0.004167375s (llround=80014
@ 19.2 MHz) and SendPeriod=0.008334750s (llround=160027 @ 19.2 MHz), where udiv(160027, 80014)=1
instead of 2. Combined with UseNextEventInformation=true and absent Apple SPI 0xff1c/0x20
NextEventInformation packets (lastScanTime=0), UIKitCore __UIUpdateHIDDigitizerReadyForModelTime
arms UCDriverTimerArm to ~2*uptime after synthetic touch cancel, stalling _UIUpdateCycle.
"""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import plistlib

NX789J_TIMEBASE_HZ = 19_200_000
EVENT_TIMING_TOUCH_PERIOD_S = 1.0 / 240.0
EVENT_TIMING_TOUCH_SEND_PERIOD_S = 1.0 / 120.0
EVENT_TIMING_TOUCH_CONFIDENCE_S = 1.0 / 480.0
EVENT_TIMING_TOUCH_LATENCY_S = 0.012451155134073558
EVENT_TIMING_TOUCH_DEADLINE_S = 0.00952640513407356


def build_nx789j_event_timing_profiles() -> tuple[bytes, bytes, dict]:
    """Build SM8750 19.2 MHz V53.Touch.plist and stock empty V53.Default.plist binary plists."""
    touch_doc = {
        "Profiles": {
            "Touch": {
                "Latency": EVENT_TIMING_TOUCH_LATENCY_S,
                "Period": EVENT_TIMING_TOUCH_PERIOD_S,
                "Ready": {
                    "ReceiveDeadline": EVENT_TIMING_TOUCH_DEADLINE_S,
                },
                "ReadyExpecting": {
                    "ReceiveDeadline": EVENT_TIMING_TOUCH_DEADLINE_S,
                    "UseNextEventInformation": False,
                },
                "SendPeriod": EVENT_TIMING_TOUCH_SEND_PERIOD_S,
                "TimestampConfidence": EVENT_TIMING_TOUCH_CONFIDENCE_S,
                "UseNextEventInformation": False,
            }
        }
    }
    touch_bytes = plistlib.dumps(touch_doc, fmt=plistlib.FMT_BINARY, sort_keys=True)
    default_bytes = plistlib.dumps({}, fmt=plistlib.FMT_BINARY, sort_keys=True)

    chk_touch = plistlib.loads(touch_bytes)
    t = chk_touch["Profiles"]["Touch"]
    assert t["UseNextEventInformation"] is False
    assert t["ReadyExpecting"]["UseNextEventInformation"] is False
    period_ticks = round(t["Period"] * NX789J_TIMEBASE_HZ)
    send_ticks = round(t["SendPeriod"] * NX789J_TIMEBASE_HZ)
    conf_ticks = round(t["TimestampConfidence"] * NX789J_TIMEBASE_HZ)
    assert period_ticks == 80_000, f"unexpected Period ticks @ 19.2 MHz: {period_ticks}"
    assert send_ticks == 160_000, f"unexpected SendPeriod ticks @ 19.2 MHz: {send_ticks}"
    assert conf_ticks == 40_000, f"unexpected TimestampConfidence ticks @ 19.2 MHz: {conf_ticks}"
    assert send_ticks % period_ticks == 0 and (send_ticks // period_ticks) == 2
    assert plistlib.loads(default_bytes) == {}

    report = {
        "period_ticks_19_2mhz": period_ticks,
        "send_period_ticks_19_2mhz": send_ticks,
        "confidence_ticks_19_2mhz": conf_ticks,
        "send_div_period": send_ticks // period_ticks,
        "use_next_event_information": t["UseNextEventInformation"],
        "ready_expecting_use_next_event_information": t["ReadyExpecting"]["UseNextEventInformation"],
        "touch_bytes": len(touch_bytes),
        "default_bytes": len(default_bytes),
        "touch_sha256": hashlib.sha256(touch_bytes).hexdigest().lower(),
        "default_sha256": hashlib.sha256(default_bytes).hexdigest().lower(),
    }
    return touch_bytes, default_bytes, report


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate Wave-79 19.2 MHz EventTimingProfiles.")
    parser.add_argument("--out-dir", type=Path, required=True, help="Output directory")
    args = parser.parse_args()

    args.out_dir.mkdir(parents=True, exist_ok=True)
    touch_bytes, default_bytes, rep = build_nx789j_event_timing_profiles()
    p_touch = args.out_dir / "V53.Touch.plist"
    p_default = args.out_dir / "V53.Default.plist"
    p_touch.write_bytes(touch_bytes)
    p_default.write_bytes(default_bytes)
    os.chmod(p_touch, 0o644)
    os.chmod(p_default, 0o644)
    print(
        f"EventTimingProfiles generated: V53.Touch.plist={rep['touch_bytes']}B "
        f"Period={rep['period_ticks_19_2mhz']} SendPeriod={rep['send_period_ticks_19_2mhz']} "
        f"div={rep['send_div_period']} UseNextEventInformation={rep['use_next_event_information']} "
        f"sha256={rep['touch_sha256'][:16]}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
