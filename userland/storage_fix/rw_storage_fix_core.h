/*
 * rw_storage_fix_core.h -- Pure C helpers for RedwoodStorageFix v2.
 *
 * Shared verbatim between RedwoodStorageFix.dylib and host ASan+UBSan tests.
 */
#ifndef RW_STORAGE_FIX_CORE_H
#define RW_STORAGE_FIX_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define RW_STFIX_DEBUG_FLAG "/private/var/hakios/.storage_fix_debug"
#define RW_STFIX_CACHE_TTL_SEC 30
#define RW_STFIX_MAX_GROUPS 512

static inline uint64_t
rw_stfix_sat_add_u64(uint64_t a, uint64_t b)
{
	return (UINT64_MAX - a < b) ? UINT64_MAX : (a + b);
}

static inline uint64_t
rw_stfix_fnv1a(const char *s)
{
	uint64_t h = 0xcbf29ce484222325ULL;
	if (s == NULL) {
		return h;
	}
	for (const unsigned char *p = (const unsigned char *)s; *p != '\0'; p++) {
		h ^= (uint64_t)(*p);
		h *= 0x100000001b3ULL;
	}
	return h;
}

struct rw_stfix_seen_groups {
	uint64_t hashes[RW_STFIX_MAX_GROUPS];
	size_t count;
};

static inline void
rw_stfix_seen_reset(struct rw_stfix_seen_groups *s)
{
	if (s != NULL) {
		s->count = 0;
	}
}

/*
 * Returns true if path should be scanned (first time seen), false if NULL/empty,
 * already accounted for by an earlier app, or capacity reached.
 */
static inline bool
rw_stfix_seen_add(struct rw_stfix_seen_groups *s, const char *path)
{
	if (s == NULL || path == NULL || path[0] == '\0') {
		return false;
	}
	uint64_t h = rw_stfix_fnv1a(path);
	for (size_t i = 0; i < s->count; i++) {
		if (s->hashes[i] == h) {
			return false;
		}
	}
	if (s->count >= RW_STFIX_MAX_GROUPS) {
		return false;
	}
	s->hashes[s->count++] = h;
	return true;
}

static inline bool
rw_stfix_cache_is_fresh(int64_t now_sec, int64_t built_sec, int64_t ttl_sec)
{
	if (built_sec <= 0 || ttl_sec <= 0 || now_sec < built_sec) {
		return false;
	}
	return (now_sec - built_sec) < ttl_sec;
}

#endif /* RW_STORAGE_FIX_CORE_H */
