/*
 * SPDX-License-Identifier: BSD-2-Clause-Patent
 *
 * Choicy preference evaluation for libredwood-tweaks.dylib (NX789J iOS 26.6.2).
 *
 * Adapted from melvincarroz/ios-hyper components/tweaks/choicy.h and opa334's
 * Choicy Tweak.c (MIT). Evaluates appSettings / daemonSettings,
 * globalDeniedTweaks, overwriteGlobalTweakConfiguration, allowDenyMode (1/2),
 * tweakInjectionDisabled, _ChoicyInjectionEnabledFromSpringBoard, and
 * CHOICY_*_OVERRIDE environment variables before dlopen().
 */
#ifndef RW_CHOICY_CORE_H
#define RW_CHOICY_CORE_H

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define RW_CHOICY_DYLIB_NAME "   Choicy"
#define RW_CHOICY_PREFS_PATH_1 "/var/jb/var/mobile/Library/Preferences/com.opa334.choicyprefs.plist"
#define RW_CHOICY_PREFS_PATH_2 "/private/var/mobile/Library/Preferences/com.opa334.choicyprefs.plist"

enum {
	RW_CHOICY_BINARY = 0,
	RW_CHOICY_APP = 1,
	RW_CHOICY_PLUGIN = 2,
};

typedef struct {
	bool set;
	int n;
	char **v;
} rw_choicy_list_t;

typedef struct {
	int type;
	char bundle[256];
	char exe[256];
	bool disabled;
	rw_choicy_list_t allowed;
	rw_choicy_list_t denied;
	rw_choicy_list_t global_denied;
} rw_choicy_ctx_t;

static inline bool
rw_choicy_list_has(const rw_choicy_list_t *list, const char *name)
{
	if (list == NULL || !list->set || name == NULL) {
		return false;
	}
	for (int i = 0; i < list->n; i++) {
		if (list->v[i] != NULL && strcmp(list->v[i], name) == 0) {
			return true;
		}
	}
	return false;
}

static inline void
rw_choicy_list_add(rw_choicy_list_t *list, const char *name)
{
	char **more;
	char *copy;
	size_t len;

	if (list == NULL || name == NULL) {
		return;
	}
	list->set = true;
	len = strlen(name);
	copy = (char *)malloc(len + 1);
	if (copy == NULL) {
		return;
	}
	memcpy(copy, name, len + 1);
	more = (char **)realloc(list->v, sizeof(char *) * (size_t)(list->n + 1));
	if (more == NULL) {
		free(copy);
		return;
	}
	list->v = more;
	list->v[list->n++] = copy;
}

static inline void
rw_choicy_list_free(rw_choicy_list_t *list)
{
	if (list == NULL) {
		return;
	}
	for (int i = 0; i < list->n; i++) {
		free(list->v[i]);
	}
	free(list->v);
	memset(list, 0, sizeof(*list));
}

static inline void
rw_choicy_free(rw_choicy_ctx_t *c)
{
	if (c == NULL) {
		return;
	}
	rw_choicy_list_free(&c->allowed);
	rw_choicy_list_free(&c->denied);
	rw_choicy_list_free(&c->global_denied);
	memset(c, 0, sizeof(*c));
}

static inline void
rw_choicy_list_from_colon_env(rw_choicy_list_t *list, const char *value)
{
	char *copy, *word, *rest = NULL;
	size_t len;

	if (list == NULL || value == NULL) {
		return;
	}
	list->set = true;
	if (value[0] == '\0') {
		return;
	}
	len = strlen(value);
	copy = (char *)malloc(len + 1);
	if (copy == NULL) {
		return;
	}
	memcpy(copy, value, len + 1);
	for (word = strtok_r(copy, ":", &rest); word != NULL; word = strtok_r(NULL, ":", &rest)) {
		rw_choicy_list_add(list, word);
	}
	free(copy);
}

static inline int
rw_choicy_process_type(const char *exe_path)
{
	const char *slash;
	size_t dir;

	if (exe_path == NULL) {
		return RW_CHOICY_BINARY;
	}
	slash = strrchr(exe_path, '/');
	dir = slash != NULL ? (size_t)(slash - exe_path) : 0;
	if (dir >= 6 && strncmp(slash - 6, ".appex", 6) == 0) {
		return RW_CHOICY_PLUGIN;
	}
	if (dir >= 4 && strncmp(slash - 4, ".app", 4) == 0) {
		return RW_CHOICY_APP;
	}
	return RW_CHOICY_BINARY;
}

static inline void
rw_choicy_init_identity(rw_choicy_ctx_t *c, const char *exe_path, const char *bundle_id)
{
	const char *slash;

	memset(c, 0, sizeof(*c));
	if (exe_path == NULL) {
		return;
	}
	c->type = rw_choicy_process_type(exe_path);
	slash = strrchr(exe_path, '/');
	snprintf(c->exe, sizeof(c->exe), "%s", slash != NULL ? slash + 1 : exe_path);
	if ((c->type == RW_CHOICY_APP || c->type == RW_CHOICY_PLUGIN) && bundle_id != NULL) {
		snprintf(c->bundle, sizeof(c->bundle), "%s", bundle_id);
	}
}

static inline bool
rw_choicy_allows(
    const rw_choicy_ctx_t *c,
    const char *dylib_stem,
    bool is_tweak,
    const char **why_out)
{
	const char *why = NULL;

	if (why_out != NULL) {
		*why_out = NULL;
	}
	if (c == NULL || dylib_stem == NULL) {
		return false;
	}
	if (strcmp(dylib_stem, RW_CHOICY_DYLIB_NAME) == 0 || !is_tweak) {
		return true;
	}
	if (c->type == RW_CHOICY_APP && c->bundle[0] != '\0') {
		if (strcmp(c->bundle, "com.apple.Preferences") == 0 &&
		    (strcmp(dylib_stem, "PreferenceLoader") == 0 ||
		     strcmp(dylib_stem, "preferred") == 0)) {
			return true;
		}
		if (strcmp(c->bundle, "com.apple.springboard") == 0 &&
		    strcmp(dylib_stem, "ChoicySB") == 0) {
			return true;
		}
	}
	if (c->disabled) {
		why = "tweak injection disabled";
	} else if (rw_choicy_list_has(&c->global_denied, dylib_stem)) {
		why = "denied globally";
	} else if (c->allowed.set && !rw_choicy_list_has(&c->allowed, dylib_stem)) {
		why = "not on the allow list";
	} else if (c->denied.set && rw_choicy_list_has(&c->denied, dylib_stem)) {
		why = "on the deny list";
	}
	if (why_out != NULL) {
		*why_out = why;
	}
	return why == NULL;
}

#if defined(__APPLE__) && !defined(RW_CHOICY_NO_CF)
#include <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <unistd.h>

static inline void
rw_choicy_list_from_cf(rw_choicy_list_t *list, CFTypeRef array)
{
	if (list == NULL || array == NULL || CFGetTypeID(array) != CFArrayGetTypeID()) {
		return;
	}
	list->set = true;
	for (CFIndex i = 0, n = CFArrayGetCount((CFArrayRef)array); i < n; i++) {
		CFTypeRef item = CFArrayGetValueAtIndex((CFArrayRef)array, i);
		char text[256];

		if (item != NULL && CFGetTypeID(item) == CFStringGetTypeID() &&
		    CFStringGetCString((CFStringRef)item, text, sizeof(text), kCFStringEncodingUTF8)) {
			rw_choicy_list_add(list, text);
		}
	}
}

static inline CFTypeRef
rw_choicy_cf_get(CFTypeRef dict, const char *key)
{
	CFStringRef name;
	CFTypeRef value;

	if (dict == NULL || key == NULL || CFGetTypeID(dict) != CFDictionaryGetTypeID()) {
		return NULL;
	}
	name = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
	if (name == NULL) {
		return NULL;
	}
	value = CFDictionaryGetValue((CFDictionaryRef)dict, name);
	CFRelease(name);
	return value;
}

static inline CFTypeRef
rw_choicy_cf_get_dict(CFTypeRef dict, const char *key)
{
	CFTypeRef value = rw_choicy_cf_get(dict, key);
	return (value != NULL && CFGetTypeID(value) == CFDictionaryGetTypeID()) ? value : NULL;
}

static inline bool
rw_choicy_cf_bool(CFTypeRef dict, const char *key)
{
	CFTypeRef value = rw_choicy_cf_get(dict, key);
	long long number = 0;

	if (value == NULL) {
		return false;
	}
	if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
		return CFBooleanGetValue((CFBooleanRef)value) != 0;
	}
	return CFGetTypeID(value) == CFNumberGetTypeID() &&
	       CFNumberGetValue((CFNumberRef)value, kCFNumberLongLongType, &number) &&
	       number != 0;
}

static inline void
rw_choicy_load_cf(
    rw_choicy_ctx_t *c,
    const char *exe_path,
    const char *bundle_id,
    CFTypeRef prefs)
{
	CFTypeRef process = NULL;
	const char *overwrite;

	rw_choicy_init_identity(c, exe_path, bundle_id);
	rw_choicy_list_from_colon_env(&c->denied, getenv("CHOICY_DENIED_TWEAKS_OVERRIDE"));
	rw_choicy_list_from_colon_env(&c->allowed, getenv("CHOICY_ALLOWED_TWEAKS_OVERRIDE"));
	if (prefs == NULL || CFGetTypeID(prefs) != CFDictionaryGetTypeID()) {
		return;
	}
	if (c->bundle[0] != '\0') {
		process = rw_choicy_cf_get_dict(rw_choicy_cf_get_dict(prefs, "appSettings"), c->bundle);
	} else {
		process = rw_choicy_cf_get_dict(rw_choicy_cf_get_dict(prefs, "daemonSettings"), c->exe);
	}
	overwrite = getenv("CHOICY_OVERWRITE_GLOBAL_TWEAK_CONFIGURATION_OVERRIDE");
	if (!(overwrite != NULL
	        ? strcmp(overwrite, "1") == 0
	        : (process != NULL && rw_choicy_cf_bool(process, "overwriteGlobalTweakConfiguration")))) {
		rw_choicy_list_from_cf(&c->global_denied, rw_choicy_cf_get(prefs, "globalDeniedTweaks"));
	}
	if (c->denied.set || c->allowed.set || process == NULL) {
		return;
	}
	c->disabled = (getenv("_ChoicyInjectionEnabledFromSpringBoard") == NULL) &&
	    rw_choicy_cf_bool(process, "tweakInjectionDisabled");
	if (rw_choicy_cf_bool(process, "customTweakConfigurationEnabled")) {
		CFTypeRef mode_value = rw_choicy_cf_get(process, "allowDenyMode");
		long long mode = 1;

		if (mode_value != NULL && CFGetTypeID(mode_value) == CFNumberGetTypeID()) {
			CFNumberGetValue((CFNumberRef)mode_value, kCFNumberLongLongType, &mode);
		}
		if (mode == 2) {
			rw_choicy_list_from_cf(&c->denied, rw_choicy_cf_get(process, "deniedTweaks"));
		} else if (mode == 1) {
			rw_choicy_list_from_cf(&c->allowed, rw_choicy_cf_get(process, "allowedTweaks"));
		}
	}
}

static inline CFDictionaryRef
rw_choicy_read_prefs_plist(void)
{
	static const char *const kPaths[2] = {
		RW_CHOICY_PREFS_PATH_1,
		RW_CHOICY_PREFS_PATH_2,
	};
	for (unsigned i = 0; i < 2u; i++) {
		int fd = open(kPaths[i], O_RDONLY);
		uint8_t buf[65536];
		ssize_t n;
		CFDataRef data;
		CFPropertyListRef plist;

		if (fd < 0) {
			continue;
		}
		n = read(fd, buf, sizeof(buf));
		close(fd);
		if (n <= 0) {
			continue;
		}
		data = CFDataCreate(NULL, buf, (CFIndex)n);
		if (data == NULL) {
			continue;
		}
		plist = CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL);
		CFRelease(data);
		if (plist != NULL && CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
			return (CFDictionaryRef)plist;
		}
		if (plist != NULL) {
			CFRelease(plist);
		}
	}
	return NULL;
}
#endif /* __APPLE__ && !RW_CHOICY_NO_CF */

#endif /* RW_CHOICY_CORE_H */
