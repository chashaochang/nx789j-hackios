/*
 * Minimal os/base.h shim for compiling XNU's vfs_unicode.c on Linux host tests.
 */
#ifndef _RW_HOST_SHIM_OS_BASE_H_
#define _RW_HOST_SHIM_OS_BASE_H_

#ifndef __unused
#define __unused __attribute__((unused))
#endif
#ifndef __dead2
#define __dead2 __attribute__((noreturn))
#endif
#ifndef __pure2
#define __pure2 __attribute__((const))
#endif
#ifndef __printflike
#define __printflike(a, b)
#endif
#ifndef XNU_KERNEL_PRIVATE
#define __BEGIN_DECLS
#define __END_DECLS
#endif

#ifndef OS_FALLTHROUGH
#if defined(__has_attribute) && __has_attribute(fallthrough)
#define OS_FALLTHROUGH __attribute__((fallthrough))
#else
#define OS_FALLTHROUGH
#endif
#endif

#endif /* _RW_HOST_SHIM_OS_BASE_H_ */
