#!/usr/bin/env python3
"""Host ASan/UBSan + TSan verification suite for Phase 1 pure userland call recorder."""
import os
import subprocess
import sys
import tempfile

WORK = os.path.dirname(os.path.abspath(__file__))

UNIT_TEST_C = r"""
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "rw_callrec_ring.h"
#include "rw_callrec_core.h"

static void test_config(void) {
    struct rw_callrec_config cfg;
    rw_callrec_config_default(&cfg);
    assert(cfg.enabled == 0);
    assert(cfg.stereo == 1);
    assert(cfg.min_duration_s == 3u);
    assert(cfg.retention_days == 30u);
    assert(cfg.app_mask == RW_APP_MASK_ALL);
    assert(!rw_callrec_app_allowed(&cfg, RW_APP_PHONE));
    assert(!rw_callrec_app_allowed(&cfg, RW_APP_WECHAT));

    const char *txt =
        "# comment\n"
        "enabled=1\n"
        "mode=mono\n"
        "min_duration_s=5\n"
        "retention_days=14\n"
        "hangup_debounce_ms=2000\n"
        "output_dir=/private/var/mobile/Media/CallRecordings\n"
        "app.phone=1\n"
        "app.wechat=1\n"
        "app.qq=0\n"
        "app.wecom=1\n"
        "app.dingtalk=0\n"
        "app.feishu=1\n"
        "output_dir=/evil/../escape\n";
    rw_callrec_config_parse(&cfg, txt);
    assert(cfg.enabled == 1);
    assert(cfg.stereo == 0);
    assert(cfg.min_duration_s == 5u);
    assert(cfg.retention_days == 14u);
    assert(cfg.hangup_debounce_ms == 2000u);
    assert(strcmp(cfg.output_dir, "/private/var/mobile/Media/CallRecordings") == 0);
    assert(rw_callrec_app_allowed(&cfg, RW_APP_PHONE));
    assert(rw_callrec_app_allowed(&cfg, RW_APP_WECHAT));
    assert(!rw_callrec_app_allowed(&cfg, RW_APP_QQ));
    assert(rw_callrec_app_allowed(&cfg, RW_APP_WECOM));
    assert(!rw_callrec_app_allowed(&cfg, RW_APP_DINGTALK));
    assert(rw_callrec_app_allowed(&cfg, RW_APP_FEISHU));

    assert(rw_callrec_app_from_bundle_id("com.tencent.xin") == RW_APP_WECHAT);
    assert(rw_callrec_app_from_bundle_id("com.tencent.mqq") == RW_APP_QQ);
    assert(rw_callrec_app_from_bundle_id("com.tencent.ww") == RW_APP_WECOM);
    assert(rw_callrec_app_from_bundle_id("com.laiwang.DingTalk") == RW_APP_DINGTALK);
    assert(rw_callrec_app_from_bundle_id("com.bytedance.ee.lark") == RW_APP_FEISHU);

    assert(rw_callrec_match_proc_comm("WeChat") == RW_APP_WECHAT);
    assert(rw_callrec_match_proc_comm("WeChatNotificati") == RW_APP_NONE);
    assert(rw_callrec_match_proc_comm("QQ") == RW_APP_QQ);
    assert(rw_callrec_match_proc_comm("mqq") == RW_APP_QQ);
    assert(rw_callrec_match_proc_comm("WeWork") == RW_APP_WECOM);
    assert(rw_callrec_match_proc_comm("DingTalk") == RW_APP_DINGTALK);
    assert(rw_callrec_match_proc_comm("Feishu") == RW_APP_FEISHU);
    assert(rw_callrec_match_proc_comm("Lark") == RW_APP_FEISHU);
    assert(rw_callrec_match_proc_comm("SpringBoard") == RW_APP_NONE);
    assert(strcmp(rw_callrec_app_name(RW_APP_MANUAL), "manual") == 0);
    assert(sizeof(struct rw_callrec_shm) == (5u * 64u) + (2u * RW_CALLREC_RING_FRAMES * sizeof(int16_t)));

    char out[2048];
    int n = rw_callrec_config_format(&cfg, out, sizeof(out));
    assert(n > 0 && (size_t)n < sizeof(out));
    struct rw_callrec_config cfg2;
    rw_callrec_config_parse(&cfg2, out);
    assert(cfg2.enabled == cfg.enabled);
    assert(cfg2.stereo == cfg.stereo);
    assert(cfg2.app_mask == cfg.app_mask);
    assert(cfg2.min_duration_s == cfg.min_duration_s);
    assert(cfg2.retention_days == cfg.retention_days);
    assert(cfg2.hangup_debounce_ms == cfg.hangup_debounce_ms);

    /* File save/load round-trip */
    const char *tmpf = "/tmp/rw_callrec_test.conf";
    assert(rw_callrec_config_save(&cfg, tmpf));
    struct rw_callrec_config cfg3;
    assert(rw_callrec_config_load(&cfg3, tmpf));
    assert(cfg3.app_mask == cfg.app_mask && cfg3.enabled == 1);
    remove(tmpf);
    printf("PASS test_config\n");
}

static void test_filenames_and_gc(void) {
    struct tm tm_v;
    memset(&tm_v, 0, sizeof(tm_v));
    tm_v.tm_year = 2026 - 1900;
    tm_v.tm_mon = 12 - 1;
    tm_v.tm_mday = 27;
    tm_v.tm_hour = 11;
    tm_v.tm_min = 42;
    tm_v.tm_sec = 9;

    char fn[160];
    assert(rw_callrec_format_filename(fn, sizeof(fn), &tm_v, "WeChat", "../../etc/passwd!@#", false) > 0);
    assert(strcmp(fn, "20261227_114209_wechat_etc_passwd.m4a") == 0);
    assert(rw_callrec_is_safe_basename(fn));

    assert(rw_callrec_format_filename(fn, sizeof(fn), &tm_v, "phone", "", true) > 0);
    assert(strcmp(fn, "20261227_114209_phone_call.m4a.tmp") == 0);
    assert(!rw_callrec_is_safe_basename(fn));

    assert(!rw_callrec_is_safe_basename("../foo.m4a"));
    assert(!rw_callrec_is_safe_basename("dir/foo.m4a"));
    assert(!rw_callrec_is_safe_basename("a\\b.m4a"));
    assert(!rw_callrec_is_safe_basename("bad.wav"));
    assert(!rw_callrec_is_safe_basename("bad space.m4a"));

    int64_t now = 1800000000LL;
    assert(rw_callrec_gc_should_delete("20261101_000000_phone_in.m4a", now - 31LL * 86400LL, now, 30u));
    assert(!rw_callrec_gc_should_delete("20261220_000000_phone_in.m4a", now - 10LL * 86400LL, now, 30u));
    assert(!rw_callrec_gc_should_delete("20261101_000000_phone_in.m4a", now - 100LL * 86400LL, now, 0u));
    assert(!rw_callrec_gc_should_delete("../escape.m4a", now - 100LL * 86400LL, now, 30u));
    printf("PASS test_filenames_and_gc\n");
}

static void test_fsm(void) {
    struct rw_callrec_config cfg;
    rw_callrec_config_default(&cfg);
    struct rw_callrec_fsm fsm;
    rw_callrec_fsm_init(&fsm);
    struct rw_callrec_signals sig;
    memset(&sig, 0, sizeof(sig));

    /* 1. Disabled by default -> never records even on CallKit */
    sig.now_ms = 1000;
    sig.callkit_active = true;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);

    cfg.enabled = 1;
    /* 2. Media playback (RX only) -> ignored */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 2000;
    sig.rx_running = 1;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    sig.now_ms = 5000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);

    /* 3. Voice note recording (TX only) -> ignored */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 6000;
    sig.tx_running = 1;
    sig.tx_decim = 1;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    sig.now_ms = 10000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);

    /* 4. Passive 16 kHz Hey Siri + media playback -> ignored */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 11000;
    sig.rx_running = 1;
    sig.tx_running = 1;
    sig.tx_decim = 3;
    sig.voice_mode = RW_VOICE_NORMAL;
    sig.rx_ref_active = false;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    sig.now_ms = 15000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);

    /* 5. Real VoIP call (48k full-duplex + VPIO speaker/ref) -> onset filter 250 ms -> START -> brief gap -> STOP_KEEP */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 20000;
    sig.rx_running = 1;
    sig.tx_running = 1;
    sig.tx_decim = 1;
    sig.voice_mode = RW_VOICE_SPEAKER;
    sig.detected_app = RW_APP_WECHAT;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    assert(fsm.state == RW_FSM_CANDIDATE);
    sig.now_ms = 20250;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_START);
    assert(fsm.active_app == RW_APP_WECHAT);

    /* Brief 1000 ms drop (e.g. speaker<->earpiece switch) within 1500 ms debounce */
    sig.rx_running = 0;
    sig.tx_running = 0;
    sig.now_ms = 22000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    assert(fsm.state == RW_FSM_HANGUP_DEBOUNCE);
    sig.voice_mode = RW_VOICE_EARPIECE;
    sig.rx_running = 1;
    sig.tx_running = 1;
    sig.now_ms = 23000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    assert(fsm.state == RW_FSM_RECORDING);

    /* Real hangup after 5s total */
    sig.voice_mode = RW_VOICE_NORMAL;
    sig.rx_running = 0;
    sig.tx_running = 0;
    sig.now_ms = 25250;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    sig.now_ms = 26750;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_STOP_KEEP);

    /* 6. Short CallKit call (< 3s) -> STOP_DISCARD */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 30000;
    sig.callkit_active = true;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_START);
    assert(fsm.active_app == RW_APP_PHONE);
    sig.callkit_active = false;
    sig.now_ms = 31000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    sig.now_ms = 32500;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_STOP_DISCARD);

    /* 7. Disabled app in whitelist -> ignored */
    cfg.app_mask &= ~RW_APP_BIT(RW_APP_FEISHU);
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 40000;
    sig.voice_mode = RW_VOICE_EARPIECE;
    sig.rx_running = 1;
    sig.tx_running = 1;
    sig.tx_decim = 1;
    sig.detected_app = RW_APP_FEISHU;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);

    /* 8. WeType (wxkb) PlayAndRecord -> RW_VOICE_EARPIECE with rx_running=0, tx_running=1 -> ignored */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 50000;
    sig.voice_mode = RW_VOICE_EARPIECE;
    sig.rx_running = 0;
    sig.tx_running = 1;
    sig.tx_decim = 1;
    sig.detected_app = RW_APP_WECHAT;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    sig.now_ms = 55000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);

    /* 9. Earpiece voice message playback (rx only, and rx + passive 16 kHz Hey Siri) -> ignored */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 60000;
    sig.voice_mode = RW_VOICE_EARPIECE;
    sig.rx_running = 1;
    sig.tx_running = 0;
    sig.detected_app = RW_APP_WECHAT;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    sig.tx_running = 1;
    sig.tx_decim = 3;
    sig.rx_ref_active = false;
    sig.now_ms = 65000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);

    /* 10. Media playback + normal-mode voice IME (no VPIO/earp/BT HFP) -> ignored */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 70000;
    sig.voice_mode = RW_VOICE_NORMAL;
    sig.active_route = RW_AUDIO_ROUTE_SPEAKER;
    sig.rx_running = 1;
    sig.tx_running = 1;
    sig.tx_decim = 1;
    sig.rx_ref_active = false;
    sig.detected_app = RW_APP_WECHAT;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    sig.now_ms = 75000;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);

    /* 11. BT HFP full-duplex VoIP -> starts after onset */
    memset(&sig, 0, sizeof(sig));
    sig.now_ms = 80000;
    sig.voice_mode = RW_VOICE_NORMAL;
    sig.active_route = RW_AUDIO_ROUTE_BT_HFP;
    sig.rx_running = 1;
    sig.tx_running = 1;
    sig.tx_decim = 1;
    sig.detected_app = RW_APP_WECHAT;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_NONE);
    assert(fsm.state == RW_FSM_CANDIDATE);
    sig.now_ms = 80250;
    assert(rw_callrec_fsm_step(&fsm, &cfg, &sig) == RW_FSM_ACT_START);
    assert(fsm.active_app == RW_APP_WECHAT);
    assert(!fsm.started_via_callkit);

    /* 12. Downlink RX activity gate thresholds */
    assert(!rw_callrec_voip_has_rx_activity(0u, 0u));
    assert(!rw_callrec_voip_has_rx_activity(48000u, 0u));
    assert(!rw_callrec_voip_has_rx_activity(48000u, 6000u));
    assert(!rw_callrec_voip_has_rx_activity(23999u, 12000u));
    assert(rw_callrec_voip_has_rx_activity(24000u, 12000u));

    printf("PASS test_fsm\n");
}

static void test_ring_basics(void) {
    struct rw_callrec_shm *shm = (struct rw_callrec_shm *)calloc(1, sizeof(*shm));
    assert(shm != NULL);
    rw_callrec_shm_init(shm);
    assert(rw_callrec_shm_valid(shm));
    assert(!rw_callrec_shm_is_armed(shm));

    /* Idle tap writes 0 frames */
    int16_t stereo[2 * 16];
    for (int i = 0; i < 16; i++) {
        stereo[2 * i] = 1000;
        stereo[2 * i + 1] = -500;
    }
    assert(rw_callrec_tap_rx_stereo(shm, stereo, 16, false) == 0u);
    assert(rw_callrec_rx_avail(shm) == 0u);

    /* Arm and verify stereo downmix + mono_mirror */
    rw_callrec_shm_arm(shm);
    assert(rw_callrec_tap_rx_stereo(shm, stereo, 16, false) == 16u);
    int16_t out[16];
    assert(rw_callrec_read_rx(shm, out, 16) == 16u);
    assert(out[0] == 250);

    stereo[0] = 1234; stereo[1] = 0;
    assert(rw_callrec_tap_rx_stereo(shm, stereo, 1, true) == 1u);
    assert(rw_callrec_read_rx(shm, out, 1) == 1u);
    assert(out[0] == 1234);

    /* Verify TX codec4 with decim=3 (16k -> 48k x3 repeat) and stereo hw_ch=2 */
    int16_t c4[4 * 4];
    for (int i = 0; i < 4; i++) {
        c4[4 * i] = (int16_t)(100 * (i + 1));
        c4[4 * i + 1] = (int16_t)(300 * (i + 1));
        c4[4 * i + 2] = c4[4 * i];
        c4[4 * i + 3] = c4[4 * i + 1];
    }
    assert(rw_callrec_tap_tx_codec4(shm, c4, 4, 2, 3) == 12u);
    int16_t txout[12];
    assert(rw_callrec_read_tx(shm, txout, 12) == 12u);
    assert(txout[0] == 200 && txout[1] == 200 && txout[2] == 200);
    assert(txout[3] == 400 && txout[11] == 800);

    /* Verify multi-stride TX codec helper for 1ch mono default (decim=1 and decim=3) */
    int16_t m1[4] = { -1234, 567, -32768, 32767 };
    assert(rw_callrec_tap_tx_codec(shm, m1, 4, 0, 1, 1) == 0u);
    assert(rw_callrec_tap_tx_codec(shm, m1, 4, 1, 1, 1) == 4u);
    int16_t txm1[4];
    assert(rw_callrec_read_tx(shm, txm1, 4) == 4u);
    assert(txm1[0] == -1234 && txm1[1] == 567 && txm1[2] == -32768 && txm1[3] == 32767);
    assert(rw_callrec_tap_tx_codec(shm, m1, 4, 1, 1, 3) == 12u);
    assert(rw_callrec_read_tx(shm, txout, 12) == 12u);
    assert(txout[0] == -1234 && txout[1] == -1234 && txout[2] == -1234);
    assert(txout[3] == 567 && txout[6] == -32768 && txout[9] == 32767 && txout[11] == 32767);

    /* Verify wrap-around and overflow drop accounting */
    int16_t big[1024];
    memset(big, 0x11, sizeof(big));
    uint64_t total_written = 0;
    for (int k = 0; k < 300; k++) {
        total_written += rw_callrec_ring_write_mono(
            shm->rx_pcm, &shm->rx_head, &shm->rx_tail, &shm->rx_drops, big, 1024);
    }
    assert(total_written == RW_CALLREC_RING_FRAMES);
    assert(shm->rx_drops == (300u * 1024u) - RW_CALLREC_RING_FRAMES);
    assert(rw_callrec_rx_avail(shm) == RW_CALLREC_RING_FRAMES);

    free(shm);
    printf("PASS test_ring_basics\n");
}

int main(void) {
    test_config();
    test_filenames_and_gc();
    test_fsm();
    test_ring_basics();
    printf("ALL_UNIT_TESTS_PASSED\n");
    return 0;
}
"""

TSAN_TEST_C = r"""
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>

#include "rw_callrec_ring.h"

#define TOTAL_FRAMES (RW_CALLREC_RING_FRAMES * 6u)
#define CHUNK_FRAMES 480u

static struct rw_callrec_shm *g_shm;
static volatile int g_done = 0;
static uint64_t g_rx_sent = 0;
static uint64_t g_rx_recv = 0;
static uint64_t g_tx_sent = 0;
static uint64_t g_tx_recv = 0;

static void *rx_producer(void *arg) {
    (void)arg;
    int16_t stereo[CHUNK_FRAMES * 2];
    uint64_t sent = 0;
    uint32_t seq = 0;
    while (sent < TOTAL_FRAMES) {
        uint32_t n = CHUNK_FRAMES;
        if (TOTAL_FRAMES - sent < n) n = (uint32_t)(TOTAL_FRAMES - sent);
        for (uint32_t i = 0; i < n; i++) {
            int16_t v = (int16_t)((seq + i) & 0x3fff);
            stereo[2 * i] = v;
            stereo[2 * i + 1] = v;
        }
        uint32_t w = rw_callrec_tap_rx_stereo(g_shm, stereo, n, false);
        (void)w;
        seq += n;
        sent += n;
    }
    g_rx_sent = sent;
    return NULL;
}

static void *tx_producer(void *arg) {
    (void)arg;
    int16_t c4[CHUNK_FRAMES * 4];
    uint64_t sent = 0;
    uint32_t seq = 0;
    while (sent < TOTAL_FRAMES) {
        uint32_t n = CHUNK_FRAMES;
        if (TOTAL_FRAMES - sent < n) n = (uint32_t)(TOTAL_FRAMES - sent);
        for (uint32_t i = 0; i < n; i++) {
            int16_t v = (int16_t)-((int32_t)((seq + i) & 0x3fff));
            c4[4 * i] = v;
            c4[4 * i + 1] = v;
            c4[4 * i + 2] = v;
            c4[4 * i + 3] = v;
        }
        uint32_t w = rw_callrec_tap_tx_codec4(g_shm, c4, n, 1, 1);
        (void)w;
        seq += n;
        sent += n;
    }
    g_tx_sent = sent;
    return NULL;
}

static void *consumer(void *arg) {
    (void)arg;
    int16_t buf[1024];
    while (!__atomic_load_n(&g_done, __ATOMIC_ACQUIRE) ||
           rw_callrec_rx_avail(g_shm) > 0 || rw_callrec_tx_avail(g_shm) > 0) {
        uint32_t r = rw_callrec_read_rx(g_shm, buf, 1024);
        uint32_t t = rw_callrec_read_tx(g_shm, buf, 1024);
        g_rx_recv += r;
        g_tx_recv += t;
        if (r == 0 && t == 0) {
            sched_yield();
        }
    }
    return NULL;
}

int main(void) {
    g_shm = (struct rw_callrec_shm *)calloc(1, sizeof(*g_shm));
    assert(g_shm != NULL);
    rw_callrec_shm_init(g_shm);
    rw_callrec_shm_arm(g_shm);

    pthread_t prx, ptx, cons;
    assert(pthread_create(&cons, NULL, consumer, NULL) == 0);
    assert(pthread_create(&prx, NULL, rx_producer, NULL) == 0);
    assert(pthread_create(&ptx, NULL, tx_producer, NULL) == 0);

    pthread_join(prx, NULL);
    pthread_join(ptx, NULL);
    __atomic_store_n(&g_done, 1, __ATOMIC_RELEASE);
    pthread_join(cons, NULL);

    uint64_t rxd = __atomic_load_n(&g_shm->rx_drops, __ATOMIC_ACQUIRE);
    uint64_t txd = __atomic_load_n(&g_shm->tx_drops, __ATOMIC_ACQUIRE);
    printf("TSAN rx: sent=%llu recv=%llu drops=%llu (sum=%llu)\n",
           (unsigned long long)g_rx_sent, (unsigned long long)g_rx_recv,
           (unsigned long long)rxd, (unsigned long long)(g_rx_recv + rxd));
    printf("TSAN tx: sent=%llu recv=%llu drops=%llu (sum=%llu)\n",
           (unsigned long long)g_tx_sent, (unsigned long long)g_tx_recv,
           (unsigned long long)txd, (unsigned long long)(g_tx_recv + txd));
    assert(g_rx_recv + rxd == g_rx_sent);
    assert(g_tx_recv + txd == g_tx_sent);

    free(g_shm);
    printf("ALL_TSAN_TESTS_PASSED\n");
    return 0;
}
"""


def run(cmd, env=None):
    print("+", " ".join(cmd))
    res = subprocess.run(cmd, env=env, text=True, capture_output=True)
    if res.stdout:
        print(res.stdout, end="")
    if res.stderr:
        print(res.stderr, end="", file=sys.stderr)
    if res.returncode != 0:
        raise SystemExit(res.returncode)


def main():
    env = os.environ.copy()
    env["ASAN_OPTIONS"] = "detect_leaks=0"
    with tempfile.TemporaryDirectory(prefix="rw_callrec_test_") as td:
        unit_src = os.path.join(td, "unit.c")
        unit_bin = os.path.join(td, "unit")
        with open(unit_src, "w", encoding="utf-8") as f:
            f.write(UNIT_TEST_C)
        run([
            "clang", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", f"-I{WORK}", unit_src, "-o", unit_bin
        ])
        run([unit_bin], env=env)

        tsan_src = os.path.join(td, "tsan.c")
        tsan_bin = os.path.join(td, "tsan")
        with open(tsan_src, "w", encoding="utf-8") as f:
            f.write(TSAN_TEST_C)
        run([
            "clang", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=thread", "-pthread", f"-I{WORK}", tsan_src, "-o", tsan_bin
        ])
        run([tsan_bin], env=env)


if __name__ == "__main__":
    main()
