/*
 * Kernel boundary between XNU BSD/Apple80211 (redwood_apple80211.c) and QCC2072 SoftAP (hakios_dada_wlan.c).
 * Plain C types only.
 */
#ifndef _SYS_REDWOOD_AP_H_
#define _SYS_REDWOOD_AP_H_

#ifdef KERNEL
#include <stdbool.h>
#include <stdint.h>

#define REDWOOD_AP_MAX_CLIENTS 8

struct redwood_ap_config {
	uint8_t ssid[32];
	uint8_t ssid_length;
	uint8_t bssid[6];
	uint8_t hidden;
	uint32_t frequency;
	uint32_t channel;
	uint32_t auth_lower;
	uint32_t auth_upper;
	uint32_t cipher;
	uint16_t beacon_interval;
	uint8_t dtim_period;
	uint8_t reserved0;
	uint16_t elements_length;
	uint8_t elements[512];
};

struct redwood_ap_status {
	uint32_t active;
	uint32_t frequency;
	uint32_t channel;
	uint8_t bssid[6];
	uint8_t ssid[32];
	uint8_t ssid_length;
	uint32_t client_count;
	uint8_t clients[REDWOOD_AP_MAX_CLIENTS][6];
};

enum redwood_ap_event {
	REDWOOD_AP_EV_LINK = 1,
	REDWOOD_AP_EV_STA_ARRIVE = 2,
	REDWOOD_AP_EV_STA_LEAVE = 3,
	REDWOOD_AP_EV_CH_CHANGED = 4,
};

struct redwood_ap_ops {
	int (*create_vif)(uint32_t role, char *ifname_out, uint32_t ifname_max);
	int (*delete_vif)(const char *ifname);
	int (*start_ap)(const struct redwood_ap_config *cfg);
	int (*stop_ap)(void);
	int (*set_key)(uint32_t cipher, uint16_t idx, uint16_t flags, const uint8_t ea[6],
	    const uint8_t *key, uint32_t key_len);
	int (*get_key_rsc)(uint16_t idx, const uint8_t ea[6], uint8_t rsc_out[8]);
	int (*get_sta_ie)(const uint8_t mac[6], uint8_t *ie_out, uint32_t max_len, uint32_t *len_out);
	int (*sta_authorize)(const uint8_t mac[6], bool authorize);
	int (*sta_kick)(const uint8_t mac[6], uint32_t reason, bool is_deauth);
	void (*get_status)(struct redwood_ap_status *status);
};

void redwood_ap_register(const struct redwood_ap_ops *ops);
void redwood_apple80211_ap_event(enum redwood_ap_event event, const void *data, uint32_t len);

#endif /* KERNEL */
#endif /* _SYS_REDWOOD_AP_H_ */
