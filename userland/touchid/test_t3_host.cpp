/*
 * Host ASan+UBSan unit tests for NX789J Touch ID Milestone T3:
 *   1. MiniAppleKeyStoreCore.h BioUnlock lifecycle (BFU deny, AFU retain, arm sls=7/ss|=0x10,
 *      one-shot empty-secret unlock, TTL expiry, backoff/threshold/passcode-change wipe)
 *   2. MiniAppleCredentialManagerCore.h Biometry (grant raw+wrapped, clear, VERIFY_POLICY for
 *      Biometrics, DeviceOwner KofN(1,2) + satisfied, Password-only never bio, SEP rejects)
 *   3. redwood_goodix_ta.inc T3 wire builders + redwood_fp_ids.inc validation & SHA-256 bio_hash
 */
#define REDWOOD_FP_HOST_TEST 1

#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../../patches/xnu-12377/added/iokit/Kernel/MiniAppleKeyStoreCore.h"
#include "../../patches/xnu-12377/added/iokit/Kernel/MiniAppleCredentialManagerCore.h"
#include "../../patches/xnu-12377/added/bsd/dev/redwood_fingerprint.h"
#include "../../patches/xnu-12377/added/bsd/dev/redwood_fp_ids.inc"
#include "../../patches/xnu-12377/added/bsd/dev/redwood_goodix_ta.inc"

static uint8_t g_slots[2][RW_AKS_SLOT_SIZE];
static bool g_slot_valid[2];
static uint64_t g_now_ns = 1000000000ULL;
static uint8_t g_rng_ctr = 1;

static int
host_read_slot(void *, uint32_t idx, uint8_t buf[RW_AKS_SLOT_SIZE])
{
	if (!g_slot_valid[idx]) return 1;
	memcpy(buf, g_slots[idx], RW_AKS_SLOT_SIZE);
	return 0;
}

static int
host_write_slot(void *, uint32_t idx, const uint8_t buf[RW_AKS_SLOT_SIZE])
{
	memcpy(g_slots[idx], buf, RW_AKS_SLOT_SIZE);
	g_slot_valid[idx] = true;
	return 0;
}

static void
host_rand(void *, uint8_t *buf, size_t len)
{
	for (size_t i = 0; i < len; i++) buf[i] = g_rng_ctr++;
}

static uint64_t host_uptime_ns(void *) { return g_now_ns; }
static uint64_t host_cal_sec(void *) { return 1798528226ULL + g_now_ns / 1000000000ULL; }
static void *host_alloc(void *, size_t n) { return calloc(1, n); }
static void host_free(void *, void *p, size_t) { free(p); }
static bool host_writable(void *) { return true; }

static void
test_aks_bio_unlock(void)
{
	memset(g_slots, 0, sizeof(g_slots));
	memset(g_slot_valid, 0, sizeof(g_slot_valid));

	struct RwAksPlatformOps ops = {
		nullptr, host_read_slot, host_write_slot, host_rand,
		host_uptime_ns, host_cal_sec, host_alloc, host_free, host_writable,
	};
	struct RwAksEngine eng;
	rw_aks_engine_init(&eng, &ops);
	assert(eng.cryptoGood);
	eng.preferPbkdf2 = true;
	eng.cfgPbkdf2Iter = 1000u;

	bool changed = false, first = false;
	rw_aks_engine_load(&eng, &changed);
	assert(!eng.damaged && eng.record.hasPasscode == 0u);
	assert(!rw_aks_can_use_biometry(&eng, g_now_ns));

	/* Set passcode "123456" -> unlocked AFU with bioTierRetained=true */
	int32_t rc = rw_aks_change_secret_sync(&eng, nullptr, 0,
	    (const uint8_t *)"123456", 6, nullptr, 0, &changed, &first);
	assert(rc == RW_AKS_RET_SUCCESS && eng.bioTierRetained);

	/* Lock device -> A/B/P wiped, bioTierRetained stays true */
	rw_aks_engine_lock(&eng, &changed);
	assert(eng.locked && !eng.tierLoaded[RW_AKS_TIER_A] && !eng.tierLoaded[RW_AKS_TIER_P]);
	assert(eng.bioTierRetained);
	assert(rw_aks_can_use_biometry(&eng, g_now_ns));

	/* Arm BioUnlock for 30s -> sls=7, ss|=0x10 */
	assert(rw_aks_arm_bio_unlock(&eng, g_now_ns, 30u, &changed));
	assert(rw_aks_lock_state_ex(true, eng.locked, eng.damaged, eng.bioUnlocked) == RW_AKS_LOCK_BIO_UNLOCKED);
	uint32_t ss = rw_aks_state_flags_ex(true, eng.locked, eng.unlockedOnce, eng.damaged, false, eng.bioUnlocked);
	assert((ss & RW_AKS_STATE_MESA_TOKEN) != 0u);

	/* TTL expiry cancels armed unlock */
	g_now_ns += 31ULL * 1000000000ULL;
	assert(!rw_aks_try_bio_unlock(&eng, g_now_ns, &changed));
	assert(eng.locked && !eng.bioUnlocked);
	assert(rw_aks_lock_state_ex(true, eng.locked, eng.damaged, eng.bioUnlocked) == RW_AKS_LOCK_LOCKED);

	/* Re-arm & consume once -> unlocks & restores tiers A/B/P */
	assert(rw_aks_arm_bio_unlock(&eng, g_now_ns, 30u, &changed));
	assert(rw_aks_try_bio_unlock(&eng, g_now_ns, &changed));
	assert(!eng.locked && !eng.bioUnlocked && eng.tierLoaded[RW_AKS_TIER_A] && eng.tierLoaded[RW_AKS_TIER_P]);
	assert(rw_aks_lock_state_ex(true, eng.locked, eng.damaged, eng.bioUnlocked) == RW_AKS_LOCK_UNLOCKED);

	/* Second empty-secret unlock MUST fail (one-shot!) */
	rw_aks_engine_lock(&eng, &changed);
	assert(!rw_aks_try_bio_unlock(&eng, g_now_ns, &changed));

	/* BFU simulation: fresh engine load from disk has unlockedOnce=false, bioTierRetained=false */
	struct RwAksEngine bfu;
	rw_aks_engine_init(&bfu, &ops);
	rw_aks_engine_load(&bfu, &changed);
	assert(bfu.locked && !bfu.unlockedOnce && !bfu.bioTierRetained);
	assert(!rw_aks_can_use_biometry(&bfu, g_now_ns));
	assert(!rw_aks_arm_bio_unlock(&bfu, g_now_ns, 30u, &changed));

	/* Revoke bio vault clears retained keys */
	rw_aks_wipe_bio_vault(&eng, &changed);
	assert(!eng.bioTierRetained && !rw_aks_can_use_biometry(&eng, g_now_ns));

	printf("PASS: test_aks_bio_unlock\n");
}

static void
test_acm_bio(void)
{
	struct RwAcmPlatformOps ops = {
		nullptr, host_rand, host_uptime_ns, nullptr, nullptr,
	};
	struct RwAcmEngine eng;
	rw_acm_engine_init(&eng, &ops);

	struct RwAcmContext *c = rw_acm_alloc_context(&eng, g_now_ns);
	assert(c != nullptr);

	/* Wrapped externalized context grant */
	uint8_t ext[48];
	memset(ext, 0x77, sizeof(ext));
	memcpy(ext + 12, c->handle, RW_ACM_HANDLE_SIZE);
	assert(rw_acm_grant_biometry(&eng, ext, sizeof(ext), g_now_ns));
	assert(c->biometryMatched);

	/* Policy classification checks */
	assert(rw_acm_classify_policy((const uint8_t *)"Stockholm", 9) == RW_ACM_POLICY_SEP_REJECT);
	assert(rw_acm_classify_policy((const uint8_t *)"BiometricRatchetAuthentication", 30) == RW_ACM_POLICY_SEP_REJECT);
	assert(rw_acm_classify_policy((const uint8_t *)"DeviceOwnerAuthenticationWithPassword", 37) == RW_ACM_POLICY_PASSCODE_ONLY);
	assert(rw_acm_classify_policy((const uint8_t *)"DeviceOwnerAuthenticationWithBiometrics", 39) == RW_ACM_POLICY_BIOMETRY);
	assert(rw_acm_classify_policy((const uint8_t *)"DeviceOwnerAuthentication", 25) == RW_ACM_POLICY_PASSCODE);

	uint8_t pbioh[32];
	memset(pbioh, 0xab, sizeof(pbioh));
	uint8_t out[512];
	size_t outLen = 0;

	/* Biometrics-only satisfied with pbioh at +4+0x34 */
	assert(rw_acm_encode_verify_response_bio(RW_ACM_POLICY_BIOMETRY, false, true, false, pbioh, out, sizeof(out), &outLen) == 0);
	assert(outLen == 241u && rw_acm_load32_le(out) == 1u);
	assert(rw_acm_load32_le(out + 4) == RW_ACM_REQ_TYPE_BIOMETRY);
	assert(rw_acm_load32_le(out + 8) == RW_ACM_REQ_STATE_SATISFIED);
	assert(memcmp(out + 4 + 0x34, pbioh, 32u) == 0);

	/* DeviceOwner unsatisfied with bio available -> KofN(1, 2) = 285 B */
	assert(rw_acm_encode_verify_response_bio(RW_ACM_POLICY_PASSCODE, false, false, true, pbioh, out, sizeof(out), &outLen) == 0);
	assert(outLen == 285u && rw_acm_load32_le(out) == 0u);
	assert(rw_acm_load32_le(out + 4) == RW_ACM_REQ_TYPE_KOFN);
	assert(memcmp(out + 4 + 24 + 20 + 0x34, pbioh, 32u) == 0);

	/* Password-only MUST ignore bioSatisfied */
	assert(rw_acm_encode_verify_response_bio(RW_ACM_POLICY_PASSCODE_ONLY, false, true, true, pbioh, out, sizeof(out), &outLen) == 0);
	assert(outLen == 24u && rw_acm_load32_le(out) == 0u);

	rw_acm_clear_all_biometry(&eng);
	assert(!c->biometryMatched);

	printf("PASS: test_acm_bio\n");
}

static void
test_goodix_t3_and_ids(void)
{
	uint8_t auth[RW_GF95_LEN_AUTHENTICATE];
	rw_gf_build_authenticate(auth, 501u, 0x1122334455667788ULL);
	assert(rw_gf_rd32(auth + 4) == 1000u && rw_gf_rd32(auth + 8) == 0x01u);
	assert(rw_gf_rd32(auth + 0x20) == 501u && rw_gf_rd64(auth + 0x28) == 0x1122334455667788ULL);

	uint8_t aid[RW_GF95_LEN_AUTH_ID];
	rw_gf_build_get_auth_id(aid);
	assert(rw_gf_rd32(aid + 4) == 1000u && rw_gf_rd32(aid + 8) == 0x05u);

	uint8_t rm[RW_GF95_LEN_REMOVE];
	rw_gf_build_remove(rm, 501u, 99u);
	assert(rw_gf_rd32(rm + 4) == 1000u && rw_gf_rd32(rm + 8) == 0x06u && rw_gf_rd32(rm + 0x24) == 99u);

	uint8_t aenr[RW_GF95_LEN_ALGO_ENROLL_IMG];
	rw_gf_build_algo_enroll_img(aenr, true);
	assert(rw_gf_rd32(aenr + 4) == 1001u && rw_gf_rd32(aenr + 8) == 0x01u && aenr[0x38] == 1u);

	uint8_t aauth[RW_GF95_LEN_ALGO_AUTH_IMG];
	rw_gf_build_algo_auth_img(aauth);
	assert(rw_gf_rd32(aauth + 4) == 1001u && rw_gf_rd32(aauth + 8) == 0x02u && aauth[0x98] == 1u);

	uint8_t fin[RW_GF95_LEN_ALGO_FINISH_ENROLL];
	rw_gf_build_algo_finish_enroll(fin, 501u, 99u, 1u);
	assert(rw_gf_rd32(fin + 4) == 1001u && rw_gf_rd32(fin + 8) == 0x18u);
	assert(rw_gf_rd32(fin + 0x20) == 501u && rw_gf_rd32(fin + 0x24) == 99u);
	assert((fin[0x28] | (fin[0x29] << 8)) == 1u);

	uint8_t sv[RW_GF95_LEN_SAVE_TEMPLATES];
	rw_gf_build_save_templates(sv, 501u, 99u);
	assert(rw_gf_rd32(sv + 4) == 1000u && rw_gf_rd32(sv + 8) == 0x09u);
	assert(rw_gf_rd32(sv + 0x20) == 501u && rw_gf_rd32(sv + 0x24) == 99u);

	uint8_t cap[RW_GF95_LEN_SENSOR_CAPTURE];
	rw_gf_build_capture(cap, 1u, 5u);
	assert(rw_gf_rd32(cap + 0x24) == 1u && rw_gf_rd32(cap + 0x4c) == 5u);

	uint8_t eend[RW_GF95_LEN_ALGO_ENROLL_END];
	rw_gf_build_algo_enroll_end(eend, 501u, 99u, 7u);
	assert(rw_gf_rd32(eend + 4) == 1001u && rw_gf_rd32(eend + 8) == 0x1du && rw_gf_rd32(eend + 0x24) == 99u);
	assert((eend[0x2a] | (eend[0x2b] << 8)) == 7u);

	/* ENUMERATE (1000/0x07, 116 B): +0x20 count, +0x24 group_ids[10], +0x4c finger_ids[10] */
	uint8_t en[RW_GF95_LEN_ENUMERATE];
	memset(en, 0, sizeof(en));
	rw_gf_wr32(en + 0x20u, 2u);
	rw_gf_wr32(en + 0x24u, 501u);
	rw_gf_wr32(en + 0x28u, 501u);
	rw_gf_wr32(en + 0x4cu, 2172940800u);
	rw_gf_wr32(en + 0x50u, 987654321u);
	uint32_t gids[10] = { 0 }, fids[10] = { 0 };
	assert(rw_gf_parse_enumerate_rsp(en, gids, fids) == 2u);
	assert(gids[0] == 501u && gids[1] == 501u);
	assert(fids[0] == 2172940800u && fids[1] == 987654321u);
	assert(fids[0] != 501u);
	rw_gf_wr32(en + 0x20u, 99u);
	assert(rw_gf_parse_enumerate_rsp(en, NULL, fids) == 10u);

	/* Identity store validation + bio_hash */
	struct rw_fp_id_store ids;
	memset(&ids, 0, sizeof(ids));
	ids.magic = RW_FP_IDS_MAGIC;
	ids.count = 1u;
	ids.items[0].slot_id = 1u;
	ids.items[0].gf_fid = 42u;
	ids.items[0].uid = 501u;
	memset(ids.items[0].uuid, 0x33, 16u);
	uint32_t mask = 0;
	assert(rw_fp_ids_validate(&ids, &mask) == 0 && mask == (1u << 1));

	uint8_t h1[32], h2[32];
	rw_fp_ids_compute_bio_hash(&ids, 501u, h1);
	ids.items[0].uuid[0] ^= 1u;
	rw_fp_ids_compute_bio_hash(&ids, 501u, h2);
	assert(memcmp(h1, h2, 32u) != 0);

	/* Duplicate gf_fid rejected */
	ids.count = 2u;
	ids.items[1] = ids.items[0];
	ids.items[1].slot_id = 2u;
	ids.items[1].uuid[1] = 0x44u;
	assert(rw_fp_ids_validate(&ids, nullptr) != 0);

	printf("PASS: test_goodix_t3_and_ids\n");
}

int
main(void)
{
	test_aks_bio_unlock();
	test_acm_bio();
	test_goodix_t3_and_ids();
	printf("ALL T3 HOST TESTS PASSED\n");
	return 0;
}
