/*
 * redwood_fp_ids.inc -- Isolated iOS Touch ID identity store (/private/var/hakios/goodix/identities.bin)
 * and SHA-256 biometric DB hash (pbioh) publisher for MiniACM / MiniAKS / libBKDM1.dylib.
 *
 * Shared pure validation and bio-hash logic runs unchanged in host ASan+UBSan unit tests.
 */

#ifndef _REDWOOD_FP_IDS_INC_
#define _REDWOOD_FP_IDS_INC_

#define RW_FP_IDS_FILE_PATH     "/private/var/hakios/goodix/identities.bin"
#define RW_FP_IDS_MAGIC         0x47464944u /* 'GFID' */
#define RW_FP_IOS_UID           501u

struct rw_fp_id_store {
	uint32_t magic;
	uint32_t count;
	struct redwood_fp_identity_rec items[RW_FP_MAX_IDENTITIES];
	uint32_t crc;
};

/* Pure integer SHA-256 (self-contained so host tests & kernel match byte-for-byte, FP_ARITH=0) */
struct rw_fp_sha256_ctx {
	uint32_t h[8];
	uint64_t total;
	uint8_t  buf[64];
	size_t   len;
};

static inline uint32_t
rw_fp_rotr32(uint32_t x, unsigned n)
{
	return (x >> n) | (x << (32u - n));
}

static inline void
rw_fp_sha256_block(uint32_t h[8], const uint8_t b[64])
{
	static const uint32_t k[64] = {
		0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u,
		0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
		0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
		0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
		0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
		0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
		0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u,
		0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
		0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
		0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
		0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u,
		0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
		0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u,
		0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
		0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
		0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u,
	};
	uint32_t w[64];
	for (unsigned i = 0u; i < 16u; i++) {
		w[i] = ((uint32_t)b[i * 4u] << 24) | ((uint32_t)b[i * 4u + 1u] << 16) |
		       ((uint32_t)b[i * 4u + 2u] << 8) | (uint32_t)b[i * 4u + 3u];
	}
	for (unsigned i = 16u; i < 64u; i++) {
		uint32_t s0 = rw_fp_rotr32(w[i - 15u], 7u) ^ rw_fp_rotr32(w[i - 15u], 18u) ^ (w[i - 15u] >> 3);
		uint32_t s1 = rw_fp_rotr32(w[i - 2u], 17u) ^ rw_fp_rotr32(w[i - 2u], 19u) ^ (w[i - 2u] >> 10);
		w[i] = w[i - 16u] + s0 + w[i - 7u] + s1;
	}
	uint32_t a = h[0], bb = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
	for (unsigned i = 0u; i < 64u; i++) {
		uint32_t S1 = rw_fp_rotr32(e, 6u) ^ rw_fp_rotr32(e, 11u) ^ rw_fp_rotr32(e, 25u);
		uint32_t ch = (e & f) ^ ((~e) & g);
		uint32_t t1 = hh + S1 + ch + k[i] + w[i];
		uint32_t S0 = rw_fp_rotr32(a, 2u) ^ rw_fp_rotr32(a, 13u) ^ rw_fp_rotr32(a, 22u);
		uint32_t maj = (a & bb) ^ (a & c) ^ (bb & c);
		uint32_t t2 = S0 + maj;
		hh = g; g = f; f = e; e = d + t1;
		d = c; c = bb; bb = a; a = t1 + t2;
	}
	h[0] += a; h[1] += bb; h[2] += c; h[3] += d;
	h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

static inline void
rw_fp_sha256_init(struct rw_fp_sha256_ctx *c)
{
	c->h[0] = 0x6a09e667u; c->h[1] = 0xbb67ae85u;
	c->h[2] = 0x3c6ef372u; c->h[3] = 0xa54ff53au;
	c->h[4] = 0x510e527fu; c->h[5] = 0x9b05688cu;
	c->h[6] = 0x1f83d9abu; c->h[7] = 0x5be0cd19u;
	c->total = 0ULL;
	c->len = 0u;
}

static inline void
rw_fp_sha256_update(struct rw_fp_sha256_ctx *c, const uint8_t *data, size_t n)
{
	c->total += n;
	while (n > 0u) {
		size_t take = 64u - c->len;
		if (take > n) take = n;
		memcpy(c->buf + c->len, data, take);
		c->len += take;
		data += take;
		n -= take;
		if (c->len == 64u) {
			rw_fp_sha256_block(c->h, c->buf);
			c->len = 0u;
		}
	}
}

static inline void
rw_fp_sha256_final(struct rw_fp_sha256_ctx *c, uint8_t out[32])
{
	uint64_t bits = c->total * 8ULL;
	c->buf[c->len++] = 0x80u;
	if (c->len > 56u) {
		memset(c->buf + c->len, 0, 64u - c->len);
		rw_fp_sha256_block(c->h, c->buf);
		c->len = 0u;
	}
	memset(c->buf + c->len, 0, 56u - c->len);
	for (unsigned i = 0u; i < 8u; i++) {
		c->buf[56u + i] = (uint8_t)(bits >> (56u - 8u * i));
	}
	rw_fp_sha256_block(c->h, c->buf);
	for (unsigned i = 0u; i < 8u; i++) {
		out[i * 4u + 0u] = (uint8_t)(c->h[i] >> 24);
		out[i * 4u + 1u] = (uint8_t)(c->h[i] >> 16);
		out[i * 4u + 2u] = (uint8_t)(c->h[i] >> 8);
		out[i * 4u + 3u] = (uint8_t)(c->h[i]);
	}
}

static inline uint32_t
rw_fp_crc32_pure(const void *buf, size_t len)
{
	const uint8_t *p = (const uint8_t *)buf;
	uint32_t crc = 0xffffffffu;
	for (size_t i = 0u; i < len; i++) {
		crc ^= (uint32_t)p[i];
		for (unsigned b = 0u; b < 8u; b++) {
			crc = (crc & 1u) ? ((crc >> 1) ^ 0xedb88320u) : (crc >> 1);
		}
	}
	return ~crc;
}

/* Matches K90 bkdm1_catacomb.inc performGetCatacombHashCommand:
 * SHA-256 over packed (uint32_t uid LE, uint8_t uuid[16]) for uid in ids order. */
static inline void
rw_fp_ids_compute_bio_hash(const struct rw_fp_id_store *ids, uint32_t uid, uint8_t out_hash[32])
{
	struct rw_fp_sha256_ctx ctx;
	rw_fp_sha256_init(&ctx);
	for (uint32_t i = 0u; i < ids->count && i < RW_FP_MAX_IDENTITIES; i++) {
		if (ids->items[i].uid != uid) {
			continue;
		}
		uint8_t rec[20];
		rec[0] = (uint8_t)(uid & 0xffu);
		rec[1] = (uint8_t)((uid >> 8) & 0xffu);
		rec[2] = (uint8_t)((uid >> 16) & 0xffu);
		rec[3] = (uint8_t)((uid >> 24) & 0xffu);
		memcpy(rec + 4u, ids->items[i].uuid, 16u);
		rw_fp_sha256_update(&ctx, rec, sizeof(rec));
	}
	rw_fp_sha256_final(&ctx, out_hash);
}

static inline int
rw_fp_ids_validate(const struct rw_fp_id_store *ids, uint32_t *slot_mask_out)
{
	static const uint8_t empty[16] = { 0 };
	uint32_t mask = 0u;

	if (ids == NULL || ids->count > RW_FP_MAX_IDENTITIES) {
		return -1;
	}
	for (uint32_t i = 0u; i < ids->count; i++) {
		const struct redwood_fp_identity_rec *it = &ids->items[i];
		if (it->slot_id == 0u || it->slot_id > RW_FP_MAX_IDENTITIES ||
		    (mask & (1u << it->slot_id)) != 0u ||
		    it->gf_fid == 0u ||
		    it->uid != RW_FP_IOS_UID ||
		    memcmp(it->uuid, empty, sizeof(empty)) == 0) {
			return -1;
		}
		for (uint32_t j = 0u; j < i; j++) {
			if (it->gf_fid == ids->items[j].gf_fid ||
			    memcmp(it->uuid, ids->items[j].uuid, sizeof(it->uuid)) == 0) {
				return -1;
			}
		}
		mask |= 1u << it->slot_id;
	}
	if (slot_mask_out != NULL) {
		*slot_mask_out = mask;
	}
	return 0;
}

#ifndef REDWOOD_FP_HOST_TEST

static bool g_fp_ids_loaded;
static struct rw_fp_id_store g_fp_ids;
static bool g_fp_bio_hash_valid;
static uint32_t g_fp_bio_hash_primed;
static uint8_t g_fp_bio_hash[32];
static uint32_t g_fp_published_count;

static int
rw_fp_apfs_rw_exact(const char *path, bool is_write, void *buf, size_t len)
{
	vfs_context_t vctx = vfs_context_kernel();
	vnode_t vp = NULL;
	int fmode = is_write ? (O_CREAT | FREAD | FWRITE) : FREAD;
	int err = vnode_open(path, fmode, is_write ? 0600 : 0, VNODE_LOOKUP_NOFOLLOW, &vp, vctx);
	if (err != 0 || vp == NULL) {
		return err ? err : ENOENT;
	}
	if (!vnode_isreg(vp)) {
		vnode_close(vp, fmode, vctx);
		return EINVAL;
	}
	int resid = 0;
	err = vn_rdwr(is_write ? UIO_WRITE : UIO_READ, vp, (caddr_t)buf, (int)len, 0,
	    UIO_SYSSPACE, is_write ? IO_SYNC : 0, vfs_context_ucred(vctx), &resid,
	    vfs_context_proc(vctx));
	if (is_write && err == 0 && resid == 0) {
		(void)VNOP_FSYNC(vp, MNT_WAIT, vctx);
	}
	vnode_close(vp, fmode, vctx);
	if (err != 0) {
		return err;
	}
	return (resid == 0) ? 0 : EIO;
}

static void
rw_fp_ids_publish_bio_hash(const struct rw_fp_id_store *ids)
{
	uint8_t digest[32];
	rw_fp_ids_compute_bio_hash(ids, RW_FP_IOS_UID, digest);
	lck_mtx_lock(&fp_lock);
	memcpy(g_fp_bio_hash, digest, sizeof(g_fp_bio_hash));
	g_fp_bio_hash_valid = true;
	__atomic_store_n(&g_fp_published_count, ids->count, __ATOMIC_RELEASE);
	__atomic_store_n(&g_fp_bio_hash_primed, 1u, __ATOMIC_RELEASE);
	lck_mtx_unlock(&fp_lock);
}

void
redwood_fp_prime_bio_hash(void)
{
	if (__atomic_load_n(&g_fp_bio_hash_primed, __ATOMIC_ACQUIRE) != 0u) {
		return;
	}
	struct rw_fp_id_store disk;
	bzero(&disk, sizeof(disk));
	int err = rw_fp_apfs_rw_exact(RW_FP_IDS_FILE_PATH, false, &disk, sizeof(disk));
	if (err == ENOENT) {
		disk.magic = RW_FP_IDS_MAGIC;
		disk.count = 0u;
	} else if (err != 0) {
		return;
	} else if (disk.magic != RW_FP_IDS_MAGIC ||
	    rw_fp_crc32_pure(&disk, offsetof(struct rw_fp_id_store, crc)) != disk.crc ||
	    rw_fp_ids_validate(&disk, NULL) != 0) {
		return;
	}
	uint8_t digest[32];
	rw_fp_ids_compute_bio_hash(&disk, RW_FP_IOS_UID, digest);
	lck_mtx_lock(&fp_lock);
	if (!g_fp_bio_hash_valid) {
		memcpy(g_fp_bio_hash, digest, sizeof(g_fp_bio_hash));
		g_fp_bio_hash_valid = true;
		__atomic_store_n(&g_fp_published_count, disk.count, __ATOMIC_RELEASE);
		__atomic_store_n(&g_fp_bio_hash_primed, 1u, __ATOMIC_RELEASE);
	}
	lck_mtx_unlock(&fp_lock);
}

bool
redwood_fp_current_bio_hash(uint8_t out_hash[32])
{
	if (out_hash == NULL) {
		return false;
	}
	lck_mtx_lock(&fp_lock);
	bool ok = g_fp_bio_hash_valid;
	if (ok) {
		memcpy(out_hash, g_fp_bio_hash, 32u);
	}
	lck_mtx_unlock(&fp_lock);
	return ok;
}

bool
redwood_fp_has_identities(void)
{
	return __atomic_load_n(&g_fp_published_count, __ATOMIC_ACQUIRE) != 0u;
}

static int
rw_fp_ids_load_once(void)
{
	if (g_fp_ids_loaded) {
		return 0;
	}
	struct rw_fp_id_store disk;
	bzero(&disk, sizeof(disk));
	int err = rw_fp_apfs_rw_exact(RW_FP_IDS_FILE_PATH, false, &disk, sizeof(disk));
	if (err == ENOENT) {
		disk.magic = RW_FP_IDS_MAGIC;
		disk.count = 0u;
	} else if (err != 0) {
		return err;
	} else if (disk.magic != RW_FP_IDS_MAGIC ||
	    rw_fp_crc32_pure(&disk, offsetof(struct rw_fp_id_store, crc)) != disk.crc ||
	    rw_fp_ids_validate(&disk, NULL) != 0) {
		return EIO;
	}
	g_fp_ids = disk;
	g_fp_ids_loaded = true;
	rw_fp_ids_publish_bio_hash(&g_fp_ids);
	return 0;
}

static int
rw_fp_ids_save(struct rw_fp_id_store *next)
{
	if (rw_fp_ids_validate(next, NULL) != 0) {
		return EINVAL;
	}
	next->magic = RW_FP_IDS_MAGIC;
	next->crc = rw_fp_crc32_pure(next, offsetof(struct rw_fp_id_store, crc));
	int err = rw_fp_apfs_rw_exact(RW_FP_IDS_FILE_PATH, true, next, sizeof(*next));
	if (err == 0) {
		g_fp_ids = *next;
		g_fp_ids_loaded = true;
		rw_fp_ids_publish_bio_hash(&g_fp_ids);
	}
	return err;
}

#endif /* !REDWOOD_FP_HOST_TEST */
#endif /* _REDWOOD_FP_IDS_INC_ */