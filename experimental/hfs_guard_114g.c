/* Offline 114 GiB init candidate. Included after mount_ufs_var_hfs().
 * Darwin DKIOCGETBLOCKSIZE and DKIOCGETBLOCKCOUNT from bsd/sys/disk.h.
 * Both driver nodes use virtual minor 160 on distinct dynamic majors. */
#define VAR_BLOCK_SIZE_IO  0x40046418u
#define VAR_BLOCK_COUNT_IO 0x40086419u
#define VAR_MINOR_MASK     0x00ffffffu
#define VAR_MINOR          160u
#define VAR_BLOCKS         26214400u
_Static_assert(VAR_BLOCKS == HFSX_MAX_UFS_VAR_BLOCKS, "100 GiB data geometry");

static int
var_node(const char *path, unsigned type, uint32_t *id)
{
	struct stat st;
	if (lstat(path, &st) != 0 || (st.st_mode & S_IFMT) != type) {
		return 0;
	}
	*id = (uint32_t)st.st_rdev;
	return 1;
}

static int
var_identity(uint32_t *block, uint32_t *raw)
{
	uint32_t b, r;
	return var_node("/dev/ufs_unixnu", S_IFBLK, &b) &&
	    var_node("/dev/rufs_unixnu", S_IFCHR, &r) &&
	    var_node("/dev/ufs_var", S_IFBLK, block) &&
	    var_node("/dev/rufs_var", S_IFCHR, raw) &&
	    (b & VAR_MINOR_MASK) == (r & VAR_MINOR_MASK) && (b & VAR_MINOR_MASK) < VAR_MINOR &&
	    *block == ((b & ~VAR_MINOR_MASK) | VAR_MINOR) &&
	    *raw == ((r & ~VAR_MINOR_MASK) | VAR_MINOR);
}

static int
var_geometry(int fd, unsigned type, uint32_t id)
{
	struct stat st;
	uint32_t size = 0;
	uint64_t count = 0;
	return fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == type && (uint32_t)st.st_rdev == id &&
	    mini_syscall(SYS_ioctl, fd, VAR_BLOCK_SIZE_IO, (long)&size, 0, 0, 0) == 0 &&
	    mini_syscall(SYS_ioctl, fd, VAR_BLOCK_COUNT_IO, (long)&count, 0, 0, 0) == 0 &&
	    size == HFSX_BLOCK_SIZE && count == VAR_BLOCKS;
}

static int
var_fs_hfs_try_mount(int *fresh)
{
	static uint8_t first[HFSX_BLOCK_SIZE], last[HFSX_BLOCK_SIZE];
	const char *vfs = boot_arg("var_fs");
	uint32_t ready = 0, b, r, check_b, check_r;
	size_t len = sizeof(ready);
	int bfd, rfd, ok;
	*fresh = 0;
	if (!vfs || strcmp(vfs, "hfs") != 0 ||
	    sysctlbyname("kern.redwood.ufs_var_ready", &ready, &len, NULL, 0) != 0 ||
	    len != sizeof(ready) || ready != 1 || !var_identity(&b, &r)) {
		return 0;
	}
	bfd = open("/dev/ufs_var", O_RDONLY, 0);
	if (bfd < 0) {
		return 0;
	}
	rfd = open("/dev/rufs_var", O_RDONLY, 0);
	if (rfd < 0) {
		close(bfd);
		return 0;
	}
	/* Alternate volume header is 1024 bytes before the end of the volume.
	 * Compare stable geometry and journal location, not mutable counters. */
	ok = var_geometry(bfd, S_IFBLK, b) && var_geometry(rfd, S_IFCHR, r) &&
	    pread(rfd, first, sizeof(first), 0) == (ssize_t)sizeof(first) &&
	    pread(rfd, last, sizeof(last), (VAR_BLOCKS - 1ULL) * HFSX_BLOCK_SIZE) == (ssize_t)sizeof(last) &&
	    hfs_header_is_valid(first, sizeof(first), 1) &&
	    hfs_header_is_valid(last + 2048, sizeof(last) - 2048, 1) &&
	    hfs_be32(first + 1024 + 44) == VAR_BLOCKS && hfs_be32(last + 3072 + 44) == VAR_BLOCKS &&
	    hfs_be32(first + 1024 + 12) == hfs_be32(last + 3072 + 12) &&
	    hfs_be32(first + 1024 + 12) < VAR_BLOCKS - 1u;
	close(rfd);
	close(bfd);
	return ok && var_identity(&check_b, &check_r) && b == check_b && r == check_r &&
	    mount_ufs_var_hfs();
}
