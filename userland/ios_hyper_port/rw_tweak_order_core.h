/*
 * SPDX-License-Identifier: BSD-2-Clause-Patent
 *
 * ElleKit-compatible merged cross-directory tweak ordering and IsTweakManager
 * deferred-opening logic for libredwood-tweaks.dylib (NX789J iOS 26.6.2).
 *
 * Adapted from melvincarroz/ios-hyper components/tweaks/tweak_order.h and
 * ElleKit's injector/injector.c (MIT).
 *
 * Rules:
 *   - Scan all configured tweak directories (skipping secondary directories
 *     that are symlinks when skip_symlink_secondary is true).
 *   - Require a sibling ".plist" next to each ".dylib" (matching ElleKit).
 *   - Deduplicate by ".dylib" filename (first directory wins) and sort the
 *     merged list in ascending bytewise strcmp() order (so leading spaces such
 *     as "   Choicy.dylib" sort before ASCII letters).
 *   - A tweak whose Filter plist sets IsTweakManager = true is held back and
 *     opened immediately before the first subsequent non-manager tweak that
 *     matches the process; if no non-manager tweak opens, no manager opens.
 */
#ifndef RW_TWEAK_ORDER_CORE_H
#define RW_TWEAK_ORDER_CORE_H

#include <dirent.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define RW_MAX_TWEAK_MANAGERS 20

typedef struct {
	char file[256];      /* "NAME.dylib" */
	unsigned dir_idx;    /* index into dirs[] where first found */
} rw_tweak_cand_t;

static inline int
rw_tweak_cand_cmp(const void *a, const void *b)
{
	return strcmp(((const rw_tweak_cand_t *)a)->file,
	              ((const rw_tweak_cand_t *)b)->file);
}

static inline bool
rw_tweak_is_valid_dylib_name(const char *name)
{
	size_t len;

	if (name == NULL) {
		return false;
	}
	len = strlen(name);
	if (len < 7 || len >= 256 || strcmp(name + len - 6, ".dylib") != 0) {
		return false;
	}
	if (name[0] == '.' || strchr(name, '/') != NULL || strstr(name, "..") != NULL) {
		return false;
	}
	return true;
}

static inline bool
rw_tweak_cand_pair_paths(
    const char *dir,
    const char *dylib_name,
    char *plist_out,
    size_t plist_cap,
    char *dylib_out,
    size_t dylib_cap)
{
	size_t nlen, stem_len;
	int pn, dn;

	if (dir == NULL || dir[0] != '/' || !rw_tweak_is_valid_dylib_name(dylib_name) ||
	    plist_out == NULL || dylib_out == NULL || plist_cap < 16 || dylib_cap < 16) {
		return false;
	}
	nlen = strlen(dylib_name);
	stem_len = nlen - 6;
	pn = snprintf(plist_out, plist_cap, "%s/%.*s.plist", dir, (int)stem_len, dylib_name);
	dn = snprintf(dylib_out, dylib_cap, "%s/%s", dir, dylib_name);
	if (pn <= 0 || (size_t)pn >= plist_cap || dn <= 0 || (size_t)dn >= dylib_cap) {
		plist_out[0] = '\0';
		dylib_out[0] = '\0';
		return false;
	}
	return true;
}

static inline rw_tweak_cand_t *
rw_tweak_collect_candidates(
    const char *const *dirs,
    unsigned ndirs,
    bool skip_symlink_secondary,
    int *out_count)
{
	rw_tweak_cand_t *list = NULL;
	int n = 0;
	int cap = 0;

	if (out_count != NULL) {
		*out_count = 0;
	}
	if (dirs == NULL || ndirs == 0) {
		return NULL;
	}

	for (unsigned d = 0; d < ndirs; d++) {
		struct stat st;
		struct dirent *entry;
		DIR *dir;

		if (dirs[d] == NULL || dirs[d][0] != '/') {
			continue;
		}
		if (skip_symlink_secondary && d > 0 &&
		    lstat(dirs[d], &st) == 0 && S_ISLNK(st.st_mode)) {
			continue;
		}
		dir = opendir(dirs[d]);
		if (dir == NULL) {
			continue;
		}
		while ((entry = readdir(dir)) != NULL) {
			char plist_path[1024];
			char dylib_path[1024];
			bool seen = false;
			size_t len;

			if (!rw_tweak_is_valid_dylib_name(entry->d_name)) {
				continue;
			}
			len = strlen(entry->d_name);
			for (int i = 0; i < n; i++) {
				if (strcmp(list[i].file, entry->d_name) == 0) {
					seen = true;
					break;
				}
			}
			if (seen) {
				continue;
			}
			if (!rw_tweak_cand_pair_paths(
			        dirs[d], entry->d_name,
			        plist_path, sizeof(plist_path),
			        dylib_path, sizeof(dylib_path))) {
				continue;
			}
			if (stat(plist_path, &st) != 0) {
				continue;
			}
			if (n == cap) {
				int new_cap = cap ? cap * 2 : 32;
				rw_tweak_cand_t *more = (rw_tweak_cand_t *)realloc(
				    list, sizeof(*list) * (size_t)new_cap);
				if (more == NULL) {
					break;
				}
				list = more;
				cap = new_cap;
			}
			memcpy(list[n].file, entry->d_name, len + 1);
			list[n].dir_idx = d;
			n++;
		}
		closedir(dir);
	}

	if (n > 1) {
		qsort(list, (size_t)n, sizeof(*list), rw_tweak_cand_cmp);
	}
	if (out_count != NULL) {
		*out_count = n;
	}
	return list;
}

static inline int
rw_tweak_open_sequence(
    const bool *wanted,
    const bool *is_manager,
    int n,
    int *out_order)
{
	int held[RW_MAX_TWEAK_MANAGERS];
	int nheld = 0;
	int nout = 0;

	if (wanted == NULL || is_manager == NULL || out_order == NULL || n <= 0) {
		return 0;
	}
	for (int i = 0; i < n; i++) {
		if (!wanted[i]) {
			continue;
		}
		if (is_manager[i]) {
			if (nheld < RW_MAX_TWEAK_MANAGERS) {
				held[nheld++] = i;
			}
			continue;
		}
		for (int k = 0; k < nheld; k++) {
			out_order[nout++] = held[k];
		}
		nheld = 0;
		out_order[nout++] = i;
	}
	return nout;
}

#endif /* RW_TWEAK_ORDER_CORE_H */
