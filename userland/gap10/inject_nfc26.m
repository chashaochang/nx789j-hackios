#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include "rw_nfc_core.h"

#define RW_NFC_DISABLE_FLAG "/var/jb/.nfc_bridge_disabled"

static volatile int g_nfc_hooked = 0;
static volatile int g_nfc_in_reg = 0;
static volatile int g_nfc_active = 0;
static pthread_mutex_t g_nfc_lock = PTHREAD_MUTEX_INITIALIZER;
static id g_nfc_session = nil;
static id g_nfc_delegate = nil;
static dispatch_queue_t g_nfc_queue = nil;

static int
rw_nfc_sock_query(const char *cmd, char *resp, size_t cap)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    struct timeval tv = { .tv_sec = 2, .tv_usec = 0 };
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    strncpy(sa.sun_path, RW_NFC_SOCK_PATH, sizeof(sa.sun_path) - 1u);
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        (void)close(fd);
        return -1;
    }
    char line[128];
    int n = snprintf(line, sizeof(line), "%s\n", cmd);
    if (n <= 0 || write(fd, line, (size_t)n) != n) {
        (void)close(fd);
        return -1;
    }
    ssize_t r = read(fd, resp, cap - 1u);
    (void)close(fd);
    if (r <= 0) {
        return -1;
    }
    resp[r] = '\0';
    return 0;
}

static BOOL
rw_nfc_reading_available(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    if (access(RW_NFC_DISABLE_FLAG, F_OK) == 0) {
        return NO;
    }
    char resp[512];
    if (rw_nfc_sock_query("STATUS", resp, sizeof(resp)) == 0 &&
        strstr(resp, "\"ok\":true") != NULL) {
        return YES;
    }
    return NO;
}

static void
rw_nfc_deliver_ndef_json(id session, id del, dispatch_queue_t q, const char *json)
{
    rw_nfc_ndef_rec_t rec;
    if (rw_nfc_json_tag_to_ndef(json, &rec) != 0) {
        return;
    }
    Class p_cls = objc_getClass("NFCNDEFPayload");
    Class m_cls = objc_getClass("NFCNDEFMessage");
    if (p_cls == Nil || m_cls == Nil) {
        return;
    }
    NSData *typeData = [NSData dataWithBytes:rec.type length:rec.type_len];
    NSData *idData = [NSData dataWithBytes:rec.id length:rec.id_len];
    NSData *payloadData = [NSData dataWithBytes:rec.payload length:rec.payload_len];
    id payload = ((id (*)(id, SEL, NSUInteger, id, id, id))objc_msgSend)(
        [p_cls alloc],
        sel_registerName("initWithFormat:type:identifier:payload:"),
        (NSUInteger)rec.tnf, typeData, idData, payloadData);
    if (payload == nil) {
        return;
    }
    id msg = ((id (*)(id, SEL, id))objc_msgSend)(
        [m_cls alloc], sel_registerName("initWithNDEFRecords:"), @[ payload ]);
    if (msg == nil) {
        return;
    }
    SEL s_det = sel_registerName("readerSession:didDetectNDEFs:");
    if ([del respondsToSelector:s_det]) {
        dispatch_async(q ?: dispatch_get_main_queue(), ^{
            ((void (*)(id, SEL, id, id))objc_msgSend)(del, s_det, session, @[ msg ]);
        });
    }
}

static void *
rw_nfc_poll_thread(void *arg)
{
    (void)arg;
    pthread_setname_np("rw nfc poll");
    for (int i = 0; i < 120 && __atomic_load_n(&g_nfc_active, __ATOMIC_ACQUIRE) != 0; i++) {
        char resp[1024];
        if (rw_nfc_sock_query("TAG", resp, sizeof(resp)) == 0 &&
            (strstr(resp, "\"ndef\"") != NULL || strstr(resp, "\"ok\":true") != NULL)) {
            pthread_mutex_lock(&g_nfc_lock);
            id sess = g_nfc_session;
            id del = g_nfc_delegate;
            dispatch_queue_t q = g_nfc_queue;
            pthread_mutex_unlock(&g_nfc_lock);
            if (sess != nil && del != nil) {
                rw_nfc_deliver_ndef_json(sess, del, q, resp);
            }
            break;
        }
        usleep(500000u);
    }
    return NULL;
}

static void
rw_nfc_begin_session(id self, SEL _cmd)
{
    (void)_cmd;
    if (access(RW_NFC_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    id del = [self respondsToSelector:sel_registerName("delegate")]
        ? ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("delegate")) : nil;
    dispatch_queue_t q = [self respondsToSelector:sel_registerName("delegateQueue")]
        ? ((dispatch_queue_t (*)(id, SEL))objc_msgSend)(self, sel_registerName("delegateQueue")) : nil;
    pthread_mutex_lock(&g_nfc_lock);
    g_nfc_session = self;
    g_nfc_delegate = del;
    g_nfc_queue = q;
    pthread_mutex_unlock(&g_nfc_lock);
    __atomic_store_n(&g_nfc_active, 1, __ATOMIC_RELEASE);
    SEL s_active = sel_registerName("readerSessionDidBecomeActive:");
    if (del != nil && [del respondsToSelector:s_active]) {
        dispatch_async(q ?: dispatch_get_main_queue(), ^{
            ((void (*)(id, SEL, id))objc_msgSend)(del, s_active, self);
        });
    }
    pthread_t thr;
    if (pthread_create(&thr, NULL, rw_nfc_poll_thread, NULL) == 0) {
        pthread_detach(thr);
    }
}

static void
rw_nfc_invalidate_session(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    __atomic_store_n(&g_nfc_active, 0, __ATOMIC_RELEASE);
    char resp[128];
    (void)rw_nfc_sock_query("DEACTIVATE", resp, sizeof(resp));
    pthread_mutex_lock(&g_nfc_lock);
    g_nfc_session = nil;
    g_nfc_delegate = nil;
    g_nfc_queue = nil;
    pthread_mutex_unlock(&g_nfc_lock);
}

static void
rw_nfc_invalidate_with_msg(id self, SEL _cmd, id msg)
{
    (void)msg;
    rw_nfc_invalidate_session(self, _cmd);
}

static void
rw_nfc_restart_polling(id self, SEL _cmd)
{
    rw_nfc_begin_session(self, _cmd);
}

static void
rw_nfc_vas_block(id self, SEL _cmd)
{
    id del = [self respondsToSelector:sel_registerName("delegate")]
        ? ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("delegate")) : nil;
    SEL s_inv = sel_registerName("readerSession:didInvalidateWithError:");
    if (del != nil && [del respondsToSelector:s_inv]) {
        NSError *err = [NSError errorWithDomain:@"NFCError" code:1
            userInfo:@{ NSLocalizedDescriptionKey: @"Apple Pay / VAS eSE is unsupported on NX789J" }];
        ((void (*)(id, SEL, id, id))objc_msgSend)(del, s_inv, self, err);
    }
    (void)_cmd;
}

static void
rw_nfc_install_hooks(void)
{
    if (__atomic_load_n(&g_nfc_hooked, __ATOMIC_ACQUIRE)) {
        return;
    }
    Class cls = objc_getClass("NFCNDEFReaderSession");
    if (cls == Nil || !__sync_bool_compare_and_swap(&g_nfc_hooked, 0, 1)) {
        return;
    }
    Class meta = object_getClass((id)cls);
    Method m_avail = class_getInstanceMethod(meta, sel_registerName("readingAvailable"));
    if (m_avail != NULL) (void)method_setImplementation(m_avail, (IMP)rw_nfc_reading_available);
    Method m_begin = class_getInstanceMethod(cls, sel_registerName("beginSession"));
    if (m_begin != NULL) (void)method_setImplementation(m_begin, (IMP)rw_nfc_begin_session);
    Method m_inv = class_getInstanceMethod(cls, sel_registerName("invalidateSession"));
    if (m_inv != NULL) (void)method_setImplementation(m_inv, (IMP)rw_nfc_invalidate_session);
    Method m_invm = class_getInstanceMethod(cls, sel_registerName("invalidateSessionWithErrorMessage:"));
    if (m_invm != NULL) (void)method_setImplementation(m_invm, (IMP)rw_nfc_invalidate_with_msg);
    Method m_rst = class_getInstanceMethod(cls, sel_registerName("restartPolling"));
    if (m_rst != NULL) (void)method_setImplementation(m_rst, (IMP)rw_nfc_restart_polling);

    Class vas = objc_getClass("NFCVASReaderSession");
    if (vas != Nil) {
        Method mv = class_getInstanceMethod(vas, sel_registerName("beginSession"));
        if (mv != NULL) (void)method_setImplementation(mv, (IMP)rw_nfc_vas_block);
    }
}

static void
rw_nfc_on_image_added(const struct mach_header *hdr, intptr_t slide)
{
    (void)hdr;
    (void)slide;
    if (__atomic_load_n(&g_nfc_in_reg, __ATOMIC_ACQUIRE) != 0) {
        return;
    }
    rw_nfc_install_hooks();
}

__attribute__((constructor))
static void
rw_nfc_bridge_init(void)
{
    if (access(RW_NFC_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    rw_nfc_install_hooks();
    __atomic_store_n(&g_nfc_in_reg, 1, __ATOMIC_RELEASE);
    _dyld_register_func_for_add_image(rw_nfc_on_image_added);
    __atomic_store_n(&g_nfc_in_reg, 0, __ATOMIC_RELEASE);
    rw_nfc_install_hooks();
}
