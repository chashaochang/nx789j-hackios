/*
 * rw_callrec_ring.h -- Pure-C11 lock-free SPSC shared-memory PCM ring buffer
 *
 * Phase 1 pure userland call recorder for RedwoodAudio.driver <-> rw-callrecd.
 * - Backing file: /private/var/tmp/rw_callrec_shm.bin
 * - Separate RX (downlink: Speaker/Receiver) and TX (uplink: Codec mic) mono
 *   int16 PCM rings normalized to 48 kHz.
 * - Zero malloc, zero locks, zero blocking in the real-time audio path.
 * - When idle (armed == 0), RT audio does a single atomic load and returns.
 * - On overflow, only recorder frames are dropped (never stalls audio).
 * - Strictly SPSC:
 *     RX producer: Speaker/Receiver DoIOOperation (mutually exclusive in HAL)
 *     TX producer: Codec DoIOOperation
 *     Consumer:    rw-callrecd
 */
#ifndef RW_CALLREC_RING_H
#define RW_CALLREC_RING_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RW_CALLREC_SHM_PATH      "/private/var/tmp/rw_callrec_shm.bin"
#define RW_CALLREC_SHM_MAGIC     0x52574352u /* "RWCR" */
#define RW_CALLREC_SHM_VERSION   1u
#define RW_CALLREC_SAMPLE_RATE   48000u

/* 262144 frames = 2^18 = ~5.46 s @ 48 kHz int16 mono per direction (512 KiB each). */
#define RW_CALLREC_RING_FRAMES   262144u
#define RW_CALLREC_RING_MASK     (RW_CALLREC_RING_FRAMES - 1u)

_Static_assert((RW_CALLREC_RING_FRAMES & RW_CALLREC_RING_MASK) == 0u,
    "RW_CALLREC_RING_FRAMES must be a power of two");

/*
 * Shared-memory layout (~1 MiB + 256 B cacheline-padded header).
 * Each cacheline group separates producer-owned and consumer-owned atomics to
 * prevent false sharing on arm64e big.LITTLE cores.
 */
struct rw_callrec_shm {
	/* Cacheline 0: immutable identity + consumer-controlled arming */
	_Alignas(64) uint32_t magic;
	uint32_t version;
	uint32_t sample_rate;
	uint32_t ring_frames;
	uint32_t armed;             /* consumer writes (0=idle, 1=record) */
	uint32_t session_gen;       /* consumer bumps on each arm transition */
	uint32_t manual_req;        /* CLI/UI sets 1=manual start, 0=stop */
	uint32_t live_state;        /* daemon mirrors enum rw_callrec_state (0..3) */

	/* Cacheline 1: control-plane audio state mirrored by RedwoodAudio.driver (non-RT) */
	_Alignas(64) uint32_t rx_running;     /* Speaker/Receiver running count > 0 */
	uint32_t tx_running;                  /* Codec running count */
	uint32_t tx_decim;                    /* 1=48kHz, 2=24kHz, 3=16kHz */
	uint32_t active_route;                /* REDWOOD_AUDIO_ROUTE_* */
	uint32_t active_voice_mode;           /* REDWOOD_AUDIO_VOICE_* */
	uint32_t siri_suspended;              /* 1 when passive Siri mic gated off */
	uint32_t rx_ref_active;               /* 1 when VPIO playback ref active */
	uint32_t reserved1;
	uint64_t plugin_heartbeat;            /* bumped on control transitions */

	/* Cacheline 2: RX (downlink) producer-owned state */
	_Alignas(64) uint64_t rx_head;        /* monotonic frames written */
	uint64_t rx_drops;                    /* frames dropped on overflow */
	uint64_t rx_last_ns;                  /* producer timestamp (optional) */

	/* Cacheline 3: TX (uplink) producer-owned state */
	_Alignas(64) uint64_t tx_head;        /* monotonic frames written */
	uint64_t tx_drops;                    /* frames dropped on overflow */
	uint64_t tx_last_ns;                  /* producer timestamp (optional) */

	/* Cacheline 4: consumer-owned tail indices */
	_Alignas(64) uint64_t rx_tail;        /* monotonic frames read */
	uint64_t tx_tail;                     /* monotonic frames read */
	uint64_t consumer_heartbeat;          /* bumped by rw-callrecd */

	/* Sample storage: int16 mono 48 kHz PCM */
	_Alignas(64) int16_t rx_pcm[RW_CALLREC_RING_FRAMES];
	_Alignas(64) int16_t tx_pcm[RW_CALLREC_RING_FRAMES];
};

#define RW_CALLREC_SHM_SIZE (sizeof(struct rw_callrec_shm))

static inline void
rw_callrec_shm_init(struct rw_callrec_shm *shm)
{
	if (shm == NULL) {
		return;
	}
	memset(shm, 0, sizeof(*shm));
	__atomic_store_n(&shm->sample_rate, RW_CALLREC_SAMPLE_RATE, __ATOMIC_RELAXED);
	__atomic_store_n(&shm->ring_frames, RW_CALLREC_RING_FRAMES, __ATOMIC_RELAXED);
	__atomic_store_n(&shm->tx_decim, 1u, __ATOMIC_RELAXED);
	__atomic_store_n(&shm->version, RW_CALLREC_SHM_VERSION, __ATOMIC_RELAXED);
	/* Publish magic last with release semantics so readers validate atomically. */
	__atomic_store_n(&shm->magic, RW_CALLREC_SHM_MAGIC, __ATOMIC_RELEASE);
}

static inline bool
rw_callrec_shm_valid(const struct rw_callrec_shm *shm)
{
	if (shm == NULL) {
		return false;
	}
	return __atomic_load_n(&shm->magic, __ATOMIC_ACQUIRE) == RW_CALLREC_SHM_MAGIC &&
	    __atomic_load_n(&shm->version, __ATOMIC_RELAXED) == RW_CALLREC_SHM_VERSION &&
	    __atomic_load_n(&shm->sample_rate, __ATOMIC_RELAXED) == RW_CALLREC_SAMPLE_RATE &&
	    __atomic_load_n(&shm->ring_frames, __ATOMIC_RELAXED) == RW_CALLREC_RING_FRAMES;
}

static inline bool
rw_callrec_shm_is_armed(const struct rw_callrec_shm *shm)
{
	return shm != NULL && __atomic_load_n(&shm->armed, __ATOMIC_ACQUIRE) != 0u;
}

/*
 * Consumer-side arm/disarm helpers.
 * Safe under SPSC because disarm happens before tail reset and re-arm happens after.
 */
static inline void
rw_callrec_shm_arm(struct rw_callrec_shm *shm)
{
	if (!rw_callrec_shm_valid(shm)) {
		return;
	}
	__atomic_store_n(&shm->armed, 0u, __ATOMIC_RELEASE);
	uint64_t rxh = __atomic_load_n(&shm->rx_head, __ATOMIC_ACQUIRE);
	uint64_t txh = __atomic_load_n(&shm->tx_head, __ATOMIC_ACQUIRE);
	__atomic_store_n(&shm->rx_tail, rxh, __ATOMIC_RELEASE);
	__atomic_store_n(&shm->tx_tail, txh, __ATOMIC_RELEASE);
	uint32_t gen = __atomic_load_n(&shm->session_gen, __ATOMIC_RELAXED);
	__atomic_store_n(&shm->session_gen, gen + 1u, __ATOMIC_RELEASE);
	__atomic_store_n(&shm->armed, 1u, __ATOMIC_RELEASE);
}

static inline void
rw_callrec_shm_disarm(struct rw_callrec_shm *shm)
{
	if (shm == NULL) {
		return;
	}
	__atomic_store_n(&shm->armed, 0u, __ATOMIC_RELEASE);
}

static inline uint32_t
rw_callrec_ring_write_mono(int16_t *ring, uint64_t *head_ptr, const uint64_t *tail_ptr,
    uint64_t *drops_ptr, const int16_t *samples, uint32_t frames)
{
	uint64_t head = __atomic_load_n(head_ptr, __ATOMIC_RELAXED);
	uint64_t tail = __atomic_load_n(tail_ptr, __ATOMIC_ACQUIRE);
	uint64_t used = (head >= tail) ? (head - tail) : 0u;
	uint64_t space = (used < RW_CALLREC_RING_FRAMES) ? (RW_CALLREC_RING_FRAMES - used) : 0u;
	uint32_t to_write = (frames <= space) ? frames : (uint32_t)space;
	uint32_t dropped = frames - to_write;

	if (to_write > 0u) {
		uint32_t idx = (uint32_t)(head & RW_CALLREC_RING_MASK);
		uint32_t first = RW_CALLREC_RING_FRAMES - idx;
		if (first > to_write) {
			first = to_write;
		}
		memcpy(ring + idx, samples, (size_t)first * sizeof(int16_t));
		if (to_write > first) {
			memcpy(ring, samples + first, (size_t)(to_write - first) * sizeof(int16_t));
		}
		__atomic_store_n(head_ptr, head + to_write, __ATOMIC_RELEASE);
	}
	if (dropped > 0u) {
		uint64_t prev = __atomic_load_n(drops_ptr, __ATOMIC_RELAXED);
		__atomic_store_n(drops_ptr, prev + dropped, __ATOMIC_RELAXED);
	}
	return to_write;
}

static inline uint32_t
rw_callrec_ring_read_mono(const int16_t *ring, const uint64_t *head_ptr, uint64_t *tail_ptr,
    int16_t *out, uint32_t max_frames)
{
	uint64_t tail = __atomic_load_n(tail_ptr, __ATOMIC_RELAXED);
	uint64_t head = __atomic_load_n(head_ptr, __ATOMIC_ACQUIRE);
	uint64_t avail = (head >= tail) ? (head - tail) : 0u;
	uint32_t to_read = (avail <= max_frames) ? (uint32_t)avail : max_frames;

	if (to_read > 0u) {
		uint32_t idx = (uint32_t)(tail & RW_CALLREC_RING_MASK);
		uint32_t first = RW_CALLREC_RING_FRAMES - idx;
		if (first > to_read) {
			first = to_read;
		}
		memcpy(out, ring + idx, (size_t)first * sizeof(int16_t));
		if (to_read > first) {
			memcpy(out + first, ring, (size_t)(to_read - first) * sizeof(int16_t));
		}
		__atomic_store_n(tail_ptr, tail + to_read, __ATOMIC_RELEASE);
	}
	return to_read;
}

static inline uint64_t
rw_callrec_ring_available(const uint64_t *head_ptr, const uint64_t *tail_ptr)
{
	uint64_t tail = __atomic_load_n(tail_ptr, __ATOMIC_RELAXED);
	uint64_t head = __atomic_load_n(head_ptr, __ATOMIC_ACQUIRE);
	return (head >= tail) ? (head - tail) : 0u;
}

/*
 * RT-safe RX (downlink) tap: accepts stereo int16 interleaved (48 kHz),
 * downmixes to mono (matching earpiece mono-mirror rules when one channel is silent),
 * and writes into rx_pcm with zero allocations/locks.
 */
static inline uint32_t
rw_callrec_tap_rx_stereo(struct rw_callrec_shm *shm, const int16_t *stereo,
    uint32_t frames, bool mono_mirror)
{
	if (__builtin_expect(shm == NULL, 0) ||
	    __builtin_expect(__atomic_load_n(&shm->armed, __ATOMIC_ACQUIRE) == 0u, 1) ||
	    stereo == NULL || frames == 0u) {
		return 0u;
	}
	uint32_t written = 0u;
	uint32_t done = 0u;
	while (done < frames) {
		int16_t tmp[256];
		uint32_t n = frames - done;
		if (n > 256u) {
			n = 256u;
		}
		for (uint32_t i = 0u; i < n; i++) {
			int32_t l = (int32_t)stereo[(size_t)(done + i) * 2u];
			int32_t r = (int32_t)stereo[(size_t)(done + i) * 2u + 1u];
			int32_t m;
			if (mono_mirror) {
				if (l == r) {
					m = l;
				} else if (r == 0) {
					m = l;
				} else if (l == 0) {
					m = r;
				} else {
					m = (l + r) >> 1;
				}
			} else {
				m = (l + r) >> 1;
			}
			tmp[i] = (int16_t)m;
		}
		uint32_t w = rw_callrec_ring_write_mono(
		    shm->rx_pcm, &shm->rx_head, &shm->rx_tail, &shm->rx_drops, tmp, n);
		written += w;
		done += n;
		if (w < n) {
			/* Remaining frames are dropped by counting once. */
			if (done < frames) {
				uint64_t prev = __atomic_load_n(&shm->rx_drops, __ATOMIC_RELAXED);
				__atomic_store_n(&shm->rx_drops, prev + (frames - done), __ATOMIC_RELAXED);
			}
			break;
		}
	}
	return written;
}

/*
 * RT-safe TX (uplink) tap: accepts Codec interleaved int16 PCM with arbitrary
 * channel stride (`stride_ch`: 1 for mono default, 4 for 4-mic AID8021 opt-in
 * [s,s,s,s] or dual-mic stereo [L,R,L,R]) and optional decimation factor
 * (1=48kHz, 2=24kHz, 3=16kHz). Upsamples back to 48 kHz by sample repetition
 * so rx_pcm and tx_pcm share one timebase.
 */
static inline uint32_t
rw_callrec_tap_tx_codec(struct rw_callrec_shm *shm, const int16_t *codec,
    uint32_t frames, uint32_t stride_ch, uint32_t hw_ch, uint32_t decim)
{
	if (__builtin_expect(shm == NULL, 0) ||
	    __builtin_expect(__atomic_load_n(&shm->armed, __ATOMIC_ACQUIRE) == 0u, 1) ||
	    codec == NULL || frames == 0u || stride_ch == 0u) {
		return 0u;
	}
	if (decim != 2u && decim != 3u) {
		decim = 1u;
	}
	uint32_t written = 0u;
	uint32_t done = 0u;
	while (done < frames) {
		int16_t tmp[288]; /* divisible by 1, 2, 3 */
		uint32_t max_in = 288u / decim;
		uint32_t n = frames - done;
		if (n > max_in) {
			n = max_in;
		}
		uint32_t out_n = 0u;
		for (uint32_t i = 0u; i < n; i++) {
			const int16_t *f = codec + (size_t)(done + i) * stride_ch;
			int16_t s = (hw_ch == 2u && stride_ch >= 2u) ? (int16_t)(((int32_t)f[0] + (int32_t)f[1]) >> 1) : f[0];
			for (uint32_t k = 0u; k < decim; k++) {
				tmp[out_n++] = s;
			}
		}
		uint32_t w = rw_callrec_ring_write_mono(
		    shm->tx_pcm, &shm->tx_head, &shm->tx_tail, &shm->tx_drops, tmp, out_n);
		written += w;
		done += n;
		if (w < out_n) {
			if (done < frames) {
				uint64_t prev = __atomic_load_n(&shm->tx_drops, __ATOMIC_RELAXED);
				__atomic_store_n(&shm->tx_drops, prev + (uint64_t)(frames - done) * decim, __ATOMIC_RELAXED);
			}
			break;
		}
	}
	return written;
}

static inline uint32_t
rw_callrec_tap_tx_codec4(struct rw_callrec_shm *shm, const int16_t *codec4,
    uint32_t frames, uint32_t hw_ch, uint32_t decim)
{
	return rw_callrec_tap_tx_codec(shm, codec4, frames, 4u, hw_ch, decim);
}

static inline uint32_t
rw_callrec_read_rx(struct rw_callrec_shm *shm, int16_t *out, uint32_t max_frames)
{
	if (shm == NULL || out == NULL || max_frames == 0u) {
		return 0u;
	}
	return rw_callrec_ring_read_mono(shm->rx_pcm, &shm->rx_head, &shm->rx_tail, out, max_frames);
}

static inline uint32_t
rw_callrec_read_tx(struct rw_callrec_shm *shm, int16_t *out, uint32_t max_frames)
{
	if (shm == NULL || out == NULL || max_frames == 0u) {
		return 0u;
	}
	return rw_callrec_ring_read_mono(shm->tx_pcm, &shm->tx_head, &shm->tx_tail, out, max_frames);
}

static inline uint64_t
rw_callrec_rx_avail(const struct rw_callrec_shm *shm)
{
	return shm ? rw_callrec_ring_available(&shm->rx_head, &shm->rx_tail) : 0u;
}

static inline uint64_t
rw_callrec_tx_avail(const struct rw_callrec_shm *shm)
{
	return shm ? rw_callrec_ring_available(&shm->tx_head, &shm->tx_tail) : 0u;
}

static inline void
rw_callrec_shm_update_state(struct rw_callrec_shm *shm,
    uint32_t rx_running, uint32_t tx_running, uint32_t tx_decim,
    uint32_t active_route, uint32_t active_voice_mode,
    uint32_t siri_suspended, uint32_t rx_ref_active)
{
	if (shm == NULL || !rw_callrec_shm_valid(shm)) {
		return;
	}
	__atomic_store_n(&shm->rx_running, rx_running, __ATOMIC_RELEASE);
	__atomic_store_n(&shm->tx_running, tx_running, __ATOMIC_RELEASE);
	__atomic_store_n(&shm->tx_decim, tx_decim, __ATOMIC_RELEASE);
	__atomic_store_n(&shm->active_route, active_route, __ATOMIC_RELEASE);
	__atomic_store_n(&shm->active_voice_mode, active_voice_mode, __ATOMIC_RELEASE);
	__atomic_store_n(&shm->siri_suspended, siri_suspended, __ATOMIC_RELEASE);
	__atomic_store_n(&shm->rx_ref_active, rx_ref_active, __ATOMIC_RELEASE);
	__atomic_fetch_add(&shm->plugin_heartbeat, 1u, __ATOMIC_RELEASE);
}

#ifdef __cplusplus
}
#endif

#endif /* RW_CALLREC_RING_H */
