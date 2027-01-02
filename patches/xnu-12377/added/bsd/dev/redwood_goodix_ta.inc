/*
 * redwood_goodix_ta.inc -- NX789J (SM8750) Goodix GF95xx (Delmar optical) TA lifecycle,
 * command wire wrappers, and Phase T2 bringup ioctls.
 *
 * All command IDs, target IDs, and struct lengths verified directly from NX789J Slot B
 * libgf_hal.so + zte_fingerprint.ko (see T1_GOODIX_PROTOCOL_AUDIT.md).
 *
 * STRICT SAFETY:
 *   - Disabled / powered off at boot; only invoked via explicit FWRITE ioctl.
 *   - Zero writes to Android /data/vendor/goodix/ or /mnt/vendor/persist/.
 *   - Hard OLED HBM ceiling (<= 800 ms default, <= 1500 ms max) with immediate DBV restore.
 *   - NEVER invokes keymaster64 0x21004 (GK_DELETE_ALL_USERS).
 */

#ifndef _REDWOOD_GOODIX_TA_INC_
#define _REDWOOD_GOODIX_TA_INC_

#define RW_GF95_ELF_PATH                "/private/var/hakios/goodix/fw/goodixfp.elf"
#define RW_GF95_IOS_ACTIVE_DIR          "/data/vendor/goodix_ios"
#define RW_GF95_IOS_GID                 501u

#define RW_GF95_TARGET_CORE             1000u   /* 0x3e8 */
#define RW_GF95_TARGET_ALGO             1001u   /* 0x3e9 */
#define RW_GF95_TARGET_SENSOR           1002u   /* 0x3ea */
#define RW_GF95_TARGET_SYNC             1012u   /* 0x3f4 */

/* TARGET_CORE (1000) */
#define RW_GF95_CMD_SET_ACTIVE_GROUP    0x00u   /* 292 B */
#define RW_GF95_CMD_AUTHENTICATE        0x01u   /* 56 B */
#define RW_GF95_CMD_ENROLL              0x03u   /* 112 B, 69 B HAT @ +0x25 */
#define RW_GF95_CMD_GET_AUTH_ID         0x05u   /* 40 B */
#define RW_GF95_CMD_REMOVE              0x06u   /* 124 B */
#define RW_GF95_CMD_ENUMERATE           0x07u   /* 116 B */
#define RW_GF95_CMD_CANCEL              0x08u   /* 32 B */
#define RW_GF95_CMD_SAVE_TEMPLATES      0x09u   /* 40 B */
#define RW_GF95_CMD_SEND_HMAC_KEY       0x0au   /* 288 B, 256 B raw KM 0x205 rsp @ +0x20 */
#define RW_GF95_CMD_GEN_CHALLENGE       0x0eu   /* 40 B */
#define RW_GF95_CMD_REVOKE_CHALLENGE    0x0fu   /* 40 B */
#define RW_GF95_CMD_INVAL_AUTH_ID       0x10u   /* 40 B */

/* TARGET_ALGO (1001) */
#define RW_GF95_CMD_ALGO_INIT           0x00u   /* 48 B */
#define RW_GF95_CMD_ALGO_ENROLL_IMG     0x01u   /* 184 B */
#define RW_GF95_CMD_ALGO_AUTH_IMG       0x02u   /* 240 B */
#define RW_GF95_CMD_ALGO_FINISH_ENROLL  0x18u   /* 44 B */
#define RW_GF95_CMD_ALGO_ENROLL_END     0x1du   /* 44 B */

/* TARGET_SENSOR (1002) */
#define RW_GF95_CMD_SENSOR_DETECTOR_INIT 0x00u  /* 40 B */
#define RW_GF95_CMD_SENSOR_DETECT       0x01u   /* 48 B */
#define RW_GF95_CMD_SENSOR_INIT         0x02u   /* 656 B (0x290) */
#define RW_GF95_CMD_SENSOR_CAPTURE      0x03u   /* 96 B */
#define RW_GF95_CMD_SENSOR_WAKEUP       0x09u   /* 36 B */
#define RW_GF95_CMD_SENSOR_READ_IMG     0x65u   /* 88 B */

#define RW_GF95_LEN_SET_ACTIVE_GROUP    292u
#define RW_GF95_LEN_AUTHENTICATE        56u
#define RW_GF95_LEN_ENROLL              112u
#define RW_GF95_LEN_AUTH_ID             40u
#define RW_GF95_LEN_REMOVE              124u
#define RW_GF95_LEN_ENUMERATE           116u
#define RW_GF95_LEN_CANCEL              32u
#define RW_GF95_LEN_SAVE_TEMPLATES      40u
#define RW_GF95_LEN_SEND_HMAC_KEY       288u
#define RW_GF95_LEN_CHALLENGE           40u
#define RW_GF95_LEN_ALGO_INIT           48u
#define RW_GF95_LEN_ALGO_ENROLL_IMG     184u
#define RW_GF95_LEN_ALGO_AUTH_IMG       240u
#define RW_GF95_LEN_ALGO_FINISH_ENROLL  44u
#define RW_GF95_LEN_ALGO_ENROLL_END     44u
#define RW_GF95_LEN_SENSOR_DETECTOR_INIT 40u
#define RW_GF95_LEN_SENSOR_DETECT       48u
#define RW_GF95_LEN_SENSOR_INIT         656u
#define RW_GF95_LEN_SENSOR_CAPTURE      96u
#define RW_GF95_LEN_SENSOR_WAKEUP       36u
#define RW_GF95_LEN_SENSOR_READ_IMG     88u
#define RW_GF95_LEN_SYNC_INIT           14264u

static inline void
rw_gf_wr32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v & 0xffu); p[1] = (uint8_t)((v >> 8) & 0xffu);
	p[2] = (uint8_t)((v >> 16) & 0xffu); p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static inline void
rw_gf_wr64(uint8_t *p, uint64_t v)
{
	rw_gf_wr32(p, (uint32_t)(v & 0xffffffffULL));
	rw_gf_wr32(p + 4u, (uint32_t)(v >> 32));
}

static inline uint32_t
rw_gf_rd32(const uint8_t *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
	       ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint64_t
rw_gf_rd64(const uint8_t *p)
{
	return (uint64_t)rw_gf_rd32(p) | ((uint64_t)rw_gf_rd32(p + 4u) << 32);
}

/* Pure wire-format builders shared with host unit tests */
static inline void
rw_gf_build_hdr(uint8_t *buf, uint32_t target_id, uint32_t cmd_id)
{
	buf[0] = 0u; /* reset_flag cleared before TX */
	rw_gf_wr32(buf + 4u, target_id);
	rw_gf_wr32(buf + 8u, cmd_id);
	rw_gf_wr32(buf + 12u, 0u);
}

static inline void
rw_gf_build_send_hmac_key(uint8_t out[RW_GF95_LEN_SEND_HMAC_KEY], const uint8_t km_rsp_256[256])
{
	memset(out, 0, RW_GF95_LEN_SEND_HMAC_KEY);
	rw_gf_build_hdr(out, RW_GF95_TARGET_CORE, RW_GF95_CMD_SEND_HMAC_KEY);
	memcpy(out + 0x20u, km_rsp_256, 256u);
}

static inline void
rw_gf_build_wakeup(uint8_t out[RW_GF95_LEN_SENSOR_WAKEUP], uint8_t screen_idx)
{
	memset(out, 0, RW_GF95_LEN_SENSOR_WAKEUP);
	rw_gf_build_hdr(out, RW_GF95_TARGET_SENSOR, RW_GF95_CMD_SENSOR_WAKEUP);
	out[0x20u] = 0u;
	out[0x21u] = screen_idx;
	out[0x22u] = 0u;
}

static inline void
rw_gf_build_detector_init(uint8_t out[RW_GF95_LEN_SENSOR_DETECTOR_INIT], uint64_t unix_sec)
{
	memset(out, 0, RW_GF95_LEN_SENSOR_DETECTOR_INIT);
	rw_gf_build_hdr(out, RW_GF95_TARGET_SENSOR, RW_GF95_CMD_SENSOR_DETECTOR_INIT);
	rw_gf_wr64(out + 0x20u, unix_sec);
}

static inline void
rw_gf_build_detect(uint8_t out[RW_GF95_LEN_SENSOR_DETECT])
{
	memset(out, 0, RW_GF95_LEN_SENSOR_DETECT);
	rw_gf_build_hdr(out, RW_GF95_TARGET_SENSOR, RW_GF95_CMD_SENSOR_DETECT);
}

static inline void
rw_gf_build_sensor_init(uint8_t out[RW_GF95_LEN_SENSOR_INIT])
{
	memset(out, 0, RW_GF95_LEN_SENSOR_INIT);
	rw_gf_build_hdr(out, RW_GF95_TARGET_SENSOR, RW_GF95_CMD_SENSOR_INIT);
	out[0x286u] = 1u; /* bootloader unlocked -> load *.so.unlocked calibration files */
}

static inline void
rw_gf_build_algo_init(uint8_t out[RW_GF95_LEN_ALGO_INIT])
{
	memset(out, 0, RW_GF95_LEN_ALGO_INIT);
	rw_gf_build_hdr(out, RW_GF95_TARGET_ALGO, RW_GF95_CMD_ALGO_INIT);
}

static inline void
rw_gf_build_set_active_group(uint8_t out[RW_GF95_LEN_SET_ACTIVE_GROUP], uint32_t gid, const char *dir)
{
	memset(out, 0, RW_GF95_LEN_SET_ACTIVE_GROUP);
	rw_gf_build_hdr(out, RW_GF95_TARGET_CORE, RW_GF95_CMD_SET_ACTIVE_GROUP);
	rw_gf_wr32(out + 0x20u, gid);
	size_t n = strlen(dir);
	if (n > 255u) n = 255u;
	memcpy(out + 0x24u, dir, n);
}

static inline void
rw_gf_build_capture(uint8_t out[RW_GF95_LEN_SENSOR_CAPTURE], uint32_t mode, uint32_t enroll_step)
{
	memset(out, 0, RW_GF95_LEN_SENSOR_CAPTURE);
	rw_gf_build_hdr(out, RW_GF95_TARGET_SENSOR, RW_GF95_CMD_SENSOR_CAPTURE);
	rw_gf_wr32(out + 0x20u, 0u);     /* sensor_id */
	rw_gf_wr32(out + 0x24u, mode);   /* 1=enroll, 2=auth */
	rw_gf_wr64(out + 0x30u, 1ULL);   /* sensor_ids mask */
	rw_gf_wr32(out + 0x3cu, 1u);     /* flag_hbm */
	out[0x49u] = 1u;                 /* hbm_mode */
	rw_gf_wr32(out + 0x4cu, enroll_step);
}

static inline void
rw_gf_build_read_img(uint8_t out[RW_GF95_LEN_SENSOR_READ_IMG], uint16_t x_px, uint16_t y_px, uint16_t major_px)
{
	memset(out, 0, RW_GF95_LEN_SENSOR_READ_IMG);
	rw_gf_build_hdr(out, RW_GF95_TARGET_SENSOR, RW_GF95_CMD_SENSOR_READ_IMG);
	rw_gf_wr64(out + 0x20u, 1ULL);
	out[0x28u] = 1u;                 /* flag */
	out[0x29u] = 1u;                 /* ui_ready */
	rw_gf_wr32(out + 0x2cu, x_px);
	rw_gf_wr32(out + 0x30u, y_px);
	rw_gf_wr32(out + 0x34u, major_px);
}

static inline void
rw_gf_build_enroll_start(uint8_t out[RW_GF95_LEN_ENROLL], uint32_t gid, const uint8_t hat69[69])
{
	memset(out, 0, RW_GF95_LEN_ENROLL);
	rw_gf_build_hdr(out, RW_GF95_TARGET_CORE, RW_GF95_CMD_ENROLL);
	rw_gf_wr32(out + 0x20u, gid);
	memcpy(out + 0x25u, hat69, 69u);
}

static inline void
rw_gf_build_authenticate(uint8_t out[RW_GF95_LEN_AUTHENTICATE], uint32_t gid, uint64_t op_id)
{
	memset(out, 0, RW_GF95_LEN_AUTHENTICATE);
	rw_gf_build_hdr(out, RW_GF95_TARGET_CORE, RW_GF95_CMD_AUTHENTICATE);
	rw_gf_wr32(out + 0x20u, gid);
	rw_gf_wr64(out + 0x28u, op_id);
}

static inline void
rw_gf_build_get_auth_id(uint8_t out[RW_GF95_LEN_AUTH_ID])
{
	memset(out, 0, RW_GF95_LEN_AUTH_ID);
	rw_gf_build_hdr(out, RW_GF95_TARGET_CORE, RW_GF95_CMD_GET_AUTH_ID);
}

static inline void
rw_gf_build_remove(uint8_t out[RW_GF95_LEN_REMOVE], uint32_t gid, uint32_t fid)
{
	memset(out, 0, RW_GF95_LEN_REMOVE);
	rw_gf_build_hdr(out, RW_GF95_TARGET_CORE, RW_GF95_CMD_REMOVE);
	rw_gf_wr32(out + 0x20u, gid);
	rw_gf_wr32(out + 0x24u, fid);
}

static inline void
rw_gf_build_algo_enroll_img(uint8_t out[RW_GF95_LEN_ALGO_ENROLL_IMG], bool first_sensor)
{
	memset(out, 0, RW_GF95_LEN_ALGO_ENROLL_IMG);
	rw_gf_build_hdr(out, RW_GF95_TARGET_ALGO, RW_GF95_CMD_ALGO_ENROLL_IMG);
	rw_gf_wr64(out + 0x30u, 1ULL);
	out[0x38u] = first_sensor ? 1u : 0u;
	out[0x48u] = 0u;
}

static inline void
rw_gf_build_algo_auth_img(uint8_t out[RW_GF95_LEN_ALGO_AUTH_IMG])
{
	memset(out, 0, RW_GF95_LEN_ALGO_AUTH_IMG);
	rw_gf_build_hdr(out, RW_GF95_TARGET_ALGO, RW_GF95_CMD_ALGO_AUTH_IMG);
	rw_gf_wr64(out + 0x90u, 1ULL);
	out[0x98u] = 1u;
	rw_gf_wr32(out + 0x9cu, 0u);
	out[0xaau] = 0u;
}

static inline void
rw_gf_build_save_templates(uint8_t out[RW_GF95_LEN_SAVE_TEMPLATES], uint32_t gid, uint32_t fid)
{
	memset(out, 0, RW_GF95_LEN_SAVE_TEMPLATES);
	rw_gf_build_hdr(out, RW_GF95_TARGET_CORE, RW_GF95_CMD_SAVE_TEMPLATES);
	rw_gf_wr32(out + 0x20u, gid);
	rw_gf_wr32(out + 0x24u, fid);
}

static inline void
rw_gf_build_algo_finish_enroll(uint8_t out[RW_GF95_LEN_ALGO_FINISH_ENROLL],
    uint32_t gid, uint32_t fid, uint16_t rem)
{
	memset(out, 0, RW_GF95_LEN_ALGO_FINISH_ENROLL);
	rw_gf_build_hdr(out, RW_GF95_TARGET_ALGO, RW_GF95_CMD_ALGO_FINISH_ENROLL);
	rw_gf_wr32(out + 0x20u, gid);
	rw_gf_wr32(out + 0x24u, fid);
	out[0x28u] = (uint8_t)(rem & 0xffu);
	out[0x29u] = (uint8_t)(rem >> 8);
}

static inline void
rw_gf_build_algo_enroll_end(uint8_t out[RW_GF95_LEN_ALGO_ENROLL_END],
    uint32_t gid, uint32_t fid, uint16_t rem)
{
	memset(out, 0, RW_GF95_LEN_ALGO_ENROLL_END);
	rw_gf_build_hdr(out, RW_GF95_TARGET_ALGO, RW_GF95_CMD_ALGO_ENROLL_END);
	rw_gf_wr32(out + 0x20u, gid);
	rw_gf_wr32(out + 0x24u, fid);
	out[0x28u] = 0u;
	out[0x29u] = 0u;
	out[0x2au] = (uint8_t)(rem & 0xffu);
	out[0x2bu] = (uint8_t)(rem >> 8);
}

static inline uint32_t
rw_gf_parse_enumerate_rsp(const uint8_t en[RW_GF95_LEN_ENUMERATE],
    uint32_t gids[10], uint32_t fids[10])
{
	uint32_t cnt = rw_gf_rd32(en + 0x20u);
	if (cnt > 10u) {
		cnt = 10u;
	}
	for (uint32_t i = 0u; i < cnt; i++) {
		if (gids != NULL) {
			gids[i] = rw_gf_rd32(en + 0x24u + (size_t)i * 4u);
		}
		if (fids != NULL) {
			fids[i] = rw_gf_rd32(en + 0x4cu + (size_t)i * 4u);
		}
	}
	return cnt;
}

#ifndef REDWOOD_FP_HOST_TEST

#define RW_GF95_HBM_DBV         0x0fe0u /* stock NX789J optical FOD global HBM (4064) */

extern bool hakios_dada_panel_set_fp_hbm(bool on, uint32_t dbv) __attribute__((weak));
extern bool MiniAppleKeyStoreArmBioUnlock(uint32_t ttl_sec) __attribute__((weak));
extern void MiniAppleKeyStoreDropBioUnlock(void) __attribute__((weak));
extern void MiniAppleKeyStoreRevokeBioVault(void) __attribute__((weak));
extern bool MiniAppleCredentialManagerGrantBiometry(const uint8_t *ext_buf, size_t ext_len) __attribute__((weak));
extern void MiniAppleCredentialManagerClearAllBiometry(void) __attribute__((weak));

static struct redwood_qtee_compat_app g_gf_ta;
static bool g_gf_ta_loaded;
static bool g_gf_ta_inited;
static uint32_t g_gf_last_error;
static int32_t g_gf_last_errno;
static uint32_t g_gf_chip_type;
static uint32_t g_gf_cali_state;
static uint64_t g_gf_authenticator_id;
static uint64_t g_gf_active_challenge;
static char g_gf_ta_name_used[24];

static bool g_gf_hbm_pulsing;
static uint32_t g_gf_hbm_chan;
static uint32_t g_gf_hbm_off_gen;
static uint32_t g_gf_active_op;
static uint32_t g_gf_cancel_gen;
static uint32_t g_gf_fod_chan;
static uint32_t g_gf_fod_down;
static uint32_t g_gf_fod_px;
static uint32_t g_gf_fod_py;
static uint32_t g_gf_fod_major;
static uint32_t g_gf_panel_on = 1u;
static uint32_t g_gf_unlock_waiting;
static uint64_t g_gf_target_until_ms;

struct rw_gf_enroll_ctx {
	bool active;
	bool need_lift;
	uint32_t slot_id;
	uint32_t gf_fid;
	uint32_t steps_done;
	uint32_t total_steps;
	uint64_t challenge;
	struct redwood_fp_identity_rec pending;
};
static struct rw_gf_enroll_ctx g_gf_enroll;

static bool
rw_gf_hbm_pulse_start(void)
{
	if (hakios_dada_panel_set_fp_hbm != NULL &&
	    hakios_dada_panel_set_fp_hbm(true, RW_GF95_HBM_DBV)) {
		__atomic_store_n(&g_gf_hbm_pulsing, true, __ATOMIC_RELEASE);
		lck_mtx_lock(&fp_lock);
		g_fp_state.hbm_active = true;
		g_fp_state.hbm_on_count++;
		g_fp_state.current_dbv = RW_GF95_HBM_DBV;
		lck_mtx_unlock(&fp_lock);
		return true;
	}
	return false;
}

static void
rw_gf_hbm_pulse_stop(void)
{
	bool was = __atomic_exchange_n(&g_gf_hbm_pulsing, false, __ATOMIC_ACQ_REL);
	if (was) {
		/*
		 * w40: Restore normal panel DBV (0x51 at VBlank) BEFORE waking userland
		 * waiters so RedwoodFODHud does not dismiss _dimView while the OLED is
		 * still latched at global-HBM 0x0FE0 (eliminates end-of-capture flash).
		 */
		if (hakios_dada_panel_set_fp_hbm != NULL) {
			(void)hakios_dada_panel_set_fp_hbm(false, 0u);
		}
		__atomic_add_fetch(&g_gf_hbm_off_gen, 1u, __ATOMIC_ACQ_REL);
		wakeup(&g_gf_hbm_chan);
	}
	lck_mtx_lock(&fp_lock);
	g_fp_state.hbm_active = false;
	if (hakios_dada_panel_get_brightness != NULL) {
		g_fp_state.current_dbv = hakios_dada_panel_get_brightness();
	}
	lck_mtx_unlock(&fp_lock);
}

bool
redwood_fingerprint_lock_target(void)
{
	return __atomic_load_n(&g_gf_unlock_waiting, __ATOMIC_ACQUIRE) != 0u &&
	       __atomic_load_n(&g_gf_panel_on, __ATOMIC_ACQUIRE) != 0u &&
	       fp_now_ms() < __atomic_load_n(&g_gf_target_until_ms, __ATOMIC_ACQUIRE);
}

static void
rw_gf_end_lock_target(void)
{
	__atomic_store_n(&g_gf_unlock_waiting, 0u, __ATOMIC_RELEASE);
	__atomic_store_n(&g_gf_target_until_ms, 0ULL, __ATOMIC_RELEASE);
}

static bool
rw_gf_caller_is_exe(const char *path)
{
	char buf[128];
	bzero(buf, sizeof(buf));
	proc_selfname(buf, sizeof(buf));
	const char *base = strrchr(path, '/');
	base = (base != NULL) ? (base + 1) : path;
	return strcmp(buf, base) == 0;
}

static bool
rw_gf_caller_is_bkd_root(void)
{
	return kauth_cred_getuid(kauth_cred_get()) == 0u &&
	       rw_gf_caller_is_exe("/usr/libexec/biometrickitd");
}

static int
rw_gf_wait_fod_state(bool want_down, uint32_t timeout_ms, uint32_t cancel_snap)
{
	if (timeout_ms == 0u) {
		timeout_ms = 2500u;
	}
	if (timeout_ms > 30000u) {
		timeout_ms = 30000u;
	}
	uint64_t deadline = fp_now_ms() + timeout_ms;
	lck_mtx_lock(&fp_lock);
	for (;;) {
		if (__atomic_load_n(&g_fp_quiesced, __ATOMIC_ACQUIRE) != 0u) {
			lck_mtx_unlock(&fp_lock);
			return ENXIO;
		}
		if (__atomic_load_n(&g_gf_cancel_gen, __ATOMIC_ACQUIRE) != cancel_snap) {
			lck_mtx_unlock(&fp_lock);
			return ECANCELED;
		}
		if (__atomic_load_n(&g_gf_panel_on, __ATOMIC_ACQUIRE) == 0u) {
			lck_mtx_unlock(&fp_lock);
			return ECANCELED;
		}
		bool is_down = (__atomic_load_n(&g_gf_fod_down, __ATOMIC_ACQUIRE) != 0u);
		if (is_down == want_down) {
			lck_mtx_unlock(&fp_lock);
			return 0;
		}
		uint64_t now = fp_now_ms();
		if (now >= deadline) {
			lck_mtx_unlock(&fp_lock);
			return ETIMEDOUT;
		}
		uint64_t rem_ms = deadline - now;
		if (rem_ms > 500u) {
			rem_ms = 500u;
		}
		struct timespec ts = {
			.tv_sec = (time_t)(rem_ms / 1000u),
			.tv_nsec = (long)((rem_ms % 1000u) * 1000000ULL),
		};
		int sr = msleep(&g_gf_fod_chan, &fp_lock, PZERO | PCATCH, "rw-fp-fod", &ts);
		if (sr == EINTR || sr == ERESTART) {
			lck_mtx_unlock(&fp_lock);
			return EINTR;
		}
	}
}

static int
rw_gf_wait_hbm_off(struct redwood_fp_hbm_wait *hw, uint32_t cancel_snap)
{
	if (hw->timeout_ms == 0u) {
		hw->cur_gen = __atomic_load_n(&g_gf_hbm_off_gen, __ATOMIC_ACQUIRE);
		hw->hbm_active = __atomic_load_n(&g_gf_hbm_pulsing, __ATOMIC_ACQUIRE) ? 1u : 0u;
		return 0;
	}
	uint32_t tmo = hw->timeout_ms;
	if (tmo > 2000u) {
		tmo = 2000u;
	}
	uint64_t deadline = fp_now_ms() + tmo;
	lck_mtx_lock(&fp_lock);
	for (;;) {
		if (__atomic_load_n(&g_fp_quiesced, __ATOMIC_ACQUIRE) != 0u) {
			lck_mtx_unlock(&fp_lock);
			return ENXIO;
		}
		if (__atomic_load_n(&g_gf_cancel_gen, __ATOMIC_ACQUIRE) != cancel_snap ||
		    __atomic_load_n(&g_gf_panel_on, __ATOMIC_ACQUIRE) == 0u) {
			lck_mtx_unlock(&fp_lock);
			return ECANCELED;
		}
		uint32_t cur = __atomic_load_n(&g_gf_hbm_off_gen, __ATOMIC_ACQUIRE);
		if (cur != hw->after_gen) {
			hw->cur_gen = cur;
			hw->hbm_active = __atomic_load_n(&g_gf_hbm_pulsing, __ATOMIC_ACQUIRE) ? 1u : 0u;
			lck_mtx_unlock(&fp_lock);
			return 0;
		}
		uint64_t now = fp_now_ms();
		if (now >= deadline) {
			hw->cur_gen = cur;
			hw->hbm_active = __atomic_load_n(&g_gf_hbm_pulsing, __ATOMIC_ACQUIRE) ? 1u : 0u;
			lck_mtx_unlock(&fp_lock);
			return ETIMEDOUT;
		}
		uint64_t rem_ms = deadline - now;
		if (rem_ms > 200u) {
			rem_ms = 200u;
		}
		struct timespec ts = {
			.tv_sec = (time_t)(rem_ms / 1000u),
			.tv_nsec = (long)((rem_ms % 1000u) * 1000000ULL),
		};
		int sr = msleep(&g_gf_hbm_chan, &fp_lock, PZERO | PCATCH, "rw-fp-hbm", &ts);
		if (sr == EINTR || sr == ERESTART) {
			lck_mtx_unlock(&fp_lock);
			return EINTR;
		}
	}
}

static int
rw_gf_ta_invoke(uint8_t *cmd, size_t cmd_len, uint32_t *gf_err_out)
{
	if (!g_gf_ta_loaded || cmd == NULL || cmd_len < 32u) {
		return ENODEV;
	}
	cmd[0] = 0u;
	uint64_t ts_ms = fp_now_ms();
	int err = redwood_qtee_compat_send_modified(&g_gf_ta, cmd, cmd_len, ts_ms);
	if (err != 0) {
		g_gf_last_error = (uint32_t)err;
		return err;
	}
	uint32_t gferr = rw_gf_rd32(cmd + 12u);
	g_gf_last_error = gferr;
	if (gf_err_out != NULL) {
		*gf_err_out = gferr;
	}
	if (cmd[0] != 0u) {
		printf("rw-gf: TA requested hardware reset (cmd=%u/%u)\n",
		    rw_gf_rd32(cmd + 4u), rw_gf_rd32(cmd + 8u));
	}
	return 0;
}

static void
rw_gf_hw_power_on_reset(void)
{
	/* Verified zte_fingerprint.ko sequence: GPIO 214 HIGH, wait 10ms, RST 78 LOW 10ms -> HIGH 5ms */
	fp_tlmm_gpio_output(RW_FP_GPIO_PWR, true, 8u);
	delay(10000u);
	fp_tlmm_gpio_output(RW_FP_GPIO_RST, false, 8u);
	delay(10000u);
	fp_tlmm_gpio_output(RW_FP_GPIO_RST, true, 8u);
	delay(5000u);
	(void)fp_tlmm_gpio_read(RW_FP_GPIO_IRQ);
	uint32_t c_pwr = 0, io_pwr = 0, c_rst = 0, io_rst = 0, c_irq = 0, io_irq = 0;
	fp_tlmm_dump_pin(RW_FP_GPIO_PWR, &c_pwr, &io_pwr);
	fp_tlmm_dump_pin(RW_FP_GPIO_RST, &c_rst, &io_rst);
	fp_tlmm_dump_pin(RW_FP_GPIO_IRQ, &c_irq, &io_irq);
	printf("rw-gf: gpio pwr214=%#x/%#x rst78=%#x/%#x irq99=%#x/%#x\n",
	    c_pwr, io_pwr, c_rst, io_rst, c_irq, io_irq);
	lck_mtx_lock(&fp_lock);
	g_fp_state.power_state = (uint32_t)RW_FP_PWR_ON_IDLE;
	g_fp_state.reset_count++;
	lck_mtx_unlock(&fp_lock);
}

static int
rw_gf_ta_probe_and_init(struct redwood_fp_ta_probe *out)
{
	bzero(out, sizeof(*out));
	int err = 0;

	/* 0. Load isolated APFS SFS & identity store before starting TA */
	(void)redwood_qtee_vfs_load_apfs();
	(void)rw_fp_ids_load_once();

	/* 1. Power + reset sensor GPIOs (strictly no TZ SPI MMIO access) */
	rw_gf_hw_power_on_reset();
	out->irq_low = fp_hw_read_irq_low(NULL) ? 1u : 0u;

	/* 2. Load goodixfp.elf via CQSEEComCompatAppLoader (0x7a) op=0 loadFromRegion */
	if (!g_gf_ta_loaded) {
		err = redwood_qtee_compat_open_elf(RW_GF95_ELF_PATH, "goodixfp", &g_gf_ta);
		if (err == 0) {
			strlcpy(g_gf_ta_name_used, "goodixfp", sizeof(g_gf_ta_name_used));
		} else {
			printf("rw-gf: loadFromRegion(\"goodixfp\") err=%d; trying \"fingerprint\"\n", err);
			err = redwood_qtee_compat_open_elf(RW_GF95_ELF_PATH, "fingerprint", &g_gf_ta);
			if (err == 0) {
				strlcpy(g_gf_ta_name_used, "fingerprint", sizeof(g_gf_ta_name_used));
			}
		}
		if (err != 0) {
			out->step_failed = 1u;
			out->rc = err;
			return err;
		}
		g_gf_ta_loaded = true;
	}
	out->ta_loaded = 1u;
	strlcpy(out->ta_name, g_gf_ta_name_used, sizeof(out->ta_name));

	/* 3. keymaster64 GET_AUTH_TOKEN_KEY (0x205, ver=2) -> sendHmacKey (1000/0x0a, 288 B) */
	uint8_t km_rsp[256];
	uint32_t km_st = 0;
	err = rw_fp_km_fetch_raw_205_rsp(km_rsp, &km_st);
	out->km_status = km_st;
	if (err != 0) {
		out->step_failed = 2u;
		out->rc = err;
		return err;
	}
	uint8_t hmac_cmd[RW_GF95_LEN_SEND_HMAC_KEY];
	uint32_t gf_err = 0;
	rw_gf_build_send_hmac_key(hmac_cmd, km_rsp);
	err = rw_gf_ta_invoke(hmac_cmd, sizeof(hmac_cmd), &gf_err);
	out->hmac_gf_err = gf_err;
	bzero(km_rsp, sizeof(km_rsp));
	bzero(hmac_cmd, sizeof(hmac_cmd));
	if (err != 0 || gf_err != 0u) {
		out->step_failed = 3u;
		out->rc = err ? err : (int)gf_err;
		return err ? err : EIO;
	}

	/* 4. Sensor::doWakeup (1002/0x09, 36 B) — matches HalContext::init() */
	uint8_t wk[RW_GF95_LEN_SENSOR_WAKEUP];
	rw_gf_build_wakeup(wk, 0xffu);
	err = rw_gf_ta_invoke(wk, sizeof(wk), &gf_err);
	out->wakeup_gf_err = gf_err;
	printf("rw-gf: wakeup err=%d gf_err=%u\n", err, gf_err);

	/* 5. SensorDetector::init (1002/0x00, 40 B, +0x20 = unix_sec) — matches HalContext::init() */
	clock_sec_t cal_sec = 0;
	clock_nsec_t cal_nsec = 0;
	clock_get_calendar_nanotime(&cal_sec, &cal_nsec);
	uint8_t dinit[RW_GF95_LEN_SENSOR_DETECTOR_INIT];
	for (int tries = 0; tries < 3; tries++) {
		rw_gf_build_detector_init(dinit, (uint64_t)cal_sec);
		err = rw_gf_ta_invoke(dinit, sizeof(dinit), &gf_err);
		if (err != 0 || gf_err != 0x458u) {
			break;
		}
		rw_gf_hw_power_on_reset();
	}
	printf("rw-gf: detector_init err=%d gf_err=%u sec=%llu\n",
	    err, gf_err, (unsigned long long)cal_sec);

	/* 6. SensorDetector::detectSensor (1002/0x01, 48 B) */
	uint8_t det[RW_GF95_LEN_SENSOR_DETECT];
	for (int tries = 0; tries < 3; tries++) {
		rw_gf_build_detect(det);
		err = rw_gf_ta_invoke(det, sizeof(det), &gf_err);
		if (err != 0 || gf_err != 0x458u) {
			break;
		}
		rw_gf_hw_power_on_reset();
	}
	out->detect_gf_err = gf_err;
	out->chip_type = rw_gf_rd32(det + 0x24u); /* +0x20 is hardcoded 3=DELMAR; +0x24 is real chip_type */
	g_gf_chip_type = out->chip_type;
	printf("rw-gf: detect err=%d gf_err=%u chip=%#x d=[%#x %#x %#x %#x]\n",
	    err, gf_err, out->chip_type,
	    rw_gf_rd32(det + 0x20u), rw_gf_rd32(det + 0x24u),
	    rw_gf_rd32(det + 0x28u), rw_gf_rd32(det + 0x2cu));

	/* 7. DataSynchronizer::init (1012/0x00, 14,264 B / 0x37b8) — matches HalContext::init() */
	uint8_t *sync = kalloc_data(RW_GF95_LEN_SYNC_INIT, Z_WAITOK | Z_ZERO);
	if (sync != NULL) {
		rw_gf_build_hdr(sync, RW_GF95_TARGET_SYNC, 0u);
		err = rw_gf_ta_invoke(sync, RW_GF95_LEN_SYNC_INIT, &gf_err);
		printf("rw-gf: sync_init err=%d gf_err=%u d=[%#x %#x %#x %#x]\n",
		    err, gf_err,
		    rw_gf_rd32(sync + 0x20u), rw_gf_rd32(sync + 0x24u),
		    rw_gf_rd32(sync + 0x28u), rw_gf_rd32(sync + 0x2cu));
		kfree_data(sync, RW_GF95_LEN_SYNC_INIT);
	}

	/* 8. DelmarSensor::init (1002/0x02, 656 B) */
	uint8_t *sinit = kalloc_data(RW_GF95_LEN_SENSOR_INIT, Z_WAITOK | Z_ZERO);
	if (sinit != NULL) {
		rw_gf_build_sensor_init(sinit);
		err = rw_gf_ta_invoke(sinit, RW_GF95_LEN_SENSOR_INIT, &gf_err);
		if (gf_err == 1064u) {
			rw_gf_hw_power_on_reset();
			rw_gf_build_sensor_init(sinit);
			err = rw_gf_ta_invoke(sinit, RW_GF95_LEN_SENSOR_INIT, &gf_err);
		}
		out->sensor_init_gf_err = gf_err;
		out->sensor_id_raw = rw_gf_rd32(sinit + 0x200u);
		kfree_data(sinit, RW_GF95_LEN_SENSOR_INIT);
		printf("rw-gf: sensor_init err=%d gf_err=%u id0=%#x\n", err, gf_err, out->sensor_id_raw);
	}

	/* 7. DelmarAlgo::init (1001/0x00, 48 B) */
	uint8_t ainit[RW_GF95_LEN_ALGO_INIT];
	rw_gf_build_algo_init(ainit);
	err = rw_gf_ta_invoke(ainit, sizeof(ainit), &gf_err);
	out->algo_init_gf_err = gf_err;
	g_gf_cali_state = rw_gf_rd32(ainit + 0x28u);
	out->cali_state = g_gf_cali_state;
	printf("rw-gf: algo_init err=%d gf_err=%u cali_state=%#x\n", err, gf_err, g_gf_cali_state);

	/* 8. FingerprintCore::setActiveGroup (1000/0x00, 292 B, isolated iOS dir) */
	uint8_t grp[RW_GF95_LEN_SET_ACTIVE_GROUP];
	rw_gf_build_set_active_group(grp, RW_GF95_IOS_GID, RW_GF95_IOS_ACTIVE_DIR);
	err = rw_gf_ta_invoke(grp, sizeof(grp), &gf_err);
	out->group_gf_err = gf_err;
	printf("rw-gf: setActiveGroup err=%d gf_err=%u\n", err, gf_err);

	/* 9. Enumerate templates (1000/0x07, 116 B) */
	uint8_t en[RW_GF95_LEN_ENUMERATE];
	memset(en, 0, sizeof(en));
	rw_gf_build_hdr(en, RW_GF95_TARGET_CORE, RW_GF95_CMD_ENUMERATE);
	err = rw_gf_ta_invoke(en, sizeof(en), &gf_err);
	out->enum_gf_err = gf_err;
	out->template_count = rw_gf_rd32(en + 0x20u);

	/* 10. Fetch authenticator_id (1000/0x05, 40 B) */
	uint8_t aid[RW_GF95_LEN_AUTH_ID];
	rw_gf_build_get_auth_id(aid);
	if (rw_gf_ta_invoke(aid, sizeof(aid), &gf_err) == 0 && gf_err == 0u) {
		g_gf_authenticator_id = rw_gf_rd64(aid + 0x20u);
	}

	out->fs_ops = (uint32_t)qtee_fs_ops;
	out->gpfs_ops = (uint32_t)qtee_gpfs_ops;
	out->rpmb_ops = (uint32_t)qtee_rpmb_ops;
	out->time_ops = (uint32_t)qtee_time_ops;
	g_gf_ta_inited = (out->sensor_init_gf_err == 0u && out->algo_init_gf_err == 0u);
	return 0;
}

static int
rw_gf_ensure_ready(void)
{
	if (g_gf_ta_loaded && g_gf_ta_inited) {
		return 0;
	}
	struct redwood_fp_ta_probe pr;
	int err = rw_gf_ta_probe_and_init(&pr);
	if (err != 0) {
		g_gf_last_errno = err;
		return err;
	}
	if (!g_gf_ta_inited) {
		g_gf_last_errno = EIO;
		return EIO;
	}
	return 0;
}

static int
rw_gf_refresh_auth_id(void)
{
	uint8_t aid[RW_GF95_LEN_AUTH_ID];
	uint32_t gf_err = 0;
	rw_gf_build_get_auth_id(aid);
	int err = rw_gf_ta_invoke(aid, sizeof(aid), &gf_err);
	if (err == 0 && gf_err == 0u) {
		g_gf_authenticator_id = rw_gf_rd64(aid + 0x20u);
	}
	return err;
}

static int
rw_gf_ta_enumerate_fids(uint32_t *out_count, uint32_t fids[10])
{
	uint8_t en[RW_GF95_LEN_ENUMERATE];
	uint32_t gf_err = 0;
	memset(en, 0, sizeof(en));
	rw_gf_build_hdr(en, RW_GF95_TARGET_CORE, RW_GF95_CMD_ENUMERATE);
	int err = rw_gf_ta_invoke(en, sizeof(en), &gf_err);
	if (err != 0 || gf_err != 0u) {
		return err ? err : EIO;
	}
	uint32_t cnt = rw_gf_parse_enumerate_rsp(en, NULL, fids);
	if (out_count != NULL) {
		*out_count = cnt;
	}
	return 0;
}

static bool
rw_gf_fid_in_list(uint32_t fid, const uint32_t *fids, uint32_t cnt)
{
	for (uint32_t i = 0u; i < cnt; i++) {
		if (fids[i] == fid) {
			return true;
		}
	}
	return false;
}

static void
rw_gf_cancel_ta(void)
{
	if (!g_gf_ta_loaded) {
		return;
	}
	uint8_t cxl[RW_GF95_LEN_CANCEL];
	memset(cxl, 0, sizeof(cxl));
	rw_gf_build_hdr(cxl, RW_GF95_TARGET_CORE, RW_GF95_CMD_CANCEL);
	(void)rw_gf_ta_invoke(cxl, sizeof(cxl), NULL);
}

static int
rw_gf_capture_and_read(uint32_t mode, uint32_t enroll_step, uint16_t x_px, uint16_t y_px,
    uint16_t major_px, uint32_t *cap_err_out, uint32_t *read_err_out,
    bool *hbm_on_out, uint32_t *hbm_dbv_out, uint32_t *restored_dbv_out)
{
	bool hbm_on = rw_gf_hbm_pulse_start();
	if (hbm_on_out != NULL) *hbm_on_out = hbm_on;
	if (hbm_dbv_out != NULL) *hbm_dbv_out = hbm_on ? RW_GF95_HBM_DBV : 0u;

	delay(85000u); /* w40: 85 ms HBM settle after 4 ms UI commit so dim+HBM hit same 120 Hz VBlank */

	uint8_t cap[RW_GF95_LEN_SENSOR_CAPTURE];
	uint32_t gf_err = 0;
	rw_gf_build_capture(cap, mode ? mode : 1u, enroll_step);
	int err = rw_gf_ta_invoke(cap, sizeof(cap), &gf_err);
	if (cap_err_out != NULL) *cap_err_out = gf_err;

	uint32_t read_err = 0;
	if (err == 0 && gf_err == 0u) {
		uint8_t rd[RW_GF95_LEN_SENSOR_READ_IMG];
		rw_gf_build_read_img(rd, x_px ? x_px : RW_FP_UFP_CENTER_X_PX,
		    y_px ? y_px : RW_FP_UFP_CENTER_Y_PX, major_px ? major_px : 80u);
		err = rw_gf_ta_invoke(rd, sizeof(rd), &read_err);
	}
	if (read_err_out != NULL) *read_err_out = read_err;
	printf("rw-gf: cap mode=%u step=%u xy=(%u,%u) hbm=%d cap=%u rd=%u\n",
	    mode, enroll_step, x_px, y_px, hbm_on ? 1 : 0, gf_err, read_err);

	/* ALWAYS restore DBV immediately after read (OLED anti-burn-in). */
	rw_gf_hbm_pulse_stop();
	if (restored_dbv_out != NULL) {
		*restored_dbv_out = (hakios_dada_panel_get_brightness != NULL)
		    ? hakios_dada_panel_get_brightness() : 0u;
	}
	return err;
}

static void
rw_gf_mesa_fill_status(struct redwood_fp_mesa_status *st)
{
	bzero(st, sizeof(*st));
	st->version = RW_FP_MESA_ABI_VERSION;
	st->powered = g_gf_ta_loaded ? 1u : 0u;
	st->ta_inited = g_gf_ta_inited ? 1u : 0u;
	st->km_ready = fp_km_hmac_ready ? 1u : 0u;
	st->gk_ready = fp_gk_loaded ? 1u : 0u;
	st->panel_on = __atomic_load_n(&g_gf_panel_on, __ATOMIC_ACQUIRE);
	st->fod_down = __atomic_load_n(&g_gf_fod_down, __ATOMIC_ACQUIRE);
	st->fod_px = __atomic_load_n(&g_gf_fod_px, __ATOMIC_ACQUIRE);
	st->fod_py = __atomic_load_n(&g_gf_fod_py, __ATOMIC_ACQUIRE);
	st->identity_count = __atomic_load_n(&g_fp_published_count, __ATOMIC_ACQUIRE);
	st->active_op = __atomic_load_n(&g_gf_active_op, __ATOMIC_ACQUIRE);
	st->hbm_active = __atomic_load_n(&g_gf_hbm_pulsing, __ATOMIC_ACQUIRE) ? 1u : 0u;
	st->last_gf_err = (int32_t)g_gf_last_error;
	st->last_errno = g_gf_last_errno;
	st->chip_type = g_gf_chip_type;
	st->cali_state = g_gf_cali_state;
	st->gk_sid = fp_gk_rec.sid;
	st->authenticator_id = g_gf_authenticator_id;
}

static int
rw_gf_mesa_enroll_begin(struct redwood_fp_enroll_begin *eb)
{
	if (eb->uid != 0u && eb->uid != RW_FP_IOS_UID) {
		return EINVAL;
	}
	int err = rw_gf_ensure_ready();
	if (err != 0) {
		return err;
	}
	if (g_gf_enroll.active) {
		rw_gf_cancel_ta();
		bzero(&g_gf_enroll, sizeof(g_gf_enroll));
	}

	uint32_t used_mask = 0u;
	for (uint32_t i = 0u; i < g_fp_ids.count; i++) {
		if (memcmp(g_fp_ids.items[i].uuid, eb->uuid, 16u) == 0) {
			return EEXIST;
		}
		used_mask |= 1u << g_fp_ids.items[i].slot_id;
	}
	uint32_t free_slot = 0u;
	for (uint32_t sl = 1u; sl <= RW_FP_MAX_IDENTITIES; sl++) {
		if ((used_mask & (1u << sl)) == 0u) {
			free_slot = sl;
			break;
		}
	}
	if (free_slot == 0u) {
		return ENOSPC;
	}

	uint8_t ch[RW_GF95_LEN_CHALLENGE];
	uint32_t gf_err = 0;
	memset(ch, 0, sizeof(ch));
	rw_gf_build_hdr(ch, RW_GF95_TARGET_CORE, RW_GF95_CMD_GEN_CHALLENGE);
	err = rw_gf_ta_invoke(ch, sizeof(ch), &gf_err);
	eb->ta_status = (int32_t)gf_err;
	if (err != 0 || gf_err != 0u) {
		return err ? err : EIO;
	}
	uint64_t challenge = rw_gf_rd64(ch + 0x20u);

	uint8_t hat69[69];
	uint64_t sid = 0;
	err = rw_fp_km_gk_verify_hat69(challenge, hat69, &sid);
	if (err != 0) {
		eb->ta_status = err;
		return err;
	}

	uint8_t enr[RW_GF95_LEN_ENROLL];
	rw_gf_build_enroll_start(enr, RW_GF95_IOS_GID, hat69);
	bzero(hat69, sizeof(hat69));
	err = rw_gf_ta_invoke(enr, sizeof(enr), &gf_err);
	bzero(enr, sizeof(enr));
	eb->ta_status = (int32_t)gf_err;
	if (err != 0 || gf_err != 0u) {
		return err ? err : EACCES;
	}

	bzero(&g_gf_enroll, sizeof(g_gf_enroll));
	g_gf_enroll.active = true;
	g_gf_enroll.slot_id = free_slot;
	g_gf_enroll.total_steps = 16u;
	g_gf_enroll.challenge = challenge;
	g_gf_enroll.pending.slot_id = free_slot;
	g_gf_enroll.pending.uid = RW_FP_IOS_UID;
	memcpy(g_gf_enroll.pending.uuid, eb->uuid, 16u);
	static const uint8_t zero_uuid[16] = { 0 };
	if (memcmp(g_gf_enroll.pending.uuid, zero_uuid, 16u) == 0) {
		read_random(g_gf_enroll.pending.uuid, 16u);
		g_gf_enroll.pending.uuid[6] = (g_gf_enroll.pending.uuid[6] & 0x0fu) | 0x40u;
		g_gf_enroll.pending.uuid[8] = (g_gf_enroll.pending.uuid[8] & 0x3fu) | 0x80u;
		memcpy(eb->uuid, g_gf_enroll.pending.uuid, 16u);
	}
	if (eb->name[0] != '\0') {
		strlcpy(g_gf_enroll.pending.name, eb->name, sizeof(g_gf_enroll.pending.name));
	} else {
		snprintf(g_gf_enroll.pending.name, sizeof(g_gf_enroll.pending.name), "Finger %u", free_slot);
	}
	eb->slot_id_out = free_slot;
	return 0;
}

static int
rw_gf_mesa_enroll_step(struct redwood_fp_enroll_step *es, uint32_t cancel_snap)
{
	if (!g_gf_enroll.active || !g_gf_ta_inited) {
		return EINVAL;
	}
	int err = 0;
	if (es->wait_finger != 0u) {
		if (g_gf_enroll.need_lift) {
			err = rw_gf_wait_fod_state(false, es->timeout_ms, cancel_snap);
			if (err != 0) return err;
			g_gf_enroll.need_lift = false;
		}
		err = rw_gf_wait_fod_state(true, es->timeout_ms, cancel_snap);
		if (err != 0) return err;
	}

	uint16_t px = (uint16_t)__atomic_load_n(&g_gf_fod_px, __ATOMIC_ACQUIRE);
	uint16_t py = (uint16_t)__atomic_load_n(&g_gf_fod_py, __ATOMIC_ACQUIRE);
	uint16_t maj = (uint16_t)__atomic_load_n(&g_gf_fod_major, __ATOMIC_ACQUIRE);
	uint32_t cap_err = 0, read_err = 0;
	err = rw_gf_capture_and_read(1u, g_gf_enroll.steps_done + 1u, px, py, maj,
	    &cap_err, &read_err, NULL, NULL, NULL);
	g_gf_enroll.need_lift = true;
	if (err != 0 || cap_err != 0u || read_err != 0u) {
		es->ta_status = (int32_t)(cap_err ? cap_err : read_err);
		es->capture_code = -1;
		es->steps_remaining = g_gf_enroll.total_steps > g_gf_enroll.steps_done
		    ? (g_gf_enroll.total_steps - g_gf_enroll.steps_done) : 1u;
		es->total_steps = g_gf_enroll.total_steps;
		es->done = 0u;
		es->committed = 0u;
		return err;
	}

	uint8_t aenr[RW_GF95_LEN_ALGO_ENROLL_IMG];
	uint32_t gf_err = 0;
	rw_gf_build_algo_enroll_img(aenr, true);
	err = rw_gf_ta_invoke(aenr, sizeof(aenr), &gf_err);
	es->ta_status = (int32_t)gf_err;
	if (err != 0) {
		return err;
	}
	uint32_t fid = rw_gf_rd32(aenr + 0x24u);
	uint16_t rem = (uint16_t)aenr[0x2cu] | ((uint16_t)aenr[0x2du] << 8);
	if (gf_err != 0u) {
		es->capture_code = -2;
		es->steps_remaining = rem ? rem :
		    (g_gf_enroll.total_steps > g_gf_enroll.steps_done
		        ? (g_gf_enroll.total_steps - g_gf_enroll.steps_done) : 1u);
		es->total_steps = g_gf_enroll.total_steps;
		es->done = 0u;
		es->committed = 0u;
		return 0;
	}
	g_gf_enroll.steps_done++;
	if (g_gf_enroll.gf_fid == 0u && fid != 0u) {
		g_gf_enroll.gf_fid = fid;
	}
	uint8_t f88 = aenr[0x88u];
	uint8_t fac = aenr[0xacu];
	uint32_t fin_err = 0u, save_err = 0u, end_err = 0u;
	bool ran_fin = false;

	if (g_gf_enroll.steps_done > 1u && f88 >= 1u) {
		uint8_t fin[RW_GF95_LEN_ALGO_FINISH_ENROLL];
		rw_gf_build_algo_finish_enroll(fin, RW_GF95_IOS_GID, g_gf_enroll.gf_fid, rem);
		err = rw_gf_ta_invoke(fin, sizeof(fin), &fin_err);
		ran_fin = true;
		if (err == 0 && fin_err == 0u) {
			rem = 0u;
		}
	}
	if (err == 0 && fac != 0u && rem > 0u) {
		rw_gf_build_hdr(aenr, RW_GF95_TARGET_ALGO, RW_GF95_CMD_ALGO_ENROLL_IMG);
		rw_gf_wr64(aenr + 0x30u, 1ULL);
		aenr[0x38u] = 1u;
		aenr[0x48u] = 0u;
		err = rw_gf_ta_invoke(aenr, sizeof(aenr), &gf_err);
		if (err == 0 && gf_err == 0u) {
			uint32_t fid2 = rw_gf_rd32(aenr + 0x24u);
			if (g_gf_enroll.gf_fid == 0u && fid2 != 0u) {
				g_gf_enroll.gf_fid = fid2;
			}
			rem = (uint16_t)aenr[0x2cu] | ((uint16_t)aenr[0x2du] << 8);
			f88 = aenr[0x88u];
			if (g_gf_enroll.steps_done > 1u && f88 >= 1u && rem > 0u) {
				uint8_t fin[RW_GF95_LEN_ALGO_FINISH_ENROLL];
				rw_gf_build_algo_finish_enroll(fin, RW_GF95_IOS_GID, g_gf_enroll.gf_fid, rem);
				err = rw_gf_ta_invoke(fin, sizeof(fin), &fin_err);
				ran_fin = true;
				if (err == 0 && fin_err == 0u) {
					rem = 0u;
				}
			}
		} else {
			es->ta_status = (int32_t)gf_err;
		}
	}
	if (err == 0 && rem == 0u) {
		uint8_t sv[RW_GF95_LEN_SAVE_TEMPLATES];
		rw_gf_build_save_templates(sv, RW_GF95_IOS_GID, g_gf_enroll.gf_fid);
		err = rw_gf_ta_invoke(sv, sizeof(sv), &save_err);
	}
	if (err == 0) {
		uint8_t eend[RW_GF95_LEN_ALGO_ENROLL_END];
		rw_gf_build_algo_enroll_end(eend, RW_GF95_IOS_GID, g_gf_enroll.gf_fid, rem);
		err = rw_gf_ta_invoke(eend, sizeof(eend), &end_err);
	}
	printf("rw-gf: enroll step=%u fid=%u rem=%u f88=%u fac=%u fin=%d/%u save=%u end=%u\n",
	    g_gf_enroll.steps_done, g_gf_enroll.gf_fid, (unsigned)rem,
	    (unsigned)f88, (unsigned)fac, ran_fin ? 1 : 0, fin_err, save_err, end_err);

	es->gf_fid = g_gf_enroll.gf_fid;
	es->steps_remaining = rem;
	es->total_steps = (g_gf_enroll.steps_done + rem > g_gf_enroll.total_steps)
	    ? (g_gf_enroll.steps_done + rem) : g_gf_enroll.total_steps;
	g_gf_enroll.total_steps = es->total_steps;
	es->done = 0u;
	es->committed = 0u;
	es->capture_code = (rem == 0u) ? 1 : 2;
	if (fin_err != 0u) {
		es->ta_status = (int32_t)fin_err;
	} else if (save_err != 0u) {
		es->ta_status = (int32_t)save_err;
	} else if (end_err != 0u) {
		es->ta_status = (int32_t)end_err;
	}

	if (rem == 0u) {
		(void)redwood_qtee_vfs_flush_apfs();
		(void)rw_gf_refresh_auth_id();
		uint32_t ecnt = 0, efids[10] = { 0 };
		bool verified = (err == 0 && fin_err == 0u && save_err == 0u && end_err == 0u &&
		    rw_gf_ta_enumerate_fids(&ecnt, efids) == 0 &&
		    rw_gf_fid_in_list(g_gf_enroll.gf_fid, efids, ecnt));
		printf("rw-gf: enroll commit verified=%d fid=%u enum_cnt=%u e0=%u\n",
		    verified ? 1 : 0, g_gf_enroll.gf_fid, ecnt, ecnt ? efids[0] : 0u);
		if (MiniAppleKeyStoreRevokeBioVault != NULL) {
			MiniAppleKeyStoreRevokeBioVault();
		}
		if (MiniAppleCredentialManagerClearAllBiometry != NULL) {
			MiniAppleCredentialManagerClearAllBiometry();
		}
		if (verified) {
			struct rw_fp_id_store next = g_fp_ids;
			if (next.count >= RW_FP_MAX_IDENTITIES) {
				err = ENOSPC;
			} else {
				g_gf_enroll.pending.gf_fid = g_gf_enroll.gf_fid;
				next.items[next.count++] = g_gf_enroll.pending;
				err = rw_fp_ids_save(&next);
			}
			if (err == 0) {
				es->done = 1u;
				es->committed = 1u;
			}
		} else if (err == 0) {
			err = EIO;
		}
		bzero(&g_gf_enroll, sizeof(g_gf_enroll));
	}
	return err;
}

static int
rw_gf_mesa_match(struct redwood_fp_match_req *mr, bool caller_is_bkd, uint32_t cancel_snap)
{
	mr->bio_unlock_armed = 0u;
	mr->acm_granted = 0u;
	mr->match_status = 0;

	if ((mr->for_unlock != 0u || mr->for_credential_set != 0u) && !caller_is_bkd) {
		return EPERM;
	}
	int err = rw_fp_ids_load_once();
	if (err != 0) return err;
	if (g_fp_ids.count == 0u) return ENOENT;
	err = rw_gf_ensure_ready();
	if (err != 0) return err;

	if (mr->wait_finger == 2u) {
		__atomic_store_n(&g_gf_unlock_waiting, (caller_is_bkd && mr->for_unlock) ? 1u : 0u, __ATOMIC_RELEASE);
		return 0;
	}
	if (mr->wait_finger != 0u) {
		err = rw_gf_wait_fod_state(true, mr->timeout_ms, cancel_snap);
		if (err != 0) return err;
	}

	uint8_t auth_cmd[RW_GF95_LEN_AUTHENTICATE];
	uint32_t gf_err = 0;
	rw_gf_build_authenticate(auth_cmd, RW_GF95_IOS_GID, 0ULL);
	err = rw_gf_ta_invoke(auth_cmd, sizeof(auth_cmd), &gf_err);
	if (err != 0 || gf_err != 0u) {
		mr->ta_status = (int32_t)gf_err;
		return err ? err : EIO;
	}

	uint16_t px = (uint16_t)__atomic_load_n(&g_gf_fod_px, __ATOMIC_ACQUIRE);
	uint16_t py = (uint16_t)__atomic_load_n(&g_gf_fod_py, __ATOMIC_ACQUIRE);
	uint16_t maj = (uint16_t)__atomic_load_n(&g_gf_fod_major, __ATOMIC_ACQUIRE);
	uint32_t cap_err = 0, read_err = 0;
	err = rw_gf_capture_and_read(2u, 0u, px, py, maj, &cap_err, &read_err, NULL, NULL, NULL);
	if (err != 0 || cap_err != 0u || read_err != 0u) {
		mr->ta_status = (int32_t)(cap_err ? cap_err : read_err);
		mr->match_status = 0;
		rw_gf_cancel_ta();
		return err;
	}

	uint8_t aimg[RW_GF95_LEN_ALGO_AUTH_IMG];
	rw_gf_build_algo_auth_img(aimg);
	err = rw_gf_ta_invoke(aimg, sizeof(aimg), &gf_err);
	mr->ta_status = (int32_t)gf_err;
	if (err != 0) {
		rw_gf_cancel_ta();
		return err;
	}
	uint32_t matched_gid = rw_gf_rd32(aimg + 0x30u);
	uint32_t matched_fid = rw_gf_rd32(aimg + 0x34u);
	printf("rw-gf: match gf_err=%u gid=%u fid=%u\n", gf_err, matched_gid, matched_fid);
	bzero(aimg, sizeof(aimg));
	rw_gf_cancel_ta();

	if (gf_err == 0u && matched_fid != 0u) {
		const struct redwood_fp_identity_rec *rec = NULL;
		for (uint32_t i = 0u; i < g_fp_ids.count; i++) {
			if (g_fp_ids.items[i].gf_fid == matched_fid &&
			    (mr->uid == 0xffffffffu || g_fp_ids.items[i].uid == mr->uid)) {
				rec = &g_fp_ids.items[i];
				break;
			}
		}
		if (rec != NULL) {
			mr->match_status = 1;
			mr->matched = *rec;
			if (mr->for_unlock != 0u && MiniAppleKeyStoreArmBioUnlock != NULL &&
			    MiniAppleKeyStoreArmBioUnlock(30u)) {
				mr->bio_unlock_armed = 1u;
			}
			if (mr->for_credential_set != 0u && mr->acm_context_len >= 16u &&
			    mr->acm_context_len <= RW_FP_MAX_ACM_CTX &&
			    MiniAppleCredentialManagerGrantBiometry != NULL &&
			    MiniAppleCredentialManagerGrantBiometry(mr->acm_context, mr->acm_context_len)) {
				mr->acm_granted = 1u;
			}
			return 0;
		}
	}
	mr->match_status = -1;
	return 0;
}

static int
rw_gf_mesa_delete(struct redwood_fp_delete_req *dr)
{
	int err = rw_fp_ids_load_once();
	if (err != 0) return err;
	err = rw_gf_ensure_ready();
	if (err != 0) return err;

	if (dr->mode == RW_FP_DELETE_ALL) {
		uint8_t rm[RW_GF95_LEN_REMOVE];
		uint32_t gf_err = 0;
		rw_gf_build_remove(rm, RW_GF95_IOS_GID, 0u);
		err = rw_gf_ta_invoke(rm, sizeof(rm), &gf_err);
		dr->ta_status = (int32_t)gf_err;
		if (err != 0 || gf_err != 0u) return err ? err : EIO;
		if (MiniAppleKeyStoreRevokeBioVault != NULL) MiniAppleKeyStoreRevokeBioVault();
		if (MiniAppleCredentialManagerClearAllBiometry != NULL) MiniAppleCredentialManagerClearAllBiometry();
		(void)redwood_qtee_vfs_flush_apfs();
		struct rw_fp_id_store empty;
		bzero(&empty, sizeof(empty));
		return rw_fp_ids_save(&empty);
	}
	if (dr->mode > RW_FP_DELETE_ALL_UID) {
		return EINVAL;
	}
	bool removed_any = false;
	for (uint32_t i = 0u; i < g_fp_ids.count;) {
		const struct redwood_fp_identity_rec *it = &g_fp_ids.items[i];
		bool hit = (dr->mode == RW_FP_DELETE_BY_UUID && it->uid == dr->uid &&
		    memcmp(it->uuid, dr->uuid, 16u) == 0) ||
		    (dr->mode == RW_FP_DELETE_BY_SLOT && it->slot_id == dr->slot_id) ||
		    (dr->mode == RW_FP_DELETE_ALL_UID && it->uid == dr->uid);
		if (!hit) {
			i++;
			continue;
		}
		uint8_t rm[RW_GF95_LEN_REMOVE];
		uint32_t gf_err = 0;
		rw_gf_build_remove(rm, RW_GF95_IOS_GID, it->gf_fid);
		err = rw_gf_ta_invoke(rm, sizeof(rm), &gf_err);
		dr->ta_status = (int32_t)gf_err;
		if (err != 0 || gf_err != 0u) return err ? err : EIO;
		if (MiniAppleKeyStoreRevokeBioVault != NULL) MiniAppleKeyStoreRevokeBioVault();
		if (MiniAppleCredentialManagerClearAllBiometry != NULL) MiniAppleCredentialManagerClearAllBiometry();
		(void)redwood_qtee_vfs_flush_apfs();
		struct rw_fp_id_store next = g_fp_ids;
		for (uint32_t j = i + 1u; j < next.count; j++) {
			next.items[j - 1u] = next.items[j];
		}
		next.count--;
		bzero(&next.items[next.count], sizeof(next.items[0]));
		err = rw_fp_ids_save(&next);
		if (err != 0) return err;
		removed_any = true;
		if (dr->mode != RW_FP_DELETE_ALL_UID) {
			return 0;
		}
	}
	return (removed_any || dr->mode == RW_FP_DELETE_ALL_UID) ? 0 : ENOENT;
}

static int
rw_gf_ta_km_test(struct redwood_fp_ta_km_test *out)
{
	bzero(out, sizeof(*out));
	if (!g_gf_ta_loaded) {
		return ENODEV;
	}
	uint8_t ch[RW_GF95_LEN_CHALLENGE];
	uint32_t gf_err = 0;
	memset(ch, 0, sizeof(ch));
	rw_gf_build_hdr(ch, RW_GF95_TARGET_CORE, RW_GF95_CMD_GEN_CHALLENGE);
	int err = rw_gf_ta_invoke(ch, sizeof(ch), &gf_err);
	out->chal_gf_err = gf_err;
	if (err != 0 || gf_err != 0u) {
		return err ? err : EIO;
	}
	g_gf_active_challenge = rw_gf_rd64(ch + 0x20u);
	out->challenge = g_gf_active_challenge;

	uint8_t hat69[69];
	uint64_t sid = 0;
	err = rw_fp_km_gk_verify_hat69(g_gf_active_challenge, hat69, &sid);
	out->gk_rc = err;
	out->sid = sid;
	if (err != 0) {
		return err;
	}

	uint8_t enr[RW_GF95_LEN_ENROLL];
	rw_gf_build_enroll_start(enr, RW_GF95_IOS_GID, hat69);
	bzero(hat69, sizeof(hat69));
	err = rw_gf_ta_invoke(enr, sizeof(enr), &gf_err);
	bzero(enr, sizeof(enr));
	out->enroll_start_gf_err = gf_err;

	/* Immediately cancel so km-test never leaves a partial template. */
	uint8_t cxl[RW_GF95_LEN_CANCEL];
	memset(cxl, 0, sizeof(cxl));
	rw_gf_build_hdr(cxl, RW_GF95_TARGET_CORE, RW_GF95_CMD_CANCEL);
	(void)rw_gf_ta_invoke(cxl, sizeof(cxl), NULL);

	return err;
}

static int
rw_gf_ta_capture_once(uint32_t mode, uint16_t x_px, uint16_t y_px, uint16_t major_px,
    struct redwood_fp_ta_capture_res *out)
{
	bzero(out, sizeof(*out));
	if (!g_gf_ta_loaded) {
		return ENODEV;
	}
	bool hbm_on = false;
	uint32_t hbm_dbv = 0u, restored_dbv = 0u;
	int err = rw_gf_capture_and_read(mode, 0u, x_px, y_px, major_px,
	    &out->capture_gf_err, &out->read_gf_err, &hbm_on, &hbm_dbv, &restored_dbv);
	out->hbm_was_active = hbm_on ? 1u : 0u;
	out->hbm_dbv = hbm_dbv;
	out->restored_dbv = restored_dbv;
	return err;
}

static void
rw_gf_ta_shutdown(void)
{
	rw_gf_end_lock_target();
	rw_gf_hbm_pulse_stop();
	bzero(&g_gf_enroll, sizeof(g_gf_enroll));
	lck_mtx_lock(&fp_lock);
	fp_hbm_disable(&g_fp_state, &g_fp_ring, &g_fp_hw_ops, NULL, false, fp_now_ms(), mach_absolute_time());
	lck_mtx_unlock(&fp_lock);
	if (g_gf_ta_loaded) {
		rw_gf_cancel_ta();
		redwood_qtee_compat_close(&g_gf_ta);
		g_gf_ta_loaded = false;
		g_gf_ta_inited = false;
	}
	fp_tlmm_gpio_output(RW_FP_GPIO_RST, false, 8u);
	fp_tlmm_gpio_output(RW_FP_GPIO_PWR, false, 8u);
	lck_mtx_lock(&fp_lock);
	g_fp_state.power_state = (uint32_t)RW_FP_PWR_OFF;
	lck_mtx_unlock(&fp_lock);
}

static int
sysctl_nx789j_qtee_stats(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char buf[256];
	snprintf(buf, sizeof(buf),
	    "ready=%d ta_loaded=%d ta_inited=%d name=%s cali=%#x last_err=%u "
	    "fs_ops=%llu gpfs_ops=%llu rpmb_ops=%llu time_ops=%llu",
	    qtee_ready_flag, g_gf_ta_loaded ? 1 : 0, g_gf_ta_inited ? 1 : 0,
	    g_gf_ta_name_used[0] ? g_gf_ta_name_used : "none",
	    g_gf_cali_state, g_gf_last_error,
	    (unsigned long long)qtee_fs_ops, (unsigned long long)qtee_gpfs_ops,
	    (unsigned long long)qtee_rpmb_ops, (unsigned long long)qtee_time_ops);
	return sysctl_io_string(req, buf, sizeof(buf), 0, NULL);
}

SYSCTL_PROC(_hw, OID_AUTO, nx789j_qtee_stats, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    NULL, 0, sysctl_nx789j_qtee_stats, "A",
    "NX789J QTEE 5.2.0 / Goodix GF95xx TA & listener stats");

#endif /* !REDWOOD_FP_HOST_TEST */
#endif /* _REDWOOD_GOODIX_TA_INC_ */
