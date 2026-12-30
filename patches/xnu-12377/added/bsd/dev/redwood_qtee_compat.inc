/*
 * redwood_qtee_compat.inc -- NX789J (SM8750) CQSEEComCompatAppLoader (UID 122 = 0x7a)
 * external ELF loader + plain & modified QSEECom command dispatch.
 *
 * Verified against NX789J libQSEEComAPI.so & libgf_hal.so:
 *   - CQSEEComCompatAppLoader (0x7a):
 *       op 0 loadFromRegion : counts = 0x1101 (BI=1 name, OI=1 IMemRegion, OO=1 ICompatApp)
 *       op 2 lookup         : counts = 0x1011 (BI=1 name, BO=1 u32 arch, OO=1 ICompatApp)
 *   - ICompatApp:
 *       op 0 sendRequest    : counts = 0x0424 (BI=4 req/rsp/offsets[4]/is64, BO=2 req/rsp, OI=4)
 *       op 1 disconnect     : counts = 0x0000 (builtin TA)
 *       op 2 unload         : counts = 0x0000 (external TA)
 *   - CaEntry::sendCommand 64-byte wrapper:
 *       +0x08 u32 cmd_len, +0x0c u32 seq_num, +0x10 u64 ts_ms, +0x18 u32 dump_lvl,
 *       +0x20 u64 cmd_buf_pa (patched by TZ from oi[0] via offsets[0] = 0x20).
 */

#ifndef _REDWOOD_QTEE_COMPAT_INC_
#define _REDWOOD_QTEE_COMPAT_INC_

#define QTEE_UID_COMPAT_APPLOADER       122u

#define QTEE_COMPAT_LOADER_OP_REGION    0u
#define QTEE_COMPAT_LOADER_OP_LOOKUP    2u

#define QTEE_COMPAT_APP_OP_SEND         0u
#define QTEE_COMPAT_APP_OP_DISCONNECT   1u
#define QTEE_COMPAT_APP_OP_UNLOAD       2u

#define QTEE_COMPAT_MAX_SLOTS           4u
#define QTEE_COMPAT_MAX_ELF_SIZE        (24u * 1024u * 1024u)
#define QTEE_FP_CMD_SHM_SIZE            (128u * 1024u)
#define QTEE_FP_CARVEOUT_SIZE           (2u * 1024u * 1024u)

#define QTEE_DYN_RGN_OBJID_BASE         16u
#define QTEE_CMD_RGN_OBJID              8u
#define QTEE_CARVEOUT_RGN_OBJID         9u

struct redwood_qtee_compat_app {
	uint32_t obj;
	uint32_t arch_type;     /* 1 = 32-bit, 2 = 64-bit */
	uint16_t rgn_slot;      /* 0 = builtin, >= 16 = external ShmBridge slot */
	bool     is_external;
};

#ifndef REDWOOD_FP_HOST_TEST

struct qtee_dyn_region {
	bool            used;
	char            name[32];
	uint32_t        arch_type;
	size_t          image_len;
	struct qtee_shm shm;
	uint32_t        mem_rgn_handle;
	uint32_t        mem_map_handle;
};

static struct qtee_dyn_region qtee_dyn_regions[QTEE_COMPAT_MAX_SLOTS];
static struct qtee_shm qtee_fp_reserve;
static struct qtee_shm qtee_fp_cmd_shm;
static uint32_t qtee_fp_cmd_rgn_handle;
static uint32_t qtee_fp_cmd_map_handle;
static struct qtee_shm qtee_fp_carveout_shm;
static uint32_t qtee_fp_carveout_rgn_handle;
static uint32_t qtee_fp_carveout_map_handle;
static uint32_t qtee_compat_loader_obj;
static uint32_t qtee_cmd_seq;

static struct qtee_dyn_region *
qtee_dyn_region_by_objid(uint16_t objid)
{
	if (objid < QTEE_DYN_RGN_OBJID_BASE) {
		return NULL;
	}
	uint32_t slot = (uint32_t)(objid - QTEE_DYN_RGN_OBJID_BASE);
	if (slot >= QTEE_COMPAT_MAX_SLOTS || !qtee_dyn_regions[slot].used) {
		return NULL;
	}
	return &qtee_dyn_regions[slot];
}

static bool
qtee_dyn_region_map_info(uint16_t rgn_idx, uint64_t *pa_out, uint64_t *len_out, uint32_t *map_h_out)
{
	if (rgn_idx == QTEE_CMD_RGN_OBJID && qtee_fp_cmd_shm.va != NULL) {
		*pa_out = qtee_fp_cmd_shm.pa;
		*len_out = qtee_fp_cmd_shm.size;
		*map_h_out = qtee_fp_cmd_map_handle;
		return true;
	}
	if (rgn_idx == QTEE_CARVEOUT_RGN_OBJID && qtee_fp_carveout_shm.va != NULL) {
		*pa_out = qtee_fp_carveout_shm.pa;
		*len_out = qtee_fp_carveout_shm.size;
		*map_h_out = qtee_fp_carveout_map_handle;
		return true;
	}
	struct qtee_dyn_region *r = qtee_dyn_region_by_objid(rgn_idx);
	if (r == NULL || r->shm.va == NULL) {
		return false;
	}
	*pa_out = r->shm.pa;
	*len_out = r->shm.size;
	*map_h_out = r->mem_map_handle;
	return true;
}

static int
qtee_ensure_compat_loader_locked(void)
{
	if (qtee_compat_loader_obj != QTEE_OBJ_NULL) {
		return 0;
	}
	return qtee_client_env_open(QTEE_UID_COMPAT_APPLOADER, &qtee_compat_loader_obj);
}

static int
qtee_ensure_fp_cmd_shm_locked(void)
{
	if (qtee_fp_cmd_shm.va == NULL) {
		int e = qtee_shm_alloc(&qtee_fp_cmd_shm, QTEE_FP_CMD_SHM_SIZE);
		if (e != 0) {
			printf("rw-qtee: fp_cmd_shm alloc failed (%d)\n", e);
			return e;
		}
		qtee_fp_cmd_rgn_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_MEM_RGN_SRVR_ID, QTEE_CMD_RGN_OBJID);
		qtee_fp_cmd_map_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_MEM_MAP_SRVR_ID, QTEE_CMD_RGN_OBJID);
		printf("rw-qtee: fp_cmd_shm ready pa=%#llx sz=%zu rgn=%#x\n",
		    (unsigned long long)qtee_fp_cmd_shm.pa, qtee_fp_cmd_shm.size, qtee_fp_cmd_rgn_handle);
	}
	if (qtee_fp_carveout_shm.va == NULL) {
		int e = qtee_shm_alloc(&qtee_fp_carveout_shm, QTEE_FP_CARVEOUT_SIZE);
		if (e != 0) {
			printf("rw-qtee: fp_carveout_shm alloc failed (%d)\n", e);
			return e;
		}
		qtee_fp_carveout_rgn_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_MEM_RGN_SRVR_ID, QTEE_CARVEOUT_RGN_OBJID);
		qtee_fp_carveout_map_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_MEM_MAP_SRVR_ID, QTEE_CARVEOUT_RGN_OBJID);
		printf("rw-qtee: fp_carveout_shm ready pa=%#llx sz=%zu rgn=%#x\n",
		    (unsigned long long)qtee_fp_carveout_shm.pa, qtee_fp_carveout_shm.size,
		    qtee_fp_carveout_rgn_handle);
	}
	return 0;
}

static void
redwood_qtee_reserve_fp_firmware(void)
{
	lck_mtx_lock(&qtee_lock);
	if (qtee_fp_reserve.va == NULL) {
		/* Reserve 16 MiB contiguous region for 14.64 MiB goodixfp.elf (non-fatal if absent). */
		int err = qtee_shm_reserve(&qtee_fp_reserve, 16u * 1024u * 1024u);
		printf("rw-qtee: goodixfp boot reserve 16MiB err=%d pa=%#llx\n",
		    err, (unsigned long long)qtee_fp_reserve.pa);
	}
	lck_mtx_unlock(&qtee_lock);
}

static int
redwood_qtee_compat_open_builtin(const char *app_name, struct redwood_qtee_compat_app *app_out)
{
	if (app_name == NULL || app_out == NULL) {
		return EINVAL;
	}
	bzero(app_out, sizeof(*app_out));

	int ie = redwood_qtee_init();
	if (ie != 0) {
		return ie;
	}
	(void)redwood_qtee_vfs_load_apfs();

	size_t nlen = strlen(app_name);
	if (nlen == 0 || nlen > 127u) {
		return EINVAL;
	}

	lck_mtx_lock(&qtee_lock);
	int err = qtee_ensure_compat_loader_locked();
	if (err != 0) {
		lck_mtx_unlock(&qtee_lock);
		return err;
	}
	uint32_t arch_type = 0;
	uint32_t app_obj = QTEE_OBJ_NULL;
	struct qtee_buf_arg bi = { .ptr = __DECONST(char *, app_name), .size = nlen };
	struct qtee_buf_arg bo = { .ptr = &arch_type, .size = sizeof(arch_type) };
	int32_t res = -1;
	err = qtee_invoke(qtee_compat_loader_obj, QTEE_COMPAT_LOADER_OP_LOOKUP,
	    &bi, 1, &bo, 1, NULL, 0, &app_obj, 1, &res);
	lck_mtx_unlock(&qtee_lock);
	(void)redwood_qtee_vfs_flush_apfs();

	if (err != 0 || res != QTEE_OBJ_OK || app_obj == QTEE_OBJ_NULL) {
		printf("rw-qtee: lookup(%s) failed (e=%d res=%d obj=%u)\n",
		    app_name, err, res, app_obj);
		return err != 0 ? err : EIO;
	}
	app_out->obj = app_obj;
	app_out->arch_type = (arch_type == 1u || arch_type == 2u) ? arch_type : 2u;
	app_out->rgn_slot = 0;
	app_out->is_external = false;
	printf("rw-qtee: builtin TA %s opened (obj=%u arch=%u)\n",
	    app_name, app_obj, app_out->arch_type);
	return 0;
}

static int
qtee_load_elf_region_locked(const char *elf_path, const char *slot_key,
    struct qtee_dyn_region **rgn_out)
{
	for (uint32_t i = 0; i < QTEE_COMPAT_MAX_SLOTS; i++) {
		if (qtee_dyn_regions[i].used && strcmp(qtee_dyn_regions[i].name, slot_key) == 0) {
			*rgn_out = &qtee_dyn_regions[i];
			return 0;
		}
	}
	int free_slot = -1;
	for (uint32_t i = 0; i < QTEE_COMPAT_MAX_SLOTS; i++) {
		if (!qtee_dyn_regions[i].used) {
			free_slot = (int)i;
			break;
		}
	}
	if (free_slot < 0) {
		return ENOMEM;
	}

	vfs_context_t ctx = vfs_context_kernel();
	vnode_t vp = NULLVP;
	int err = vnode_open(elf_path, FREAD | O_NONBLOCK, 0, 0, &vp, ctx);
	if (err != 0 || vp == NULLVP) {
		printf("rw-qtee: vnode_open(%s) failed (%d)\n", elf_path, err);
		return err ? err : ENOENT;
	}
	struct vnode_attr va;
	VATTR_INIT(&va);
	VATTR_WANTED(&va, va_data_size);
	err = vnode_getattr(vp, &va, ctx);
	if (err != 0 || va.va_data_size < 64 || va.va_data_size > QTEE_COMPAT_MAX_ELF_SIZE) {
		vnode_close(vp, FREAD, ctx);
		printf("rw-qtee: bad ELF size %llu for %s\n",
		    (unsigned long long)va.va_data_size, elf_path);
		return EINVAL;
	}
	size_t elf_len = (size_t)va.va_data_size;

	struct qtee_dyn_region *r = &qtee_dyn_regions[free_slot];
	bzero(r, sizeof(*r));
	if (qtee_fp_reserve.va != NULL && qtee_fp_reserve.size >= round_page(elf_len)) {
		r->shm = qtee_fp_reserve;
		bzero(&qtee_fp_reserve, sizeof(qtee_fp_reserve));
	} else {
		err = qtee_shm_reserve(&r->shm, elf_len);
		if (err != 0) {
			vnode_close(vp, FREAD, ctx);
			printf("rw-qtee: contig alloc %zu failed (%d)\n", elf_len, err);
			return err;
		}
	}
	bzero(r->shm.va, r->shm.size);

	int resid = 0;
	err = vn_rdwr(UIO_READ, vp, (caddr_t)r->shm.va, (int)elf_len, 0,
	    UIO_SYSSPACE, 0, vfs_context_ucred(ctx), &resid,
	    vfs_context_proc(ctx));
	vnode_close(vp, FREAD, ctx);
	if (err != 0 || resid != 0) {
		printf("rw-qtee: read(%s) failed err=%d resid=%d\n", elf_path, err, resid);
		return EIO;
	}
	if (r->shm.va[0] != 0x7fu || r->shm.va[1] != 'E' ||
	    r->shm.va[2] != 'L' || r->shm.va[3] != 'F') {
		printf("rw-qtee: %s is not an ELF binary\n", elf_path);
		return ENOEXEC;
	}
	r->arch_type = (r->shm.va[4] == 2u) ? 2u : 1u;
	r->image_len = elf_len;
	strlcpy(r->name, slot_key, sizeof(r->name));
	if (!r->shm.registered) {
		qtee_shm_register(&r->shm);
	}
	FlushPoC_DcacheRegion((vm_offset_t)r->shm.va, r->shm.size);

	uint16_t objid = (uint16_t)(QTEE_DYN_RGN_OBJID_BASE + (uint16_t)free_slot);
	r->mem_rgn_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_MEM_RGN_SRVR_ID, objid);
	r->mem_map_handle = QTEE_HANDLE_MAKE_LOCAL(QTEE_MEM_MAP_SRVR_ID, objid);
	r->used = true;
	*rgn_out = r;
	printf("rw-qtee: staged %s (%zu B, arch=%u, pa=%#llx, reg=%u)\n",
	    elf_path, elf_len, r->arch_type, (unsigned long long)r->shm.pa, r->shm.registered ? 1u : 0u);
	return 0;
}

static int
redwood_qtee_compat_open_elf(const char *elf_path, const char *app_name,
    struct redwood_qtee_compat_app *app_out)
{
	if (elf_path == NULL || app_name == NULL || app_out == NULL) {
		return EINVAL;
	}
	bzero(app_out, sizeof(*app_out));

	int ie = redwood_qtee_init();
	if (ie != 0) {
		return ie;
	}
	(void)redwood_qtee_vfs_load_apfs();

	lck_mtx_lock(&qtee_lock);
	int err = qtee_ensure_compat_loader_locked();
	if (err == 0) {
		err = qtee_ensure_fp_cmd_shm_locked();
	}
	struct qtee_dyn_region *rgn = NULL;
	if (err == 0) {
		err = qtee_load_elf_region_locked(elf_path, "goodixfp_elf", &rgn);
	}
	if (err != 0) {
		lck_mtx_unlock(&qtee_lock);
		return err;
	}

	uint32_t app_obj = QTEE_OBJ_NULL;
	struct qtee_buf_arg bi = { .ptr = __DECONST(char *, app_name), .size = strlen(app_name) };
	uint32_t oi = rgn->mem_rgn_handle;
	int32_t res = -1;
	err = qtee_invoke(qtee_compat_loader_obj, QTEE_COMPAT_LOADER_OP_REGION,
	    &bi, 1, NULL, 0, &oi, 1, &app_obj, 1, &res);
	lck_mtx_unlock(&qtee_lock);
	(void)redwood_qtee_vfs_flush_apfs();

	if (err != 0 || res != QTEE_OBJ_OK || app_obj == QTEE_OBJ_NULL) {
		printf("rw-qtee: loadFromRegion(%s) failed (e=%d res=%d obj=%u)\n",
		    app_name, err, res, app_obj);
		return err != 0 ? err : EIO;
	}
	app_out->obj = app_obj;
	app_out->arch_type = rgn->arch_type;
	app_out->rgn_slot = QTEE_HANDLE_OBJID(rgn->mem_rgn_handle);
	app_out->is_external = true;
	printf("rw-qtee: external TA %s loaded (obj=%u arch=%u)\n",
	    app_name, app_obj, app_out->arch_type);
	return 0;
}

static int
redwood_qtee_compat_send(const struct redwood_qtee_compat_app *app,
    const void *req, size_t req_len, void *rsp, size_t rsp_len)
{
	if (app == NULL || app->obj == QTEE_OBJ_NULL || req == NULL || rsp == NULL ||
	    req_len == 0 || rsp_len == 0 || req_len > 32768u || rsp_len > 69632u) {
		return EINVAL;
	}
	uint8_t *req_echo = kalloc_data(req_len, Z_WAITOK | Z_ZERO);
	if (req_echo == NULL) {
		return ENOMEM;
	}
	uint32_t is64 = (app->arch_type == 2u) ? 1u : 0u;
	struct qtee_buf_arg bi[4] = {
		{ .ptr = __DECONST(void *, req), .size = req_len },
		{ .ptr = rsp,                    .size = rsp_len },
		{ .ptr = NULL,                   .size = 0 },
		{ .ptr = &is64,                  .size = sizeof(is64) },
	};
	struct qtee_buf_arg bo[2] = {
		{ .ptr = req_echo, .size = req_len },
		{ .ptr = rsp,      .size = rsp_len },
	};
	uint32_t oi[4] = { QTEE_OBJ_NULL, QTEE_OBJ_NULL, QTEE_OBJ_NULL, QTEE_OBJ_NULL };
	int32_t res = -1;

	lck_mtx_lock(&qtee_lock);
	int err = qtee_invoke(app->obj, QTEE_COMPAT_APP_OP_SEND,
	    bi, 4, bo, 2, oi, 4, NULL, 0, &res);
	lck_mtx_unlock(&qtee_lock);
	kfree_data(req_echo, req_len);
	(void)redwood_qtee_vfs_flush_apfs();

	if (err != 0 || res != QTEE_OBJ_OK) {
		printf("rw-qtee: send(obj=%u req=%zu rsp=%zu) failed (e=%d res=%d)\n",
		    app->obj, req_len, rsp_len, err, res);
		return err != 0 ? err : EIO;
	}
	return 0;
}

/*
 * Exact NX789J libgf_hal.so CaEntry::sendCommand -> QSEECom_send_modified_cmd wire ABI:
 *   - Copies cmd[0..cmd_len) into dedicated 64 KiB ShmBridge buffer qtee_fp_cmd_shm.
 *   - 64 B wrapper req[]:
 *       +0x08 u32 cmd_len, +0x0c u32 seq_num, +0x10 u64 ts_ms, +0x18 u32 dump_level (0),
 *       +0x20 u64 cmd_buf_pa (patched by TZ from oi[0] via offsets[0] = 0x20).
 *   - After return, copies updated cmd[0..cmd_len) back out from qtee_fp_cmd_shm.
 */
static int
redwood_qtee_compat_send_modified(const struct redwood_qtee_compat_app *app,
    void *cmd_buf, size_t cmd_len, uint64_t ts_ms)
{
	if (app == NULL || app->obj == QTEE_OBJ_NULL || cmd_buf == NULL ||
	    cmd_len < 32u || cmd_len > QTEE_FP_CMD_SHM_SIZE) {
		return EINVAL;
	}

	uint8_t req[64];
	uint8_t rsp[64];
	uint8_t req_echo[64];
	uint32_t offsets[4] = { 0x00u, 0x20u, 0u, 0u };
	uint32_t is64 = (app->arch_type == 2u) ? 1u : 0u;
	int32_t res = -1;

	bzero(req, sizeof(req));
	bzero(rsp, sizeof(rsp));
	bzero(req_echo, sizeof(req_echo));

	lck_mtx_lock(&qtee_lock);
	int err = qtee_ensure_fp_cmd_shm_locked();
	if (err != 0) {
		lck_mtx_unlock(&qtee_lock);
		return err;
	}
	uint32_t seq = ++qtee_cmd_seq;
	qtee_wr_u32(req + 0x08u, (uint32_t)cmd_len);
	qtee_wr_u32(req + 0x0cu, seq);
	qtee_wr_u64(req + 0x10u, ts_ms);
	qtee_wr_u32(req + 0x18u, (qtee_cmd_seq < 80u) ? 3u : 1u); /* dump_level=3 during initial enrollment, 1 (E only) steady-state */
	qtee_wr_u32(req + 0x28u, (uint32_t)QTEE_FP_CARVEOUT_SIZE); /* carveout size (2 MiB) */
	memcpy(rsp, req, sizeof(req)); /* matches libgf_hal.so: x1=x22, x3=x22 */

	size_t zlen = cmd_len + 32768u;
	if (zlen > qtee_fp_cmd_shm.size) {
		zlen = qtee_fp_cmd_shm.size;
	}
	bzero(qtee_fp_cmd_shm.va, zlen);
	memcpy(qtee_fp_cmd_shm.va, cmd_buf, cmd_len);
	FlushPoC_DcacheRegion((vm_offset_t)qtee_fp_cmd_shm.va, qtee_fp_cmd_shm.size);

	struct qtee_buf_arg bi[4] = {
		{ .ptr = req,     .size = sizeof(req) },
		{ .ptr = rsp,     .size = sizeof(rsp) },
		{ .ptr = offsets, .size = sizeof(offsets) },
		{ .ptr = &is64,   .size = sizeof(is64) },
	};
	struct qtee_buf_arg bo[2] = {
		{ .ptr = req_echo, .size = sizeof(req_echo) },
		{ .ptr = rsp,      .size = sizeof(rsp) },
	};
	uint32_t oi[4] = {
		qtee_fp_cmd_rgn_handle, qtee_fp_carveout_rgn_handle,
		QTEE_OBJ_NULL, QTEE_OBJ_NULL
	};

	err = qtee_invoke(app->obj, QTEE_COMPAT_APP_OP_SEND,
	    bi, 4, bo, 2, oi, 4, NULL, 0, &res);

	if (err == 0 && res == QTEE_OBJ_OK) {
		FlushPoC_DcacheRegion((vm_offset_t)qtee_fp_cmd_shm.va, qtee_fp_cmd_shm.size);
		memcpy(cmd_buf, qtee_fp_cmd_shm.va, cmd_len);
		uint32_t wrap_rc = qtee_rd_u32(rsp + 0x1cu);
		const uint8_t *cb = (const uint8_t *)cmd_buf;
		uint32_t gf_err_val = qtee_rd_u32(cb + 12u);
		if (seq <= 16u || wrap_rc != 0u || gf_err_val != 0u) {
			printf("rw-qtee: send_mod seq=%u len=%zu wrap_rc=%#x cmd=[%#x %#x %#x %#x]\n",
			    seq, cmd_len, wrap_rc,
			    qtee_rd_u32(cb + 0u), qtee_rd_u32(cb + 4u),
			    qtee_rd_u32(cb + 8u), gf_err_val);
			if (cmd_len < qtee_fp_cmd_shm.size) {
				size_t avail = qtee_fp_cmd_shm.size - cmd_len;
				if (avail > 32768u) {
					avail = 32768u;
				}
				const uint8_t *lp = qtee_fp_cmd_shm.va + cmd_len;
				char line[256];
				size_t li = 0, total = 0;
				for (size_t i = 0; i < avail && total < 2048u; i++) {
					uint8_t ch = lp[i];
					if (ch == 0u) {
						if (li > 0u) {
							line[li] = '\0';
							printf("rw-gf-ta[%u]: %s\n", seq, line);
							li = 0u;
						}
						/* Skip small padding gaps, stop after 4 consecutive NULs when text already seen */
						if (total > 0u && i + 4u < avail &&
						    lp[i + 1u] == 0u && lp[i + 2u] == 0u && lp[i + 3u] == 0u) {
							break;
						}
						continue;
					}
					if (ch == '\n' || ch == '\r') {
						if (li > 0u) {
							line[li] = '\0';
							printf("rw-gf-ta[%u]: %s\n", seq, line);
							li = 0u;
						}
						continue;
					}
					if (ch >= 0x20u && ch < 0x7fu) {
						if (li + 1u < sizeof(line)) {
							line[li++] = (char)ch;
							total++;
						} else {
							line[li] = '\0';
							printf("rw-gf-ta[%u]: %s\n", seq, line);
							li = 0u;
						}
					}
				}
				if (li > 0u) {
					line[li] = '\0';
					printf("rw-gf-ta[%u]: %s\n", seq, line);
				}
			}
		}
	}
	lck_mtx_unlock(&qtee_lock);
	(void)redwood_qtee_vfs_flush_apfs();

	if (err != 0 || res != QTEE_OBJ_OK) {
		printf("rw-qtee: send_mod(obj=%u len=%zu seq=%u) failed (e=%d res=%d)\n",
		    app->obj, cmd_len, seq, err, res);
		return err != 0 ? err : EIO;
	}
	return 0;
}

static void
redwood_qtee_compat_close(struct redwood_qtee_compat_app *app)
{
	if (app == NULL || app->obj == QTEE_OBJ_NULL) {
		return;
	}
	lck_mtx_lock(&qtee_lock);
	int32_t res = 0;
	uint32_t close_op = app->is_external ? QTEE_COMPAT_APP_OP_UNLOAD : QTEE_COMPAT_APP_OP_DISCONNECT;
	(void)qtee_invoke(app->obj, close_op, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &res);
	(void)qtee_invoke(app->obj, QTEE_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &res);
	lck_mtx_unlock(&qtee_lock);
	(void)redwood_qtee_vfs_flush_apfs();
	bzero(app, sizeof(*app));
}

#endif /* !REDWOOD_FP_HOST_TEST */
#endif /* _REDWOOD_QTEE_COMPAT_INC_ */
