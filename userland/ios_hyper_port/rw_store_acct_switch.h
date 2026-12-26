#ifndef RW_STORE_ACCT_SWITCH_H
#define RW_STORE_ACCT_SWITCH_H

/*
 * Pure-C helper for multi-account (CN <-> foreign region) App Store switching.
 * Zero Apple SDK dependencies so it compiles cleanly under host ASan+UBSan.
 */
#include <stdbool.h>
#include <stdint.h>

static inline bool
rw_dd_should_reset_account_cache(uint64_t prev_dsid, uint64_t new_dsid)
{
	return prev_dsid != 0ULL && new_dsid != 0ULL && new_dsid != prev_dsid;
}

#endif /* RW_STORE_ACCT_SWITCH_H */
