#ifndef RW_REPLAY26_CORE_H
#define RW_REPLAY26_CORE_H

/*
 * Pure-C11 helpers for Screen Recording virtual display concurrency (max_count >= 2)
 * and HFSX / non-APFS Photos import RENAME_SECLUDE -> plain rename fallback.
 * Host-testable with zero Apple SDK dependencies.
 */
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define RW_REPLAY_MIN_WD_MAX_COUNT      2
#define RW_REPLAY_CAP_COREMEDIA         (1u << 0)
#define RW_REPLAY_CAP_SECLUDE_RENAME    (1u << 1)

static inline uint32_t
rw_replay_process_caps(const char *prog)
{
	if (prog == NULL || prog[0] == '\0') {
		return 0u;
	}
	const char *base = strrchr(prog, '/');
	const char *name = (base != NULL) ? (base + 1) : prog;
	uint32_t caps = 0u;

	if (strcmp(name, "backboardd") == 0 ||
	    strcmp(name, "replayd") == 0 ||
	    strcmp(name, "cameracaptured") == 0 ||
	    strcmp(name, "deferredmediad") == 0 ||
	    strcmp(name, "mediaserverd") == 0 ||
	    strcmp(name, "videocodecd") == 0) {
		caps |= RW_REPLAY_CAP_COREMEDIA;
	}
	if (strcmp(name, "assetsd") == 0 ||
	    strcmp(name, "replayd") == 0 ||
	    strcmp(name, "PhotoLibraryServices") == 0) {
		caps |= RW_REPLAY_CAP_SECLUDE_RENAME;
	}
	return caps;
}

static inline int32_t
rw_replay_effective_wd_max_count(bool has_num, int32_t cur_val, bool is_bool_false)
{
	if (!has_num || is_bool_false || cur_val < RW_REPLAY_MIN_WD_MAX_COUNT) {
		return RW_REPLAY_MIN_WD_MAX_COUNT;
	}
	return cur_val;
}

static inline bool
rw_replay_should_retry_plain_rename(
    int rc, int err_no, unsigned int flags, unsigned int seclude_bit, unsigned int *out_flags)
{
	if (rc == -1 && err_no == ENOTSUP && seclude_bit != 0u && (flags & seclude_bit) != 0u) {
		if (out_flags != NULL) {
			*out_flags = flags & ~seclude_bit;
		}
		return true;
	}
	return false;
}

#endif /* RW_REPLAY26_CORE_H */
