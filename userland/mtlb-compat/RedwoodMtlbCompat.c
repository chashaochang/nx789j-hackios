/*
 * RedwoodMtlbCompat.c — Universal legacy Apple Metal AIR (LLVM 3.5 / MTLB v2.1-v2.2)
 * compatibility shim for RedwoodMetal (metal2vulkan-air).
 *
 * Hooks NativeAdrenoMetalDevice's standard MTLLibrary loading entry points when
 * RedwoodMetal.bundle is loaded, transparently upgrading any legacy LLVM 3.5 bitcode
 * in-memory to modern LLVM 5.0+ bitcode (zero on-disk modification, zero PrivateFrameworks).
 */
#include "mtlb_llvm35_upgrade.h"

#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef id (*imp_data_t)(id, SEL, dispatch_data_t, id *);
typedef id (*imp_file_t)(id, SEL, id, id *);
typedef id (*imp_url_t)(id, SEL, id, id *);
typedef id (*imp_init_port_t)(id, SEL, unsigned);

static imp_data_t orig_with_data = NULL;
static imp_file_t orig_with_file = NULL;
static imp_url_t  orig_with_url  = NULL;
static imp_init_port_t orig_init_port = NULL;
static SEL sel_with_data = NULL;
static pthread_mutex_t g_hook_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_hooked_nb = 0;
static int g_hooked_dev = 0;

static void compat_log(const char *msg) {
    int fd = open("/dev/console", O_WRONLY);
    if (fd >= 0) {
        (void)write(fd, msg, strlen(msg));
        close(fd);
    }
}

static dispatch_data_t try_upgrade_file_path(const char *path) {
    if (!path || !path[0]) return NULL;
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return NULL;
    if (st.st_size < 88 || st.st_size > 64 * 1024 * 1024) return NULL;

    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    uint8_t magic[4];
    if (read(fd, magic, 4) != 4 || memcmp(magic, "MTLB", 4) != 0) {
        close(fd);
        return NULL;
    }
    size_t len = (size_t)st.st_size;
    uint8_t *buf = (uint8_t *)malloc(len);
    if (!buf) { close(fd); return NULL; }
    memcpy(buf, magic, 4);
    size_t got = 4;
    while (got < len) {
        ssize_t r = read(fd, buf + got, len - got);
        if (r <= 0) { free(buf); close(fd); return NULL; }
        got += (size_t)r;
    }
    close(fd);

    uint8_t *up = NULL;
    size_t up_len = 0;
    int rc = mtlb_upgrade_llvm35(buf, len, &up, &up_len);
    free(buf);
    if (rc != 1 || !up || up_len == 0) {
        free(up);
        return NULL;
    }

    char logbuf[256];
    snprintf(logbuf, sizeof(logbuf),
             "redwood-mtlb-compat[%s %d]: upgraded legacy MTLB %zu -> %zu B (%s)\n",
             getprogname(), (int)getpid(), len, up_len, path);
    compat_log(logbuf);

    return dispatch_data_create(up, up_len, NULL, DISPATCH_DATA_DESTRUCTOR_FREE);
}

static id hooked_with_data(id self, SEL _cmd, dispatch_data_t data, id *err) {
    if (data && orig_with_data) {
        const void *ptr = NULL;
        size_t len = 0;
        dispatch_data_t mapped = dispatch_data_create_map(data, &ptr, &len);
        if (mapped && ptr && len >= 88 && memcmp(ptr, "MTLB", 4) == 0) {
            uint8_t *up = NULL;
            size_t up_len = 0;
            int rc = mtlb_upgrade_llvm35((const uint8_t *)ptr, len, &up, &up_len);
            dispatch_release(mapped);
            if (rc == 1 && up && up_len > 0) {
                char logbuf[200];
                snprintf(logbuf, sizeof(logbuf),
                         "redwood-mtlb-compat[%s %d]: upgraded in-memory MTLB %zu -> %zu B\n",
                         getprogname(), (int)getpid(), len, up_len);
                compat_log(logbuf);
                dispatch_data_t up_data = dispatch_data_create(up, up_len, NULL, DISPATCH_DATA_DESTRUCTOR_FREE);
                if (up_data) {
                    id lib = orig_with_data(self, _cmd, up_data, err);
                    dispatch_release(up_data);
                    if (lib) return lib;
                }
            } else {
                free(up);
            }
        } else if (mapped) {
            dispatch_release(mapped);
        }
    }
    return orig_with_data(self, _cmd, data, err);
}

static id hooked_with_file(id self, SEL _cmd, id filepath, id *err) {
    if (filepath && orig_with_data) {
        const char *cpath = ((const char *(*)(id, SEL))objc_msgSend)(
            filepath, sel_registerName("fileSystemRepresentation"));
        dispatch_data_t up_data = try_upgrade_file_path(cpath);
        if (up_data) {
            id lib = orig_with_data(self, sel_with_data, up_data, err);
            dispatch_release(up_data);
            if (lib) return lib;
        }
    }
    return orig_with_file(self, _cmd, filepath, err);
}

static id hooked_with_url(id self, SEL _cmd, id url, id *err) {
    if (url && orig_with_data) {
        id path_obj = ((id (*)(id, SEL))objc_msgSend)(url, sel_registerName("path"));
        if (path_obj) {
            const char *cpath = ((const char *(*)(id, SEL))objc_msgSend)(
                path_obj, sel_registerName("fileSystemRepresentation"));
            dispatch_data_t up_data = try_upgrade_file_path(cpath);
            if (up_data) {
                id lib = orig_with_data(self, sel_with_data, up_data, err);
                dispatch_release(up_data);
                if (lib) return lib;
            }
        }
    }
    return orig_with_url(self, _cmd, url, err);
}

static void hook_device_class(Class cls) {
    if (!cls) return;
    sel_with_data = sel_registerName("newLibraryWithData:error:");
    SEL sel_file  = sel_registerName("newLibraryWithFile:error:");
    SEL sel_url   = sel_registerName("newLibraryWithURL:error:");

    Method m_data = class_getInstanceMethod(cls, sel_with_data);
    Method m_file = class_getInstanceMethod(cls, sel_file);
    Method m_url  = class_getInstanceMethod(cls, sel_url);

    if (m_data && method_getImplementation(m_data) != (IMP)hooked_with_data) {
        IMP prev = method_setImplementation(m_data, (IMP)hooked_with_data);
        if (!orig_with_data) orig_with_data = (imp_data_t)prev;
    }
    if (m_file && method_getImplementation(m_file) != (IMP)hooked_with_file) {
        IMP prev = method_setImplementation(m_file, (IMP)hooked_with_file);
        if (!orig_with_file) orig_with_file = (imp_file_t)prev;
    }
    if (m_url && method_getImplementation(m_url) != (IMP)hooked_with_url) {
        IMP prev = method_setImplementation(m_url, (IMP)hooked_with_url);
        if (!orig_with_url) orig_with_url = (imp_url_t)prev;
    }
}

static id hooked_init_port(id self, SEL _cmd, unsigned port) {
    id dev = orig_init_port(self, _cmd, port);
    if (dev) {
        pthread_mutex_lock(&g_hook_lock);
        if (!g_hooked_dev) {
            hook_device_class(object_getClass(dev));
            g_hooked_dev = 1;
        }
        pthread_mutex_unlock(&g_hook_lock);
    }
    return dev;
}

static void try_install_hooks(void) {
    pthread_mutex_lock(&g_hook_lock);
    if (!g_hooked_nb) {
        Class nb = objc_getClass("NBDeviceMethods");
        if (nb) {
            hook_device_class(nb);
            g_hooked_nb = 1;
        }
        Class fac = objc_getClass("NativeAdrenoMetalDevice");
        if (fac && !orig_init_port) {
            Method mi = class_getInstanceMethod(fac, sel_registerName("initWithAcceleratorPort:"));
            if (mi && method_getImplementation(mi) != (IMP)hooked_init_port) {
                orig_init_port = (imp_init_port_t)method_setImplementation(mi, (IMP)hooked_init_port);
            }
        }
    }
    pthread_mutex_unlock(&g_hook_lock);
}

static void on_image_added(const struct mach_header *mh, intptr_t slide) {
    (void)mh;
    (void)slide;
    if (!g_hooked_nb) try_install_hooks();
}

__attribute__((constructor))
static void redwood_mtlb_compat_init(void) {
    try_install_hooks();
    if (!g_hooked_nb) {
        _dyld_register_func_for_add_image(on_image_added);
    }
}
