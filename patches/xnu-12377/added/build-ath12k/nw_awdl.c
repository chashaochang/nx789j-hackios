/*
 * AWDL (Apple Wireless Direct Link) silent-AP virtual interface and raw 802.11
 * TX/RX bridge for ath12k (QCC2072 / WCN7880), modeled directly on nw_ap.c.
 *
 * Design & hard safety rules:
 *   - Default awdl=0: nw_wifi_awdl_enable() is never called, g_awdl_armed
 *     stays 0, and nw_awdl_run() / nw_awdl_rx() / nw_awdl_tx_complete() /
 *     nw_awdl_tx_pending() return immediately on a single atomic/byte check
 *     with zero lock acquisitions, zero allocations, and zero behavior change.
 *   - Single-channel QCC2072 protection: shares en0 STA's (or SoftAP's) active
 *     chanctx when already on 5220 MHz (ch 44). If STA or SoftAP is active on a
 *     different frequency, enable fails cleanly with EBUSY without disrupting
 *     en0 or adding a conflicting chanctx.
 *   - Silent AP (NL80211_IFTYPE_AP, offload_flags=0, enable_beacon=false):
 *     never emits 802.11 beacons. Submits raw 802.11 Action and data frames
 *     through ath12k_mac_mgmt_tx() (WMI_MGMT_TX_SEND_CMDID).
 *   - Honest timestamps: ath12k_mgmt_rx_event() does not populate hardware
 *     TSF (status->mactime), so RX/state always report has_tsf=0 / tsf_us=0
 *     and let awdl0.c fall back to the monotonic host clock.
 *   - Monitor RX gap: ath12k_wifi7_dp_mon_process_ring() has no caller in this
 *     build, so no un-polled monitor vdev is created (avoids filling an
 *     undrained monitor ring on QCC2072). Action frames arrive via WMI
 *     WMI_MGMT_RX_EVENTID; raw 802.11 AWDL data RX requires wiring dp_mon.
 */
#include "lx_pci.h"
#include "lx_plat.h"
#include <net/mac80211.h>
#include "core.h"
#include "mac.h"
#include "nw_mac80211.h"
#include "nw_sta.h"

#define NW_AWDL_FREQ        5220u
#define NW_AWDL_MAX_FRAME   1600u
#define NW_AWDL_CMDQ_MAX    8u
#define NW_AWDL_TXQ_MAX     32u
#define NW_AWDL_PENDING_MAX 64u
#define NW_AWDL_TXDONE_MAX  64u

enum {
	NW_AWDL_TX_ACKED = 0,
	NW_AWDL_TX_UNACKED = 1,
	NW_AWDL_TX_EXPIRED = 2,
	NW_AWDL_TX_CANCELLED = 3,
	NW_AWDL_TX_FAILED = 4,
};

struct nw_wifi_awdl_events {
	void (*state)(int running, int error, const uint8_t mac[6], uint64_t tsf_us);
	void (*rx)(const uint8_t *frame, size_t length, uint64_t tsf_us, int has_tsf, int8_t rssi, int has_rssi);
	void (*tx_done)(uint16_t token, unsigned outcome);
	void (*tx_flush)(void);
};

extern struct ieee80211_chanctx_conf *nw_ap_active_chanctx(u32 *freq_mhz_out);

static const u8 g_awdl_bssid[6] = { 0x00, 0x25, 0x00, 0xff, 0x94, 0x73 };
static const u8 g_awdl_oui[3] = { 0x00, 0x17, 0xf2 };

/* Leaf spinlock (never sleeps; never held while calling mac80211 or ev.*). */
static volatile int g_awdl_lock;
static inline void
awdl_lock(void)
{
	while (__atomic_exchange_n(&g_awdl_lock, 1, __ATOMIC_ACQUIRE)) {
#if defined(__aarch64__) || defined(__arm64__)
		__asm__ volatile("yield" ::: "memory");
#else
		__asm__ volatile("pause" ::: "memory");
#endif
	}
}
static inline void
awdl_unlock(void)
{
	__atomic_store_n(&g_awdl_lock, 0, __ATOMIC_RELEASE);
}

struct awdl_cmd {
	int on;
	u8 mac[6];
};

struct awdl_tx_slot {
	u16 len;
	int token;
	u64 deadline_ms;
	u8 frame[NW_AWDL_MAX_FRAME];
};

struct awdl_pending_tx {
	bool used;
	struct sk_buff *skb;
	u16 token;
};

struct awdl_txdone_item {
	u16 token;
	unsigned outcome;
};

static volatile int g_awdl_armed;
static volatile int g_awdl_active;
static volatile unsigned g_pending_count;
static volatile unsigned g_awdl_tx_submitted;

static struct nw_wifi_awdl_events g_awdl_ev;
static struct ieee80211_hw *g_awdl_hw;
static const struct ieee80211_ops *g_awdl_ops;

static struct {
	int active;
	u8 mac[6];
	u32 freq_mhz;
	struct ieee80211_vif *vif;
	struct ieee80211_chanctx_conf *ctx;
} W;

static struct awdl_cmd g_cmdq[NW_AWDL_CMDQ_MAX];
static unsigned g_cmd_head, g_cmd_tail, g_cmd_count;

static struct awdl_tx_slot g_txq[NW_AWDL_TXQ_MAX];
static unsigned g_txq_head, g_txq_tail, g_txq_count;

static struct awdl_pending_tx g_pending[NW_AWDL_PENDING_MAX];

static struct awdl_txdone_item g_txdone[NW_AWDL_TXDONE_MAX];
static unsigned g_txdone_head, g_txdone_tail, g_txdone_count;

static inline bool
awdl_valid_unicast(const u8 mac[6])
{
	return mac != NULL &&
	       (mac[0] | mac[1] | mac[2] | mac[3] | mac[4] | mac[5]) != 0u &&
	       (mac[0] & 1u) == 0u;
}

static inline int
awdl_pos_err(int err)
{
	return err < 0 ? -err : err;
}

static void
awdl_derive_mac(u8 out[6])
{
	u8 perm[6] = { 0 };

	nw_sta_get_perm_mac(perm);
	memcpy(out, perm, 6);
	out[0] = (u8)((out[0] & 0xfeu) | 0x02u);
	out[5] ^= 0x02u; /* distinct from STA (perm) and SoftAP (^= 0x01) */
}

static void
awdl_txdone_push_locked(u16 token, unsigned outcome)
{
	if (g_txdone_count >= NW_AWDL_TXDONE_MAX)
		return;
	g_txdone[g_txdone_tail].token = token;
	g_txdone[g_txdone_tail].outcome = outcome;
	g_txdone_tail = (g_txdone_tail + 1u) % NW_AWDL_TXDONE_MAX;
	g_txdone_count++;
}

static void
awdl_flush_queues_cancelled(void)
{
	void (*tx_done_cb)(uint16_t, unsigned);
	void (*tx_flush_cb)(void);
	u16 tokens[NW_AWDL_TXQ_MAX + NW_AWDL_PENDING_MAX];
	unsigned n = 0;

	awdl_lock();
	while (g_txq_count > 0u) {
		int tok = g_txq[g_txq_head].token;
		g_txq_head = (g_txq_head + 1u) % NW_AWDL_TXQ_MAX;
		g_txq_count--;
		if (tok >= 0 && n < (unsigned)(sizeof tokens / sizeof tokens[0]))
			tokens[n++] = (u16)tok;
	}
	for (unsigned i = 0; i < NW_AWDL_PENDING_MAX; i++) {
		if (g_pending[i].used) {
			if (n < (unsigned)(sizeof tokens / sizeof tokens[0]))
				tokens[n++] = g_pending[i].token;
			g_pending[i].used = false;
			g_pending[i].skb = NULL;
			g_pending[i].token = 0;
		}
	}
	__atomic_store_n(&g_pending_count, 0u, __ATOMIC_RELEASE);
	tx_done_cb = g_awdl_ev.tx_done;
	tx_flush_cb = g_awdl_ev.tx_flush;
	awdl_unlock();

	if (n > 0u && tx_done_cb) {
		for (unsigned i = 0; i < n; i++)
			tx_done_cb(tokens[i], NW_AWDL_TX_CANCELLED);
		if (tx_flush_cb)
			tx_flush_cb();
	}
}

static void
awdl_emit_state(int running, int error, const u8 mac[6])
{
	void (*state_cb)(int, int, const uint8_t[6], uint64_t);

	awdl_lock();
	state_cb = g_awdl_ev.state;
	awdl_unlock();
	if (state_cb)
		state_cb(running, error, mac, 0ULL); /* honest: no HW TSF */
}

static void
do_awdl_disable(bool notify_state)
{
	u8 mac[6];
	int was_active = W.active;

	memcpy(mac, W.mac, 6);
	awdl_flush_queues_cancelled();

	__atomic_store_n(&g_awdl_active, 0, __ATOMIC_RELEASE);
	W.active = 0;
	W.freq_mhz = 0;

	if (W.vif && g_awdl_hw && g_awdl_ops) {
		if (W.ctx) {
			g_awdl_ops->unassign_vif_chanctx(g_awdl_hw, W.vif,
			    &W.vif->bss_conf, W.ctx);
			RCU_INIT_POINTER(W.vif->bss_conf.chanctx_conf, NULL);
		}
		g_awdl_ops->remove_interface(g_awdl_hw, W.vif);
		nw_wifi_vif_del(W.vif);
		lx_free(W.vif);
		W.vif = NULL;
	}
	if (W.ctx) {
		if (nw_wifi_chanctx_unref(W.ctx) == 0 && g_awdl_hw && g_awdl_ops) {
			g_awdl_ops->remove_chanctx(g_awdl_hw, W.ctx);
			nw_wifi_chanctx_del(W.ctx);
			lx_free(W.ctx);
		}
		W.ctx = NULL;
	}
	if (was_active)
		lx_log(6, "wifi: AWDL silent AP stopped");
	if (notify_state)
		awdl_emit_state(0, 0, mac);
}

static void
do_awdl_enable(const u8 req_mac[6])
{
	u8 want_mac[6];
	int err;

	g_awdl_hw = nw_wifi_hw();
	g_awdl_ops = nw_wifi_ops();
	if (awdl_valid_unicast(req_mac))
		memcpy(want_mac, req_mac, 6);
	else
		awdl_derive_mac(want_mac);

	if (!g_awdl_hw || !g_awdl_hw->wiphy || !g_awdl_ops) {
		lx_log(4, "wifi: AWDL enable failed: hardware not ready");
		awdl_emit_state(0, ENODEV, want_mac);
		return;
	}

	if (W.active && W.vif) {
		if (ether_addr_equal(W.mac, want_mac)) {
			awdl_emit_state(1, 0, W.mac);
			return;
		}
		do_awdl_disable(false);
	}

	/* Single-channel QCC2072 safety: share chanctx only on 5220 MHz (ch 44). */
	struct ieee80211_chanctx_conf *ctx = NULL;
	struct ieee80211_channel *ch = NULL;
	u32 peer_freq = 0;
	struct ieee80211_chanctx_conf *sta_ctx = nw_sta_active_chanctx(&peer_freq);
	if (sta_ctx && sta_ctx->def.chan) {
		u32 f = sta_ctx->def.chan->center_freq;
		if (f != NW_AWDL_FREQ) {
			lx_log(4, "wifi: AWDL needs %u MHz (ch 44), STA is on %u MHz; refusing to protect en0",
			    NW_AWDL_FREQ, f);
			awdl_emit_state(0, EBUSY, want_mac);
			return;
		}
		ctx = sta_ctx;
		ch = ctx->def.chan;
		nw_wifi_chanctx_ref(ctx);
		lx_log(6, "wifi: AWDL SCC sharing STA chanctx on %u MHz", f);
	} else {
		peer_freq = 0;
		struct ieee80211_chanctx_conf *ap_ctx = nw_ap_active_chanctx(&peer_freq);
		if (ap_ctx && ap_ctx->def.chan) {
			u32 f = ap_ctx->def.chan->center_freq;
			if (f != NW_AWDL_FREQ) {
				lx_log(4, "wifi: AWDL needs %u MHz (ch 44), SoftAP is on %u MHz; refusing",
				    NW_AWDL_FREQ, f);
				awdl_emit_state(0, EBUSY, want_mac);
				return;
			}
			ctx = ap_ctx;
			ch = ctx->def.chan;
			nw_wifi_chanctx_ref(ctx);
			lx_log(6, "wifi: AWDL SCC sharing SoftAP chanctx on %u MHz", f);
		}
	}

	if (!ctx) {
		ch = ieee80211_get_channel_khz(g_awdl_hw->wiphy, NW_AWDL_FREQ * 1000u);
		if (!ch || (ch->flags & (IEEE80211_CHAN_DISABLED | IEEE80211_CHAN_RADAR))) {
			lx_log(4, "wifi: AWDL channel %u MHz unavailable (flags=0x%x)",
			    NW_AWDL_FREQ, ch ? ch->flags : 0u);
			awdl_emit_state(0, EINVAL, want_mac);
			return;
		}
		if (ch->flags & IEEE80211_CHAN_NO_IR)
			lx_log(4, "wifi: AWDL %u MHz marked NO_IR; attempting silent AP start", NW_AWDL_FREQ);

		ctx = lx_alloc(sizeof *ctx + g_awdl_hw->chanctx_data_size + 16u, 1);
		if (!ctx) {
			awdl_emit_state(0, ENOMEM, want_mac);
			return;
		}
		ctx->def.chan = ch;
		ctx->def.width = NL80211_CHAN_WIDTH_20;
		ctx->def.center_freq1 = ch->center_freq;
		ctx->def.center_freq2 = 0;
		ctx->min_def = ctx->def;
		ctx->ap = ctx->def;
		{
			extern int hakios_dada_wifi_max_nss(void);
			u8 chn = (u8)hakios_dada_wifi_max_nss();
			ctx->rx_chains_static = chn ? chn : 1u;
			ctx->rx_chains_dynamic = chn ? chn : 1u;
		}
		err = g_awdl_ops->add_chanctx(g_awdl_hw, ctx);
		if (err) {
			lx_log(4, "wifi: AWDL add_chanctx(%u MHz) failed: %d", NW_AWDL_FREQ, err);
			lx_free(ctx);
			awdl_emit_state(0, awdl_pos_err(err), want_mac);
			return;
		}
		(void)nw_wifi_chanctx_add(ctx);
	}

	struct ieee80211_vif *vif = lx_alloc(sizeof *vif + g_awdl_hw->vif_data_size + 64u, 1);
	if (!vif) {
		if (nw_wifi_chanctx_unref(ctx) == 0) {
			g_awdl_ops->remove_chanctx(g_awdl_hw, ctx);
			nw_wifi_chanctx_del(ctx);
			lx_free(ctx);
		}
		awdl_emit_state(0, ENOMEM, want_mac);
		return;
	}

	vif->type = NL80211_IFTYPE_AP;
	vif->offload_flags = 0u; /* raw 802.11 frames; no encap/decap offload */
	vif->bss_conf.vif = vif;
	vif->bss_conf.link_id = 0;
	vif->link_conf[0] = &vif->bss_conf;
	memcpy(vif->addr, want_mac, 6);
	vif->addr_valid = true;
	memcpy(vif->bss_conf.addr, want_mac, 6);
	memcpy(W.mac, want_mac, 6);
	vif->bss_conf.bssid = W.mac;
	vif->cab_queue = IEEE80211_INVAL_HW_QUEUE;
	for (int i = 0; i < IEEE80211_NUM_ACS; i++)
		vif->hw_queue[i] = IEEE80211_INVAL_HW_QUEUE;

	err = g_awdl_ops->add_interface(g_awdl_hw, vif);
	if (err) {
		lx_log(4, "wifi: AWDL add_interface failed: %d", err);
		lx_free(vif);
		if (nw_wifi_chanctx_unref(ctx) == 0) {
			g_awdl_ops->remove_chanctx(g_awdl_hw, ctx);
			nw_wifi_chanctx_del(ctx);
			lx_free(ctx);
		}
		awdl_emit_state(0, awdl_pos_err(err), want_mac);
		return;
	}
	nw_wifi_vif_add(vif);

	vif->bss_conf.chanreq.oper = ctx->def;
	vif->bss_conf.qos = true;
	vif->bss_conf.beacon_int = 100u;
	vif->bss_conf.dtim_period = 1u;
	vif->bss_conf.txpower = ch->max_power;
	vif->bss_conf.txpower_type = NL80211_TX_POWER_AUTOMATIC;
	rcu_assign_pointer(vif->bss_conf.chanctx_conf, ctx);

	err = g_awdl_ops->assign_vif_chanctx(g_awdl_hw, vif, &vif->bss_conf, ctx);
	if (err) {
		lx_log(4, "wifi: AWDL assign_vif_chanctx(%u MHz) failed: %d", NW_AWDL_FREQ, err);
		RCU_INIT_POINTER(vif->bss_conf.chanctx_conf, NULL);
		g_awdl_ops->remove_interface(g_awdl_hw, vif);
		nw_wifi_vif_del(vif);
		lx_free(vif);
		if (nw_wifi_chanctx_unref(ctx) == 0) {
			g_awdl_ops->remove_chanctx(g_awdl_hw, ctx);
			nw_wifi_chanctx_del(ctx);
			lx_free(ctx);
		}
		awdl_emit_state(0, awdl_pos_err(err), want_mac);
		return;
	}

	/* Never set enable_beacon=true: silent AP vdev stays started, not beaconing. */
	struct ath12k_vif *ahvif = ath12k_vif_to_ahvif(vif);
	struct ath12k_link_vif *arvif = rcu_dereference(ahvif->link[0]);
	struct ath12k *ar = arvif ? arvif->ar : NULL;
	if (!ar || !(ar->allocated_vdev_map & (1ULL << arvif->vdev_id))) {
		lx_log(4, "wifi: AWDL vdev not allocated after assign_vif_chanctx");
		g_awdl_ops->unassign_vif_chanctx(g_awdl_hw, vif, &vif->bss_conf, ctx);
		RCU_INIT_POINTER(vif->bss_conf.chanctx_conf, NULL);
		g_awdl_ops->remove_interface(g_awdl_hw, vif);
		nw_wifi_vif_del(vif);
		lx_free(vif);
		if (nw_wifi_chanctx_unref(ctx) == 0) {
			g_awdl_ops->remove_chanctx(g_awdl_hw, ctx);
			nw_wifi_chanctx_del(ctx);
			lx_free(ctx);
		}
		awdl_emit_state(0, ENODEV, want_mac);
		return;
	}

	W.vif = vif;
	W.ctx = ctx;
	W.freq_mhz = ch->center_freq;
	W.active = 1;
	__atomic_store_n(&g_awdl_active, 1, __ATOMIC_RELEASE);

	lx_log(6, "wifi: AWDL silent AP active on %u MHz (vdev %u, mac %pM; tsf=host, dp_mon=off)",
	    W.freq_mhz, arvif->vdev_id, W.mac);
	awdl_emit_state(1, 0, W.mac);
}

static void
do_awdl_tx_one(const struct awdl_tx_slot *slot)
{
	if (!W.active || !W.vif) {
		if (slot->token >= 0) {
			awdl_lock();
			awdl_txdone_push_locked((u16)slot->token, NW_AWDL_TX_CANCELLED);
			awdl_unlock();
		}
		return;
	}
	if (slot->token >= 0 && slot->deadline_ms != 0ULL && lx_now_ms() > slot->deadline_ms) {
		awdl_lock();
		awdl_txdone_push_locked((u16)slot->token, NW_AWDL_TX_EXPIRED);
		awdl_unlock();
		return;
	}

	struct ath12k_vif *ahvif = ath12k_vif_to_ahvif(W.vif);
	struct ath12k_link_vif *arvif = rcu_dereference(ahvif->link[0]);
	struct ath12k *ar = arvif ? arvif->ar : NULL;
	if (!ar || !(ar->allocated_vdev_map & (1ULL << arvif->vdev_id))) {
		if (slot->token >= 0) {
			awdl_lock();
			awdl_txdone_push_locked((u16)slot->token, NW_AWDL_TX_FAILED);
			awdl_unlock();
		}
		return;
	}

	struct sk_buff *skb = alloc_skb((unsigned)slot->len + 64u, 0);
	if (!skb) {
		if (slot->token >= 0) {
			awdl_lock();
			awdl_txdone_push_locked((u16)slot->token, NW_AWDL_TX_FAILED);
			awdl_unlock();
		}
		return;
	}
	skb_reserve(skb, 32);
	skb_put_data(skb, slot->frame, slot->len);

	struct ieee80211_tx_info *info = IEEE80211_SKB_CB(skb);
	memset(info, 0, sizeof *info);
	info->control.vif = W.vif;
	if (slot->token < 0) {
		const struct ieee80211_hdr *hdr = (const void *)skb->data;
		if (is_multicast_ether_addr(hdr->addr1))
			info->flags |= IEEE80211_TX_CTL_NO_ACK;
	}

	struct ath12k_skb_cb *skb_cb = ATH12K_SKB_CB(skb);
	memset(skb_cb, 0, sizeof *skb_cb);
	skb_cb->vif = W.vif;
	skb_cb->link_id = 0;
	skb_cb->ar = ar;

	int pend_idx = -1;
	if (slot->token >= 0) {
		awdl_lock();
		for (int i = 0; i < (int)NW_AWDL_PENDING_MAX; i++) {
			if (!g_pending[i].used) {
				g_pending[i].used = true;
				g_pending[i].skb = skb;
				g_pending[i].token = (u16)slot->token;
				pend_idx = i;
				__atomic_fetch_add(&g_pending_count, 1u, __ATOMIC_RELEASE);
				break;
			}
		}
		if (pend_idx < 0)
			awdl_txdone_push_locked((u16)slot->token, NW_AWDL_TX_FAILED);
		awdl_unlock();
		if (pend_idx < 0) {
			kfree_skb(skb);
			return;
		}
	}

	int r = ath12k_mac_mgmt_tx(ar, skb, false);
	if (r) {
		if (pend_idx >= 0) {
			awdl_lock();
			if (g_pending[pend_idx].used && g_pending[pend_idx].skb == skb) {
				g_pending[pend_idx].used = false;
				g_pending[pend_idx].skb = NULL;
				g_pending[pend_idx].token = 0;
				__atomic_fetch_sub(&g_pending_count, 1u, __ATOMIC_RELEASE);
			}
			awdl_txdone_push_locked((u16)slot->token, NW_AWDL_TX_FAILED);
			awdl_unlock();
		}
		kfree_skb(skb);
		return;
	}
	__atomic_fetch_add(&g_awdl_tx_submitted, 1u, __ATOMIC_RELAXED);
}

static void
awdl_drain_txdone(void)
{
	struct awdl_txdone_item items[NW_AWDL_TXDONE_MAX];
	unsigned n = 0;
	void (*tx_done_cb)(uint16_t, unsigned);
	void (*tx_flush_cb)(void);

	awdl_lock();
	while (g_txdone_count > 0u && n < NW_AWDL_TXDONE_MAX) {
		items[n++] = g_txdone[g_txdone_head];
		g_txdone_head = (g_txdone_head + 1u) % NW_AWDL_TXDONE_MAX;
		g_txdone_count--;
	}
	tx_done_cb = g_awdl_ev.tx_done;
	tx_flush_cb = g_awdl_ev.tx_flush;
	awdl_unlock();

	if (n == 0u || !tx_done_cb)
		return;
	for (unsigned i = 0; i < n; i++)
		tx_done_cb(items[i].token, items[i].outcome);
	if (tx_flush_cb)
		tx_flush_cb();
}

/* ---- Internal hooks (called by nw_wifi.c, nw_mac80211.c, nw_ap.c) ---- */

struct ieee80211_chanctx_conf *
nw_awdl_active_chanctx(u32 *freq_mhz_out)
{
	if (W.active && W.ctx) {
		if (freq_mhz_out)
			*freq_mhz_out = W.freq_mhz;
		return W.ctx;
	}
	return NULL;
}

void
nw_awdl_restart(struct ieee80211_hw *hw)
{
	(void)hw;
	if (!__atomic_load_n(&g_awdl_armed, __ATOMIC_ACQUIRE))
		return;

	bool was_active = W.active != 0;
	u8 mac[6];
	memcpy(mac, W.mac, 6);

	awdl_flush_queues_cancelled();
	__atomic_store_n(&g_awdl_active, 0, __ATOMIC_RELEASE);
	W.active = 0;
	W.freq_mhz = 0;

	if (W.vif) {
		nw_wifi_vif_del(W.vif);
		lx_free(W.vif);
		W.vif = NULL;
	}
	if (W.ctx) {
		if (nw_wifi_chanctx_unref(W.ctx) == 0) {
			nw_wifi_chanctx_del(W.ctx);
			lx_free(W.ctx);
		}
		W.ctx = NULL;
	}
	awdl_lock();
	g_cmd_head = g_cmd_tail = g_cmd_count = 0u;
	g_txdone_head = g_txdone_tail = g_txdone_count = 0u;
	awdl_unlock();

	if (was_active)
		awdl_emit_state(0, EIO, mac);
}

void
nw_awdl_tx_complete(struct sk_buff *skb, int acked)
{
	if (!__atomic_load_n(&g_pending_count, __ATOMIC_ACQUIRE) || !skb)
		return;
	awdl_lock();
	for (unsigned i = 0; i < NW_AWDL_PENDING_MAX; i++) {
		if (g_pending[i].used && g_pending[i].skb == skb) {
			u16 tok = g_pending[i].token;
			unsigned out = acked < 0 ? NW_AWDL_TX_FAILED :
			    (acked ? NW_AWDL_TX_ACKED : NW_AWDL_TX_UNACKED);
			g_pending[i].used = false;
			g_pending[i].skb = NULL;
			g_pending[i].token = 0;
			__atomic_fetch_sub(&g_pending_count, 1u, __ATOMIC_RELEASE);
			awdl_txdone_push_locked(tok, out);
			break;
		}
	}
	awdl_unlock();
}

int
nw_awdl_rx(struct sk_buff *skb)
{
	if (!__atomic_load_n(&g_awdl_active, __ATOMIC_ACQUIRE) || !skb)
		return 0;

	struct ieee80211_rx_status *rs = IEEE80211_SKB_RXCB(skb);
	if ((rs->flag & RX_FLAG_8023) || skb->len < 24u)
		return 0;
	if (rs->freq != 0u && rs->freq != NW_AWDL_FREQ)
		return 0;

	const struct ieee80211_hdr *hdr = (const void *)skb->data;
	bool is_awdl = false;
	if (ieee80211_is_action(hdr->frame_control)) {
		if (ether_addr_equal(hdr->addr3, g_awdl_bssid)) {
			is_awdl = true;
		} else if (skb->len >= 29u && skb->data[24] == 127u &&
		    memcmp(skb->data + 25, g_awdl_oui, 3) == 0) {
			is_awdl = true;
		}
	} else if (ieee80211_is_data(hdr->frame_control) &&
	    ether_addr_equal(hdr->addr3, g_awdl_bssid)) {
		is_awdl = true;
	}
	if (!is_awdl)
		return 0;

	void (*rx_cb)(const uint8_t *, size_t, uint64_t, int, int8_t, int);
	awdl_lock();
	rx_cb = g_awdl_ev.rx;
	awdl_unlock();
	if (rx_cb) {
		int has_rssi = (rs->signal != 0 && !(rs->flag & RX_FLAG_NO_SIGNAL_VAL)) ? 1 : 0;
		/* Honest TSF: ath12k_mgmt_rx_event() does not provide status->mactime. */
		rx_cb(skb->data, skb->len, 0ULL, 0, (int8_t)rs->signal, has_rssi);
	}
	nw_wifi_stats.frames++;
	return 1;
}

void
nw_awdl_run(void)
{
	if (!__atomic_load_n(&g_awdl_armed, __ATOMIC_ACQUIRE))
		return;

	for (;;) {
		struct awdl_cmd cmd;
		int have = 0;
		awdl_lock();
		if (g_cmd_count > 0u) {
			cmd = g_cmdq[g_cmd_head];
			g_cmd_head = (g_cmd_head + 1u) % NW_AWDL_CMDQ_MAX;
			g_cmd_count--;
			have = 1;
		}
		awdl_unlock();
		if (!have)
			break;
		if (cmd.on)
			do_awdl_enable(cmd.mac);
		else
			do_awdl_disable(true);
	}

	for (;;) {
		struct awdl_tx_slot slot;
		int have = 0;
		awdl_lock();
		if (g_txq_count > 0u) {
			slot = g_txq[g_txq_head];
			g_txq_head = (g_txq_head + 1u) % NW_AWDL_TXQ_MAX;
			g_txq_count--;
			have = 1;
		}
		awdl_unlock();
		if (!have)
			break;
		do_awdl_tx_one(&slot);
	}

	awdl_drain_txdone();
}

int
nw_awdl_tx_pending(void)
{
	if (!__atomic_load_n(&g_awdl_armed, __ATOMIC_ACQUIRE))
		return 0;
	awdl_lock();
	int p = (g_cmd_count > 0u || g_txq_count > 0u || g_txdone_count > 0u) ? 1 : 0;
	awdl_unlock();
	return p;
}

unsigned
nw_awdl_tx_submitted(void)
{
	return __atomic_load_n(&g_awdl_tx_submitted, __ATOMIC_RELAXED);
}

/* ---- Exported public ABI (matched by _nw_wifi_* in exported.txt) ---- */

void
nw_wifi_awdl_set_events(const struct nw_wifi_awdl_events *ev)
{
	awdl_lock();
	if (ev)
		g_awdl_ev = *ev;
	else
		memset(&g_awdl_ev, 0, sizeof g_awdl_ev);
	awdl_unlock();
}

int
nw_wifi_awdl_enable(int on, const uint8_t mac[6])
{
	int rc = 0;

	awdl_lock();
	if (g_cmd_count >= NW_AWDL_CMDQ_MAX) {
		rc = EAGAIN;
	} else {
		g_cmdq[g_cmd_tail].on = on ? 1 : 0;
		if (mac)
			memcpy(g_cmdq[g_cmd_tail].mac, mac, 6);
		else
			memset(g_cmdq[g_cmd_tail].mac, 0, 6);
		g_cmd_tail = (g_cmd_tail + 1u) % NW_AWDL_CMDQ_MAX;
		g_cmd_count++;
		__atomic_store_n(&g_awdl_armed, 1, __ATOMIC_RELEASE);
	}
	awdl_unlock();
	return rc;
}

int
nw_wifi_awdl_tx(const uint8_t *frame, size_t length, int token, uint64_t for_us)
{
	if (!frame || length < 24u || length > NW_AWDL_MAX_FRAME)
		return EINVAL;
	if (!__atomic_load_n(&g_awdl_active, __ATOMIC_ACQUIRE))
		return EAGAIN;

	int rc = 0;
	u64 deadline_ms = 0ULL;
	if (token >= 0 && for_us > 0ULL) {
		u64 clamped = for_us > 60000000ULL ? 60000000ULL : for_us;
		u64 wait_ms = (clamped + 999ULL) / 1000ULL;
		deadline_ms = lx_now_ms() + wait_ms;
	}

	awdl_lock();
	if (g_txq_count >= NW_AWDL_TXQ_MAX) {
		rc = EAGAIN;
	} else {
		struct awdl_tx_slot *s = &g_txq[g_txq_tail];
		s->len = (u16)length;
		s->token = token;
		s->deadline_ms = deadline_ms;
		memcpy(s->frame, frame, length);
		g_txq_tail = (g_txq_tail + 1u) % NW_AWDL_TXQ_MAX;
		g_txq_count++;
	}
	awdl_unlock();
	return rc;
}
