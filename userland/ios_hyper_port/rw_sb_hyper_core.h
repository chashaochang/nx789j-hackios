#ifndef RW_SB_HYPER_CORE_H
#define RW_SB_HYPER_CORE_H

/*
 * Pure-C11 decision logic for RedwoodSBHyper (SpringBoard):
 *   1. Native iOS Low Power Mode notification -> rw-gamectl lowpower 0|1 bridge.
 *   2. Event-driven Control Center Bluetooth cold-boot state synchronization.
 * Zero Apple SDK dependencies so it compiles cleanly under host ASan+UBSan.
 */
#include <stdbool.h>
#include <stdint.h>

#define RW_SBBT_STATE_ON        3
#define RW_SBBT_START_WINDOW_S  600ULL

typedef enum {
	RW_SBBT_DONE = 0,
	RW_SBBT_WAIT = 1,
	RW_SBBT_REATTACH = 2,
	RW_SBBT_CLEAR_DENYLIST = 3,
	RW_SBBT_REFRESH_STATE = 4,
} rw_sbbt_action_t;

static inline bool
rw_sb_lp_should_apply(int prev_told, uint64_t notify_state, int *out_on)
{
	int on = (notify_state != 0ULL) ? 1 : 0;
	if (out_on != 0) {
		*out_on = on;
	}
	return on != prev_told;
}

static inline rw_sbbt_action_t
rw_sb_bt_decide_action(
    bool available,
    int bt_state,
    int power_state,
    bool denylist_on,
    bool ended_denylist_once,
    uint64_t uptime_sec,
    int unavail_streak,
    int attempt,
    int max_attempts)
{
	if (attempt >= max_attempts) {
		return RW_SBBT_DONE;
	}
	if (!available) {
		if (unavail_streak > 0 && (unavail_streak % 3) == 0) {
			return RW_SBBT_REATTACH;
		}
		return RW_SBBT_WAIT;
	}
	if (bt_state == RW_SBBT_STATE_ON) {
		return RW_SBBT_DONE;
	}
	if (power_state == 0) {
		return (attempt >= 2) ? RW_SBBT_DONE : RW_SBBT_WAIT;
	}
	if (power_state != 1) {
		return RW_SBBT_WAIT;
	}
	if (denylist_on) {
		if (!ended_denylist_once && uptime_sec <= RW_SBBT_START_WINDOW_S) {
			return RW_SBBT_CLEAR_DENYLIST;
		}
		return RW_SBBT_DONE;
	}
	return RW_SBBT_REFRESH_STATE;
}

#endif /* RW_SB_HYPER_CORE_H */
