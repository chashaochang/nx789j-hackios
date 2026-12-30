#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "bkdm1_policy.h"
#include "bkdm1_alignment.h"

int
main(void)
{
	/* SKS lockout transitions */
	assert(bkdm1_sks_lockout_state(false, 0, 0, false, true, true) == kBKSKSStateUnavailable);
	assert(bkdm1_sks_lockout_state(true, kBKPolicyAKSFlagNoPin, 0, false, true, true) == kBKSKSStateUnavailable);
	assert(bkdm1_sks_lockout_state(true, kBKPolicyAKSFlagLocked, 0, false, true, true) == kBKSKSStateBeforeFirstUnlock);
	assert(bkdm1_sks_lockout_state(true, kBKPolicyAKSFlagBeenUnlocked, 0, false, true, true) == kBKSKSStateHealthyDefault);
	assert(bkdm1_sks_lockout_state(true, kBKPolicyAKSFlagBeenUnlocked | kBKPolicyAKSFlagThreshold, 0, false, true, true) == kBKSKSStatePasscodeLockout);
	assert(bkdm1_sks_lockout_state(true, kBKPolicyAKSFlagBeenUnlocked, 15, false, true, true) == kBKSKSStatePasscodeLockout);
	assert(bkdm1_sks_lockout_state(true, kBKPolicyAKSFlagBeenUnlocked, 0, true, true, true) == kBKSKSStateBioLockout);
	assert(bkdm1_sks_is_locked_out(kBKSKSStateBioLockout) == true);
	assert(bkdm1_sks_is_locked_out(kBKSKSStateHealthyDefault) == false);

	/* Enrollment rollback invariant */
	struct bkdm1_policy_ident local[1] = { { .uid = 501, .uuid = { 1 } } };
	struct bkdm1_policy_ident drv_ok[2] = { { .uid = 501, .uuid = { 1 } }, { .uid = 501, .uuid = { 2 } } };
	struct bkdm1_policy_ident drv_bad[2] = { { .uid = 501, .uuid = { 3 } }, { .uid = 501, .uuid = { 2 } } };
	uint8_t fresh[16] = { 2 };
	assert(bkdm1_enroll_rollback_authorized(501, fresh, local, 1, drv_ok, 2) == true);
	assert(bkdm1_enroll_rollback_authorized(501, fresh, local, 1, drv_bad, 2) == false);
	assert(bkdm1_enroll_rollback_authorized(501, fresh, local, 1, local, 1) == false);

	/* Catalog flags & UUID sync */
	assert(bkdm1_catalog_flags_on_clear(kBKPolicyCatalogPresent | kBKPolicyCatalogLoaded | kBKPolicyCatalogDirty) ==
	    (kBKPolicyCatalogPresent | kBKPolicyCatalogDirty));
	assert(bkdm1_catacomb_uuid_needs_persist(false, NULL, fresh) == true);
	assert(bkdm1_catacomb_uuid_needs_persist(true, fresh, fresh) == false);

	/* Alignment packet */
	uint8_t pkt[BKDM1_ALIGNMENT_BYTES];
	bkdm1_build_alignment_packet(pkt, 1, false);
	assert((uint16_t)(pkt[0] | (pkt[1] << 8)) == BKDM1_ALIGNMENT_BYTES);
	assert((int16_t)(pkt[4] | (pkt[5] << 8)) == 1);
	assert((int16_t)(pkt[6] | (pkt[7] << 8)) == 0);
	bkdm1_consume_alignment_new_node(pkt);
	assert((int16_t)(pkt[6] | (pkt[7] << 8)) == -1);

	printf("ALL T4 POLICY HOST TESTS PASSED\n");
	return 0;
}
