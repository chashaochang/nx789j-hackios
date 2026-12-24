#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#include "rw_pedometer_core.h"

#define RW_PEDO_DISABLE_FLAG "/var/jb/.pedometer_disabled"
#define RW_PEDO_STORE_PATH   "/private/var/mobile/Library/Caches/rw_pedometer_steps.bin"
#define RW_SENSORS_DEV       "/dev/redwood-sensors"

#define RW_IMU_BATCH_MAX     32u
struct rw_pedo_imu_sample {
    uint64_t timestamp_abs;
    int32_t  v0;
    int32_t  v1;
    int32_t  v2;
    int32_t  accuracy;
};
struct rw_pedo_imu_ctl {
    uint32_t enable;
    uint32_t rate_hz;
    uint32_t active_refs;
    uint32_t applied_mhz;
};
struct rw_pedo_imu_batch {
    uint64_t since_seq;
    uint32_t count;
    uint32_t dropped;
    struct rw_pedo_imu_sample samples[RW_IMU_BATCH_MAX];
};
#define RW_SNSIOC_ACCEL_CTL      _IOWR('S', 5, struct rw_pedo_imu_ctl)
#define RW_SNSIOC_G_ACCEL_BATCH  _IOWR('S', 6, struct rw_pedo_imu_batch)

static pthread_mutex_t g_pedo_lock = PTHREAD_MUTEX_INITIALIZER;
static volatile int g_pedo_hooked = 0;
static volatile int g_pedo_in_reg = 0;
static volatile int g_pedo_streaming = 0;
static rw_pedo_store_t g_pedo_store;
static bool g_pedo_store_loaded = false;
static id g_pedo_active_handler = nil;
static NSDate *g_pedo_stream_start = nil;
static uint32_t g_pedo_stream_steps = 0u;
static pthread_t g_pedo_thr;

static uint32_t
rw_pedo_date_to_daykey(NSDate *d)
{
    time_t t = d != nil ? (time_t)[d timeIntervalSince1970] : time(NULL);
    struct tm tm_buf;
    if (localtime_r(&t, &tm_buf) == NULL) {
        return 0u;
    }
    return (uint32_t)((tm_buf.tm_year + 1900) * 10000 + (tm_buf.tm_mon + 1) * 100 + tm_buf.tm_mday);
}

static void
rw_pedo_load_store_locked(void)
{
    if (g_pedo_store_loaded) {
        return;
    }
    rw_pedo_store_init(&g_pedo_store);
    int fd = open(RW_PEDO_STORE_PATH, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd >= 0) {
        rw_pedo_store_t tmp;
        ssize_t n = read(fd, &tmp, sizeof(tmp));
        (void)close(fd);
        if (n == (ssize_t)sizeof(tmp) && tmp.magic == RW_PEDO_MAGIC && tmp.count <= RW_PEDO_MAX_DAYS) {
            g_pedo_store = tmp;
        }
    }
    g_pedo_store_loaded = true;
}

static void
rw_pedo_save_store_locked(void)
{
    char tmp_path[128];
    snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%d", RW_PEDO_STORE_PATH, (int)getpid());
    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        return;
    }
    ssize_t wr = write(fd, &g_pedo_store, sizeof(g_pedo_store));
    (void)close(fd);
    if (wr == (ssize_t)sizeof(g_pedo_store)) {
        (void)rename(tmp_path, RW_PEDO_STORE_PATH);
    } else {
        (void)unlink(tmp_path);
    }
}

static id
rw_pedo_make_data(NSDate *start, NSDate *end, uint32_t steps)
{
    Class cls = objc_getClass("CMPedometerData");
    if (cls == Nil) {
        return nil;
    }
    id obj = [cls alloc];
    if (obj == nil) {
        return nil;
    }
    SEL s_init = @selector(init);
    if ([obj respondsToSelector:s_init]) {
        obj = ((id (*)(id, SEL))objc_msgSend)(obj, s_init);
    }
    NSDate *s = start ?: [NSDate date];
    NSDate *e = end ?: [NSDate date];
    NSNumber *n_steps = [NSNumber numberWithUnsignedInt:steps];
    NSNumber *n_dist = [NSNumber numberWithDouble:rw_pedo_steps_to_distance_m(steps)];
    const char *ivars[4] = { "fStartDate", "fEndDate", "fNumberOfSteps", "fDistance" };
    id vals[4] = { s, e, n_steps, n_dist };
    for (int i = 0; i < 4; i++) {
        Ivar iv = class_getInstanceVariable(cls, ivars[i]);
        if (iv != NULL) {
            object_setIvar(obj, iv, vals[i]);
        }
    }
    return obj;
}

static uint64_t
rw_pedo_now_ms(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0ULL;
    }
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static void *
rw_pedo_worker(void *arg)
{
    (void)arg;
    pthread_setname_np("rw pedometer");
    int fd = open(RW_SENSORS_DEV, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return NULL;
    }
    struct rw_pedo_imu_ctl ctl = { .enable = 1u, .rate_hz = 25u };
    if (ioctl(fd, RW_SNSIOC_ACCEL_CTL, &ctl) != 0) {
        (void)close(fd);
        return NULL;
    }
    rw_pedo_detector_t det;
    rw_pedo_detector_init(&det);
    uint64_t since_seq = 0ULL;
    uint32_t unsaved = 0u;

    while (__atomic_load_n(&g_pedo_streaming, __ATOMIC_ACQUIRE) != 0) {
        struct rw_pedo_imu_batch batch;
        memset(&batch, 0, sizeof(batch));
        batch.since_seq = since_seq;
        if (ioctl(fd, RW_SNSIOC_G_ACCEL_BATCH, &batch) == 0 && batch.count > 0u) {
            since_seq = batch.since_seq;
            uint32_t cnt = batch.count <= RW_IMU_BATCH_MAX ? batch.count : RW_IMU_BATCH_MAX;
            uint32_t new_steps = 0u;
            uint64_t now_ms = rw_pedo_now_ms();
            for (uint32_t i = 0u; i < cnt; i++) {
                uint64_t sample_ms = now_ms - (uint64_t)((cnt - 1u - i) * 40u);
                if (rw_pedo_detector_step(&det, batch.samples[i].v0, batch.samples[i].v1, batch.samples[i].v2, sample_ms)) {
                    new_steps++;
                }
            }
            if (new_steps > 0u) {
                void (^cb)(id, NSError *) = nil;
                NSDate *start = nil;
                uint32_t cur_total = 0u;
                pthread_mutex_lock(&g_pedo_lock);
                rw_pedo_load_store_locked();
                rw_pedo_store_add(&g_pedo_store, rw_pedo_date_to_daykey(nil), new_steps);
                unsaved += new_steps;
                if (unsaved >= 10u) {
                    rw_pedo_save_store_locked();
                    unsaved = 0u;
                }
                g_pedo_stream_steps += new_steps;
                cur_total = g_pedo_stream_steps;
                start = g_pedo_stream_start;
                cb = g_pedo_active_handler;
                pthread_mutex_unlock(&g_pedo_lock);
                if (cb != NULL) {
                    id data = rw_pedo_make_data(start, [NSDate date], cur_total);
                    cb(data, nil);
                }
            }
        }
        usleep(200000u); /* 5 Hz drain only while live update session is active */
    }

    ctl.enable = 0u;
    ctl.rate_hz = 0u;
    (void)ioctl(fd, RW_SNSIOC_ACCEL_CTL, &ctl);
    (void)close(fd);

    pthread_mutex_lock(&g_pedo_lock);
    if (unsaved > 0u && g_pedo_store_loaded) {
        rw_pedo_save_store_locked();
    }
    pthread_mutex_unlock(&g_pedo_lock);
    return NULL;
}

static BOOL
rw_pedo_yes(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return YES;
}

static void
rw_pedo_query(id self, SEL _cmd, NSDate *start, NSDate *end, void (^handler)(id, NSError *))
{
    (void)self;
    (void)_cmd;
    if (handler == NULL) {
        return;
    }
    uint32_t sk = rw_pedo_date_to_daykey(start);
    uint32_t ek = rw_pedo_date_to_daykey(end);
    pthread_mutex_lock(&g_pedo_lock);
    rw_pedo_load_store_locked();
    uint32_t steps = rw_pedo_store_query_range(&g_pedo_store, sk, ek);
    pthread_mutex_unlock(&g_pedo_lock);
    id data = rw_pedo_make_data(start, end, steps);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        handler(data, nil);
    });
}

static void
rw_pedo_start(id self, SEL _cmd, NSDate *start, void (^handler)(id, NSError *))
{
    (void)self;
    (void)_cmd;
    if (handler == NULL) {
        return;
    }
    pthread_mutex_lock(&g_pedo_lock);
    g_pedo_active_handler = [handler copy];
    g_pedo_stream_start = start ?: [NSDate date];
    g_pedo_stream_steps = 0u;
    bool need_spawn = (__atomic_exchange_n(&g_pedo_streaming, 1, __ATOMIC_ACQ_REL) == 0);
    pthread_mutex_unlock(&g_pedo_lock);
    if (need_spawn && pthread_create(&g_pedo_thr, NULL, rw_pedo_worker, NULL) == 0) {
        pthread_detach(g_pedo_thr);
    }
}

static void
rw_pedo_stop(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    __atomic_store_n(&g_pedo_streaming, 0, __ATOMIC_RELEASE);
    pthread_mutex_lock(&g_pedo_lock);
    g_pedo_active_handler = nil;
    pthread_mutex_unlock(&g_pedo_lock);
}

static bool
rw_pedo_is_target_proc(const char *p)
{
    if (p == NULL) {
        return false;
    }
    return strcmp(p, "Health") == 0 ||
           strcmp(p, "Fitness") == 0 ||
           strcmp(p, "healthd") == 0;
}

static void
rw_pedo_install_hooks(void)
{
    if (__atomic_load_n(&g_pedo_hooked, __ATOMIC_ACQUIRE)) {
        return;
    }
    Class cls = objc_getClass("CMPedometer");
    if (cls == Nil || !__sync_bool_compare_and_swap(&g_pedo_hooked, 0, 1)) {
        return;
    }
    Class meta = object_getClass((id)cls);
    const char *csels[2] = { "isStepCountingAvailable", "isDistanceAvailable" };
    for (int i = 0; i < 2; i++) {
        Method m = class_getInstanceMethod(meta, sel_registerName(csels[i]));
        if (m != NULL) (void)method_setImplementation(m, (IMP)rw_pedo_yes);
    }
    Method mq = class_getInstanceMethod(cls, sel_registerName("queryPedometerDataFromDate:toDate:withHandler:"));
    if (mq != NULL) (void)method_setImplementation(mq, (IMP)rw_pedo_query);
    Method ms = class_getInstanceMethod(cls, sel_registerName("startPedometerUpdatesFromDate:withHandler:"));
    if (ms != NULL) (void)method_setImplementation(ms, (IMP)rw_pedo_start);
    Method mp = class_getInstanceMethod(cls, sel_registerName("stopPedometerUpdates"));
    if (mp != NULL) (void)method_setImplementation(mp, (IMP)rw_pedo_stop);
}

static void
rw_pedo_on_image_added(const struct mach_header *hdr, intptr_t slide)
{
    (void)hdr;
    (void)slide;
    if (__atomic_load_n(&g_pedo_in_reg, __ATOMIC_ACQUIRE) != 0) {
        return;
    }
    rw_pedo_install_hooks();
}

__attribute__((constructor))
static void
rw_pedometer_init(void)
{
    if (!rw_pedo_is_target_proc(getprogname()) || access(RW_PEDO_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    rw_pedo_install_hooks();
    __atomic_store_n(&g_pedo_in_reg, 1, __ATOMIC_RELEASE);
    _dyld_register_func_for_add_image(rw_pedo_on_image_added);
    __atomic_store_n(&g_pedo_in_reg, 0, __ATOMIC_RELEASE);
    rw_pedo_install_hooks();
}
