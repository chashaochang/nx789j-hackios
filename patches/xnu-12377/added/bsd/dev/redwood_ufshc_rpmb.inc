/*
 * redwood_ufshc_rpmb.inc -- Narrow UFS RPMB W-LUN (0xC4) SCSI SPO/SPI/REQUEST SENSE
 * and read-only UFS Query Read Descriptor support for the QTEE RPMB listener (lid 0x2000).
 *
 * Adapted from K90 annibale_ufshc_rpmb.inc for NX789J (SM8750).
 * Ordinary LUN READ/WRITE paths remain strictly governed by hc_refusal_ext().
 */

#ifndef _REDWOOD_UFSHC_RPMB_INC_
#define _REDWOOD_UFSHC_RPMB_INC_

#define UPIU_QUERY_REQUEST      0x16u
#define UPIU_QUERY_RESPONSE     0x36u
#define UPIU_QUERY_FUNC_STD_RD  0x01u
#define UPIU_QUERY_OP_READ_DESC 0x01u

#define UFS_DESC_IDN_DEVICE     0x00u
#define UFS_DESC_IDN_UNIT       0x02u
#define UFS_DESC_IDN_GEOMETRY   0x07u

#define UFS_WLUN_RPMB           0xc4u
#define UFS_RPMB_FRAME_SIZE     512u

/* Allow only single 512 B frames until Geometry descriptor supplies bRPMB_ReadWriteSize. */
static uint32_t hc_rpmb_max_bytes = UFS_RPMB_FRAME_SIZE;

static bool
hc_rpmb_valid_length(uint32_t len)
{
	return len != 0u && len <= hc_rpmb_max_bytes && len <= hc_slot_buffer &&
	       (len % UFS_RPMB_FRAME_SIZE) == 0u;
}

static const char *
hc_refusal_rpmb_or_query(const uint8_t *upiu, uint32_t dw0)
{
	uint8_t tx = upiu[0] & 0x3fu;
	uint32_t dd = dw0 & UTRD_DD_MASK;

	if (tx == UPIU_QUERY_REQUEST) {
		uint8_t qfunc = upiu[5];
		uint8_t qop = upiu[12];
		uint8_t idn = upiu[13];
		uint8_t idx = upiu[14];
		uint16_t dlen = ((uint16_t)upiu[18] << 8) | upiu[19];

		if (dd != UTRD_DD_NONE) {
			return "QUERY REQUEST with unexpected data direction";
		}
		if (qfunc != UPIU_QUERY_FUNC_STD_RD) {
			return "QUERY REQUEST with non-read query function";
		}
		if (qop != UPIU_QUERY_OP_READ_DESC) {
			return "QUERY REQUEST other than standard READ DESCRIPTOR";
		}
		if (dlen == 0u || dlen > 255u) {
			return "QUERY READ DESCRIPTOR with invalid length";
		}
		if (idn == UFS_DESC_IDN_DEVICE || idn == UFS_DESC_IDN_GEOMETRY) {
			return idx == 0u ? NULL : "QUERY READ DESCRIPTOR non-zero index";
		}
		if (idn == UFS_DESC_IDN_UNIT) {
			return idx == UFS_WLUN_RPMB ? NULL : "QUERY READ UNIT DESCRIPTOR not for RPMB";
		}
		return "QUERY READ DESCRIPTOR for unpermitted IDN";
	}

	if (tx == UPIU_COMMAND && upiu[2] == UFS_WLUN_RPMB) {
		const uint8_t *cdb = upiu + 16;
		uint32_t expected = ((uint32_t)upiu[12] << 24) | ((uint32_t)upiu[13] << 16) |
		    ((uint32_t)upiu[14] << 8) | upiu[15];
		uint32_t cdb_len = ((uint32_t)cdb[6] << 24) | ((uint32_t)cdb[7] << 16) |
		    ((uint32_t)cdb[8] << 8) | cdb[9];

		if (upiu[4] & 0x0fu) {
			return "RPMB command not in SCSI command set";
		}
		if (cdb[0] == 0xa2u) { /* SECURITY PROTOCOL IN */
			if (dd != UTRD_DD_IN || (upiu[1] & UPIU_FLAG_READ) == 0u ||
			    (upiu[1] & UPIU_FLAG_WRITE) != 0u) {
				return "RPMB SPI with wrong data direction or flags";
			}
			if (cdb[1] != 0xecu || cdb[2] != 0x00u || cdb[3] != 0x01u) {
				return "RPMB SPI with invalid security protocol header";
			}
			if (!hc_rpmb_valid_length(expected) || cdb_len != expected) {
				return "RPMB SPI with invalid transfer length";
			}
			return NULL;
		}
		if (cdb[0] == 0xb5u) { /* SECURITY PROTOCOL OUT */
			if (dd != UTRD_DD_OUT || (upiu[1] & UPIU_FLAG_WRITE) == 0u ||
			    (upiu[1] & UPIU_FLAG_READ) != 0u) {
				return "RPMB SPO with wrong data direction or flags";
			}
			if (cdb[1] != 0xecu || cdb[2] != 0x00u || cdb[3] != 0x01u) {
				return "RPMB SPO with invalid security protocol header";
			}
			if (!hc_rpmb_valid_length(expected) || cdb_len != expected) {
				return "RPMB SPO with invalid transfer length";
			}
			return NULL;
		}
		if (cdb[0] == 0x03u) { /* REQUEST SENSE */
			if (dd != UTRD_DD_IN || (upiu[1] & UPIU_FLAG_READ) == 0u ||
			    (upiu[1] & UPIU_FLAG_WRITE) != 0u || expected == 0u || expected > 252u) {
				return "RPMB REQUEST SENSE with invalid flags or length";
			}
			return NULL;
		}
		return "unpermitted SCSI op on RPMB W-LUN";
	}

	return "unexpected RPMB or QUERY command";
}

#ifdef KERNEL

static int
hc_rpmb_wait_done(struct hc_slot *s, const char *what)
{
	uint64_t started = mach_absolute_time();
	uint32_t bit = 1u << s->number;

	while ((hc_read(UFSHC_UTRLDBR) & bit) != 0u && hc_us_since(started) < hc_spin_us) {
		__builtin_arm_yield();
	}
	if ((hc_read(UFSHC_UTRLDBR) & bit) != 0u) {
		struct timespec ts = { 0, 2 * 1000 * 1000 }; /* 2 ms poll interval */
		lck_mtx_lock(&hc_lock);
		hc_sleeps++;
		while ((hc_read(UFSHC_UTRLDBR) & bit) != 0u) {
			(void)msleep(s, &hc_lock, PRIBIO, "ufshc-rpmb", &ts);
			if (hc_us_since(started) > TIMEOUT_MS * 1000ULL) {
				break;
			}
		}
		lck_mtx_unlock(&hc_lock);
	}
	if ((hc_read(UFSHC_UTRLDBR) & bit) != 0u) {
		hc_say("ufs: native: slot %u (%s) timed out (DBR %08x IS %08x)\n",
		    s->number, what, hc_read(UFSHC_UTRLDBR), hc_read(UFSHC_IS));
		hc_off();
		return ETIMEDOUT;
	}
	__asm__ volatile ("dsb sy" ::: "memory");
	return 0;
}

/* ---- Lazy, zero-boot-overhead 1-slot synchronous polled RPMB engine ---- */

#define HC_RPMB_SLAB_SIZE   49152u  /* 3 * 16K: +0x0000 1K UTRL, +0x1000 2K UCD, +0x2000 32K data */
#define HC_RPMB_UCD_OFF     0x1000u
#define HC_RPMB_DATA_OFF    0x2000u
#define HC_RPMB_MAX_DATA    32768u  /* 64 * 512 B RPMB frames (UFS 4.0 rel_wr_sec_c = 64) */

struct hc_rpmb_saved {
	uint32_t lo;
	uint32_t hi;
	uint32_t cnr;
	bool     swapped;
};

static vm_offset_t rpmb_hc_va;
static uint8_t    *rpmb_slab_va;
static uint64_t    rpmb_slab_pa;

static inline uint32_t
hc_rpmb_rd(uint32_t off)
{
	return *(volatile uint32_t *)(rpmb_hc_va + off);
}

static inline void
hc_rpmb_wr(uint32_t off, uint32_t val)
{
	__asm__ volatile ("dsb sy" ::: "memory");
	*(volatile uint32_t *)(rpmb_hc_va + off) = val;
	__asm__ volatile ("dsb sy" ::: "memory");
}

static int
hc_rpmb_lazy_init(void)
{
	if (rpmb_hc_va == 0) {
		rpmb_hc_va = (hc != 0) ? hc :
		    ((ufs_v24_hc != 0) ? ufs_v24_hc : ml_io_map(UFSHC_PHYS, UFSHC_SIZE));
		if (rpmb_hc_va == 0) {
			return ENXIO;
		}
	}
	if (rpmb_slab_va == NULL) {
		vm_offset_t va = 0;
		if (kmem_alloc_contig(kernel_map, &va, HC_RPMB_SLAB_SIZE, PAGE_MASK, 0, 0,
		    KMA_KOBJECT | KMA_ZERO | KMA_DATA, VM_KERN_MEMORY_IOKIT) != KERN_SUCCESS) {
			return ENOMEM;
		}
		uint64_t pa = kvtophys(va);
		if (pa == 0ULL || (pa & 0x3ffULL) != 0ULL) {
			kmem_free(kernel_map, va, HC_RPMB_SLAB_SIZE);
			return EFAULT;
		}
		rpmb_slab_va = (uint8_t *)va;
		rpmb_slab_pa = pa;
		hc_say("ufs: rpmb: lazy 1-slot slab ready pa=%#llx sz=%u\n",
		    (unsigned long long)rpmb_slab_pa, HC_RPMB_SLAB_SIZE);
	}
	return 0;
}

static int
hc_rpmb_swap_in(struct hc_rpmb_saved *sv)
{
	bzero(sv, sizeof(*sv));
	int e = hc_rpmb_lazy_init();
	if (e != 0) {
		return e;
	}
	if (hc_dead || hc_closed) {
		return ENXIO;
	}
	if ((hc_rpmb_rd(UFSHC_HCE) & 1u) == 0u ||
	    (hc_rpmb_rd(UFSHC_HCS) & (HCS_DP | HCS_UTRLRDY)) != (HCS_DP | HCS_UTRLRDY) ||
	    (hc_rpmb_rd(UFSHC_UTRLRSR) & 1u) == 0u ||
	    hc_rpmb_rd(UFSHC_UTRLDBR) != 0u) {
		hc_say("ufs: rpmb: HC not idle (hce=%#x hcs=%#x rsr=%#x db=%#x)\n",
		    hc_rpmb_rd(UFSHC_HCE), hc_rpmb_rd(UFSHC_HCS),
		    hc_rpmb_rd(UFSHC_UTRLRSR), hc_rpmb_rd(UFSHC_UTRLDBR));
		return EBUSY;
	}
	sv->lo = hc_rpmb_rd(UFSHC_UTRLBA);
	sv->hi = hc_rpmb_rd(UFSHC_UTRLBAU);
	sv->cnr = hc_rpmb_rd(UFSHC_UTRLCNR);

	boolean_t istate = ml_set_interrupts_enabled(FALSE);
	hc_rpmb_wr(UFSHC_UTRLRSR, 0u);
	uint64_t t0 = mach_absolute_time();
	while ((hc_rpmb_rd(UFSHC_UTRLRSR) & 1u) != 0u && hc_us_since(t0) < 5000ULL) {
		__builtin_arm_yield();
	}
	if ((hc_rpmb_rd(UFSHC_UTRLRSR) & 1u) != 0u) {
		hc_rpmb_wr(UFSHC_UTRLRSR, 1u);
		ml_set_interrupts_enabled(istate);
		return EBUSY;
	}
	hc_rpmb_wr(UFSHC_UTRLBA, (uint32_t)rpmb_slab_pa);
	hc_rpmb_wr(UFSHC_UTRLBAU, (uint32_t)(rpmb_slab_pa >> 32));
	hc_rpmb_wr(UFSHC_UTRLRSR, 1u);
	uint32_t lo_rb = hc_rpmb_rd(UFSHC_UTRLBA);
	uint32_t hi_rb = hc_rpmb_rd(UFSHC_UTRLBAU);
	uint32_t rsr_rb = hc_rpmb_rd(UFSHC_UTRLRSR);
	if (lo_rb != (uint32_t)rpmb_slab_pa || hi_rb != (uint32_t)(rpmb_slab_pa >> 32) ||
	    (rsr_rb & 1u) == 0u) {
		hc_rpmb_wr(UFSHC_UTRLRSR, 0u);
		hc_rpmb_wr(UFSHC_UTRLBA, sv->lo);
		hc_rpmb_wr(UFSHC_UTRLBAU, sv->hi);
		hc_rpmb_wr(UFSHC_UTRLRSR, 1u);
		ml_set_interrupts_enabled(istate);
		return EIO;
	}
	ml_set_interrupts_enabled(istate);
	sv->swapped = true;
	return 0;
}

static void
hc_rpmb_swap_out(struct hc_rpmb_saved *sv)
{
	if (!sv->swapped) {
		return;
	}
	uint64_t t0 = mach_absolute_time();
	while (hc_rpmb_rd(UFSHC_UTRLDBR) != 0u && hc_us_since(t0) < 1000000ULL) {
		delay(50u);
	}
	if (hc_rpmb_rd(UFSHC_UTRLDBR) != 0u &&
	    hc_rpmb_rd(UFSHC_UTRLBA) == (uint32_t)rpmb_slab_pa &&
	    hc_rpmb_rd(UFSHC_UTRLBAU) == (uint32_t)(rpmb_slab_pa >> 32)) {
		hc_rpmb_wr(UFSHC_UTRLCLR, 0u);
		t0 = mach_absolute_time();
		while (hc_rpmb_rd(UFSHC_UTRLDBR) != 0u && hc_us_since(t0) < 1000000ULL) {
			delay(50u);
		}
	}
	uint32_t cnr_ours = hc_rpmb_rd(UFSHC_UTRLCNR) & ~sv->cnr;
	if (cnr_ours != 0u) {
		hc_rpmb_wr(UFSHC_UTRLCNR, cnr_ours);
	}
	boolean_t istate = ml_set_interrupts_enabled(FALSE);
	hc_rpmb_wr(UFSHC_UTRLRSR, 0u);
	t0 = mach_absolute_time();
	while ((hc_rpmb_rd(UFSHC_UTRLRSR) & 1u) != 0u && hc_us_since(t0) < 5000ULL) {
		__builtin_arm_yield();
	}
	hc_rpmb_wr(UFSHC_UTRLBA, sv->lo);
	hc_rpmb_wr(UFSHC_UTRLBAU, sv->hi);
	hc_rpmb_wr(UFSHC_UTRLRSR, 1u);
	ml_set_interrupts_enabled(istate);
	sv->swapped = false;
}

static int
hc_rpmb_exec_slot0(const uint8_t upiu[32], uint32_t dw0,
    uint8_t *data, uint32_t data_len, bool is_out,
    uint8_t *rsp_out, uint32_t rsp_cap, const char *what)
{
	const char *why = hc_refusal_rpmb_or_query(upiu, dw0);
	if (why != NULL) {
		hc_say("ufs: rpmb: REFUSED %s: %s\n", what, why);
		return EPERM;
	}
	if (data_len > HC_RPMB_MAX_DATA) {
		return EINVAL;
	}

	volatile uint32_t *utrd = (volatile uint32_t *)(void *)rpmb_slab_va;
	volatile uint32_t *ucd = (volatile uint32_t *)(void *)(rpmb_slab_va + HC_RPMB_UCD_OFF);
	uint8_t *dbuf = rpmb_slab_va + HC_RPMB_DATA_OFF;
	uint64_t ucd_pa = rpmb_slab_pa + HC_RPMB_UCD_OFF;
	uint64_t data_pa = rpmb_slab_pa + HC_RPMB_DATA_OFF;

	bzero(rpmb_slab_va, HC_RPMB_DATA_OFF);
	if (data_len > 0u) {
		if (is_out) {
			memcpy(dbuf, data, data_len);
		} else {
			bzero(dbuf, data_len);
		}
	}

	uint8_t *ucd_b = (uint8_t *)(uintptr_t)ucd;
	memcpy(ucd_b, upiu, 32u);
	uint32_t n_prd = 0u;
	if (data_len > 0u) {
		volatile uint32_t *prd = ucd + UCD_PRDT / 4;
		prd[0] = (uint32_t)data_pa;
		prd[1] = (uint32_t)(data_pa >> 32);
		prd[2] = 0u;
		prd[3] = data_len - 1u;
		n_prd = 1u;
	}

	utrd[0] = dw0;
	utrd[1] = 0u;
	utrd[2] = OCS_INVALID;
	utrd[3] = 0u;
	utrd[4] = (uint32_t)ucd_pa;
	utrd[5] = (uint32_t)(ucd_pa >> 32);
	utrd[6] = ((UCD_RESPONSE / 4) << 16) | (UCD_RESPONSE / 4);
	utrd[7] = ((UCD_PRDT / 4) << 16) | n_prd;

	FlushPoC_DcacheRegion((vm_offset_t)rpmb_slab_va, HC_RPMB_SLAB_SIZE);
	__asm__ volatile ("dsb sy" ::: "memory");

	hc_rpmb_wr(UFSHC_UTRLDBR, 1u);
	uint64_t t0 = mach_absolute_time();
	while ((hc_rpmb_rd(UFSHC_UTRLDBR) & 1u) != 0u && hc_us_since(t0) < 2000000ULL) {
		delay(50u);
	}
	if ((hc_rpmb_rd(UFSHC_UTRLDBR) & 1u) != 0u) {
		hc_say("ufs: rpmb: %s TIMEOUT\n", what);
		return ETIMEDOUT;
	}

	FlushPoC_DcacheRegion((vm_offset_t)rpmb_slab_va, HC_RPMB_SLAB_SIZE);
	__asm__ volatile ("dsb sy" ::: "memory");

	uint32_t ocs = utrd[2] & 0xffu;
	if (ocs != OCS_SUCCESS) {
		hc_say("ufs: rpmb: %s bad OCS=%#x\n", what, ocs);
		return EIO;
	}
	if (rsp_out != NULL && rsp_cap > 0u) {
		uint32_t ncpy = rsp_cap < UCD_RESPONSE ? rsp_cap : UCD_RESPONSE;
		memcpy(rsp_out, (const void *)(rpmb_slab_va + HC_RPMB_UCD_OFF + UCD_RESPONSE), ncpy);
	}
	if (data_len > 0u && !is_out) {
		memcpy(data, dbuf, data_len);
	}
	return 0;
}

static int
ufshc_query_read_desc_direct(uint8_t idn, uint8_t idx, uint8_t *out, uint16_t max_len, uint16_t *actual_len)
{
	uint8_t upiu[32] = { 0 };
	uint8_t rsp[64] = { 0 };
	upiu[0] = UPIU_QUERY_REQUEST;
	upiu[3] = 0u; /* slot 0 */
	upiu[5] = UPIU_QUERY_FUNC_STD_RD;
	upiu[12] = UPIU_QUERY_OP_READ_DESC;
	upiu[13] = idn;
	upiu[14] = idx;
	upiu[18] = (uint8_t)(max_len >> 8);
	upiu[19] = (uint8_t)max_len;
	int e = hc_rpmb_exec_slot0(upiu, UTRD_CT_UFS | UTRD_DD_NONE, NULL, 0u, false,
	    rsp, sizeof(rsp), "QUERY READ DESC");
	if (e != 0) {
		return e;
	}
	if ((rsp[0] & 0x3fu) != UPIU_QUERY_RESPONSE || rsp[6] != 0u) {
		hc_say("ufs: rpmb: QUERY READ DESC idn=%u idx=%#x bad rsp=%02x qresp=%02x\n",
		    idn, idx, rsp[0], rsp[6]);
		return EIO;
	}
	uint16_t seg_len = ((uint16_t)rsp[10] << 8) | rsp[11];
	if (seg_len > max_len) {
		seg_len = max_len;
	}
	if (seg_len > 32u) {
		/* Re-copy full response if descriptor > 32 B */
		uint8_t full_rsp[320] = { 0 };
		uint32_t want = 32u + seg_len;
		if (want > sizeof(full_rsp)) {
			want = sizeof(full_rsp);
		}
		memcpy(full_rsp, (const void *)(rpmb_slab_va + HC_RPMB_UCD_OFF + UCD_RESPONSE), want);
		memcpy(out, full_rsp + 32u, seg_len);
	} else {
		memcpy(out, rsp + 32u, seg_len);
	}
	if (actual_len != NULL) {
		*actual_len = seg_len;
	}
	return 0;
}

static int
ufshc_rpmb_request_sense_direct(void)
{
	uint8_t upiu[32] = { 0 };
	uint8_t sense[18] = { 0 };
	upiu[0] = UPIU_COMMAND;
	upiu[1] = UPIU_FLAG_READ;
	upiu[2] = UFS_WLUN_RPMB;
	upiu[3] = 0u;
	upiu[15] = 18u;
	upiu[16] = 0x03u; /* REQUEST SENSE */
	upiu[20] = 18u;
	return hc_rpmb_exec_slot0(upiu, UTRD_CT_UFS | UTRD_DD_IN, sense, 18u, false,
	    NULL, 0u, "RPMB REQUEST SENSE");
}

static int
ufshc_query_read_desc(uint8_t idn, uint8_t idx, uint8_t *out, uint16_t max_len, uint16_t *actual_len)
{
	struct hc_slot *s;
	struct hc_cmd c;
	volatile const uint8_t *r;
	uint16_t seg_len;
	int e;

	if (!hc_usable || !hc_in || hc_dead || hc_closed) {
		return ENXIO;
	}
	if (out == NULL || max_len == 0u || max_len > 255u) {
		return EINVAL;
	}
	s = hc_take(true);
	if (s == NULL) {
		return ENXIO;
	}

	bzero(&c, sizeof(c));
	c.upiu[0] = UPIU_QUERY_REQUEST;
	c.upiu[3] = (uint8_t)s->number;
	c.upiu[5] = UPIU_QUERY_FUNC_STD_RD;
	c.upiu[12] = UPIU_QUERY_OP_READ_DESC;
	c.upiu[13] = idn;
	c.upiu[14] = idx;
	c.upiu[18] = (uint8_t)(max_len >> 8);
	c.upiu[19] = (uint8_t)max_len;
	c.dw0 = UTRD_CT_UFS | UTRD_DD_NONE;

	e = hc_place(s, &c, 0u);
	if (e == 0) {
		e = hc_ring(s);
	}
	if (e == 0) {
		e = hc_rpmb_wait_done(s, "QUERY READ DESC");
	}
	if (e == 0) {
		uint32_t ocs = s->utrd[2] & 0xffu;
		r = (volatile const uint8_t *)s->ucd + UCD_RESPONSE;
		if (ocs != OCS_SUCCESS || (r[0] & 0x3fu) != UPIU_QUERY_RESPONSE ||
		    r[3] != s->number || r[6] != 0u) {
			hc_say("ufs: native: QUERY READ DESC idn=%u idx=%#x failed: OCS=%x rsp=%02x tag=%02x qresp=%02x\n",
			    idn, idx, ocs, r[0], r[3], r[6]);
			e = EIO;
		} else {
			seg_len = ((uint16_t)r[10] << 8) | r[11];
			if (seg_len > max_len) {
				seg_len = max_len;
			}
			for (uint16_t i = 0; i < seg_len; i++) {
				out[i] = r[32u + i];
			}
			if (actual_len != NULL) {
				*actual_len = seg_len;
			}
		}
	}
	if (e != ETIMEDOUT) {
		hc_give(s);
	}
	return e;
}

static int
ufshc_rpmb_request_sense(void)
{
	struct hc_slot *s;
	struct hc_cmd c;
	uint32_t len = 18u;
	int e;

	if (!hc_usable || !hc_in || hc_dead || hc_closed) {
		return ENXIO;
	}
	s = hc_take(true);
	if (s == NULL) {
		return ENXIO;
	}

	bzero(s->data, len);
	FlushPoC_DcacheRegion((vm_offset_t)s->data, len);

	bzero(&c, sizeof(c));
	c.upiu[0] = UPIU_COMMAND;
	c.upiu[1] = UPIU_FLAG_READ;
	c.upiu[2] = UFS_WLUN_RPMB;
	c.upiu[3] = (uint8_t)s->number;
	c.upiu[15] = (uint8_t)len;
	c.upiu[16] = 0x03u; /* REQUEST SENSE */
	c.upiu[20] = (uint8_t)len;
	c.dw0 = UTRD_CT_UFS | UTRD_DD_IN;

	e = hc_place(s, &c, len);
	if (e == 0) {
		e = hc_ring(s);
	}
	if (e == 0) {
		e = hc_rpmb_wait_done(s, "RPMB REQUEST SENSE");
	}
	if (e != ETIMEDOUT) {
		hc_give(s);
	}
	return e;
}

int
ufshc_rpmb_get_info(uint32_t *size_mult_out, uint32_t *rel_wr_out)
{
	uint8_t dev_desc[64] = { 0 };
	uint8_t geom_desc[72] = { 0 };
	uint8_t unit_desc[36] = { 0 };
	uint16_t dev_len = 0, geom_len = 0, unit_len = 0;
	uint8_t spec_major;
	uint32_t size_mult, rel_wr;
	int e;

	if (size_mult_out == NULL || rel_wr_out == NULL) {
		return EINVAL;
	}

	if (!hc_usable || !hc_in) {
		struct hc_rpmb_saved sv;
		e = hc_rpmb_swap_in(&sv);
		if (e != 0) {
			return e;
		}
		e = ufshc_query_read_desc_direct(UFS_DESC_IDN_DEVICE, 0u, dev_desc, sizeof(dev_desc), &dev_len);
		if (e == 0 && dev_len >= 18u) {
			e = ufshc_query_read_desc_direct(UFS_DESC_IDN_GEOMETRY, 0u, geom_desc, sizeof(geom_desc), &geom_len);
		}
		if (e == 0 && geom_len >= 24u) {
			e = ufshc_query_read_desc_direct(UFS_DESC_IDN_UNIT, UFS_WLUN_RPMB, unit_desc, 35u, &unit_len);
		}
		if (e == 0 && unit_len >= 20u) {
			(void)ufshc_rpmb_request_sense_direct();
		}
		hc_rpmb_swap_out(&sv);
		if (e != 0 || dev_len < 18u || geom_len < 24u || unit_len < 20u) {
			return e != 0 ? e : EIO;
		}
	} else {
		e = ufshc_query_read_desc(UFS_DESC_IDN_DEVICE, 0u, dev_desc, sizeof(dev_desc), &dev_len);
		if (e != 0 || dev_len < 18u) {
			return e != 0 ? e : EIO;
		}
		e = ufshc_query_read_desc(UFS_DESC_IDN_GEOMETRY, 0u, geom_desc, sizeof(geom_desc), &geom_len);
		if (e != 0 || geom_len < 24u) {
			return e != 0 ? e : EIO;
		}
		e = ufshc_query_read_desc(UFS_DESC_IDN_UNIT, UFS_WLUN_RPMB, unit_desc, 35u, &unit_len);
		if (e != 0 || unit_len < 20u) {
			return e != 0 ? e : EIO;
		}
		(void)ufshc_rpmb_request_sense();
	}

	spec_major = dev_desc[16];
	rel_wr = geom_desc[23];
	if (spec_major > 2u) {
		size_mult = (uint32_t)unit_desc[19] << 8;
	} else {
		uint32_t qblk_lo = ((uint32_t)unit_desc[15] << 24) | ((uint32_t)unit_desc[16] << 16) |
		    ((uint32_t)unit_desc[17] << 8) | unit_desc[18];
		size_mult = qblk_lo >> 1;
	}

	uint32_t max_b = (rel_wr ? rel_wr : 1u) * UFS_RPMB_FRAME_SIZE;
	if (max_b > HC_RPMB_MAX_DATA) {
		max_b = HC_RPMB_MAX_DATA;
	}
	hc_rpmb_max_bytes = max_b;
	*size_mult_out = size_mult;
	*rel_wr_out = rel_wr;
	hc_say("ufs: rpmb: info spec=%u.%u size_mult=%u rel_wr_sec_c=%u (desc lens %u/%u/%u max_b=%u)\n",
	    dev_desc[16], dev_desc[17], size_mult, rel_wr, dev_len, geom_len, unit_len, max_b);
	return 0;
}

static int
ufshc_rpmb_xfer_direct(bool is_out, uint8_t *buf, uint32_t len)
{
	if (buf == NULL || !hc_rpmb_valid_length(len) || len > HC_RPMB_MAX_DATA) {
		return EINVAL;
	}
	struct hc_rpmb_saved sv;
	int e = hc_rpmb_swap_in(&sv);
	if (e != 0) {
		return e;
	}
	for (int attempt = 0; attempt < 2; attempt++) {
		uint8_t upiu[32] = { 0 };
		uint8_t rsp[64] = { 0 };
		upiu[0] = UPIU_COMMAND;
		upiu[1] = is_out ? UPIU_FLAG_WRITE : UPIU_FLAG_READ;
		upiu[2] = UFS_WLUN_RPMB;
		upiu[3] = 0u;
		upiu[12] = (uint8_t)(len >> 24);
		upiu[13] = (uint8_t)(len >> 16);
		upiu[14] = (uint8_t)(len >> 8);
		upiu[15] = (uint8_t)len;
		upiu[16] = is_out ? 0xb5u : 0xa2u;
		upiu[17] = 0xecu;
		upiu[18] = 0x00u;
		upiu[19] = 0x01u;
		upiu[22] = (uint8_t)(len >> 24);
		upiu[23] = (uint8_t)(len >> 16);
		upiu[24] = (uint8_t)(len >> 8);
		upiu[25] = (uint8_t)len;
		uint32_t dw0 = UTRD_CT_UFS | (is_out ? UTRD_DD_OUT : UTRD_DD_IN);
		e = hc_rpmb_exec_slot0(upiu, dw0, buf, len, is_out, rsp, sizeof(rsp),
		    is_out ? "RPMB SPO" : "RPMB SPI");
		if (e != 0) {
			break;
		}
		if ((rsp[0] & 0x3fu) == UPIU_RESPONSE && rsp[6] == 0u && rsp[7] == 0u) {
			break;
		}
		if ((rsp[0] & 0x3fu) == UPIU_RESPONSE && rsp[6] == 0u && rsp[7] == 0x02u &&
		    (rsp[34 + 2] & 0x0fu) == 0x06u && attempt == 0) {
			e = EIO;
			continue;
		}
		hc_say("ufs: rpmb: %s failed: rsp=%02x status=%02x sk=%x asc=%02x\n",
		    is_out ? "SPO" : "SPI", rsp[6], rsp[7], rsp[34 + 2] & 0x0fu, rsp[34 + 12]);
		e = EIO;
		break;
	}
	hc_rpmb_swap_out(&sv);
	return e;
}

static int
ufshc_rpmb_xfer(bool is_out, uint8_t *buf, uint32_t len)
{
	int e = EIO;

	if (!hc_usable || !hc_in) {
		return ufshc_rpmb_xfer_direct(is_out, buf, len);
	}
	if (hc_dead || hc_closed) {
		return ENXIO;
	}
	if (buf == NULL || !hc_rpmb_valid_length(len)) {
		return EINVAL;
	}

	for (int attempt = 0; attempt < 2; attempt++) {
		struct hc_slot *s = hc_take(true);
		struct hc_cmd c;
		volatile const uint8_t *r;

		if (s == NULL) {
			return ENXIO;
		}
		if (is_out) {
			memcpy(s->data, buf, len);
		} else {
			bzero(s->data, len);
		}
		FlushPoC_DcacheRegion((vm_offset_t)s->data, len);

		bzero(&c, sizeof(c));
		c.upiu[0] = UPIU_COMMAND;
		c.upiu[1] = is_out ? UPIU_FLAG_WRITE : UPIU_FLAG_READ;
		c.upiu[2] = UFS_WLUN_RPMB;
		c.upiu[3] = (uint8_t)s->number;
		c.upiu[12] = (uint8_t)(len >> 24);
		c.upiu[13] = (uint8_t)(len >> 16);
		c.upiu[14] = (uint8_t)(len >> 8);
		c.upiu[15] = (uint8_t)len;
		c.upiu[16] = is_out ? 0xb5u : 0xa2u;
		c.upiu[17] = 0xecu;
		c.upiu[18] = 0x00u;
		c.upiu[19] = 0x01u;
		c.upiu[22] = (uint8_t)(len >> 24);
		c.upiu[23] = (uint8_t)(len >> 16);
		c.upiu[24] = (uint8_t)(len >> 8);
		c.upiu[25] = (uint8_t)len;
		c.dw0 = UTRD_CT_UFS | (is_out ? UTRD_DD_OUT : UTRD_DD_IN);

		e = hc_place(s, &c, len);
		if (e == 0) {
			e = hc_ring(s);
		}
		if (e == 0) {
			e = hc_rpmb_wait_done(s, is_out ? "RPMB SPO" : "RPMB SPI");
		}
		bool retry_ua = false;
		if (e == 0) {
			uint32_t ocs = s->utrd[2] & 0xffu;
			r = (volatile const uint8_t *)s->ucd + UCD_RESPONSE;
			if (ocs == OCS_SUCCESS && (r[0] & 0x3fu) == UPIU_RESPONSE &&
			    r[3] == s->number && r[6] == 0u && r[7] == 0u) {
				if (!is_out) {
					FlushPoC_DcacheRegion((vm_offset_t)s->data, len);
					memcpy(buf, s->data, len);
				}
			} else if (ocs == OCS_SUCCESS && (r[0] & 0x3fu) == UPIU_RESPONSE &&
			    r[3] == s->number && r[6] == 0u && r[7] == 0x02u &&
			    (r[34 + 2] & 0x0fu) == 0x06u && attempt == 0) {
				retry_ua = true;
				e = EIO;
			} else {
				hc_say("ufs: native: %s failed: OCS=%x rsp=%02x status=%02x sk=%x asc=%02x\n",
				    is_out ? "RPMB SPO" : "RPMB SPI", ocs, r[6], r[7],
				    r[34 + 2] & 0x0fu, r[34 + 12]);
				e = EIO;
			}
		}
		if (e != ETIMEDOUT) {
			hc_give(s);
		}
		if (!retry_ua) {
			break;
		}
	}
	return e;
}

int
ufshc_rpmb_spo(const uint8_t *buf, uint32_t len)
{
	return ufshc_rpmb_xfer(true, __DECONST(uint8_t *, buf), len);
}

int
ufshc_rpmb_spi(uint8_t *buf, uint32_t len)
{
	return ufshc_rpmb_xfer(false, buf, len);
}

#endif /* KERNEL */
#endif /* _REDWOOD_UFSHC_RPMB_INC_ */
