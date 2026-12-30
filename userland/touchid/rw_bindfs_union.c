/*
 * rw-bindfs-union -- Read-only union bindfs helper for overlaying /usr/lib/libBKDM1.dylib
 * without shadowing /usr/lib/dyld or other stock libraries.
 */
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>

int
main(int argc, char **argv)
{
	if (argc == 3 && strcmp(argv[1], "-u") == 0) {
		const char *target = argv[2];
		if (!target[0]) {
			fprintf(stderr, "rw-bindfs-union: empty target path\n");
			return 2;
		}
		if (unmount(target, 0) != 0) {
			fprintf(stderr, "rw-bindfs-union: unmount(%s, 0) failed: %s (errno=%d)\n",
			    target, strerror(errno), errno);
			return 1;
		}
		printf("rw-bindfs-union: unmounted %s\n", target);
		return 0;
	}
	if (argc != 3) {
		fprintf(stderr, "Usage:\n  %s <source> <target>\n  %s -u <target>\n", argv[0], argv[0]);
		return 2;
	}
	const char *source = argv[1];
	const char *target = argv[2];
	if (!source[0] || !target[0]) {
		fprintf(stderr, "rw-bindfs-union: empty source or target path\n");
		return 2;
	}
	if (mount("bindfs", target, MNT_RDONLY | MNT_UNION, (void *)source) != 0) {
		fprintf(stderr, "rw-bindfs-union: mount(\"bindfs\", %s, MNT_RDONLY|MNT_UNION, %s) failed: %s (errno=%d)\n",
		    target, source, strerror(errno), errno);
		return 1;
	}
	printf("rw-bindfs-union: mounted %s -> %s (bindfs, rdonly, union)\n", source, target);
	return 0;
}
