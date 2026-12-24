/*
 * rw_settings_devmode_core.h -- Pure C helper for Preferences Developer Mode
 * sysctlbyname("security.mac.amfi.developer_mode_{status,resolved}") interpose.
 */
#ifndef RW_SETTINGS_DEVMODE_CORE_H
#define RW_SETTINGS_DEVMODE_CORE_H

#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define RW_SETTINGS_DEVMODE_OFF_PATH "/private/var/hakios/.developer_mode_off"

static inline bool
rw_settings_handle_devmode_sysctl(const char *name,
                                  void *oldp,
                                  size_t *oldlenp,
                                  const void *newp,
                                  size_t newlen,
                                  bool devmode_enabled,
                                  int *out_errno)
{
	int64_t val = 0;

	if (name == NULL) {
		return false;
	}
	if (strcmp(name, "security.mac.amfi.developer_mode_status") == 0) {
		val = devmode_enabled ? 1 : 0;
	} else if (strcmp(name, "security.mac.amfi.developer_mode_resolved") == 0) {
		val = 1;
	} else {
		return false;
	}
	if (newp != NULL || newlen != 0u) {
		if (out_errno != NULL) {
			*out_errno = EPERM;
		}
		return true;
	}
	if (oldlenp == NULL) {
		if (out_errno != NULL) {
			*out_errno = EINVAL;
		}
		return true;
	}
	if (oldp == NULL) {
		*oldlenp = sizeof(int64_t);
		if (out_errno != NULL) {
			*out_errno = 0;
		}
		return true;
	}
	if (*oldlenp >= sizeof(int64_t)) {
		memcpy(oldp, &val, sizeof(val));
		*oldlenp = sizeof(int64_t);
		if (out_errno != NULL) {
			*out_errno = 0;
		}
		return true;
	}
	if (*oldlenp >= sizeof(int32_t)) {
		int32_t v32 = (int32_t)val;
		memcpy(oldp, &v32, sizeof(v32));
		*oldlenp = sizeof(int32_t);
		if (out_errno != NULL) {
			*out_errno = 0;
		}
		return true;
	}
	if (out_errno != NULL) {
		*out_errno = ENOMEM;
	}
	return true;
}

#endif /* RW_SETTINGS_DEVMODE_CORE_H */
