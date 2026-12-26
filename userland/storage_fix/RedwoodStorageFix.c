/*
 * RedwoodStorageFix.dylib v2 -- Preferences-only arm64e TweakInject plugin
 *
 * Fixes Settings -> General -> iPhone Storage:
 *   1. Eagerly loads SpaceAttribution & StorageData at Preferences launch.
 *   2. Hooks all SAAppSizer observation entry points (including
 *      startObservingURLs:withUpdateHandler: in 23G90 StorageSettingsUI.bundle).
 *   3. Traverses bundle, data container, AND deduplicated groupContainerURLs
 *      with deeper limits (depth=8, per-app=8000, total=64000) and a 30-second
 *      in-process cache so large apps report accurate sizes without lag.
 *   4. Gates all logging behind /private/var/hakios/.storage_fix_debug
 *      (zero /dev/console spam by default).
 *
 * Zero PrivateFrameworks static linkage.
 */
#include <Block.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "rw_storage_fix_core.h"

extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *pool);

#define RW_SA_SERVICE        "com.apple.spaceattributiond"
#define RW_MAX_APPS          240
#define RW_MAX_ENTRIES_APP   8000
#define RW_MAX_ENTRIES_TOTAL 64000
#define RW_MAX_DEPTH         8

struct rw_disk_stats {
	uint64_t total_bytes;
	uint64_t free_bytes;
	uint64_t used_bytes;
	uint64_t system_bytes;
	uint64_t var_used_bytes;
};

static IMP g_orig_sa_start_opts;
static IMP g_orig_sa_start_simple;
static IMP g_orig_sa_start_urls;
static IMP g_orig_sa_get_cap;
static IMP g_orig_sa_get_used;
static IMP g_orig_sa_vol_opts;
static IMP g_orig_sa_vol_simple;
static IMP g_orig_st_dev_size;
static IMP g_orig_st_space;

static pthread_mutex_t g_cache_lock = PTHREAD_MUTEX_INITIALIZER;
static id g_cached_results = nil;
static int64_t g_cached_time_sec = 0;

static int64_t
mono_sec(void)
{
	struct timespec ts;
	if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
		return 0;
	}
	return (int64_t)ts.tv_sec;
}

static bool
debug_enabled(void)
{
	static int cached = -1;
	if (cached < 0) {
		cached = (access(RW_STFIX_DEBUG_FLAG, F_OK) == 0) ? 1 : 0;
	}
	return cached != 0;
}

static void
say(const char *fmt, ...)
{
	if (!debug_enabled()) {
		return;
	}
	char line[512];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	if (n <= 0) {
		return;
	}
	if (n >= (int)sizeof(line)) {
		n = (int)sizeof(line) - 1;
	}
	int fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
	if (fd >= 0) {
		(void)write(fd, line, (size_t)n);
		close(fd);
	}
	int lfd = open("/tmp/redwood_storage_fix.log",
	    O_WRONLY | O_CREAT | O_APPEND | O_NOCTTY | O_NONBLOCK, 0666);
	if (lfd >= 0) {
		(void)write(lfd, line, (size_t)n);
		close(lfd);
	}
}

static bool
responds(id obj, SEL sel)
{
	if (obj == nil || sel == NULL) {
		return false;
	}
	return ((BOOL (*)(id, SEL, SEL))objc_msgSend)(obj, sel_registerName("respondsToSelector:"), sel) != NO;
}

static bool
nsstr_to_cstr(id obj, char *buf, size_t sz)
{
	if (obj == nil || buf == NULL || sz < 2) {
		return false;
	}
	if (!responds(obj, sel_registerName("UTF8String"))) {
		return false;
	}
	const char *s = ((const char *(*)(id, SEL))objc_msgSend)(obj, sel_registerName("UTF8String"));
	if (s == NULL || s[0] == '\0') {
		return false;
	}
	size_t len = strlen(s);
	if (len >= sz) {
		len = sz - 1;
	}
	memcpy(buf, s, len);
	buf[len] = '\0';
	return true;
}

typedef kern_return_t (*bootstrap_lookup_fn)(mach_port_t, const char *, mach_port_t *);

static bool
spaceattributiond_is_sinked(void)
{
	static int cached = -1;
	if (cached >= 0) {
		return cached != 0;
	}
	int fd = open("/redwood/LaunchDaemons/com.redwood.xpc-sink.plist", O_RDONLY | O_NONBLOCK);
	if (fd < 0) {
		cached = 0;
		return false;
	}
	char buf[32768];
	size_t off = 0;
	while (off < sizeof(buf) - 1) {
		ssize_t r = read(fd, buf + off, (sizeof(buf) - 1) - off);
		if (r <= 0) {
			break;
		}
		off += (size_t)r;
	}
	close(fd);
	buf[off] = '\0';
	cached = (strstr(buf, RW_SA_SERVICE) != NULL) ? 1 : 0;
	return cached != 0;
}

static bool
mach_service_up(const char *name)
{
	if (name != NULL && strcmp(name, RW_SA_SERVICE) == 0 && spaceattributiond_is_sinked()) {
		return false;
	}
	static bootstrap_lookup_fn fn = NULL;
	static int inited = 0;
	if (!inited) {
		fn = (bootstrap_lookup_fn)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
		inited = 1;
	}
	if (fn == NULL || name == NULL) {
		return false;
	}
	mach_port_t bp = MACH_PORT_NULL, sp = MACH_PORT_NULL;
	if (task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bp) != KERN_SUCCESS || bp == MACH_PORT_NULL) {
		return false;
	}
	bool ok = false;
	if (fn(bp, name, &sp) == KERN_SUCCESS && sp != MACH_PORT_NULL) {
		ok = true;
		mach_port_deallocate(mach_task_self(), sp);
	}
	mach_port_deallocate(mach_task_self(), bp);
	return ok;
}

static bool
query_disk_stats(struct rw_disk_stats *out)
{
	struct statfs sf_r, sf_v;
	uint64_t r_tot = 0, r_free = 0, v_tot = 0, v_free = 0;
	if (statfs("/", &sf_r) == 0 && sf_r.f_bsize > 0) {
		r_tot = (uint64_t)sf_r.f_blocks * (uint64_t)sf_r.f_bsize;
		r_free = (uint64_t)sf_r.f_bavail * (uint64_t)sf_r.f_bsize;
	}
	if (statfs("/private/var", &sf_v) == 0 && sf_v.f_bsize > 0) {
		v_tot = (uint64_t)sf_v.f_blocks * (uint64_t)sf_v.f_bsize;
		v_free = (uint64_t)sf_v.f_bavail * (uint64_t)sf_v.f_bsize;
	}
	if (r_free > r_tot) r_free = r_tot;
	if (v_free > v_tot) v_free = v_tot;
	uint64_t total = rw_stfix_sat_add_u64(r_tot, v_tot);
	uint64_t free_b = rw_stfix_sat_add_u64(r_free, v_free);
	if (free_b > total) free_b = total;
	out->total_bytes = total;
	out->free_bytes = free_b;
	out->used_bytes = total - free_b;
	out->system_bytes = r_tot - r_free;
	out->var_used_bytes = v_tot - v_free;
	return total > 0;
}

static uint64_t
dir_size_bounded(const char *path, int depth, int *app_budget, int *total_budget)
{
	if (!path || !path[0] || depth > RW_MAX_DEPTH || *app_budget <= 0 || *total_budget <= 0) {
		return 0;
	}
	struct stat st;
	if (lstat(path, &st) != 0) {
		return 0;
	}
	if (S_ISREG(st.st_mode)) {
		uint64_t blks = (uint64_t)st.st_blocks * 512ULL;
		return blks > 0 ? blks : (uint64_t)st.st_size;
	}
	if (!S_ISDIR(st.st_mode)) {
		return 0;
	}
	DIR *d = opendir(path);
	if (!d) {
		return 0;
	}
	uint64_t total = 0;
	struct dirent *de;
	char child[1024];
	while ((de = readdir(d)) != NULL && *app_budget > 0 && *total_budget > 0) {
		if (de->d_name[0] == '.' && (de->d_name[1] == '\0' || (de->d_name[1] == '.' && de->d_name[2] == '\0'))) {
			continue;
		}
		(*app_budget)--;
		(*total_budget)--;
		int n = snprintf(child, sizeof(child), "%s/%s", path, de->d_name);
		if (n <= 0 || n >= (int)sizeof(child)) {
			continue;
		}
		struct stat cst;
		if (lstat(child, &cst) != 0) {
			continue;
		}
		if (S_ISREG(cst.st_mode)) {
			uint64_t blks = (uint64_t)cst.st_blocks * 512ULL;
			total = rw_stfix_sat_add_u64(total, blks > 0 ? blks : (uint64_t)cst.st_size);
		} else if (S_ISDIR(cst.st_mode) && depth < RW_MAX_DEPTH) {
			total = rw_stfix_sat_add_u64(total, dir_size_bounded(child, depth + 1, app_budget, total_budget));
		}
	}
	closedir(d);
	return total;
}

static uint64_t
scan_app_groups(id proxy, struct rw_stfix_seen_groups *seen, int *app_budget, int *total_budget)
{
	uint64_t sum = 0;
	if (!responds(proxy, sel_registerName("groupContainerURLs"))) {
		return 0;
	}
	id dict = ((id (*)(id, SEL))objc_msgSend)(proxy, sel_registerName("groupContainerURLs"));
	if (dict == nil || !responds(dict, sel_registerName("allValues"))) {
		return 0;
	}
	id vals = ((id (*)(id, SEL))objc_msgSend)(dict, sel_registerName("allValues"));
	if (vals == nil || !responds(vals, sel_registerName("count"))) {
		return 0;
	}
	unsigned long cnt = ((unsigned long (*)(id, SEL))objc_msgSend)(vals, sel_registerName("count"));
	for (unsigned long i = 0; i < cnt && *app_budget > 0 && *total_budget > 0; i++) {
		id u = ((id (*)(id, SEL, unsigned long))objc_msgSend)(vals, sel_registerName("objectAtIndex:"), i);
		if (u == nil || !responds(u, sel_registerName("path"))) {
			continue;
		}
		char gpath[512];
		if (!nsstr_to_cstr(((id (*)(id, SEL))objc_msgSend)(u, sel_registerName("path")), gpath, sizeof(gpath))) {
			continue;
		}
		if (!rw_stfix_seen_add(seen, gpath)) {
			continue;
		}
		sum = rw_stfix_sat_add_u64(sum, dir_size_bounded(gpath, 0, app_budget, total_budget));
	}
	return sum;
}

static id
build_posix_results_cached(const char *tag)
{
	int64_t now = mono_sec();
	pthread_mutex_lock(&g_cache_lock);
	if (g_cached_results != nil && rw_stfix_cache_is_fresh(now, g_cached_time_sec, RW_STFIX_CACHE_TTL_SEC)) {
		id hit = ((id (*)(id, SEL))objc_msgSend)(g_cached_results, sel_registerName("retain"));
		pthread_mutex_unlock(&g_cache_lock);
		say("[RedwoodStorageFix] cache hit (%s)\n", tag);
		return hit;
	}
	pthread_mutex_unlock(&g_cache_lock);

	struct rw_disk_stats st;
	Class res_cls = objc_getClass("SAAppSizerResults");
	Class sz_cls = objc_getClass("SAAppSize");
	Class ws_cls = objc_getClass("LSApplicationWorkspace");
	if (res_cls == Nil || sz_cls == Nil || !query_disk_stats(&st)) {
		say("[RedwoodStorageFix] build_posix_results(%s) bail: res=%p sz=%p\n", tag, (void *)res_cls, (void *)sz_cls);
		return nil;
	}
	id res = ((id (*)(id, SEL))objc_msgSend)((id)res_cls, sel_registerName("alloc"));
	res = ((id (*)(id, SEL))objc_msgSend)(res, sel_registerName("init"));
	if (res == nil) {
		return nil;
	}
	((void (*)(id, SEL, uint64_t))objc_msgSend)(res, sel_registerName("setDiskCapacity:"), st.total_bytes);
	((void (*)(id, SEL, uint64_t))objc_msgSend)(res, sel_registerName("setDiskUsed:"), st.used_bytes);
	if (responds(res, sel_registerName("setRawDiskedUsed:"))) {
		((void (*)(id, SEL, uint64_t))objc_msgSend)(res, sel_registerName("setRawDiskedUsed:"), st.used_bytes);
	}
	if (responds(res, sel_registerName("setAPFSDiskUsed:"))) {
		((void (*)(id, SEL, uint64_t))objc_msgSend)(res, sel_registerName("setAPFSDiskUsed:"), st.used_bytes);
	}

	uint64_t apps_fixed = 0, apps_data = 0;
	int total_budget = RW_MAX_ENTRIES_TOTAL;
	int app_count = 0;
	struct rw_stfix_seen_groups *seen = (struct rw_stfix_seen_groups *)calloc(1, sizeof(*seen));
	if (seen != NULL) {
		rw_stfix_seen_reset(seen);
	}

	if (ws_cls != Nil) {
		id ws = ((id (*)(id, SEL))objc_msgSend)((id)ws_cls, sel_registerName("defaultWorkspace"));
		id apps = nil;
		if (ws != nil) {
			if (responds(ws, sel_registerName("allInstalledApplications"))) {
				apps = ((id (*)(id, SEL))objc_msgSend)(ws, sel_registerName("allInstalledApplications"));
			} else if (responds(ws, sel_registerName("allApplications"))) {
				apps = ((id (*)(id, SEL))objc_msgSend)(ws, sel_registerName("allApplications"));
			}
		}
		if (apps != nil && responds(apps, sel_registerName("count"))) {
			unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(apps, sel_registerName("count"));
			for (unsigned long i = 0; i < n && app_count < RW_MAX_APPS && total_budget > 0; i++) {
				id proxy = ((id (*)(id, SEL, unsigned long))objc_msgSend)(apps, sel_registerName("objectAtIndex:"), i);
				if (proxy == nil) continue;
				id bid = nil;
				if (responds(proxy, sel_registerName("bundleIdentifier"))) {
					bid = ((id (*)(id, SEL))objc_msgSend)(proxy, sel_registerName("bundleIdentifier"));
				} else if (responds(proxy, sel_registerName("applicationIdentifier"))) {
					bid = ((id (*)(id, SEL))objc_msgSend)(proxy, sel_registerName("applicationIdentifier"));
				}
				char bid_c[192], b_path[512], d_path[512];
				if (bid == nil || !nsstr_to_cstr(bid, bid_c, sizeof(bid_c)) || strchr(bid_c, ',') != NULL) {
					continue;
				}
				b_path[0] = '\0';
				d_path[0] = '\0';
				if (responds(proxy, sel_registerName("bundleURL"))) {
					id u = ((id (*)(id, SEL))objc_msgSend)(proxy, sel_registerName("bundleURL"));
					if (u != nil && responds(u, sel_registerName("path"))) {
						(void)nsstr_to_cstr(((id (*)(id, SEL))objc_msgSend)(u, sel_registerName("path")), b_path, sizeof(b_path));
					}
				}
				if (responds(proxy, sel_registerName("dataContainerURL"))) {
					id u = ((id (*)(id, SEL))objc_msgSend)(proxy, sel_registerName("dataContainerURL"));
					if (u != nil && responds(u, sel_registerName("path"))) {
						(void)nsstr_to_cstr(((id (*)(id, SEL))objc_msgSend)(u, sel_registerName("path")), d_path, sizeof(d_path));
					}
				}
				int app_budget = RW_MAX_ENTRIES_APP;
				uint64_t fixed_sz = b_path[0] ? dir_size_bounded(b_path, 0, &app_budget, &total_budget) : 0;
				uint64_t data_sz = d_path[0] ? dir_size_bounded(d_path, 0, &app_budget, &total_budget) : 0;
				if (seen != NULL) {
					data_sz = rw_stfix_sat_add_u64(data_sz, scan_app_groups(proxy, seen, &app_budget, &total_budget));
				}
				if (fixed_sz == 0 && data_sz == 0) continue;
				id app_sz = ((id (*)(id, SEL, uint64_t, uint64_t))objc_msgSend)(
				    (id)sz_cls, sel_registerName("sizeWithFixedSize:dataSize:"), fixed_sz, data_sz);
				if (app_sz != nil) {
					((void (*)(id, SEL, uint64_t))objc_msgSend)(
					    app_sz, sel_registerName("setPhysicalSize:"), rw_stfix_sat_add_u64(fixed_sz, data_sz));
					((void (*)(id, SEL, id, id))objc_msgSend)(
					    res, sel_registerName("updateBundleIDs:withAppSize:"), bid, app_sz);
					apps_fixed = rw_stfix_sat_add_u64(apps_fixed, fixed_sz);
					apps_data = rw_stfix_sat_add_u64(apps_data, data_sz);
					app_count++;
				}
			}
		}
	}
	free(seen);

	uint64_t apps_total = rw_stfix_sat_add_u64(apps_fixed, apps_data);
	uint64_t rem = st.used_bytes > apps_total ? (st.used_bytes - apps_total) : 0;
	uint64_t ios_fixed = st.system_bytes > apps_fixed ? (st.system_bytes - apps_fixed) : 0;
	if (ios_fixed > rem) ios_fixed = rem;
	uint64_t sys_data = rem - ios_fixed;

	if (responds(res, sel_registerName("systemApp"))) {
		id s = ((id (*)(id, SEL))objc_msgSend)(res, sel_registerName("systemApp"));
		if (s != nil) {
			((void (*)(id, SEL, uint64_t))objc_msgSend)(s, sel_registerName("setFixedSize:"), ios_fixed);
			((void (*)(id, SEL, uint64_t))objc_msgSend)(s, sel_registerName("setPhysicalSize:"), ios_fixed);
		}
	}
	if (responds(res, sel_registerName("systemDataApp"))) {
		id s = ((id (*)(id, SEL))objc_msgSend)(res, sel_registerName("systemDataApp"));
		if (s != nil) {
			((void (*)(id, SEL, uint64_t))objc_msgSend)(s, sel_registerName("setDataSize:"), sys_data);
			((void (*)(id, SEL, uint64_t))objc_msgSend)(s, sel_registerName("setPhysicalSize:"), sys_data);
		}
	}

	((void (*)(id, SEL))objc_msgSend)(res, sel_registerName("populateAppsData"));
	((void (*)(id, SEL))objc_msgSend)(res, sel_registerName("updateTimestamp"));
	((void (*)(id, SEL, long))objc_msgSend)(res, sel_registerName("setStatus:"), 0L);

	pthread_mutex_lock(&g_cache_lock);
	if (g_cached_results != nil) {
		((void (*)(id, SEL))objc_msgSend)(g_cached_results, sel_registerName("release"));
	}
	g_cached_results = ((id (*)(id, SEL))objc_msgSend)(res, sel_registerName("retain"));
	g_cached_time_sec = mono_sec();
	pthread_mutex_unlock(&g_cache_lock);

	say("[RedwoodStorageFix] v2 POSIX SAAppSizer(%s): apps=%d cap=%llu used=%llu ios=%llu sysdata=%llu\n",
	    tag, app_count,
	    (unsigned long long)st.total_bytes, (unsigned long long)st.used_bytes,
	    (unsigned long long)ios_fixed, (unsigned long long)sys_data);
	return res;
}

static void
dispatch_posix(id update_handler, const char *tag)
{
	if (update_handler == nil) {
		return;
	}
	const void *copied = Block_copy((const void *)update_handler);
	if (copied == NULL) {
		return;
	}
	dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
		void *pool = objc_autoreleasePoolPush();
		id results = build_posix_results_cached(tag);
		BOOL (^cb)(id, id) = (BOOL (^)(id, id))copied;
		if (results != nil) {
			(void)cb(results, nil);
			((void (*)(id, SEL))objc_msgSend)(results, sel_registerName("release"));
		} else {
			(void)cb(nil, nil);
		}
		Block_release(copied);
		objc_autoreleasePoolPop(pool);
	});
}

static void
hook_sa_start_opts(id self, SEL _cmd, uint64_t opts, id handler)
{
	if (mach_service_up(RW_SA_SERVICE) && g_orig_sa_start_opts) {
		((void (*)(id, SEL, uint64_t, id))g_orig_sa_start_opts)(self, _cmd, opts, handler);
		return;
	}
	dispatch_posix(handler, "opts");
}

static void
hook_sa_start_simple(id self, SEL _cmd, id handler)
{
	if (mach_service_up(RW_SA_SERVICE) && g_orig_sa_start_simple) {
		((void (*)(id, SEL, id))g_orig_sa_start_simple)(self, _cmd, handler);
		return;
	}
	dispatch_posix(handler, "simple");
}

static void
hook_sa_start_urls(id self, SEL _cmd, id urls, id handler)
{
	if (mach_service_up(RW_SA_SERVICE) && g_orig_sa_start_urls) {
		((void (*)(id, SEL, id, id))g_orig_sa_start_urls)(self, _cmd, urls, handler);
		return;
	}
	dispatch_posix(handler, "urls");
}

static uint64_t
hook_sa_get_cap(id self, SEL _cmd)
{
	uint64_t orig = g_orig_sa_get_cap ? ((uint64_t (*)(id, SEL))g_orig_sa_get_cap)(self, _cmd) : 0;
	struct rw_disk_stats st;
	if (query_disk_stats(&st) && (orig == 0 || orig < st.var_used_bytes)) {
		return st.total_bytes;
	}
	return orig;
}

static uint64_t
hook_sa_get_used(id self, SEL _cmd)
{
	uint64_t orig = g_orig_sa_get_used ? ((uint64_t (*)(id, SEL))g_orig_sa_get_used)(self, _cmd) : 0;
	struct rw_disk_stats st;
	if (query_disk_stats(&st) && (orig == 0 || orig > st.total_bytes)) {
		return st.used_bytes;
	}
	return orig;
}

static void
deliver_vol(id url, id completion)
{
	struct rw_disk_stats st;
	Class cls = objc_getClass("SAVolumeSizeInfo");
	if (completion == nil || cls == Nil || !query_disk_stats(&st)) return;
	id info = ((id (*)(id, SEL))objc_msgSend)(((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("alloc")), sel_registerName("init"));
	if (info != nil) {
		id mp = (id)CFSTR("/private/var");
		if (url != nil && responds(url, sel_registerName("path"))) {
			id p = ((id (*)(id, SEL))objc_msgSend)(url, sel_registerName("path"));
			if (p != nil) mp = p;
		}
		((void (*)(id, SEL, uint64_t))objc_msgSend)(info, sel_registerName("setCapacity:"), st.total_bytes);
		((void (*)(id, SEL, uint64_t))objc_msgSend)(info, sel_registerName("setUsed:"), st.used_bytes);
		((void (*)(id, SEL, uint64_t))objc_msgSend)(info, sel_registerName("setRawUsed:"), st.used_bytes);
		((void (*)(id, SEL, uint64_t))objc_msgSend)(info, sel_registerName("setPurgeableSize:"), 0ULL);
		((void (*)(id, SEL, id))objc_msgSend)(info, sel_registerName("setMountedOn:"), mp);
		((void (^)(id, id))completion)(info, nil);
		((void (*)(id, SEL))objc_msgSend)(info, sel_registerName("release"));
	}
}

static void
hook_sa_vol_opts(id self, SEL _cmd, id url, uint64_t opts, id comp)
{
	if (mach_service_up(RW_SA_SERVICE) && g_orig_sa_vol_opts) {
		((void (*)(id, SEL, id, uint64_t, id))g_orig_sa_vol_opts)(self, _cmd, url, opts, comp);
		return;
	}
	deliver_vol(url, comp);
}

static void
hook_sa_vol_simple(id self, SEL _cmd, id url, id comp)
{
	if (mach_service_up(RW_SA_SERVICE) && g_orig_sa_vol_simple) {
		((void (*)(id, SEL, id, id))g_orig_sa_vol_simple)(self, _cmd, url, comp);
		return;
	}
	deliver_vol(url, comp);
}

static int64_t
hook_st_dev_size(id self, SEL _cmd)
{
	int64_t orig = g_orig_st_dev_size ? ((int64_t (*)(id, SEL))g_orig_st_dev_size)(self, _cmd) : 0;
	struct rw_disk_stats st;
	if (query_disk_stats(&st) && (orig <= 0 || (uint64_t)orig < st.free_bytes)) {
		return (int64_t)st.total_bytes;
	}
	return orig;
}

static id
hook_st_space(id self, SEL _cmd)
{
	id orig = g_orig_st_space ? ((id (*)(id, SEL))g_orig_st_space)(self, _cmd) : nil;
	struct rw_disk_stats st;
	if (!query_disk_stats(&st)) return orig;
	bool bad = (orig == nil);
	if (!bad && responds(orig, sel_registerName("totalBytes")) && responds(orig, sel_registerName("usedBytes"))) {
		int64_t t = ((int64_t (*)(id, SEL))objc_msgSend)(orig, sel_registerName("totalBytes"));
		int64_t u = ((int64_t (*)(id, SEL))objc_msgSend)(orig, sel_registerName("usedBytes"));
		if (t <= 0 || u <= 0 || (uint64_t)t < st.var_used_bytes) bad = true;
	}
	if (!bad) return orig;
	Class cls = objc_getClass("STStorageSpace");
	if (cls == Nil) return orig;
	id sp = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("alloc"));
	sp = ((id (*)(id, SEL, int64_t, int64_t, int64_t))objc_msgSend)(
	    sp, sel_registerName("initWithTotal:free:purgeable:"),
	    (int64_t)st.total_bytes, (int64_t)st.free_bytes, 0LL);
	if (sp != nil) {
		static int logged_st = 0;
		if (!logged_st) {
			logged_st = 1;
			say("[RedwoodStorageFix] STStorageDiskMonitor fallback total=%llu free=%llu used=%llu\n",
			    (unsigned long long)st.total_bytes,
			    (unsigned long long)st.free_bytes,
			    (unsigned long long)st.used_bytes);
		}
		((id (*)(id, SEL))objc_msgSend)(sp, sel_registerName("autorelease"));
		return sp;
	}
	return orig;
}

static int
hook_inst(Class cls, const char *sel_name, IMP repl, IMP *out_orig)
{
	Method m = class_getInstanceMethod(cls, sel_registerName(sel_name));
	if (!m) return 0;
	IMP prev = method_setImplementation(m, repl);
	if (out_orig) *out_orig = prev;
	return 1;
}

static int
hook_cls(Class cls, const char *sel_name, IMP repl, IMP *out_orig)
{
	Class meta = object_getClass((id)cls);
	if (!meta) return 0;
	Method m = class_getInstanceMethod(meta, sel_registerName(sel_name));
	if (!m) return 0;
	IMP prev = method_setImplementation(m, repl);
	if (out_orig) *out_orig = prev;
	return 1;
}

__attribute__((constructor))
static void
redwood_storage_fix_init(void)
{
	const char *proc = getprogname();
	if (!proc || strcmp(proc, "Preferences") != 0) {
		return;
	}
	void *h_sa = dlopen("/System/Library/PrivateFrameworks/SpaceAttribution.framework/SpaceAttribution", RTLD_NOW);
	void *h_sd = dlopen("/System/Library/PrivateFrameworks/StorageData.framework/StorageData", RTLD_NOW);

	int n_sa = 0, n_sup = 0, n_vol = 0, n_st = 0;
	Class cls;

	cls = objc_getClass("SAAppSizer");
	if (cls != Nil) {
		n_sa += hook_inst(cls, "startObservingWithScanOptions:updateHandler:", (IMP)hook_sa_start_opts, &g_orig_sa_start_opts);
		n_sa += hook_inst(cls, "startObservingWithUpdateHandler:", (IMP)hook_sa_start_simple, &g_orig_sa_start_simple);
		n_sa += hook_inst(cls, "startObservingURLs:withUpdateHandler:", (IMP)hook_sa_start_urls, &g_orig_sa_start_urls);
	}

	cls = objc_getClass("SASupport");
	if (cls != Nil) {
		n_sup += hook_cls(cls, "getDiskCapacity", (IMP)hook_sa_get_cap, &g_orig_sa_get_cap);
		n_sup += hook_cls(cls, "getDiskUsed", (IMP)hook_sa_get_used, &g_orig_sa_get_used);
	}

	cls = objc_getClass("SAVolumeSizer");
	if (cls != Nil) {
		n_vol += hook_cls(cls, "computeSizeOfVolumeAtURL:options:completionHandler:", (IMP)hook_sa_vol_opts, &g_orig_sa_vol_opts);
		n_vol += hook_cls(cls, "computeSizeOfVolumeAtURL:completionHandler:", (IMP)hook_sa_vol_simple, &g_orig_sa_vol_simple);
	}

	cls = objc_getClass("STStorageDiskMonitor");
	if (cls != Nil) {
		n_st += hook_inst(cls, "deviceSize", (IMP)hook_st_dev_size, &g_orig_st_dev_size);
		n_st += hook_inst(cls, "storageSpace", (IMP)hook_st_space, &g_orig_st_space);
	}

	say("[RedwoodStorageFix] v2 init in Preferences: sinked=%d sa_h=%d sd_h=%d hooks(sa=%d sup=%d vol=%d st=%d)\n",
	    spaceattributiond_is_sinked() ? 1 : 0, h_sa != NULL, h_sd != NULL, n_sa, n_sup, n_vol, n_st);
}
