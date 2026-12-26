#!/usr/bin/env python3
"""Host ASan+UBSan & patch verification for W26 Dual-SIM Slot 2 (GW_SEC=0x02) UIM 0x0038 provisioning."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
PATCH = REPO / "patches/xnu-12377/w26-dualsim-slot2-uim-prov.patch"
MODEM_BASE = Path(os.environ.get("HAKIOS_W26_MODEM_BASE", "/var/tmp/xnu-256g/xnu-12377/bsd/dev/hakios_nx789j_modem.c"))
MODEM_EXPECTED = os.environ.get("HAKIOS_W26_MODEM_EXPECTED", "")

HARNESS = r'''
#include <assert.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "hakios_nx789j_modem.c"

static void put_u16_le(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFFU);
    p[1] = (uint8_t)(v >> 8);
}

struct test_app_spec {
    uint8_t type, state, perso, upin_rep, pin1;
    uint8_t aid_len;
    uint8_t aid[32];
};

struct test_card_spec {
    uint8_t card_state, upin_state, err_code, n_apps;
    struct test_app_spec apps[2];
};

static uint32_t append_cards(uint8_t *buf, uint32_t pos, const struct test_card_spec *cards, uint8_t n_cards) {
    buf[pos++] = n_cards;
    for (uint8_t s = 0U; s < n_cards; s++) {
        buf[pos++] = cards[s].card_state;
        buf[pos++] = cards[s].upin_state;
        buf[pos++] = 3U;
        buf[pos++] = 10U;
        buf[pos++] = cards[s].err_code;
        buf[pos++] = cards[s].n_apps;
        for (uint8_t a = 0U; a < cards[s].n_apps; a++) {
            const struct test_app_spec *ap = &cards[s].apps[a];
            buf[pos++] = ap->type;
            buf[pos++] = ap->state;
            buf[pos++] = ap->perso;
            buf[pos++] = 0U; buf[pos++] = 0U; buf[pos++] = 0U;
            buf[pos++] = ap->aid_len;
            if (ap->aid_len > 0U) {
                memcpy(buf + pos, ap->aid, ap->aid_len);
                pos += ap->aid_len;
            }
            buf[pos++] = ap->upin_rep;
            buf[pos++] = ap->pin1;
            buf[pos++] = 3U; buf[pos++] = 10U;
            buf[pos++] = 0U; buf[pos++] = 3U; buf[pos++] = 10U;
        }
    }
    return pos;
}

static uint32_t build_ext(uint8_t *out, uint16_t gw_pri, uint16_t gw_sec,
    const struct test_card_spec *cards, uint8_t n_cards) {
    uint32_t pos = 0U;
    out[pos++] = 2U;
    put_u16_le(out + pos, gw_pri); pos += 2U;
    put_u16_le(out + pos, gw_sec); pos += 2U;
    out[pos++] = 2U;
    put_u16_le(out + pos, 0xFFFFU); pos += 2U;
    put_u16_le(out + pos, 0xFFFFU); pos += 2U;
    return append_cards(out, pos, cards, n_cards);
}

static uint32_t build_leg(uint8_t *out, uint16_t gw_pri, uint16_t gw_sec,
    const struct test_card_spec *cards, uint8_t n_cards) {
    put_u16_le(out + 0U, gw_pri);
    put_u16_le(out + 2U, 0xFFFFU);
    put_u16_le(out + 4U, gw_sec);
    put_u16_le(out + 6U, 0xFFFFU);
    return append_cards(out, 8U, cards, n_cards);
}

static const uint8_t AID1[16] = {
    0xA0,0x00,0x00,0x00,0x87,0x10,0x02,0xFF,0x86,0xFF,0x03,0x89,0x01,0x01,0x01,0x01
};
static const uint8_t AID2[16] = {
    0xA0,0x00,0x00,0x00,0x87,0x10,0x02,0xFF,0x86,0xFF,0x03,0x89,0x02,0x02,0x02,0x02
};

static void make_s1_allow(struct mpss_m2_uim_state *u) {
    memset(u, 0, sizeof(*u));
    u->active = true;
    u->prov_enabled = true;
    u->card.valid = true;
    u->card.num_cards = 2U;
    u->card.idx_gw_pri = 0x0000U;
    u->card.idx_gw_sec = 0xFFFFU;
    u->card.slot0_validity = 1; u->card.slot0_busy = 0;
    u->card.slot0_card_state = QMI_UIM_CARD_PRESENT;
    u->card.slot0_first_usim.present = true;
    u->card.slot0_first_usim.slot_idx = 0U;
    u->card.slot0_first_usim.app_type = QMI_UIM_APP_USIM;
    u->card.slot0_first_usim.app_state = QMI_UIM_APP_ST_READY;
    u->card.slot0_first_usim.effective_pin = QMI_UIM_PIN_DISABLED;
    u->card.slot0_first_usim.aid_len = 16U;
    memcpy(u->card.slot0_first_usim.aid, AID1, 16U);

    u->card.slot1_validity = 1; u->card.slot1_busy = 0;
    u->card.slot1_card_state = QMI_UIM_CARD_PRESENT;
    u->card.slot1_err_code = 0U;
    u->card.slot1_num_apps = 1U;
    u->card.slot1_first_usim.present = true;
    u->card.slot1_first_usim.slot_idx = 1U;
    u->card.slot1_first_usim.app_idx = 0U;
    u->card.slot1_first_usim.app_type = QMI_UIM_APP_USIM;
    u->card.slot1_first_usim.app_state = QMI_UIM_APP_ST_DETECTED;
    u->card.slot1_first_usim.effective_pin = QMI_UIM_PIN_UNKNOWN;
    u->card.slot1_first_usim.aid_len = 16U;
    memcpy(u->card.slot1_first_usim.aid, AID2, 16U);
}

int main(void) {
    /* Silence unused M1 symbols under -Werror */
    (void)mpss_m1_memshare_carve_arena; (void)mpss_m1_dhms_init; (void)mpss_m1_dhms_handle_req;
    (void)mpss_m1_dhms_release_all; (void)mpss_m1_rmtfs_init; (void)mpss_m1_rmtfs_reset_handles;
    (void)mpss_m1_rmtfs_cleanup; (void)mpss_m1_rmtfs_handle_req; (void)mpss_m1_ssreq_init;
    (void)mpss_m1_ssreq_handle_req; (void)mpss_m1_servreg_init; (void)mpss_m1_servreg_register;
    (void)mpss_m1_servreg_handle_rx; (void)mpss_m1_dms_op_name; (void)mpss_m1_dms_parse_op_mode;
    (void)mpss_m2_uim_encode_change_prov;

    /* 1. Callback bitmask mapping */
    assert(mpss_m2_uim_prov_cb_mask(1U, 0U) == 0x1U);
    assert(mpss_m2_uim_prov_cb_mask(0U, 0U) == 0x1U);
    assert(mpss_m2_uim_prov_cb_mask(0U, 6U) == 0x1U);
    assert(mpss_m2_uim_prov_cb_mask(2U, 0U) == 0x2U);
    assert(mpss_m2_uim_prov_cb_mask(0U, 2U) == 0x2U);
    assert(mpss_m2_uim_prov_cb_mask(0U, 7U) == 0x2U);
    assert(mpss_m2_uim_prov_cb_mask(0U, 99U) == 0x3U);
    printf("  [PASS] cb_bitmask mapping\n");

    /* 2. Exact live scenario: C1 READY (gw_pri=0x0000), C2 PRESENT/DETECTED (gw_sec=0xFFFF) */
    struct test_card_spec cards[2];
    memset(cards, 0, sizeof(cards));
    cards[0].card_state = QMI_UIM_CARD_PRESENT;
    cards[0].n_apps = 1U;
    cards[0].apps[0].type = QMI_UIM_APP_USIM;
    cards[0].apps[0].state = QMI_UIM_APP_ST_READY;
    cards[0].apps[0].pin1 = QMI_UIM_PIN_DISABLED;
    cards[0].apps[0].aid_len = 16U;
    memcpy(cards[0].apps[0].aid, AID1, 16U);

    cards[1].card_state = QMI_UIM_CARD_PRESENT;
    cards[1].n_apps = 1U;
    cards[1].apps[0].type = QMI_UIM_APP_USIM;
    cards[1].apps[0].state = QMI_UIM_APP_ST_DETECTED;
    cards[1].apps[0].pin1 = QMI_UIM_PIN_UNKNOWN;
    cards[1].apps[0].aid_len = 16U;
    memcpy(cards[1].apps[0].aid, AID2, 16U);

    uint8_t ext[256], leg[256], tlvs[512];
    uint32_t ext_len = build_ext(ext, 0x0000U, 0xFFFFU, cards, 2U);
    uint32_t leg_len = build_leg(leg, 0x0000U, 0xFFFFU, cards, 2U);
    uint8_t val_flags[3] = { 2U, 1U, 1U };
    uint8_t busy_flags[3] = { 2U, 0U, 0U };
    uint32_t pos = 0U;
    assert(m1_tlv_put_result(tlvs, sizeof(tlvs), &pos, 0U, 0U));
    assert(m1_tlv_put(tlvs, sizeof(tlvs), &pos, 0x10U, leg, (uint16_t)leg_len));
    assert(m1_tlv_put(tlvs, sizeof(tlvs), &pos, 0x13U, ext, (uint16_t)ext_len));
    assert(m1_tlv_put(tlvs, sizeof(tlvs), &pos, 0x12U, val_flags, sizeof(val_flags)));
    assert(m1_tlv_put(tlvs, sizeof(tlvs), &pos, 0x15U, busy_flags, sizeof(busy_flags)));

    struct mpss_m2_uim_state u;
    memset(&u, 0, sizeof(u));
    u.active = true; u.prov_enabled = true;
    assert(mpss_m2_uim_parse_card_status(tlvs, pos, false, &u.card));
    assert(u.card.num_cards == 2U);
    assert(u.card.slot0_validity == 1 && u.card.slot1_validity == 1);
    assert(u.card.slot0_busy == 0 && u.card.slot1_busy == 0);
    assert(u.card.slot1_card_state == QMI_UIM_CARD_PRESENT && u.card.slot1_err_code == 0U);
    assert(u.card.slot1_first_usim.present && u.card.slot1_first_usim.slot_idx == 1U);
    assert(memcmp(u.card.slot1_first_usim.aid, AID2, 16U) == 0);
    assert(!u.card.slot1_pin_stop_flag);
    assert(mpss_m2_uim_eval_prov(&u) == M2_PROV_DENY_ALREADY_ASSIGNED);
    assert(mpss_m2_uim_eval_prov_slot(&u, 0U) == M2_PROV_DENY_ALREADY_ASSIGNED);
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_ALLOW);
    assert(mpss_m2_uim_eval_prov_slot(&u, 2U) == M2_PROV_DENY_SLOT_INVALID);

    /* Extended IND with gw_sec=0x0100 populates gw_sec_app */
    cards[1].apps[0].state = QMI_UIM_APP_ST_READY;
    cards[1].apps[0].pin1 = QMI_UIM_PIN_DISABLED;
    ext_len = build_ext(ext, 0x0000U, 0x0100U, cards, 2U);
    pos = 0U;
    assert(m1_tlv_put(tlvs, sizeof(tlvs), &pos, 0x11U, val_flags, sizeof(val_flags)));
    assert(m1_tlv_put(tlvs, sizeof(tlvs), &pos, 0x12U, ext, (uint16_t)ext_len));
    struct mpss_m2_uim_card_status st2;
    assert(mpss_m2_uim_parse_card_status(tlvs, pos, true, &st2));
    assert(st2.gw_sec_app.present && st2.gw_sec_app.slot_idx == 1U && st2.gw_sec_app.app_state == QMI_UIM_APP_ST_READY);
    assert(st2.slot1_busy == -1 && st2.slot1_validity == 1);

    /* Slot 1 PIN stop flag isolated from slot 0 */
    cards[1].apps[0].state = QMI_UIM_APP_ST_PIN1_REQ;
    cards[1].apps[0].pin1 = QMI_UIM_PIN_NOT_VERIFIED;
    ext_len = build_ext(ext, 0x0000U, 0xFFFFU, cards, 2U);
    pos = 0U;
    assert(m1_tlv_put(tlvs, sizeof(tlvs), &pos, 0x12U, ext, (uint16_t)ext_len));
    assert(mpss_m2_uim_parse_card_status(tlvs, pos, true, &st2));
    assert(!st2.pin_stop_flag && st2.slot1_pin_stop_flag);
    printf("  [PASS] legacy+extended dual-card parsing & slot1 PIN isolation\n");

    /* 3. All 12 deny branches + allow branches for slot 1 */
    make_s1_allow(&u);
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_ALLOW);
    u.card.slot1_validity = -1; u.card.slot1_busy = -1;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_ALLOW);
    u.card.slot1_first_usim.effective_pin = QMI_UIM_PIN_VERIFIED;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_ALLOW);
    u.card.slot1_first_usim.effective_pin = QMI_UIM_PIN_DISABLED;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_ALLOW);

    make_s1_allow(&u); u.prov_enabled = false;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_DISABLED);
    make_s1_allow(&u); u.prov_attempted_s1 = true;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_ALREADY_ATTEMPTED);
    make_s1_allow(&u); u.prov_attempted = true; /* slot 0 attempt MUST NOT block slot 1 */
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_ALLOW);
    make_s1_allow(&u); u.card.valid = false;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_NO_STATUS);
    make_s1_allow(&u); u.card.num_cards = 1U;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_NO_CARD);
    make_s1_allow(&u); u.card.slot1_validity = 0;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_SLOT_INVALID);
    make_s1_allow(&u); u.card.slot1_busy = 1;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_SLOT_BUSY);
    make_s1_allow(&u); u.card.slot1_card_state = QMI_UIM_CARD_ABSENT;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_NO_CARD);
    make_s1_allow(&u); u.card.slot1_err_code = 1U;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_NO_CARD);
    make_s1_allow(&u); u.card.idx_gw_sec = 0x0100U;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_ALREADY_ASSIGNED);
    make_s1_allow(&u); u.card.slot1_first_usim.present = false;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_NO_USIM);
    make_s1_allow(&u); u.card.slot1_first_usim.app_type = QMI_UIM_APP_SIM;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_NO_USIM);
    make_s1_allow(&u); u.card.slot1_first_usim.effective_pin = QMI_UIM_PIN_NOT_VERIFIED;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_PIN_REQUIRED);
    make_s1_allow(&u); u.card.slot1_first_usim.effective_pin = QMI_UIM_PIN_BLOCKED;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_PIN_BLOCKED);
    make_s1_allow(&u); u.card.slot1_first_usim.app_state = QMI_UIM_APP_ST_READY;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_NOT_DETECTED);
    make_s1_allow(&u); u.card.slot1_first_usim.aid_len = 0U;
    assert(mpss_m2_uim_eval_prov_slot(&u, 1U) == M2_PROV_DENY_BAD_AID);
    printf("  [PASS] slot1 decision table (all 12 deny branches + allow + slot0 independence)\n");

    /* 4. Golden 0x0038 wire vector for GW_SEC (0x02) -> slot 2 */
    uint8_t pkt[64];
    uint32_t plen = 0U;
    const uint8_t *v = NULL;
    uint16_t vl = 0U;
    assert(mpss_m2_uim_encode_change_prov_sess(QMI_UIM_SESS_TYPE_GW_SEC, 2U, AID2, 16U, pkt, sizeof(pkt), &plen));
    assert(plen == 7U + 5U + 21U);
    assert(m1_tlv_find(pkt + 7U, plen - 7U, 0x01U, &v, &vl) && vl == 2U && v[0] == 0x02U && v[1] == 0x01U);
    assert(m1_tlv_find(pkt + 7U, plen - 7U, 0x10U, &v, &vl) && vl == 18U &&
        v[0] == 2U && v[1] == 16U && memcmp(v + 2U, AID2, 16U) == 0);
    assert(!mpss_m2_uim_encode_change_prov_sess(0x01U, 2U, AID2, 16U, pkt, sizeof(pkt), &plen));
    assert(!mpss_m2_uim_encode_change_prov_sess(QMI_UIM_SESS_TYPE_GW_SEC, 3U, AID2, 16U, pkt, sizeof(pkt), &plen));
    assert(!mpss_m2_uim_encode_change_prov_sess(QMI_UIM_SESS_TYPE_GW_SEC, 0U, AID2, 16U, pkt, sizeof(pkt), &plen));
    printf("  [PASS] 0x0038 GW_SEC (0x02) slot=2 golden wire vector & bounds\n");

    /* 5. Slot flag array bounds */
    uint8_t one_slot[2] = { 1U, 1U };
    uint8_t two_bad[3] = { 2U, 1U, 2U };
    assert(m2_uim_parse_slot_flag(one_slot, sizeof(one_slot), 5U, 0U) == 1);
    assert(m2_uim_parse_slot_flag(one_slot, sizeof(one_slot), 5U, 1U) == -1);
    assert(m2_uim_parse_slot_flag(two_bad, sizeof(two_bad), 5U, 1U) == -2);
    printf("  [PASS] m2_uim_parse_slot_flag bounds\n");

    /* 6. Summary formatter privacy check (no AID leaked) */
    struct mpss_m2_state m2;
    memset(&m2, 0, sizeof(m2));
    m2.active = true;
    m2.uim = u;
    char buf[768];
    mpss_m2_format_summary(&m2, buf, sizeof(buf));
    assert(strstr(buf, "a0000000") == NULL && strstr(buf, "A0000000") == NULL);
    printf("  [PASS] summary privacy check\n");
    printf("TEST_W26_DUALSIM_UIM_PROV_HOST_PASS\n");
    return 0;
}
'''


def main() -> int:
    assert PATCH.exists(), f"missing patch: {PATCH}"
    patch_bytes = PATCH.read_bytes()
    assert b"\r" not in patch_bytes, "CRLF in patch!"

    with tempfile.TemporaryDirectory(prefix="w26_dualsim_", dir="/tmp") as td_s:
        td = Path(td_s)
        dry = td / "modem_dry.c"
        dry.write_bytes(MODEM_BASE.read_bytes())
        subprocess.run(["patch", "--dry-run", "--fuzz=0", str(dry), str(PATCH)], check=True)
        print("[1/3] patch --dry-run --fuzz=0 PASS")

        src = td / "hakios_nx789j_modem.c"
        subprocess.run(["patch", "--fuzz=0", "-o", str(src), str(MODEM_BASE), str(PATCH)], check=True)
        if MODEM_EXPECTED:
            assert Path(MODEM_EXPECTED).read_bytes() == src.read_bytes(), "expected modem.c != base+patch"

        # Verify AID scrub covers all 4 app slots in source
        txt = src.read_text(encoding="utf-8")
        for needle in (
            "memset(m2_stats.uim.card.gw_pri_app.aid, 0,",
            "memset(m2_stats.uim.card.slot0_first_usim.aid, 0,",
            "memset(m2_stats.uim.card.gw_sec_app.aid, 0,",
            "memset(m2_stats.uim.card.slot1_first_usim.aid, 0,",
        ):
            assert needle in txt, f"missing AID scrub: {needle}"

        cfile = td / "test_w26_dualsim.c"
        cfile.write_text(HARNESS, encoding="utf-8")
        bin_path = td / "test_w26_dualsim"
        subprocess.run([
            "clang", "-std=gnu11", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            "-DHAKIOS_MODEM_M1_HOST_TEST", "-DHAKIOS_MODEM_M2_HOST_TEST",
            "-I", str(td), str(cfile), "-o", str(bin_path),
        ], check=True)
        subprocess.run([str(bin_path)], check=True)
        print("[2/3] Clang ASan+UBSan PASS")

        bin_gcc = td / "test_w26_dualsim_gcc"
        subprocess.run([
            "gcc", "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
            "-DHAKIOS_MODEM_M1_HOST_TEST", "-DHAKIOS_MODEM_M2_HOST_TEST",
            "-I", str(td), str(cfile), "-o", str(bin_gcc),
        ], check=True)
        subprocess.run([str(bin_gcc)], check=True)
        print("[3/3] GCC -O2 -Werror PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
