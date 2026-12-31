#!/usr/bin/env python3
"""Host verification suite for Wave-79 SM8750 19.2 MHz EventTimingProfiles alignment."""
from __future__ import annotations

import math
from pathlib import Path
import plistlib
import sys

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts/userland"))

from gen_event_timing_profiles_w79 import (  # noqa: E402
    NX789J_TIMEBASE_HZ,
    build_nx789j_event_timing_profiles,
)

STOCK_V53_TOUCH = {
    "Latency": 0.012451155134073558,
    "Period": 0.004167374999999999,
    "Ready": {"ReceiveDeadline": 0.00952640513407356},
    "ReadyExpecting": {
        "ReceiveDeadline": 0.00952640513407356,
        "UseNextEventInformation": True,
    },
    "SendPeriod": 0.008334749999999998,
    "TimestampConfidence": 0.0020836875,
    "UseNextEventInformation": True,
}
CAPTURED_MODEL_TIME = 49_956_960_000
CAPTURED_EXPLODED_TIMER = 99_913_040_357


def llround_half_away(x: float) -> int:
    return int(math.floor(x + 0.5)) if x >= 0 else int(math.ceil(x - 0.5))


def uikit_digitizer_ready_for_model_time(
    touch_cfg: dict,
    model_time: int,
    *,
    timebase_hz: int,
    last_scan_time: int = 0,
    expecting: bool = True,
) -> int:
    sub_cfg = touch_cfg["ReadyExpecting"] if expecting else touch_cfg["Ready"]
    latency_ticks = llround_half_away(touch_cfg["Latency"] * timebase_hz)
    deadline_ticks = llround_half_away(sub_cfg["ReceiveDeadline"] * timebase_hz)
    if not bool(sub_cfg.get("UseNextEventInformation", False)):
        return model_time + deadline_ticks - latency_ticks
    period_ticks = llround_half_away(touch_cfg["Period"] * timebase_hz)
    send_ticks = llround_half_away(touch_cfg["SendPeriod"] * timebase_hz)
    conf_ticks = llround_half_away(touch_cfg["TimestampConfidence"] * timebase_hz)
    ratio = send_ticks // period_ticks
    cutoff = model_time - (latency_ticks + conf_ticks)
    if last_scan_time >= cutoff:
        return last_scan_time + deadline_ticks
    n_periods = ((cutoff - last_scan_time) + period_ticks - 1) // period_ticks
    n_batches = (n_periods + ratio - 1) // ratio
    return last_scan_time + n_batches * send_ticks + deadline_ticks


def main() -> int:
    # Reproduce stock 19.2 MHz bug
    stock_period = llround_half_away(STOCK_V53_TOUCH["Period"] * NX789J_TIMEBASE_HZ)
    stock_send = llround_half_away(STOCK_V53_TOUCH["SendPeriod"] * NX789J_TIMEBASE_HZ)
    assert stock_period == 80_014 and stock_send == 160_027
    assert stock_send // stock_period == 1
    exploded = uikit_digitizer_ready_for_model_time(
        STOCK_V53_TOUCH, CAPTURED_MODEL_TIME, timebase_hz=NX789J_TIMEBASE_HZ, last_scan_time=0
    )
    assert abs(exploded - CAPTURED_EXPLODED_TIMER) < 200_000, f"got {exploded}"

    # Verify patched binary plists
    touch_bytes, default_bytes, rep = build_nx789j_event_timing_profiles()
    assert plistlib.loads(default_bytes) == {}
    t = plistlib.loads(touch_bytes)["Profiles"]["Touch"]
    assert t["UseNextEventInformation"] is False
    assert t["ReadyExpecting"]["UseNextEventInformation"] is False
    assert rep["period_ticks_19_2mhz"] == 80_000
    assert rep["send_period_ticks_19_2mhz"] == 160_000
    assert rep["confidence_ticks_19_2mhz"] == 40_000
    assert rep["send_div_period"] == 2

    # Verify 24 MHz exactness too
    assert llround_half_away(t["Period"] * 24_000_000) == 100_000
    assert llround_half_away(t["SendPeriod"] * 24_000_000) == 200_000

    # Verify bounded readyTime across uptimes
    for uptime_s in (1, 60, 2611, 86400):
        mt = uptime_s * NX789J_TIMEBASE_HZ
        rt = uikit_digitizer_ready_for_model_time(t, mt, timebase_hz=NX789J_TIMEBASE_HZ, last_scan_time=0)
        delta_ms = (rt - mt) * 1000.0 / NX789J_TIMEBASE_HZ
        assert -10.0 <= delta_ms <= 0.0, f"uptime={uptime_s}s delta_ms={delta_ms}"

    print("[PASS] Wave-79 SM8750 19.2 MHz EventTimingProfiles verified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
