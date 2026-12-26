#ifndef RW_SHARING_CORE_H
#define RW_SHARING_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define RW_SHARING_RSSI_MIN (-95)
#define RW_SHARING_RSSI_MAX (-25)
#define RW_SHARING_DEF_PAIR_RSSI (-54)
#define RW_SHARING_DEF_STATUS_RSSI (-54)
#define RW_SHARING_DEF_EXIT_RSSI (-68)

typedef struct {
    bool enable;
    int64_t pair_rssi;
    int64_t status_rssi;
    int64_t exit_rssi;
} rw_sharing_rssi_cfg_t;

static inline bool rw_sharing_is_target_process(const char *prog) {
    return prog != NULL && strcmp(prog, "sharingd") == 0;
}

static inline bool rw_sharing_should_disable_feature(const char *domain, const char *feature) {
    if (domain == NULL || feature == NULL) {
        return false;
    }
    if (strcmp(domain, "Sharing") != 0) {
        return false;
    }
    return strcmp(feature, "ni_estimator") == 0 ||
           strcmp(feature, "AirPodsProxNiAsSampleProvider") == 0;
}

static inline int64_t rw_sharing_clamp_rssi(int64_t val) {
    if (val < RW_SHARING_RSSI_MIN) {
        return RW_SHARING_RSSI_MIN;
    }
    if (val > RW_SHARING_RSSI_MAX) {
        return RW_SHARING_RSSI_MAX;
    }
    return val;
}

static inline void rw_sharing_rssi_cfg_init(rw_sharing_rssi_cfg_t *cfg) {
    if (cfg == NULL) {
        return;
    }
    cfg->enable = true;
    cfg->pair_rssi = RW_SHARING_DEF_PAIR_RSSI;
    cfg->status_rssi = RW_SHARING_DEF_STATUS_RSSI;
    cfg->exit_rssi = RW_SHARING_DEF_EXIT_RSSI;
}

static inline void rw_sharing_trim_inplace(char *s) {
    size_t len;
    char *start = s;
    if (s == NULL) {
        return;
    }
    while (*start == ' ' || *start == '\t' || *start == '\r' || *start == '\n') {
        start++;
    }
    if (start != s) {
        memmove(s, start, strlen(start) + 1u);
    }
    len = strlen(s);
    while (len > 0u && (s[len - 1u] == ' ' || s[len - 1u] == '\t' ||
                        s[len - 1u] == '\r' || s[len - 1u] == '\n')) {
        s[--len] = '\0';
    }
}

static inline void rw_sharing_rssi_cfg_parse(rw_sharing_rssi_cfg_t *cfg, const char *text) {
    const char *p;
    if (cfg == NULL || text == NULL) {
        return;
    }
    p = text;
    while (*p != '\0') {
        char line[128];
        size_t n = 0u;
        char *eq;
        while (*p != '\0' && *p != '\n' && n + 1u < sizeof(line)) {
            line[n++] = *p++;
        }
        line[n] = '\0';
        while (*p != '\0' && *p != '\n') {
            p++;
        }
        if (*p == '\n') {
            p++;
        }
        rw_sharing_trim_inplace(line);
        if (line[0] == '\0' || line[0] == '#') {
            continue;
        }
        eq = strchr(line, '=');
        if (eq == NULL) {
            continue;
        }
        *eq = '\0';
        rw_sharing_trim_inplace(line);
        rw_sharing_trim_inplace(eq + 1);
        if (line[0] == '\0' || eq[1] == '\0') {
            continue;
        }
        char *endp = NULL;
        long long v = strtoll(eq + 1, &endp, 10);
        if (endp == eq + 1 || *endp != '\0') {
            continue;
        }
        if (strcmp(line, "enable") == 0) {
            cfg->enable = (v != 0);
        } else if (strcmp(line, "ppPairRSSI") == 0 || strcmp(line, "pair_rssi") == 0) {
            cfg->pair_rssi = rw_sharing_clamp_rssi((int64_t)v);
        } else if (strcmp(line, "ppStatusRSSI") == 0 || strcmp(line, "status_rssi") == 0) {
            cfg->status_rssi = rw_sharing_clamp_rssi((int64_t)v);
        } else if (strcmp(line, "ppExitRSSI") == 0 || strcmp(line, "exit_rssi") == 0) {
            cfg->exit_rssi = rw_sharing_clamp_rssi((int64_t)v);
        }
    }
}

static inline bool rw_sharing_rssi_override_for_key(
    const char *key, const rw_sharing_rssi_cfg_t *cfg, int64_t *out_val) {
    if (key == NULL || cfg == NULL || out_val == NULL || !cfg->enable) {
        return false;
    }
    if (strcmp(key, "ppPairRSSI") == 0) {
        *out_val = rw_sharing_clamp_rssi(cfg->pair_rssi);
        return true;
    }
    if (strcmp(key, "ppStatusRSSI") == 0) {
        *out_val = rw_sharing_clamp_rssi(cfg->status_rssi);
        return true;
    }
    if (strcmp(key, "ppExitRSSI") == 0) {
        *out_val = rw_sharing_clamp_rssi(cfg->exit_rssi);
        return true;
    }
    return false;
}

#endif /* RW_SHARING_CORE_H */
