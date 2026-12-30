/*
 * redwood_qtee.inc -- SM8750 QTEE ShmBridge, SMCInvoke transport, QSEE listeners
 * (RPMB 0x2000, FS 0x0a, TIME 0x0b, GPFS 0x7000), and CQSEEComCompatAppLoader (0x7a).
 *
 * Adapted from K90 annibale_qtee.c for NX789J (SM8750).
 * Included directly by bsd/dev/redwood_fingerprint.c.
 */

#ifndef _REDWOOD_QTEE_INC_
#define _REDWOOD_QTEE_INC_

#ifndef REDWOOD_FP_HOST_TEST

#include <kern/kalloc.h>
#include <vm/vm_kern.h>
#include "redwood_ufshc.h"

extern uint64_t kvtophys(vm_offset_t va);
extern void IOSleep(unsigned int milliseconds);
extern uint32_t crc32(uint32_t crc, const void *buf, size_t len);

#define QTEE_SMC_SHM_ENABLE      0x42000c1cULL
#define QTEE_SMC_SHM_CREATE      0x42000c1eULL
#define QTEE_SMC_QSEOS_DEREG_LID 0x72000202ULL
#define QTEE_SMC_INVOKE_LEGACY   0x72000600ULL
#define QTEE_SMC_CB_RSP          0x72000601ULL
#define QTEE_SMC_INVOKE          0x72000602ULL

#define QTEE_INVOKE_PARAM_ID     0x224ULL
#define QTEE_CB_RSP_PARAM_ID     0x22ULL

#define QTEE_PERM_RW             6u
#define QTEE_VMID_HLOS           3u
#define QTEE_SHM_NOT_SUPPORTED   4LL
#define QTEE_RESULT_INBOUND_REQ  3ULL

#define QTEE_OBJ_NULL            0u
#define QTEE_OBJ_ROOT            1u
#define QTEE_OP_RETAIN           0xfffeu
#define QTEE_OP_RELEASE          0xffffu

#define QTEE_ROOT_OP_REG_CRED    5u
#define QTEE_ROOT_OP_REG_LEGACY  2u
#define QTEE_CLIENTENV_OP_OPEN   0u

#define QTEE_UID_REG_LISTENER    87u

#define QTEE_OBJ_OK              0
#define QTEE_OBJ_ERR_INVALID     2
#define QTEE_OBJ_ERR_BADOBJ      (-2)
#define QTEE_OBJ_ERR_BUSY        (-99)

#define QTEE_KRNL_SRVR_ID        0u
#define QTEE_MEM_RGN_SRVR_ID     1u
#define QTEE_MEM_MAP_SRVR_ID     2u
#define QTEE_CBOBJ_SRVR_ID       0x10u

#define QTEE_HANDLE_MAKE_LOCAL(srvr, objid) \
	((uint32_t)((((0x8000u | ((objid) & 0x7fffu)) << 16) | ((srvr) & 0xffffu))))
#define QTEE_HANDLE_IS_LOCAL(h)  (((h) & 0x80000000u) != 0)
#define QTEE_HANDLE_SRVR(h)      ((uint16_t)((h) & 0xffffu))
#define QTEE_HANDLE_OBJID(h)     ((uint16_t)(((h) >> 16) & 0x7fffu))

#define QTEE_COUNTS_PACK(bi, bo, oi, oo) \
	(((uint32_t)(bi) & 0xfu) | (((uint32_t)(bo) & 0xfu) << 4) | \
	(((uint32_t)(oi) & 0xfu) << 8) | (((uint32_t)(oo) & 0xfu) << 12))

#define QTEE_ALIGN8(x)           (((x) + 7u) & ~7u)

#define QTEE_MSG_BUF_SIZE        131072u
#define QTEE_LISTENER_BUF_SIZE   65536u
#define QTEE_NUM_LISTENERS       4u
#define QTEE_MAX_CALLBACKS       4096u
#define QTEE_MAX_ARGS            16u

struct qtee_msg_hdr {
	uint32_t tzhandle;
	uint32_t op;
	uint32_t counts;
};

union qtee_tz_arg {
	struct {
		uint32_t offset;
		uint32_t size;
	} b;
	int32_t handle;
	uint64_t raw;
} __attribute__((packed, aligned(4)));

struct qtee_cb_req {
	int32_t result;
	struct qtee_msg_hdr hdr;
	union qtee_tz_arg args[];
};

struct qtee_map_info {
	uint64_t paddr;
	uint64_t len;
	uint32_t perms;
} __attribute__((packed));

struct qtee_shm {
	uint8_t *va;
	uint64_t pa;
	size_t size;
	uint64_t bridge_handle;
	bool registered;
};

struct qtee_listener {
	uint32_t lid;
	const char *name;
	void (*dispatch)(uint8_t *buf, size_t len);
	struct qtee_shm shm;
	uint32_t reg_obj;
	uint32_t cbo_handle;
	uint32_t mem_rgn_handle;
	uint32_t mem_map_handle;
	bool active;
};

static LCK_GRP_DECLARE(qtee_lck_grp, "nx789j-qtee");
static LCK_MTX_DECLARE(qtee_lock, &qtee_lck_grp);

static int qtee_ready_flag;
static int qtee_last_err;
static uint64_t qtee_invoke_smc_id = QTEE_SMC_INVOKE;
static bool qtee_shm_enabled;
static int qtee_shm_mode;
static uint32_t qtee_client_env;
static struct qtee_shm qtee_in_shm;
static struct qtee_shm qtee_out_shm;

#include "redwood_qtee_fs.inc"
#include "redwood_qtee_persist.inc"

/* ---- TIME listener (lid 0x0b) ---- */

static void
qtee_unix_to_tm(uint64_t sec, int32_t tm_out[9])
{
	int64_t days = (int64_t)(sec / 86400ULL);
	int32_t rem = (int32_t)(sec % 86400ULL);
	int64_t z = days + 719468LL;
	int64_t era = (z >= 0 ? z : z - 146096LL) / 146097LL;
	uint32_t doe = (uint32_t)(z - era * 146097LL);
	uint32_t yoe = (doe - doe / 1460u + doe / 36524u - doe / 146096u) / 365u;
	int64_t y = (int64_t)yoe + era * 400LL;
	uint32_t doy = doe - (365u * yoe + yoe / 4u - yoe / 100u);
	uint32_t mp = (5u * doy + 2u) / 153u;
	uint32_t d = doy - (153u * mp + 2u) / 5u + 1u;
	uint32_t m = mp < 10u ? mp + 3u : mp - 9u;
	if (m <= 2u) {
		y++;
	}
	bool leap = (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0));
	uint32_t yday = (m >= 3u) ? (doy + (leap ? 60u : 59u)) : (doy - 306u);

	tm_out[0] = rem % 60;
	tm_out[1] = (rem / 60) % 60;
	tm_out[2] = rem / 3600;
	tm_out[3] = (int32_t)d;
	tm_out[4] = (int32_t)(m - 1u);
	tm_out[5] = (int32_t)(y - 1900);
	tm_out[6] = (int32_t)((days + 4LL) % 7LL);
	tm_out[7] = (int32_t)yday;
	tm_out[8] = 0;
}

static void
qtee_listener_dispatch_time(uint8_t *buf, size_t buf_len)
{
	uint32_t cmd = qtee_rd_u32(buf);
	clock_sec_t sec = 0;
	clock_nsec_t nsec = 0;
	if (buf_len < 64u) {
		return;
	}
	qtee_time_ops++;
	clock_get_calendar_nanotime(&sec, &nsec);
	qtee_wr_u32(buf + 0, cmd);
	if (cmd == 1u) { /* GET_TIME_UTC */
		qtee_wr_u32(buf + 4, (uint32_t)sec);
		qtee_wr_u32(buf + 8, (uint32_t)(nsec / 1000u));
		qtee_wr_i32(buf + 12, 0);
	} else if (cmd == 2u) { /* GET_SYSTIME */
		int32_t tm[9];
		qtee_unix_to_tm((uint64_t)sec, tm);
		memcpy(buf + 4, tm, sizeof(tm));
		qtee_wr_i32(buf + 40, 0);
	} else if (cmd == 3u) { /* GET_TIME_UTC_64 */
		qtee_wr_u64(buf + 4, (uint64_t)sec);
		qtee_wr_u64(buf + 12, (uint64_t)(nsec / 1000u));
		qtee_wr_i32(buf + 20, 0);
	} else if (cmd == 4u) { /* GET_TIME_MS */
		qtee_wr_u64(buf + 4, (uint64_t)sec * 1000ULL + (uint64_t)(nsec / 1000000u));
		qtee_wr_i32(buf + 12, 0);
	} else {
		qtee_wr_i32(buf + 4, 0);
	}
}

static struct qtee_listener qtee_listeners[QTEE_NUM_LISTENERS] = {
	{ .lid = 0x2000u, .name = "rpmb", .dispatch = qtee_listener_dispatch_rpmb },
	{ .lid = 0x000au, .name = "fs",   .dispatch = qtee_listener_dispatch_fs },
	{ .lid = 0x000bu, .name = "time", .dispatch = qtee_listener_dispatch_time },
	{ .lid = 0x7000u, .name = "gpfs", .dispatch = qtee_listener_dispatch_gpfs },
};

/* ---- ARM64 SMCCC SMC64 helper (with busy retry) ---- */

static int64_t
qtee_smc64(uint64_t smc_id, uint64_t arginfo, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
    uint64_t *r1_out, uint64_t *r2_out, uint64_t *r3_out)
{
	struct hakios_scm_res res = { 0ULL, 0ULL, 0ULL };
	int32_t rc = -1;

	for (unsigned tries = 0; tries < 200u; tries++) {
		res.a1 = 0ULL;
		res.a2 = 0ULL;
		res.a3 = 0ULL;
		rc = hakios_scm_call_ex(smc_id, arginfo, a0, a1, a2, a3, false, &res);
		if (rc != -99 /* busy */ && rc != -8 /* interrupted */) {
			break;
		}
		delay(1000u);
	}
	if (r1_out != NULL) {
		*r1_out = res.a1;
	}
	if (r2_out != NULL) {
		*r2_out = res.a2;
	}
	if (r3_out != NULL) {
		*r3_out = res.a3;
	}
	return (int64_t)rc;
}

/* ---- ShmBridge contiguous DMA management ---- */

static void
qtee_shm_enable(void)
{
	/*
	 * Do NOT invoke QTEE_SMC_SHM_ENABLE (0x42000c1c): SM8750 already operates with a
	 * default TZ bridge for MPSS/ADSP/Camera/Wi-Fi, and mutating global enable state
	 * is unnecessary (Wave 19/20 verified direct QTEE 5.2.0 works). Attempt per-buffer
	 * SHM_BRIDGE_CREATE (0x42000c1e) first and fall back to direct PA if unsupported.
	 */
	qtee_shm_enabled = true;
	printf("rw-qtee: shmbridge probe skipped (0x42000c1c untouched); per-buf CREATE enabled\n");
}

static int
qtee_shm_create_try(uint64_t pa, size_t size, int mode, uint64_t *handle_out)
{
	uint64_t a0, a1, a2, a3, r1 = 0, r2 = 0, r3 = 0;
	if (mode == 1) {
		/* Gunyah/Hypervisor self-owner format (support_hyp=true, matches K90). */
		a0 = pa;
		a1 = pa | QTEE_PERM_RW;
		a2 = (uint64_t)size | (1ULL << 1) | ((uint64_t)QTEE_PERM_RW << 2);
		a3 = 0ULL;
	} else {
		/* Direct HLOS VMID format (support_hyp=false). */
		a0 = pa | QTEE_PERM_RW;
		a1 = pa | QTEE_PERM_RW;
		a2 = (uint64_t)size | (1ULL << 9);
		a3 = QTEE_VMID_HLOS;
	}
	int64_t sr = qtee_smc64(QTEE_SMC_SHM_CREATE, 4ULL, a0, a1, a2, a3, &r1, &r2, &r3);
	if (sr != 0 || (int64_t)r1 != 0) {
		return EIO;
	}
	if (handle_out != NULL) {
		*handle_out = r2;
	}
	return 0;
}

static int
qtee_shm_reserve(struct qtee_shm *shm, size_t size)
{
	vm_offset_t va = 0;
	size_t alloc_sz = round_page(size);
	bzero(shm, sizeof(*shm));
	if (kmem_alloc_contig(kernel_map, &va, alloc_sz, PAGE_MASK, 0, 0,
	    KMA_KOBJECT | KMA_ZERO | KMA_DATA, VM_KERN_MEMORY_IOKIT) != KERN_SUCCESS) {
		return ENOMEM;
	}
	uint64_t pa = kvtophys(va);
	if (pa == 0) {
		kmem_free(kernel_map, va, alloc_sz);
		return EFAULT;
	}
	shm->va = (uint8_t *)va;
	shm->pa = pa;
	shm->size = alloc_sz;
	return 0;
}

static void
qtee_shm_register(struct qtee_shm *shm)
{
	FlushPoC_DcacheRegion((vm_offset_t)shm->va, shm->size);
	if (qtee_shm_enabled) {
		int e = EIO;
		if (qtee_shm_mode != 0) {
			e = qtee_shm_create_try(shm->pa, shm->size, qtee_shm_mode, &shm->bridge_handle);
		} else {
			if (qtee_shm_create_try(shm->pa, shm->size, 1, &shm->bridge_handle) == 0) {
				qtee_shm_mode = 1;
				e = 0;
			} else if (qtee_shm_create_try(shm->pa, shm->size, 2, &shm->bridge_handle) == 0) {
				qtee_shm_mode = 2;
				e = 0;
			}
		}
		if (e == 0) {
			shm->registered = true;
		} else {
			printf("rw-qtee: shm_create failed pa=%#llx sz=%zu (continuing direct)\n",
			    (unsigned long long)shm->pa, shm->size);
			qtee_shm_enabled = false;
		}
	}
}

static int
qtee_shm_alloc(struct qtee_shm *shm, size_t size)
{
	int err = qtee_shm_reserve(shm, size);
	if (err == 0) {
		qtee_shm_register(shm);
	}
	return err;
}

static bool qtee_dyn_region_map_info(uint16_t rgn_idx, uint64_t *pa_out, uint64_t *len_out, uint32_t *map_h_out);

/* ---- Inbound callback dispatcher ---- */

static void
qtee_handle_inbound_cb(void)
{
	struct qtee_cb_req *cb = (struct qtee_cb_req *)qtee_out_shm.va;
	uint32_t h = cb->hdr.tzhandle;
	uint32_t op = cb->hdr.op & 0xffffu;
	uint32_t counts = cb->hdr.counts;

	if (!QTEE_HANDLE_IS_LOCAL(h)) {
		cb->result = QTEE_OBJ_ERR_BADOBJ;
		return;
	}
	uint16_t srvr = QTEE_HANDLE_SRVR(h);
	uint16_t objid = QTEE_HANDLE_OBJID(h);

	if (srvr == QTEE_KRNL_SRVR_ID) {
		switch (op) {
		case 0u: { /* MAP_REGION */
			if (counts != QTEE_COUNTS_PACK(0, 1, 1, 1) ||
			    cb->args[0].b.offset + sizeof(struct qtee_map_info) > qtee_out_shm.size) {
				cb->result = QTEE_OBJ_ERR_INVALID;
				return;
			}
			uint32_t rgn_h = (uint32_t)cb->args[1].handle;
			uint16_t rgn_idx = QTEE_HANDLE_OBJID(rgn_h);
			if (!QTEE_HANDLE_IS_LOCAL(rgn_h) || QTEE_HANDLE_SRVR(rgn_h) != QTEE_MEM_RGN_SRVR_ID ||
			    rgn_idx < 1u) {
				cb->result = QTEE_OBJ_ERR_BADOBJ;
				return;
			}
			uint64_t rgn_pa = 0, rgn_len = 0;
			uint32_t map_h = 0;
			if (rgn_idx <= QTEE_NUM_LISTENERS) {
				struct qtee_listener *l = &qtee_listeners[rgn_idx - 1u];
				rgn_pa = l->shm.pa;
				rgn_len = l->shm.size;
				map_h = l->mem_map_handle;
			} else if (!qtee_dyn_region_map_info(rgn_idx, &rgn_pa, &rgn_len, &map_h)) {
				cb->result = QTEE_OBJ_ERR_BADOBJ;
				return;
			}
			struct qtee_map_info info = {
				.paddr = rgn_pa,
				.len = rgn_len,
				.perms = QTEE_PERM_RW,
			};
			memcpy(qtee_out_shm.va + cb->args[0].b.offset, &info, sizeof(info));
			cb->args[2].handle = (int32_t)map_h;
			cb->result = QTEE_OBJ_OK;
			printf("rw-qtee: cb MAP_REGION objid=%u pa=%#llx sz=%llu\n",
			    rgn_idx, (unsigned long long)rgn_pa, (unsigned long long)rgn_len);
			return;
		}
		case 1u: /* YIELD */
			cb->result = QTEE_OBJ_OK;
			return;
		case 2u: { /* SLEEP */
			if (counts == QTEE_COUNTS_PACK(1, 0, 0, 0) &&
			    cb->args[0].b.size >= sizeof(uint32_t) &&
			    cb->args[0].b.offset + sizeof(uint32_t) <= qtee_out_shm.size) {
				uint32_t ms = qtee_rd_u32(qtee_out_shm.va + cb->args[0].b.offset);
				IOSleep(MIN(ms, 5000u));
				cb->result = QTEE_OBJ_OK;
			} else {
				cb->result = QTEE_OBJ_ERR_INVALID;
			}
			return;
		}
		default:
			cb->result = QTEE_OBJ_ERR_INVALID;
			return;
		}
	}

	if (srvr == QTEE_MEM_MAP_SRVR_ID || srvr == QTEE_MEM_RGN_SRVR_ID) {
		cb->result = (op == QTEE_OP_RELEASE || op == QTEE_OP_RETAIN) ? QTEE_OBJ_OK : QTEE_OBJ_ERR_INVALID;
		return;
	}

	if (srvr == QTEE_CBOBJ_SRVR_ID && objid >= 1u && objid <= QTEE_NUM_LISTENERS) {
		struct qtee_listener *l = &qtee_listeners[objid - 1u];
		if (op == 0u) {
			uint32_t orig_sz0 = cb->args[0].b.size;
			uint32_t orig_sz1 = cb->args[1].b.size;
			FlushPoC_DcacheRegion((vm_offset_t)l->shm.va, l->shm.size);
			l->dispatch(l->shm.va, l->shm.size);
			FlushPoC_DcacheRegion((vm_offset_t)l->shm.va, l->shm.size);
			/* Match CListenerCBO_invoke (counts == 0x4020): align OB[0] size, zero OB[1] & OO[0..3]. */
			if (counts == 0x4020u) {
				cb->args[0].b.size &= ~3u;
				if (cb->args[1].b.size >= 4u &&
				    cb->args[1].b.offset + 4u <= qtee_out_shm.size) {
					qtee_wr_u32(qtee_out_shm.va + cb->args[1].b.offset, 0);
				}
				for (int i = 2; i < 6; i++) {
					cb->args[i].handle = 0;
				}
			}
			static uint32_t cb_log_cnt;
			if (cb_log_cnt < 4u) {
				cb_log_cnt++;
				printf("rw-qtee: cb listener lid=%#x counts=%#x sz0=%u->%u sz1=%u\n",
				    l->lid, counts, orig_sz0, cb->args[0].b.size, orig_sz1);
			}
			cb->result = QTEE_OBJ_OK;
			return;
		}
		if (op == 1u || op == QTEE_OP_RETAIN || op == QTEE_OP_RELEASE) {
			cb->result = QTEE_OBJ_OK;
			return;
		}
		cb->result = QTEE_OBJ_ERR_INVALID;
		return;
	}

	printf("rw-qtee: inbound cb unknown srvr=%u objid=%u op=%u\n", srvr, objid, op);
	cb->result = QTEE_OBJ_ERR_BADOBJ;
}

/* ---- SMCInvoke object invocation ---- */

struct qtee_buf_arg {
	void *ptr;
	size_t size;
	size_t out_len;
	size_t raw_len;
};

static int
qtee_invoke(uint32_t obj, uint32_t op,
    struct qtee_buf_arg *bi, uint32_t n_bi,
    struct qtee_buf_arg *bo, uint32_t n_bo,
    const uint32_t *oi, uint32_t n_oi,
    uint32_t *oo, uint32_t n_oo,
    int32_t *obj_result_out)
{
	uint32_t n_total = n_bi + n_bo + n_oi + n_oo;
	if (n_total > QTEE_MAX_ARGS || qtee_in_shm.va == NULL || qtee_out_shm.va == NULL) {
		return EINVAL;
	}

	bzero(qtee_in_shm.va, qtee_in_shm.size);
	bzero(qtee_out_shm.va, qtee_out_shm.size);

	struct qtee_msg_hdr *hdr = (struct qtee_msg_hdr *)qtee_in_shm.va;
	union qtee_tz_arg *args = (union qtee_tz_arg *)(qtee_in_shm.va + sizeof(*hdr));
	size_t off = QTEE_ALIGN8(sizeof(*hdr) + (size_t)n_total * sizeof(*args));
	uint32_t idx = 0;

	hdr->tzhandle = obj;
	hdr->op = op;
	hdr->counts = QTEE_COUNTS_PACK(n_bi, n_bo, n_oi, n_oo);

	for (uint32_t i = 0; i < n_bi; i++, idx++) {
		if (off + bi[i].size > qtee_in_shm.size) {
			return E2BIG;
		}
		args[idx].b.offset = (uint32_t)off;
		args[idx].b.size = (uint32_t)bi[i].size;
		if (bi[i].size > 0 && bi[i].ptr != NULL) {
			memcpy(qtee_in_shm.va + off, bi[i].ptr, bi[i].size);
		}
		off += QTEE_ALIGN8(bi[i].size);
	}
	for (uint32_t i = 0; i < n_bo; i++, idx++) {
		if (off + bo[i].size > qtee_in_shm.size) {
			return E2BIG;
		}
		bo[i].out_len = 0;
		bo[i].raw_len = 0;
		args[idx].b.offset = (uint32_t)off;
		args[idx].b.size = (uint32_t)bo[i].size;
		off += QTEE_ALIGN8(bo[i].size);
	}
	for (uint32_t i = 0; i < n_oi; i++, idx++) {
		args[idx].handle = (int32_t)oi[i];
	}
	for (uint32_t i = 0; i < n_oo; i++, idx++) {
		args[idx].handle = 0;
	}

	FlushPoC_DcacheRegion((vm_offset_t)qtee_in_shm.va, qtee_in_shm.size);
	FlushPoC_DcacheRegion((vm_offset_t)qtee_out_shm.va, qtee_out_shm.size);

	uint64_t resp_type = 0, r2 = 0, r3 = 0;
	int64_t sr = qtee_smc64(qtee_invoke_smc_id, QTEE_INVOKE_PARAM_ID,
	    qtee_in_shm.pa, qtee_in_shm.size, qtee_out_shm.pa, qtee_out_shm.size,
	    &resp_type, &r2, &r3);
	if (sr == -1 && qtee_invoke_smc_id == QTEE_SMC_INVOKE) {
		qtee_invoke_smc_id = QTEE_SMC_INVOKE_LEGACY;
		sr = qtee_smc64(qtee_invoke_smc_id, QTEE_INVOKE_PARAM_ID,
		    qtee_in_shm.pa, qtee_in_shm.size, qtee_out_shm.pa, qtee_out_shm.size,
		    &resp_type, &r2, &r3);
	}
	if (sr != 0) {
		printf("rw-qtee: smc invoke obj=%u op=%u failed sr=%lld\n", obj, op, (long long)sr);
		qtee_last_err = (int)sr;
		return EIO;
	}

	uint32_t cb_iter = 0;
	while (resp_type == QTEE_RESULT_INBOUND_REQ) {
		if (++cb_iter > QTEE_MAX_CALLBACKS) {
			printf("rw-qtee: exceeded max inbound callbacks (%u)\n", QTEE_MAX_CALLBACKS);
			qtee_last_err = ELOOP;
			return ELOOP;
		}
		FlushPoC_DcacheRegion((vm_offset_t)qtee_out_shm.va, qtee_out_shm.size);
		qtee_handle_inbound_cb();
		FlushPoC_DcacheRegion((vm_offset_t)qtee_out_shm.va, qtee_out_shm.size);

		sr = qtee_smc64(QTEE_SMC_CB_RSP, QTEE_CB_RSP_PARAM_ID,
		    qtee_out_shm.pa, qtee_out_shm.size, 0, 0,
		    &resp_type, &r2, &r3);
		if (sr != 0) {
			printf("rw-qtee: smc cb_rsp failed sr=%lld\n", (long long)sr);
			qtee_last_err = (int)sr;
			return EIO;
		}
	}

	FlushPoC_DcacheRegion((vm_offset_t)qtee_in_shm.va, qtee_in_shm.size);
	int32_t obj_res = (int32_t)r2;
	if (obj_result_out != NULL) {
		*obj_result_out = obj_res;
	}
	if (obj_res != QTEE_OBJ_OK) {
		printf("rw-qtee: invoke obj=%u op=%u counts=%#x -> res=%d r3=%#llx cbs=%u\n",
		    obj, op, hdr->counts, obj_res, (unsigned long long)r3, cb_iter);
		qtee_last_err = obj_res;
		return 0;
	}

	for (uint32_t i = 0; i < n_bo; i++) {
		uint32_t ai = n_bi + i;
		uint32_t roff = args[ai].b.offset;
		uint32_t rlen = args[ai].b.size;
		if (roff > qtee_in_shm.size || rlen > qtee_in_shm.size - roff) {
			return EPROTO;
		}
		bo[i].raw_len = (size_t)rlen;
		size_t copy_len = MIN((size_t)rlen, bo[i].size);
		if (copy_len > 0 && bo[i].ptr != NULL) {
			memcpy(bo[i].ptr, qtee_in_shm.va + roff, copy_len);
		}
		bo[i].out_len = copy_len;
	}
	for (uint32_t i = 0; i < n_oo; i++) {
		uint32_t ai = n_bi + n_bo + n_oi + i;
		oo[i] = (uint32_t)args[ai].handle;
	}
	return 0;
}

static int
qtee_client_env_open(uint32_t uid, uint32_t *obj_out)
{
	uint32_t uid_le = uid;
	struct qtee_buf_arg bi = { .ptr = &uid_le, .size = sizeof(uid_le) };
	int32_t res = -1;
	int e = qtee_invoke(qtee_client_env, QTEE_CLIENTENV_OP_OPEN,
	    &bi, 1, NULL, 0, NULL, 0, obj_out, 1, &res);
	if (e != 0 || res != QTEE_OBJ_OK || *obj_out == QTEE_OBJ_NULL) {
		printf("rw-qtee: IClientEnv_open(uid=%u) failed (e=%d res=%d obj=%u)\n",
		    uid, e, res, *obj_out);
		return e != 0 ? e : EIO;
	}
	return 0;
}

static int
qtee_ensure_client_env_locked(void)
{
	if (qtee_in_shm.va == NULL && qtee_out_shm.va == NULL) {
		qtee_shm_enable();
	}
	if (qtee_in_shm.va == NULL && qtee_shm_alloc(&qtee_in_shm, QTEE_MSG_BUF_SIZE) != 0) {
		return ENOMEM;
	}
	if (qtee_out_shm.va == NULL && qtee_shm_alloc(&qtee_out_shm, QTEE_MSG_BUF_SIZE) != 0) {
		return ENOMEM;
	}
	if (qtee_client_env == QTEE_OBJ_NULL) {
		uint32_t cred = QTEE_OBJ_NULL;
		int32_t res = -1;
		int e = qtee_invoke(QTEE_OBJ_ROOT, QTEE_ROOT_OP_REG_CRED,
		    NULL, 0, NULL, 0, &cred, 1, &qtee_client_env, 1, &res);
		if (e == 0 && res == QTEE_OBJ_ERR_INVALID) {
			e = qtee_invoke(QTEE_OBJ_ROOT, QTEE_ROOT_OP_REG_LEGACY,
			    NULL, 0, NULL, 0, &cred, 1, &qtee_client_env, 1, &res);
		}
		if (e != 0 || res != QTEE_OBJ_OK || qtee_client_env == QTEE_OBJ_NULL) {
			printf("rw-qtee: clientEnv open failed (e=%d res=%d)\n", e, res);
			qtee_last_err = e ? e : res;
			return e != 0 ? e : EIO;
		}
		printf("rw-qtee: clientEnv opened (h=%u shm_mode=%d)\n", qtee_client_env, qtee_shm_mode);
	}
	return 0;
}

static int
redwood_qtee_init(void)
{
	lck_mtx_lock(&qtee_lock);
	if (qtee_ready_flag) {
		lck_mtx_unlock(&qtee_lock);
		return 0;
	}

	qtee_vfs_seed_from_persist();

	int env_err = qtee_ensure_client_env_locked();
	if (env_err != 0) {
		lck_mtx_unlock(&qtee_lock);
		return env_err;
	}

	for (uint32_t i = 0; i < QTEE_NUM_LISTENERS; i++) {
		struct qtee_listener *l = &qtee_listeners[i];
		if (l->active) {
			continue;
		}
		if (l->shm.va == NULL && qtee_shm_alloc(&l->shm, QTEE_LISTENER_BUF_SIZE) != 0) {
			printf("rw-qtee: listener %s shm alloc failed\n", l->name);
			lck_mtx_unlock(&qtee_lock);
			return ENOMEM;
		}
		l->cbo_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_CBOBJ_SRVR_ID, i + 1u);
		l->mem_rgn_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_MEM_RGN_SRVR_ID, i + 1u);
		l->mem_map_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_MEM_MAP_SRVR_ID, i + 1u);

		if (qtee_client_env_open(QTEE_UID_REG_LISTENER, &l->reg_obj) != 0) {
			lck_mtx_unlock(&qtee_lock);
			return EIO;
		}
		uint32_t lid = l->lid;
		struct qtee_buf_arg bi = { .ptr = &lid, .size = sizeof(lid) };
		uint32_t oi[2] = { l->cbo_handle, l->mem_rgn_handle };
		int32_t res = -1;
		int e = qtee_invoke(l->reg_obj, 0u, &bi, 1, NULL, 0, oi, 2, NULL, 0, &res);
		if (e == 0 && res == QTEE_OBJ_ERR_BUSY) {
			uint64_t dr1 = 0, dr2 = 0, dr3 = 0;
			int64_t dsr = qtee_smc64(QTEE_SMC_QSEOS_DEREG_LID, 1ULL, lid, 0, 0, 0, &dr1, &dr2, &dr3);
			printf("rw-qtee: QSEOS dereg lid=%#x -> sr=%lld r1=%lld\n",
			    lid, (long long)dsr, (long long)(int32_t)dr1);
			res = -1;
			e = qtee_invoke(l->reg_obj, 0u, &bi, 1, NULL, 0, oi, 2, NULL, 0, &res);
		}
		if (e != 0 || res != QTEE_OBJ_OK) {
			printf("rw-qtee: register listener %s (lid=%#x) failed (e=%d res=%d)\n",
			    l->name, l->lid, e, res);
			continue;
		}
		l->active = true;
		printf("rw-qtee: listener %s (lid=%#x) registered pa=%#llx\n",
		    l->name, l->lid, (unsigned long long)l->shm.pa);
	}

	qtee_ready_flag = 1;
	lck_mtx_unlock(&qtee_lock);
	return 0;
}

#include "redwood_qtee_compat.inc"

#endif /* !REDWOOD_FP_HOST_TEST */
#endif /* _REDWOOD_QTEE_INC_ */
