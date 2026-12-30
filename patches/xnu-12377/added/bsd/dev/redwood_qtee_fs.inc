/*
 * annibale_qtee_fs.inc - QTEE QSEE listeners (RPMB 0x2000, FS 0x0a, GPFS 0x7000, TIME 0x0b).
 * Included by annibale_qtee.c to keep translation units under 1200 lines.
 */

#ifndef _REDWOOD_QTEE_FS_INC_
#define _REDWOOD_QTEE_FS_INC_

#define QTEE_VFS_MAX_NODES      512u
#define QTEE_VFS_MAX_FDS        32u
#define QTEE_VFS_MAX_DIRS       16u
#define QTEE_VFS_PATH_MAX       256u
#define QTEE_VFS_MAX_FILE_SIZE  (2u * 1024u * 1024u)
#define QTEE_VFS_MAX_TOTAL_MEM  (16u * 1024u * 1024u)
#define QTEE_FS_MAX_IO          20000u

/* Linux/Android open(2) flags used by QTEE libdrmfs requests. */
#define QTEE_LINUX_O_WRONLY     0x0001u
#define QTEE_LINUX_O_RDWR       0x0002u
#define QTEE_LINUX_O_CREAT      0x0040u
#define QTEE_LINUX_O_EXCL       0x0080u
#define QTEE_LINUX_O_TRUNC      0x0200u
#define QTEE_LINUX_O_APPEND     0x0400u

struct qtee_vfs_node {
	bool used;
	bool is_dir;
	uint64_t ino;
	char path[QTEE_VFS_PATH_MAX];
	uint8_t *data;
	size_t size;
	size_t cap;
};

struct qtee_vfs_fd {
	bool used;
	uint32_t node_idx;
	uint32_t flags;
	size_t offset;
};

struct qtee_vfs_dir {
	bool used;
	char prefix[QTEE_VFS_PATH_MAX];
	uint32_t cursor;
};

static struct qtee_vfs_node qtee_vfs_nodes[QTEE_VFS_MAX_NODES];
static struct qtee_vfs_fd qtee_vfs_fds[QTEE_VFS_MAX_FDS];
static struct qtee_vfs_dir qtee_vfs_dirs[QTEE_VFS_MAX_DIRS];
static size_t qtee_vfs_total_bytes;
static uint64_t qtee_vfs_next_ino = 100u;
static int32_t qtee_fs_last_errno;
static bool qtee_vfs_seeded;

static uint64_t qtee_rpmb_ops;
static uint64_t qtee_fs_ops;
static uint64_t qtee_gpfs_ops;
static uint64_t qtee_time_ops;

static void qtee_vfs_note_mutation(const char *norm_path, int node_idx, bool is_unlink);

static inline uint32_t
qtee_rd_u32(const uint8_t *p)
{
	uint32_t v;
	memcpy(&v, p, sizeof(v));
	return v;
}

static inline uint16_t
qtee_rd_u16(const uint8_t *p)
{
	uint16_t v;
	memcpy(&v, p, sizeof(v));
	return v;
}

static inline uint64_t
qtee_rd_u64(const uint8_t *p)
{
	uint64_t v;
	memcpy(&v, p, sizeof(v));
	return v;
}

static inline void
qtee_wr_u32(uint8_t *p, uint32_t v)
{
	memcpy(p, &v, sizeof(v));
}

static inline void
qtee_wr_i32(uint8_t *p, int32_t v)
{
	memcpy(p, &v, sizeof(v));
}

static inline void
qtee_wr_u16(uint8_t *p, uint16_t v)
{
	memcpy(p, &v, sizeof(v));
}

static inline void
qtee_wr_u64(uint8_t *p, uint64_t v)
{
	memcpy(p, &v, sizeof(v));
}

/*
 * Normalize Android /vendor/persist, /mnt/vendor/persist, /persist, and
 * /data/vendor/pfm aliases into canonical "/persist/..." paths.
 */
static void
qtee_vfs_norm_path(const char *raw, char *out, size_t out_cap)
{
	char tmp[QTEE_VFS_PATH_MAX];
	const char *p = raw != NULL ? raw : "";
	size_t n = 0;

	if (strncmp(p, "/mnt/vendor/persist", 19) == 0 && (p[19] == '/' || p[19] == '\0')) {
		snprintf(tmp, sizeof(tmp), "/persist%s", p + 19);
	} else if (strncmp(p, "/vendor/persist", 15) == 0 && (p[15] == '/' || p[15] == '\0')) {
		snprintf(tmp, sizeof(tmp), "/persist%s", p + 15);
	} else if (strncmp(p, "/data/vendor/pfm", 16) == 0 && (p[16] == '/' || p[16] == '\0')) {
		snprintf(tmp, sizeof(tmp), "/persist/data/pfm%s", p + 16);
	} else if (strncmp(p, "/data/pfm", 9) == 0 && (p[9] == '/' || p[9] == '\0')) {
		snprintf(tmp, sizeof(tmp), "/persist/data/pfm%s", p + 9);
	} else if (strncmp(p, "/data/vendor/goodix_ios", 23) == 0 &&
	    (p[23] == '/' || p[23] == '\0')) {
		snprintf(tmp, sizeof(tmp), "/data/vendor/goodix_ios%s", p + 23);
	} else if (strncmp(p, "/data/vendor/goodix", 19) == 0 &&
	    (p[19] == '/' || p[19] == '\0')) {
		/* Hard safety block: NEVER access Android /data/vendor/goodix/. */
		strlcpy(out, "/FORBIDDEN_ANDROID_GOODIX", out_cap);
		return;
	} else if (strncmp(p, "/gf_data", 8) == 0 && (p[8] == '/' || p[8] == '\0')) {
		snprintf(tmp, sizeof(tmp), "/data/vendor/goodix_ios/gf_data%s", p + 8);
	} else if (p[0] != '/') {
		snprintf(tmp, sizeof(tmp), "/persist/%s", p);
	} else {
		strlcpy(tmp, p, sizeof(tmp));
	}

	/* Collapse duplicate slashes and trim trailing slash (except root "/"). */
	for (size_t i = 0; tmp[i] != '\0' && n + 1 < out_cap; i++) {
		if (tmp[i] == '/' && n > 0 && out[n - 1] == '/') {
			continue;
		}
		out[n++] = tmp[i];
	}
	while (n > 1 && out[n - 1] == '/') {
		n--;
	}
	out[n] = '\0';
}

static int
qtee_vfs_find(const char *norm_path)
{
	for (uint32_t i = 0; i < QTEE_VFS_MAX_NODES; i++) {
		if (qtee_vfs_nodes[i].used && strcmp(qtee_vfs_nodes[i].path, norm_path) == 0) {
			return (int)i;
		}
	}
	return -1;
}

static int
qtee_vfs_ensure_dir(const char *norm_path)
{
	char cur[QTEE_VFS_PATH_MAX];
	size_t len = strlen(norm_path);
	int idx;

	if (len == 0 || len >= sizeof(cur) ||
	    strcmp(norm_path, "/FORBIDDEN_ANDROID_GOODIX") == 0 ||
	    (strncmp(norm_path, "/data/vendor/fpdump", 19) == 0 &&
	    (norm_path[19] == '/' || norm_path[19] == '\0'))) {
		return -1;
	}
	strlcpy(cur, norm_path, sizeof(cur));
	for (size_t i = 1; i <= len; i++) {
		if (cur[i] != '/' && cur[i] != '\0') {
			continue;
		}
		char saved = cur[i];
		cur[i] = '\0';
		idx = qtee_vfs_find(cur);
		if (idx < 0) {
			for (uint32_t s = 0; s < QTEE_VFS_MAX_NODES; s++) {
				if (!qtee_vfs_nodes[s].used) {
					qtee_vfs_nodes[s].used = true;
					qtee_vfs_nodes[s].is_dir = true;
					qtee_vfs_nodes[s].ino = qtee_vfs_next_ino++;
					strlcpy(qtee_vfs_nodes[s].path, cur, sizeof(qtee_vfs_nodes[s].path));
					qtee_vfs_nodes[s].data = NULL;
					qtee_vfs_nodes[s].size = 0;
					qtee_vfs_nodes[s].cap = 0;
					idx = (int)s;
					break;
				}
			}
		} else if (!qtee_vfs_nodes[idx].is_dir) {
			return -1;
		}
		cur[i] = saved;
		if (idx < 0) {
			return -1;
		}
	}
	return qtee_vfs_find(norm_path);
}

static int
qtee_vfs_create_file(const char *norm_path, const uint8_t *initial, size_t initial_len)
{
	char parent[QTEE_VFS_PATH_MAX];
	int idx = qtee_vfs_find(norm_path);

	if (initial_len > QTEE_VFS_MAX_FILE_SIZE ||
	    (strncmp(norm_path, "/data/vendor/fpdump", 19) == 0 &&
	    (norm_path[19] == '/' || norm_path[19] == '\0'))) {
		return -1;
	}
	if (idx >= 0) {
		if (qtee_vfs_nodes[idx].is_dir) {
			return -1;
		}
	} else {
		strlcpy(parent, norm_path, sizeof(parent));
		char *slash = strrchr(parent, '/');
		if (slash != NULL && slash != parent) {
			*slash = '\0';
			(void)qtee_vfs_ensure_dir(parent);
		}
		for (uint32_t s = 0; s < QTEE_VFS_MAX_NODES; s++) {
			if (!qtee_vfs_nodes[s].used) {
				qtee_vfs_nodes[s].used = true;
				qtee_vfs_nodes[s].is_dir = false;
				qtee_vfs_nodes[s].ino = qtee_vfs_next_ino++;
				strlcpy(qtee_vfs_nodes[s].path, norm_path, sizeof(qtee_vfs_nodes[s].path));
				qtee_vfs_nodes[s].data = NULL;
				qtee_vfs_nodes[s].size = 0;
				qtee_vfs_nodes[s].cap = 0;
				idx = (int)s;
				break;
			}
		}
		if (idx < 0) {
			return -1;
		}
	}

	if (initial != NULL && initial_len > 0) {
		if (qtee_vfs_total_bytes + initial_len > QTEE_VFS_MAX_TOTAL_MEM) {
			return -1;
		}
		uint8_t *buf = kalloc_data(initial_len, Z_WAITOK);
		if (buf == NULL) {
			return -1;
		}
		memcpy(buf, initial, initial_len);
		if (qtee_vfs_nodes[idx].data != NULL) {
			kfree_data(qtee_vfs_nodes[idx].data, qtee_vfs_nodes[idx].cap);
			qtee_vfs_total_bytes -= qtee_vfs_nodes[idx].cap;
		}
		qtee_vfs_nodes[idx].data = buf;
		qtee_vfs_nodes[idx].size = initial_len;
		qtee_vfs_nodes[idx].cap = initial_len;
		qtee_vfs_total_bytes += initial_len;
	}
	return idx;
}

static void qtee_vfs_seed_from_persist(void);

/* ---- FS listener (lid 0x0a, libdrmfs.so smci_dispatch_cfi contract) ---- */

static void
qtee_fs_fill_stat(uint8_t *rsp, const struct qtee_vfs_node *node)
{
	bzero(rsp + 4, 96);
	qtee_wr_u64(rsp + 4, 1ULL);
	qtee_wr_u32(rsp + 20, node->is_dir ? 0040755u : 0100644u);
	qtee_wr_u32(rsp + 24, 1u);
	qtee_wr_u64(rsp + 48, (uint64_t)node->size);
	qtee_wr_u32(rsp + 56, 4096u);
	qtee_wr_u64(rsp + 60, (uint64_t)((node->size + 511u) / 512u));
	qtee_wr_u64(rsp + 92, node->ino);
	qtee_wr_i32(rsp + 100, 0);
}

static void
qtee_listener_dispatch_fs(uint8_t *buf, size_t buf_len)
{
	uint32_t cmd = qtee_rd_u32(buf);
	char path[QTEE_VFS_PATH_MAX];
	char path2[QTEE_VFS_PATH_MAX];

	if (buf_len < 512u) {
		return;
	}
	qtee_fs_ops++;
	{
		static uint32_t fs_cmd_log_cnt;
		if (fs_cmd_log_cnt < 20u) {
			fs_cmd_log_cnt++;
			printf("rw-qtee-fs: cmd=%u (ops=%llu)\n", cmd, (unsigned long long)qtee_fs_ops);
		}
	}

	switch (cmd) {
	case 514u:   /* open */
	case 515u:   /* openat */
	case 518u: { /* creat */
		char raw[QTEE_VFS_PATH_MAX];
		size_t path_off = (cmd == 515u) ? 8u : 4u;
		uint32_t flags = (cmd == 518u) ?
		    (QTEE_LINUX_O_CREAT | QTEE_LINUX_O_WRONLY | QTEE_LINUX_O_TRUNC) :
		    qtee_rd_u32(buf + ((cmd == 515u) ? 0x108u : 0x104u));
		memcpy(raw, buf + path_off, sizeof(raw) - 1);
		raw[sizeof(raw) - 1] = '\0';
		qtee_vfs_norm_path(raw, path, sizeof(path));
		if (strncmp(path, "/FORBIDDEN_ANDROID_GOODIX", 25) == 0) {
			qtee_fs_last_errno = EACCES;
			printf("rw-qtee-fs: BLOCKED forbidden Android path raw=%s\n", raw);
			qtee_wr_u32(buf, cmd);
			qtee_wr_i32(buf + 4, -1);
			return;
		}

		int nidx = qtee_vfs_find(path);
		bool created = false;
		if (nidx < 0 && (flags & QTEE_LINUX_O_CREAT) != 0) {
			nidx = qtee_vfs_create_file(path, NULL, 0);
			created = (nidx >= 0);
		} else if (nidx >= 0 && (flags & QTEE_LINUX_O_CREAT) != 0 && (flags & QTEE_LINUX_O_EXCL) != 0) {
			qtee_fs_last_errno = EEXIST;
			qtee_wr_u32(buf, cmd);
			qtee_wr_i32(buf + 4, -1);
			return;
		}
		if (nidx < 0 || qtee_vfs_nodes[nidx].is_dir) {
			qtee_fs_last_errno = (nidx < 0) ? ENOENT : EISDIR;
			{
				static uint32_t fs_miss_log_cnt;
				if (fs_miss_log_cnt < 40u) {
					fs_miss_log_cnt++;
					printf("rw-qtee-fs: open MISS raw=%s -> %s flags=%#x err=%d\n",
					    raw, path, flags, qtee_fs_last_errno);
				}
			}
			qtee_wr_u32(buf, cmd);
			qtee_wr_i32(buf + 4, -1);
			return;
		}
		if ((flags & QTEE_LINUX_O_TRUNC) != 0) {
			qtee_vfs_nodes[nidx].size = 0;
			created = true;
		}
		if (created) {
			qtee_vfs_note_mutation(path, nidx, false);
		}
		int fd = -1;
		for (uint32_t i = 0; i < QTEE_VFS_MAX_FDS; i++) {
			if (!qtee_vfs_fds[i].used) {
				qtee_vfs_fds[i].used = true;
				qtee_vfs_fds[i].node_idx = (uint32_t)nidx;
				qtee_vfs_fds[i].flags = flags;
				qtee_vfs_fds[i].offset = (flags & QTEE_LINUX_O_APPEND) != 0 ?
				    qtee_vfs_nodes[nidx].size : 0;
				fd = (int)(i + 1u);
				break;
			}
		}
		if (fd < 0) {
			qtee_fs_last_errno = EMFILE;
		}
		{
			static uint32_t fs_log_cnt;
			if (fs_log_cnt < 40u) {
				fs_log_cnt++;
				printf("rw-qtee-fs: open raw=%s -> %s fd=%d err=%d\n",
				    raw, path, fd, fd < 0 ? qtee_fs_last_errno : 0);
			}
		}
		qtee_wr_u32(buf, cmd);
		qtee_wr_i32(buf + 4, fd);
		return;
	}
	case 517u: { /* fcntl */
		int32_t fd = (int32_t)qtee_rd_u32(buf + 4);
		int32_t fcmd = (int32_t)qtee_rd_u32(buf + 8);
		int32_t ret = -1;
		if (fd >= 1 && (uint32_t)fd <= QTEE_VFS_MAX_FDS && qtee_vfs_fds[fd - 1].used) {
			ret = (fcmd == 3) ? (int32_t)qtee_vfs_fds[fd - 1].flags : 0;
		} else {
			qtee_fs_last_errno = EBADF;
		}
		qtee_wr_u32(buf, 517u);
		qtee_wr_i32(buf + 4, ret);
		return;
	}
	case 519u: { /* read */
		int32_t fd = (int32_t)qtee_rd_u32(buf + 4);
		uint32_t count = qtee_rd_u32(buf + 8);
		if (buf_len < QTEE_FS_MAX_IO + 8u) {
			return;
		}
		if (fd < 1 || (uint32_t)fd > QTEE_VFS_MAX_FDS || !qtee_vfs_fds[fd - 1].used) {
			qtee_fs_last_errno = EBADF;
			qtee_wr_u32(buf, 519u);
			qtee_wr_i32(buf + QTEE_FS_MAX_IO + 4u, -1);
			return;
		}
		struct qtee_vfs_fd *f = &qtee_vfs_fds[fd - 1];
		struct qtee_vfs_node *n = &qtee_vfs_nodes[f->node_idx];
		if (count > QTEE_FS_MAX_IO) {
			count = QTEE_FS_MAX_IO;
		}
		size_t avail = (f->offset < n->size) ? (n->size - f->offset) : 0;
		size_t take = MIN((size_t)count, avail);
		if (take > 0 && n->data != NULL) {
			memcpy(buf + 4, n->data + f->offset, take);
			f->offset += take;
		}
		qtee_wr_u32(buf, 519u);
		qtee_wr_i32(buf + QTEE_FS_MAX_IO + 4u, (int32_t)take);
		return;
	}
	case 520u: { /* write */
		int32_t fd = (int32_t)qtee_rd_u32(buf + 4);
		uint32_t count = (buf_len >= QTEE_FS_MAX_IO + 12u) ? qtee_rd_u32(buf + QTEE_FS_MAX_IO + 8u) : 0;
		if (fd < 1 || (uint32_t)fd > QTEE_VFS_MAX_FDS || !qtee_vfs_fds[fd - 1].used) {
			qtee_fs_last_errno = EBADF;
			qtee_wr_u32(buf, 520u);
			qtee_wr_i32(buf + 4, -1);
			return;
		}
		struct qtee_vfs_fd *f = &qtee_vfs_fds[fd - 1];
		struct qtee_vfs_node *n = &qtee_vfs_nodes[f->node_idx];
		if (count > QTEE_FS_MAX_IO) {
			count = QTEE_FS_MAX_IO;
		}
		if ((f->flags & QTEE_LINUX_O_APPEND) != 0) {
			f->offset = n->size;
		}
		size_t need = f->offset + count;
		if (need > QTEE_VFS_MAX_FILE_SIZE) {
			qtee_fs_last_errno = ENOSPC;
			qtee_wr_u32(buf, 520u);
			qtee_wr_i32(buf + 4, -1);
			return;
		}
		if (need > n->cap) {
			size_t new_cap = (need + 4095u) & ~4095ULL;
			if (new_cap > QTEE_VFS_MAX_FILE_SIZE) {
				new_cap = QTEE_VFS_MAX_FILE_SIZE;
			}
			if (qtee_vfs_total_bytes - n->cap + new_cap > QTEE_VFS_MAX_TOTAL_MEM) {
				qtee_fs_last_errno = ENOSPC;
				qtee_wr_u32(buf, 520u);
				qtee_wr_i32(buf + 4, -1);
				return;
			}
			uint8_t *nbuf = kalloc_data(new_cap, Z_WAITOK | Z_ZERO);
			if (nbuf == NULL) {
				qtee_fs_last_errno = ENOMEM;
				qtee_wr_u32(buf, 520u);
				qtee_wr_i32(buf + 4, -1);
				return;
			}
			if (n->data != NULL) {
				memcpy(nbuf, n->data, n->size);
				kfree_data(n->data, n->cap);
				qtee_vfs_total_bytes -= n->cap;
			}
			n->data = nbuf;
			n->cap = new_cap;
			qtee_vfs_total_bytes += new_cap;
		}
		if (count > 0) {
			memcpy(n->data + f->offset, buf + 8, count);
			f->offset += count;
			if (f->offset > n->size) {
				n->size = f->offset;
			}
		}
		qtee_vfs_note_mutation(n->path, (int)f->node_idx, false);
		qtee_wr_u32(buf, 520u);
		qtee_wr_i32(buf + 4, (int32_t)count);
		return;
	}
	case 521u: { /* close */
		int32_t fd = (int32_t)qtee_rd_u32(buf + 4);
		int32_t ret = -1;
		if (fd >= 1 && (uint32_t)fd <= QTEE_VFS_MAX_FDS && qtee_vfs_fds[fd - 1].used) {
			qtee_vfs_fds[fd - 1].used = false;
			ret = 0;
		} else {
			qtee_fs_last_errno = EBADF;
		}
		qtee_wr_u32(buf, 521u);
		qtee_wr_i32(buf + 4, ret);
		return;
	}
	case 522u: { /* lseek */
		int32_t fd = (int32_t)qtee_rd_u32(buf + 4);
		int32_t off = (int32_t)qtee_rd_u32(buf + 8);
		int32_t whence = (int32_t)qtee_rd_u32(buf + 12);
		int32_t ret = -1;
		if (fd >= 1 && (uint32_t)fd <= QTEE_VFS_MAX_FDS && qtee_vfs_fds[fd - 1].used) {
			struct qtee_vfs_fd *f = &qtee_vfs_fds[fd - 1];
			struct qtee_vfs_node *n = &qtee_vfs_nodes[f->node_idx];
			int64_t target = (whence == 0) ? off :
			    (whence == 1) ? ((int64_t)f->offset + off) :
			    (whence == 2) ? ((int64_t)n->size + off) : -1;
			if (target >= 0 && (uint64_t)target <= QTEE_VFS_MAX_FILE_SIZE) {
				f->offset = (size_t)target;
				ret = (int32_t)target;
			} else {
				qtee_fs_last_errno = EINVAL;
			}
		} else {
			qtee_fs_last_errno = EBADF;
		}
		qtee_wr_u32(buf, 522u);
		qtee_wr_i32(buf + 4, ret);
		return;
	}
	case 516u:   /* unlinkat */
	case 524u:   /* unlink */
	case 525u:   /* rmdir */
	case 531u: { /* remove */
		char raw[QTEE_VFS_PATH_MAX];
		size_t path_off = (cmd == 516u) ? 8u : 4u;
		memcpy(raw, buf + path_off, sizeof(raw) - 1);
		raw[sizeof(raw) - 1] = '\0';
		qtee_vfs_norm_path(raw, path, sizeof(path));
		int idx = qtee_vfs_find(path);
		int32_t ret = -1;
		if (idx >= 0 && qtee_vfs_nodes[idx].is_dir) {
			size_t plen = strlen(path);
			bool has_child = false;
			for (uint32_t i = 0; i < QTEE_VFS_MAX_NODES; i++) {
				if (qtee_vfs_nodes[i].used && i != (uint32_t)idx &&
				    strncmp(qtee_vfs_nodes[i].path, path, plen) == 0 &&
				    qtee_vfs_nodes[i].path[plen] == '/') {
					has_child = true;
					break;
				}
			}
			if (has_child) {
				qtee_fs_last_errno = ENOTEMPTY;
				qtee_wr_u32(buf, cmd);
				qtee_wr_i32(buf + 4, -1);
				return;
			}
		}
		if (idx >= 0) {
			if (qtee_vfs_nodes[idx].data != NULL) {
				kfree_data(qtee_vfs_nodes[idx].data, qtee_vfs_nodes[idx].cap);
				qtee_vfs_total_bytes -= qtee_vfs_nodes[idx].cap;
			}
			bzero(&qtee_vfs_nodes[idx], sizeof(qtee_vfs_nodes[idx]));
			qtee_vfs_note_mutation(path, idx, true);
			ret = 0;
		} else {
			qtee_fs_last_errno = ENOENT;
		}
		qtee_wr_u32(buf, cmd);
		qtee_wr_i32(buf + 4, ret);
		return;
	}
	case 526u: { /* fstat */
		int32_t fd = (int32_t)qtee_rd_u32(buf + 4);
		qtee_wr_u32(buf, 526u);
		if (fd >= 1 && (uint32_t)fd <= QTEE_VFS_MAX_FDS && qtee_vfs_fds[fd - 1].used) {
			qtee_fs_fill_stat(buf, &qtee_vfs_nodes[qtee_vfs_fds[fd - 1].node_idx]);
		} else {
			qtee_fs_last_errno = EBADF;
			qtee_wr_i32(buf + 100, -1);
		}
		return;
	}
	case 527u: { /* lstat */
		char raw[QTEE_VFS_PATH_MAX];
		memcpy(raw, buf + 4, sizeof(raw) - 1);
		raw[sizeof(raw) - 1] = '\0';
		qtee_vfs_norm_path(raw, path, sizeof(path));
		int idx = qtee_vfs_find(path);
		qtee_wr_u32(buf, 527u);
		if (idx >= 0) {
			qtee_fs_fill_stat(buf, &qtee_vfs_nodes[idx]);
		} else {
			qtee_fs_last_errno = ENOENT;
			qtee_wr_i32(buf + 100, -1);
		}
		return;
	}
	case 528u: { /* mkdir */
		char raw[QTEE_VFS_PATH_MAX];
		memcpy(raw, buf + 4, sizeof(raw) - 1);
		raw[sizeof(raw) - 1] = '\0';
		qtee_vfs_norm_path(raw, path, sizeof(path));
		int idx = qtee_vfs_ensure_dir(path);
		if (idx >= 0) {
			qtee_vfs_note_mutation(path, idx, false);
		}
		qtee_wr_u32(buf, 528u);
		qtee_wr_i32(buf + 4, idx >= 0 ? 0 : -1);
		return;
	}
	case 529u: { /* testdir */
		char raw[QTEE_VFS_PATH_MAX];
		memcpy(raw, buf + 4, sizeof(raw) - 1);
		raw[sizeof(raw) - 1] = '\0';
		qtee_vfs_norm_path(raw, path, sizeof(path));
		int idx = qtee_vfs_find(path);
		qtee_wr_u32(buf, 529u);
		qtee_wr_i32(buf + 4, (idx >= 0 && qtee_vfs_nodes[idx].is_dir) ? 1 : 0);
		return;
	}
	case 530u: { /* telldir */
		char raw[QTEE_VFS_PATH_MAX];
		memcpy(raw, buf + 4, sizeof(raw) - 1);
		raw[sizeof(raw) - 1] = '\0';
		qtee_vfs_norm_path(raw, path, sizeof(path));
		int idx = qtee_vfs_find(path);
		if (idx < 0 || !qtee_vfs_nodes[idx].is_dir) {
			qtee_fs_last_errno = ENOENT;
		}
		qtee_wr_u32(buf, 530u);
		qtee_wr_i32(buf + 4, (idx >= 0 && qtee_vfs_nodes[idx].is_dir) ? 0 : -1);
		return;
	}
	case 532u:   /* chown_chmod */
	case 533u: { /* chmod */
		qtee_wr_u32(buf, cmd);
		qtee_wr_i32(buf + 4, 0);
		return;
	}
	case 534u: { /* sync */
		qtee_wr_u32(buf, 534u);
		qtee_wr_i32(buf + 4, 0);
		return;
	}
	case 535u: { /* rename */
		char raw1[QTEE_VFS_PATH_MAX], raw2[QTEE_VFS_PATH_MAX];
		memcpy(raw1, buf + 4, sizeof(raw1) - 1);
		raw1[sizeof(raw1) - 1] = '\0';
		memcpy(raw2, buf + 260, sizeof(raw2) - 1);
		raw2[sizeof(raw2) - 1] = '\0';
		qtee_vfs_norm_path(raw1, path, sizeof(path));
		qtee_vfs_norm_path(raw2, path2, sizeof(path2));
		int src = qtee_vfs_find(path);
		int dst = qtee_vfs_find(path2);
		int32_t ret = -1;
		if (src >= 0) {
			if (dst >= 0 && dst != src) {
				if (qtee_vfs_nodes[dst].data != NULL) {
					kfree_data(qtee_vfs_nodes[dst].data, qtee_vfs_nodes[dst].cap);
					qtee_vfs_total_bytes -= qtee_vfs_nodes[dst].cap;
				}
				bzero(&qtee_vfs_nodes[dst], sizeof(qtee_vfs_nodes[dst]));
			}
			strlcpy(qtee_vfs_nodes[src].path, path2, sizeof(qtee_vfs_nodes[src].path));
			qtee_vfs_note_mutation(path, -1, true);
			qtee_vfs_note_mutation(path2, src, false);
			ret = 0;
		} else {
			qtee_fs_last_errno = ENOENT;
		}
		qtee_wr_u32(buf, 535u);
		qtee_wr_i32(buf + 4, ret);
		return;
	}
	case 536u: { /* file_get_partition_free_size */
		uint64_t free_b = (qtee_vfs_total_bytes < QTEE_VFS_MAX_TOTAL_MEM) ?
		    (uint64_t)(QTEE_VFS_MAX_TOTAL_MEM - qtee_vfs_total_bytes) : 0ULL;
		qtee_wr_u32(buf, 536u);
		qtee_wr_u64(buf + 4, free_b);
		qtee_wr_i32(buf + 12, 0);
		return;
	}
	case 537u: { /* opendir */
		char raw[QTEE_VFS_PATH_MAX];
		memcpy(raw, buf + 4, sizeof(raw) - 1);
		raw[sizeof(raw) - 1] = '\0';
		qtee_vfs_norm_path(raw, path, sizeof(path));
		int idx = qtee_vfs_find(path);
		qtee_wr_u32(buf, 537u);
		if (idx < 0 || !qtee_vfs_nodes[idx].is_dir) {
			qtee_fs_last_errno = ENOENT;
			qtee_wr_u64(buf + 4, 0);
			qtee_wr_i32(buf + 12, -3);
			return;
		}
		for (uint32_t d = 0; d < QTEE_VFS_MAX_DIRS; d++) {
			if (!qtee_vfs_dirs[d].used) {
				qtee_vfs_dirs[d].used = true;
				strlcpy(qtee_vfs_dirs[d].prefix, path, sizeof(qtee_vfs_dirs[d].prefix));
				qtee_vfs_dirs[d].cursor = 0;
				qtee_wr_u64(buf + 4, (uint64_t)(d + 1u));
				qtee_wr_i32(buf + 12, 0);
				return;
			}
		}
		qtee_fs_last_errno = EMFILE;
		qtee_wr_u64(buf + 4, 0);
		qtee_wr_i32(buf + 12, -1);
		return;
	}
	case 538u: { /* readdir: packed 283-byte response matching libdrmfs.so */
		uint64_t dh = qtee_rd_u64(buf + 4);
		bzero(buf, 284u);
		qtee_wr_u32(buf, 538u);
		if (dh == 0 || dh > QTEE_VFS_MAX_DIRS || !qtee_vfs_dirs[dh - 1].used) {
			qtee_fs_last_errno = EBADF;
			qtee_wr_i32(buf + 279, -2);
			return;
		}
		struct qtee_vfs_dir *dir = &qtee_vfs_dirs[dh - 1];
		size_t plen = strlen(dir->prefix);
		while (dir->cursor < QTEE_VFS_MAX_NODES) {
			const struct qtee_vfs_node *n = &qtee_vfs_nodes[dir->cursor++];
			if (!n->used) {
				continue;
			}
			if (strncmp(n->path, dir->prefix, plen) != 0 || n->path[plen] != '/') {
				continue;
			}
			const char *child = n->path + plen + 1;
			if (*child == '\0' || strchr(child, '/') != NULL) {
				continue;
			}
			qtee_wr_u64(buf + 4, n->ino);
			qtee_wr_u64(buf + 12, (uint64_t)dir->cursor);
			qtee_wr_u16(buf + 20, (uint16_t)(24u + strlen(child) + 1u));
			buf[22] = n->is_dir ? 4u : 8u; /* DT_DIR / DT_REG */
			strlcpy((char *)(buf + 23), child, 256u);
			qtee_wr_i32(buf + 279, 0);
			return;
		}
		/* EOF: d_ino = 0, ret = 0 */
		qtee_wr_u64(buf + 4, 0);
		qtee_wr_i32(buf + 279, 0);
		return;
	}
	case 539u: { /* closedir */
		uint64_t dh = qtee_rd_u64(buf + 4);
		int32_t ret = -2;
		if (dh >= 1 && dh <= QTEE_VFS_MAX_DIRS && qtee_vfs_dirs[dh - 1].used) {
			qtee_vfs_dirs[dh - 1].used = false;
			ret = 0;
		}
		qtee_wr_u32(buf, 539u);
		qtee_wr_i32(buf + 4, ret);
		return;
	}
	case 540u: { /* get_errno */
		qtee_wr_u32(buf, 540u);
		qtee_wr_i32(buf + 4, qtee_fs_last_errno);
		return;
	}
	case 541u: { /* end */
		qtee_wr_u32(buf, 541u);
		qtee_wr_i32(buf + 4, 0);
		return;
	}
	default:
		printf("rw-qtee: fs listener unhandled cmd=%u\n", cmd);
		qtee_wr_u32(buf, cmd);
		qtee_wr_i32(buf + 4, -1);
		return;
	}
}

/* ---- RPMB listener (lid 0x2000, librpmb.so smci_dispatch_cfi contract) ---- */

static uint32_t qtee_rpmb_size_mult;
static uint32_t qtee_rpmb_rel_wr_sec_c = 1u;
static bool qtee_rpmb_inited;

static void
qtee_listener_dispatch_rpmb(uint8_t *buf, size_t buf_len)
{
	uint32_t cmd = qtee_rd_u32(buf);

	if (buf_len < 64u) {
		return;
	}
	qtee_rpmb_ops++;

	if (!qtee_rpmb_inited) {
		int ae = redwood_ufs_rpmb_lock();
		if (ae == 0) {
			uint32_t sm = 0, rw = 0;
			int ie = ufshc_rpmb_get_info(&sm, &rw);
			redwood_ufs_rpmb_unlock();
			if (ie == 0 && rw > 0) {
				qtee_rpmb_size_mult = sm;
				qtee_rpmb_rel_wr_sec_c = rw;
				qtee_rpmb_inited = true;
			} else if (ie != 0) {
				printf("rw-qtee: rpmb get_info failed (ie=%d rw=%u)\n", ie, rw);
			}
		} else {
			printf("rw-qtee: rpmb lock for init failed (ae=%d)\n", ae);
		}
	}

	switch (cmd) {
	case 257u: { /* RPMB_INIT */
		uint32_t ver = qtee_rd_u32(buf + 4);
		int32_t st = qtee_rpmb_inited ? 0 : -1;
		uint32_t rel_wr = qtee_rpmb_rel_wr_sec_c;
		/* Ensure max single-transfer response fits inside listener buffer. */
		uint32_t max_frames = (uint32_t)((buf_len - 20u) / 512u);
		if (rel_wr == 0) {
			rel_wr = 1u;
		}
		if (rel_wr > max_frames) {
			rel_wr = max_frames;
		}
		qtee_wr_u32(buf + 0, 257u);
		qtee_wr_u32(buf + 4, ver >= 2u ? 2u : 1u);
		qtee_wr_i32(buf + 8, st);
		qtee_wr_u32(buf + 12, qtee_rpmb_size_mult);
		qtee_wr_u32(buf + 16, rel_wr);
		if (ver >= 2u) {
			qtee_wr_u32(buf + 20, 9u); /* UFS */
			bzero(buf + 24, 16u);
		}
		return;
	}
	case 258u: { /* RPMB_READ */
		uint32_t num_blks = qtee_rd_u32(buf + 4);
		uint32_t req_off = qtee_rd_u32(buf + 12);
		uint32_t max_chunk = qtee_rpmb_rel_wr_sec_c ? qtee_rpmb_rel_wr_sec_c : 1u;
		uint32_t total_bytes = num_blks * 512u;
		int e = 0;

		if (num_blks == 0 || req_off >= buf_len || buf_len - req_off < 512u ||
		    total_bytes > buf_len - 20u) {
			qtee_wr_i32(buf + 4, -1);
			qtee_wr_u32(buf + 8, 0);
			qtee_wr_u32(buf + 12, 20u);
			return;
		}

		/* Copy request frames aside because responses overwrite buf + 20. */
		uint32_t num_reqs = (num_blks + max_chunk - 1u) / max_chunk;
		uint32_t req_bytes = num_reqs * 512u;
		if (req_bytes > buf_len - req_off) {
			req_bytes = 512u;
			num_reqs = 1u;
		}
		uint8_t *req_copy = kalloc_data(req_bytes, Z_WAITOK);
		if (req_copy == NULL) {
			qtee_wr_i32(buf + 4, -1);
			qtee_wr_u32(buf + 8, 0);
			qtee_wr_u32(buf + 12, 20u);
			return;
		}
		memcpy(req_copy, buf + req_off, req_bytes);

		uint32_t done = 0;
		e = redwood_ufs_rpmb_lock();
		if (e != 0) {
			printf("rw-qtee: rpmb read lock failed (e=%d num_blks=%u)\n", e, num_blks);
		} else {
			for (uint32_t r = 0; done < num_blks && e == 0; r++) {
				uint32_t cnt = MIN(max_chunk, num_blks - done);
				uint32_t ridx = (r < num_reqs) ? r : 0;
				const uint8_t *rf = req_copy + ridx * 512u;
				uint16_t req_type = ((uint16_t)rf[510] << 8) | rf[511];
				/* Read Write Counter (0x0002) always returns 1 frame; data read (0x0004) returns cnt frames. */
				uint32_t spi_blks = (req_type == 0x0002u) ? 1u : cnt;
				e = ufshc_rpmb_spo(rf, 512u);
				if (e == 0) {
					e = ufshc_rpmb_spi(buf + 20u + done * 512u, spi_blks * 512u);
				}
				if (e != 0) {
					printf("rw-qtee: rpmb read failed (e=%d num_blks=%u cnt=%u spi_blks=%u req_type=%#04x rel_wr=%u)\n",
					    e, num_blks, cnt, spi_blks, req_type, max_chunk);
				} else {
					static uint32_t rpmb_rlog_cnt;
					if (rpmb_rlog_cnt < 8u) {
						rpmb_rlog_cnt++;
						const uint8_t *rs = buf + 20u + done * 512u;
						const uint8_t *rl = rs + (spi_blks > 0u ? (spi_blks - 1u) * 512u : 0u);
						printf("rw-qtee: rpmb read OK blks=%u/%u req=%02x%02x:%02x%02x:%02x%02x:%02x%02x rsp0=%02x%02x:%02x%02x:%02x%02x:%02x%02x last=%02x%02x:%02x%02x:%02x%02x:%02x%02x d=%02x%02x%02x%02x\n",
						    cnt, spi_blks,
						    rf[504], rf[505], rf[506], rf[507], rf[508], rf[509], rf[510], rf[511],
						    rs[504], rs[505], rs[506], rs[507], rs[508], rs[509], rs[510], rs[511],
						    rl[504], rl[505], rl[506], rl[507], rl[508], rl[509], rl[510], rl[511],
						    rl[196], rl[197], rl[198], rl[199]);
					}
				}
				done += cnt;
			}
			redwood_ufs_rpmb_unlock();
		}
		kfree_data(req_copy, req_bytes);

		qtee_wr_u32(buf + 0, 258u);
		qtee_wr_i32(buf + 4, e == 0 ? 0 : -1);
		qtee_wr_u32(buf + 8, e == 0 ? total_bytes : 0);
		qtee_wr_u32(buf + 12, 20u);
		return;
	}
	case 259u: { /* RPMB_WRITE */
		uint32_t num_blks = qtee_rd_u32(buf + 4);
		uint32_t req_off = qtee_rd_u32(buf + 12);
		uint32_t rel_wr = qtee_rd_u32(buf + 20);
		uint8_t result_req[512] = { 0 };
		uint8_t resp_frame[512] = { 0 };
		int e = 0;

		if (rel_wr == 0) {
			rel_wr = 1u;
		}
		if (num_blks == 0 || req_off >= buf_len || (uint64_t)num_blks * 512u > buf_len - req_off) {
			qtee_wr_i32(buf + 4, -1);
			qtee_wr_u32(buf + 8, 0);
			qtee_wr_u32(buf + 12, 20u);
			return;
		}
		result_req[510] = 0x00u;
		result_req[511] = 0x05u; /* RPMB_REQ_RESULT_READ */

		uint32_t done = 0;
		e = redwood_ufs_rpmb_lock();
		if (e != 0) {
			printf("rw-qtee: rpmb write lock failed (e=%d num_blks=%u)\n", e, num_blks);
		} else {
			while (done < num_blks && e == 0) {
				uint32_t cnt = MIN(rel_wr, num_blks - done);
				const uint8_t *wf = buf + req_off + done * 512u;
				e = ufshc_rpmb_spo(wf, cnt * 512u);
				if (e == 0) {
					e = ufshc_rpmb_spo(result_req, 512u);
				}
				if (e == 0) {
					e = ufshc_rpmb_spi(resp_frame, 512u);
				}
				{
					static uint32_t rpmb_wlog_cnt;
					if (rpmb_wlog_cnt < 8u) {
						rpmb_wlog_cnt++;
						printf("rw-qtee: rpmb write e=%d cnt=%u req=%02x%02x:%02x%02x:%02x%02x:%02x%02x rsp=%02x%02x:%02x%02x:%02x%02x:%02x%02x\n",
						    e, cnt,
						    wf[504], wf[505], wf[506], wf[507], wf[508], wf[509], wf[510], wf[511],
						    resp_frame[504], resp_frame[505], resp_frame[506], resp_frame[507],
						    resp_frame[508], resp_frame[509], resp_frame[510], resp_frame[511]);
					}
				}
				done += cnt;
			}
			redwood_ufs_rpmb_unlock();
		}
		if (e == 0) {
			memcpy(buf + 20u, resp_frame, 512u);
		}
		qtee_wr_u32(buf + 0, 259u);
		qtee_wr_i32(buf + 4, e == 0 ? 0 : -1);
		qtee_wr_u32(buf + 8, e == 0 ? 512u : 0);
		qtee_wr_u32(buf + 12, 20u);
		return;
	}
	case 260u: { /* RPMB_PARTI_CFG */
		qtee_wr_u32(buf + 0, 260u);
		qtee_wr_i32(buf + 4, -1);
		qtee_wr_u32(buf + 8, 0);
		qtee_wr_u32(buf + 12, 16u);
		return;
	}
	default:
		printf("rw-qtee: rpmb listener unhandled cmd=%u\n", cmd);
		qtee_wr_i32(buf + 4, -1);
		return;
	}
}

#endif /* _REDWOOD_QTEE_FS_INC_ */
