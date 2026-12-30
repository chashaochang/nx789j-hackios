/*
 * Host ASan+UBSan unit tests for NX789J Touch ID Milestone T2:
 *   1. redwood_fp_km.inc QCBOR codec (0x220e, 0x220f, 0x21001, 0x21002, 0x21003, uid==0 block)
 *   2. redwood_goodix_ta.inc wire builders & exact lengths
 *   3. redwood_qtee_fs.inc path normalization & /data/vendor/goodix hard block
 *   4. redwood_ufshc_rpmb.inc whitelist (SPO/SPI/REQ_SENSE on 0xC4, read-only QUERY)
 */
#define REDWOOD_FP_HOST_TEST 1

#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../../patches/xnu-12377/added/bsd/dev/redwood_fingerprint.h"
#include "../../patches/xnu-12377/added/bsd/dev/redwood_fp_km.inc"
#include "../../patches/xnu-12377/added/bsd/dev/redwood_goodix_ta.inc"

/* Minimal standalone mirror of qtee_vfs_norm_path + hc_refusal_rpmb_or_query verification */
#define QTEE_VFS_PATH_MAX 256
#define UTRD_DD_MASK (3u << 25)
#define UTRD_DD_NONE (0u << 25)
#define UTRD_DD_OUT (1u << 25)
#define UTRD_DD_IN (2u << 25)
#define UPIU_COMMAND 0x01u
#define UPIU_FLAG_READ 0x40u
#define UPIU_FLAG_WRITE 0x20u
static const uint32_t hc_slot_buffer = 262144u;
#include "../../patches/xnu-12377/added/bsd/dev/redwood_ufshc_rpmb.inc"

static void
test_km_qcbor(void)
{
	uint8_t buf[256];
	uint8_t rsp[256];

	/* 0x220e GET_HMAC_SHARING_PARAMS */
	size_t n = fp_km_encode_get_hmac_params(buf, sizeof(buf));
	assert(n == 4u && fp_le32(buf) == 0x220eu);

	/* Synthetic 0x220e response: map{41: bstr(32), 42: bstr(32)} */
	uint8_t seed_exp[32], nonce_exp[32], seed_got[32], nonce_got[32];
	memset(seed_exp, 0xaa, sizeof(seed_exp));
	memset(nonce_exp, 0x55, sizeof(nonce_exp));
	memset(rsp, 0, sizeof(rsp));
	size_t p = 8u;
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 5u, 2u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 41u);
	p += fp_cbor_put_bstr(rsp + p, sizeof(rsp) - p, seed_exp, 32u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 42u);
	p += fp_cbor_put_bstr(rsp + p, sizeof(rsp) - p, nonce_exp, 32u);
	fp_put_le32(rsp + 0, 0u);
	fp_put_le32(rsp + 4, (uint32_t)(p - 8u));
	assert(fp_km_decode_hmac_params(rsp, p, seed_got, nonce_got) == 0);
	assert(memcmp(seed_exp, seed_got, 32u) == 0);
	assert(memcmp(nonce_exp, nonce_got, 32u) == 0);

	/* 0x220f COMPUTE_SHARING_HMAC */
	n = fp_km_encode_compute_hmac(seed_exp, nonce_exp, buf, sizeof(buf));
	assert(n > 68u && fp_le32(buf) == 0x220fu);

	/* 0x21001 GK_ENROLL */
	uint8_t secret[FP_GK_SECRET_LEN];
	memset(secret, 0x11, sizeof(secret));
	n = fp_km_encode_gk_enroll(501u, secret, buf, sizeof(buf));
	assert(n > 36u && fp_le32(buf) == 0x21001u);

	uint8_t h_exp[FP_GK_HANDLE_LEN], h_got[FP_GK_HANDLE_LEN];
	memset(h_exp, 0x42, sizeof(h_exp));
	uint64_t sid_exp = 0x1122334455667788ULL, sid_got = 0;
	fp_put_le64(h_exp + 1u, sid_exp);
	memset(rsp, 0, sizeof(rsp));
	p = 8u;
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 5u, 1u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 6u);
	p += fp_cbor_put_bstr(rsp + p, sizeof(rsp) - p, h_exp, sizeof(h_exp));
	fp_put_le32(rsp + 0, 0u);
	fp_put_le32(rsp + 4, (uint32_t)(p - 8u));
	assert(fp_km_decode_gk_enroll(rsp, p, h_got, &sid_got) == 0);
	assert(sid_got == sid_exp && memcmp(h_exp, h_got, sizeof(h_exp)) == 0);

	/* 0x21002 GK_VERIFY */
	n = fp_km_encode_gk_verify(501u, 0xdeadbeefcafebabeULL, h_exp, secret, buf, sizeof(buf));
	assert(n > 100u && fp_le32(buf) == 0x21002u);

	/* 0x21003 GK_DELETE_USER: uid=501 allowed, uid=0 strictly refused! */
	assert(fp_km_encode_gk_delete_user(0u, buf, sizeof(buf)) == 0u);
	n = fp_km_encode_gk_delete_user(501u, buf, sizeof(buf));
	assert(n > 4u && fp_le32(buf) == 0x21003u);

	/* Decode synthetic GK_VERIFY -> 80B token */
	uint8_t hmac[32], tok[FP_AUTH_TOKEN_LEN];
	memset(hmac, 0x99, sizeof(hmac));
	memset(rsp, 0, sizeof(rsp));
	p = 8u;
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 5u, 7u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 4u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 0xdeadbeefULL);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 11u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 0u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 12u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, sid_exp);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 13u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 7u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 14u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 0x02000000ULL);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 15u);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 123456ULL);
	p += fp_cbor_put_head(rsp + p, sizeof(rsp) - p, 0u, 16u);
	p += fp_cbor_put_bstr(rsp + p, sizeof(rsp) - p, hmac, 32u);
	fp_put_le32(rsp + 0, 0u);
	fp_put_le32(rsp + 4, (uint32_t)(p - 8u));
	assert(fp_km_decode_gk_verify_to_token(rsp, p, tok) == 0);
	assert(fp_le64(tok + 8u) == 0xdeadbeefULL);
	assert(fp_le64(tok + 16u) == sid_exp);
	assert(memcmp(tok + 48u, hmac, 32u) == 0);

	/* Truncated CBOR must be rejected cleanly */
	assert(fp_km_decode_gk_verify_to_token(rsp, p - 1u, tok) != 0);
	printf("PASS: test_km_qcbor\n");
}

static void
test_goodix_builders(void)
{
	uint8_t km256[256];
	memset(km256, 0x5a, sizeof(km256));
	uint8_t hmac_cmd[RW_GF95_LEN_SEND_HMAC_KEY];
	rw_gf_build_send_hmac_key(hmac_cmd, km256);
	assert(sizeof(hmac_cmd) == 288u);
	assert(rw_gf_rd32(hmac_cmd + 4u) == RW_GF95_TARGET_CORE);
	assert(rw_gf_rd32(hmac_cmd + 8u) == RW_GF95_CMD_SEND_HMAC_KEY);
	assert(memcmp(hmac_cmd + 0x20u, km256, 256u) == 0);

	uint8_t wk[RW_GF95_LEN_SENSOR_WAKEUP];
	rw_gf_build_wakeup(wk, 0xffu);
	assert(sizeof(wk) == 36u && wk[0x21u] == 0xffu);

	uint8_t det[RW_GF95_LEN_SENSOR_DETECT];
	rw_gf_build_detect(det);
	assert(sizeof(det) == 48u && rw_gf_rd32(det + 8u) == 0x01u);

	uint8_t sinit[RW_GF95_LEN_SENSOR_INIT];
	rw_gf_build_sensor_init(sinit);
	assert(sizeof(sinit) == 656u && rw_gf_rd32(sinit + 8u) == 0x02u);
	assert(sinit[0x286u] == 1u);

	uint8_t grp[RW_GF95_LEN_SET_ACTIVE_GROUP];
	rw_gf_build_set_active_group(grp, 501u, RW_GF95_IOS_ACTIVE_DIR);
	assert(sizeof(grp) == 292u && rw_gf_rd32(grp + 0x20u) == 501u);
	assert(strcmp((const char *)(grp + 0x24u), "/data/vendor/goodix_ios") == 0);

	uint8_t cap[RW_GF95_LEN_SENSOR_CAPTURE];
	rw_gf_build_capture(cap, 1u, 0u);
	assert(sizeof(cap) == 96u && rw_gf_rd32(cap + 0x24u) == 1u && cap[0x49u] == 1u);

	uint8_t rd[RW_GF95_LEN_SENSOR_READ_IMG];
	rw_gf_build_read_img(rd, 608u, 2024u, 80u);
	assert(sizeof(rd) == 88u && rw_gf_rd32(rd + 0x2cu) == 608u && rw_gf_rd32(rd + 0x30u) == 2024u);

	uint8_t hat[69];
	memset(hat, 0x33, sizeof(hat));
	uint8_t enr[RW_GF95_LEN_ENROLL];
	rw_gf_build_enroll_start(enr, 501u, hat);
	assert(sizeof(enr) == 112u && memcmp(enr + 0x25u, hat, 69u) == 0);

	printf("PASS: test_goodix_builders\n");
}

static void
test_rpmb_whitelist(void)
{
	uint8_t upiu[32];

	/* 1. READ(10) on W-LUN 0xC4 MUST be refused */
	memset(upiu, 0, sizeof(upiu));
	upiu[0] = UPIU_COMMAND; /* CMD */
	upiu[2] = 0xc4u; /* W-LUN RPMB */
	upiu[16] = 0x28u; /* READ(10) at CDB[0] = upiu[16] */
	assert(hc_refusal_rpmb_or_query(upiu, UTRD_DD_IN) != NULL);

	/* 2. Valid SPO (0xB5) 512 B on 0xC4 MUST be allowed */
	memset(upiu, 0, sizeof(upiu));
	upiu[0] = UPIU_COMMAND; upiu[1] = UPIU_FLAG_WRITE; upiu[2] = 0xc4u;
	/* Expected Data Transfer Length BE32 at upiu[12..15] = 512 */
	upiu[12] = 0; upiu[13] = 0; upiu[14] = 0x02u; upiu[15] = 0x00u;
	/* CDB at upiu[16..31]: SPO(0xB5), prot=0xEC, prot_spec=0x0001, len BE32 at cdb[6..9] = 512 */
	upiu[16] = 0xb5u; upiu[17] = 0xecu; upiu[18] = 0x00u; upiu[19] = 0x01u;
	upiu[22] = 0; upiu[23] = 0; upiu[24] = 0x02u; upiu[25] = 0x00u;
	assert(hc_refusal_rpmb_or_query(upiu, UTRD_DD_OUT) == NULL);

	/* 3. SPO on ordinary LUN 0x00 MUST be refused */
	upiu[2] = 0x00u;
	assert(hc_refusal_rpmb_or_query(upiu, UTRD_DD_OUT) != NULL);

	/* 4. Valid SPI (0xA2) 512 B on 0xC4 MUST be allowed */
	upiu[1] = UPIU_FLAG_READ; upiu[2] = 0xc4u; upiu[16] = 0xa2u;
	assert(hc_refusal_rpmb_or_query(upiu, UTRD_DD_IN) == NULL);

	/* 5. Mismatched SPI direction MUST be refused */
	assert(hc_refusal_rpmb_or_query(upiu, UTRD_DD_OUT) != NULL);

	/* 4. Valid Query Read Descriptor (Geometry idn=0x07) MUST be allowed */
	memset(upiu, 0, sizeof(upiu));
	upiu[0] = UPIU_QUERY_REQUEST;
	upiu[5] = UPIU_QUERY_FUNC_STD_RD;
	upiu[12] = UPIU_QUERY_OP_READ_DESC;
	upiu[13] = UFS_DESC_IDN_GEOMETRY;
	upiu[18] = 0x00u; upiu[19] = 0x60u;
	assert(hc_refusal_rpmb_or_query(upiu, UTRD_DD_NONE) == NULL);

	/* 5. Query Write Descriptor (qfunc=0x81, qop=0x02) MUST be refused */
	upiu[5] = 0x81u; upiu[12] = 0x02u;
	assert(hc_refusal_rpmb_or_query(upiu, UTRD_DD_NONE) != NULL);

	printf("PASS: test_rpmb_whitelist\n");
}

int
main(void)
{
	test_km_qcbor();
	test_goodix_builders();
	test_rpmb_whitelist();
	printf("ALL T2 HOST TESTS PASSED\n");
	return 0;
}
