#ifndef RW_PEDOMETER_CORE_H
#define RW_PEDOMETER_CORE_H

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define RW_PEDO_MIN_STEP_GAP_MS    280ULL   /* max cadence ~3.57 Hz */
#define RW_PEDO_MAX_STEP_GAP_MS    1250ULL  /* min cadence ~0.80 Hz */
#define RW_PEDO_PEAK_THRESH_MG     180.0f   /* >= 180 mg above 1g baseline */
#define RW_PEDO_VALLEY_THRESH_MG   (-90.0f) /* arm next step after trough */
#define RW_PEDO_STRIDE_METERS      0.72     /* conservative adult avg stride */
#define RW_PEDO_MAGIC              0x52575044u /* "RWPD" */
#define RW_PEDO_MAX_DAYS           16u

typedef struct {
    float    baseline_mg;
    float    lpf_mag_mg;
    float    prev_mag_mg;
    bool     initialized;
    bool     armed;
    uint64_t last_step_ms;
    uint64_t total_steps;
} rw_pedo_detector_t;

typedef struct {
    uint32_t day_key;     /* YYYYMMDD UTC/local */
    uint32_t steps;
    uint32_t active_sec;
    uint32_t reserved;
} rw_pedo_day_bucket_t;

typedef struct {
    uint32_t magic;
    uint32_t count;
    rw_pedo_day_bucket_t days[RW_PEDO_MAX_DAYS];
} rw_pedo_store_t;

static inline void
rw_pedo_detector_init(rw_pedo_detector_t *d)
{
    if (d == NULL) {
        return;
    }
    memset(d, 0, sizeof(*d));
    d->baseline_mg = 1000.0f;
    d->armed = true;
}

/*
 * Feed one 3-axis accelerometer sample in milli-g (mg) at monotonic timestamp ms.
 * Returns true when a walking/running step is detected.
 * Uses gravity-independent vector magnitude + low-pass baseline tracking +
 * refractory period [280 ms, ...] to reject desk taps and pocket jitter.
 */
static inline bool
rw_pedo_detector_step(rw_pedo_detector_t *d, int32_t ax_mg, int32_t ay_mg, int32_t az_mg, uint64_t now_ms)
{
    if (d == NULL) {
        return false;
    }
    double fx = (double)ax_mg;
    double fy = (double)ay_mg;
    double fz = (double)az_mg;
    float mag = (float)sqrt(fx * fx + fy * fy + fz * fz);
    if (!(mag == mag) || mag > 16000.0f) {
        return false;
    }
    if (!d->initialized) {
        d->baseline_mg = mag;
        d->lpf_mag_mg = mag;
        d->prev_mag_mg = mag;
        d->initialized = true;
        d->armed = true;
        return false;
    }

    /* Slow baseline tracks gravity (~1000 mg) while fast LPF strips high-freq impulse noise. */
    d->baseline_mg = d->baseline_mg * 0.96f + mag * 0.04f;
    float prev_hp = d->lpf_mag_mg - d->baseline_mg;
    d->lpf_mag_mg = d->lpf_mag_mg * 0.55f + mag * 0.45f;
    float cur_hp = d->lpf_mag_mg - d->baseline_mg;
    d->prev_mag_mg = mag;

    if (cur_hp < RW_PEDO_VALLEY_THRESH_MG) {
        d->armed = true;
        return false;
    }
    if (!d->armed) {
        return false;
    }
    /* Detect falling edge of a qualifying peak >= RW_PEDO_PEAK_THRESH_MG */
    if (prev_hp >= RW_PEDO_PEAK_THRESH_MG && cur_hp < prev_hp) {
        if (d->last_step_ms == 0ULL || (now_ms > d->last_step_ms && (now_ms - d->last_step_ms) >= RW_PEDO_MIN_STEP_GAP_MS)) {
            d->armed = false;
            d->last_step_ms = now_ms;
            d->total_steps++;
            return true;
        }
    }
    return false;
}

static inline void
rw_pedo_store_init(rw_pedo_store_t *st)
{
    if (st == NULL) {
        return;
    }
    memset(st, 0, sizeof(*st));
    st->magic = RW_PEDO_MAGIC;
}

static inline void
rw_pedo_store_add(rw_pedo_store_t *st, uint32_t day_key, uint32_t add_steps)
{
    if (st == NULL || day_key == 0u || add_steps == 0u) {
        return;
    }
    if (st->magic != RW_PEDO_MAGIC) {
        rw_pedo_store_init(st);
    }
    for (uint32_t i = 0u; i < st->count && i < RW_PEDO_MAX_DAYS; i++) {
        if (st->days[i].day_key == day_key) {
            uint64_t next = (uint64_t)st->days[i].steps + (uint64_t)add_steps;
            st->days[i].steps = (next > UINT32_MAX) ? UINT32_MAX : (uint32_t)next;
            return;
        }
    }
    uint32_t idx = 0u;
    if (st->count < RW_PEDO_MAX_DAYS) {
        idx = st->count++;
    } else {
        /* Evict oldest day_key */
        uint32_t oldest = st->days[0].day_key;
        for (uint32_t i = 1u; i < RW_PEDO_MAX_DAYS; i++) {
            if (st->days[i].day_key < oldest) {
                oldest = st->days[i].day_key;
                idx = i;
            }
        }
    }
    st->days[idx].day_key = day_key;
    st->days[idx].steps = add_steps;
    st->days[idx].active_sec = 0u;
    st->days[idx].reserved = 0u;
}

static inline uint32_t
rw_pedo_store_query_range(const rw_pedo_store_t *st, uint32_t start_day, uint32_t end_day)
{
    if (st == NULL || st->magic != RW_PEDO_MAGIC || end_day < start_day) {
        return 0u;
    }
    uint64_t sum = 0ULL;
    for (uint32_t i = 0u; i < st->count && i < RW_PEDO_MAX_DAYS; i++) {
        if (st->days[i].day_key >= start_day && st->days[i].day_key <= end_day) {
            sum += st->days[i].steps;
        }
    }
    return (sum > UINT32_MAX) ? UINT32_MAX : (uint32_t)sum;
}

static inline double
rw_pedo_steps_to_distance_m(uint32_t steps)
{
    return (double)steps * RW_PEDO_STRIDE_METERS;
}

#endif /* RW_PEDOMETER_CORE_H */
