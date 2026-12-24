/* SPDX-License-Identifier: MIT */
/*
 * redwood_usb_mux.h -- XNU /dev/redwood-mux character device, runtime USB mode
 * sysctls (hw.nx789j_usb_mode, hw.nx789j_usb_apple_serial, hw.nx789j_usb_mux_stats),
 * and lockdownd IOKit notification bridge for Apple USB Mode (0x05AC:0x12A8).
 *
 * Design:
 *   - Shared UAPI ioctl ABI (included by both kernel redwood_usb_data.c and
 *     userspace userland/redwood_usbmuxd.c via RWMUX_USERSPACE=1).
 *   - Strictly 0 Hz idle wakeups: rwmux_read() blocks indefinitely on rwmux_wait_chan.
 *   - Two-phase mode switch (rwmux_switch_mode_locked): quiesces DWC3, sleeps 100 ms
 *     with interrupts enabled (THREAD_UNINT), re-initializes selected personality.
 *   - Zero floating-point arithmetic (FP_ARITH=0).
 */
#ifndef _REDWOOD_USB_MUX_H_
#define _REDWOOD_USB_MUX_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(RWMUX_USERSPACE)
#include <sys/ioctl.h>
#elif !defined(RWMUX_HOST_TEST)
#include <sys/ioccom.h>
#endif

#define RWMUX_MODE_DEBUG 0u
#define RWMUX_MODE_APPLE 1u

struct rwmux_status {
	uint32_t mode;
	uint32_t apple_mode;
	uint32_t enabled;
	uint32_t active;
	uint32_t max_packet;
	uint32_t generation;
	uint32_t rx_pending;
	uint32_t tx_free;
	uint32_t tx_pending;
	uint32_t tx_idle;
	uint32_t host_notified;
};

struct rwmux_tx_sync_req {
	uint32_t send_zlp;
	uint32_t timeout_ms;
};

struct rwmux_serial_req {
	char serial[48];
};

#if defined(RWMUX_USERSPACE) || !defined(RWMUX_HOST_TEST)
#define RWMUX_IOC_STATUS      _IOR('X', 1, struct rwmux_status)
#define RWMUX_IOC_FLUSH       _IO('X', 2)
#define RWMUX_IOC_TX_SYNC     _IOW('X', 3, struct rwmux_tx_sync_req)
#define RWMUX_IOC_SET_SERIAL  _IOW('X', 4, struct rwmux_serial_req)
#define RWMUX_IOC_SET_MODE    _IOW('X', 5, uint32_t)
#define RWMUX_IOC_NOTIFY_HOST _IOW('X', 6, uint32_t)
#endif

#define RWMUX_BOUNCE_BYTES          65536u
#define RWMUX_WRITE_BACKPRESSURE_MS 10u
#define RWMUX_TX_SYNC_DEFAULT_MS    2000u
#define RWMUX_TX_SYNC_MAX_MS        10000u
#define RWMUX_MODE_SETTLE_MS        100u

/* ---- Pure Wave-5 /dev/redwood-mux wait & telemetry helpers (host-testable, FP_ARITH=0) ---- */
static inline bool
rwmux_read_should_skip_wait(uint32_t seq_now, uint32_t seq_before, size_t rx_pending,
                            int open_count, uint32_t gen_now, uint32_t gen_seen)
{
	return (seq_now != seq_before) || (rx_pending > 0u) || (open_count == 0) ||
	       (gen_now != gen_seen);
}

static inline bool
rwmux_write_should_skip_wait(uint32_t seq_now, uint32_t seq_before, size_t tx_free,
                             int active, int open_count, uint32_t gen_now, uint32_t gen_seen)
{
	return (seq_now != seq_before) || (tx_free > 0u) || (active == 0) || (open_count == 0) ||
	       (gen_now != gen_seen);
}

static inline bool
rwmux_tx_sync_should_skip_wait(uint32_t seq_now, uint32_t seq_before, int tx_idle,
                               int active, int open_count, uint32_t gen_now, uint32_t gen_seen)
{
	return (seq_now != seq_before) || (tx_idle != 0) || (active == 0) || (open_count == 0) ||
	       (gen_now != gen_seen);
}

static inline uint32_t
rwmux_clamp_sync_timeout_ms(uint32_t req_ms)
{
	if (req_ms == 0u) {
		return RWMUX_TX_SYNC_DEFAULT_MS;
	}
	if (req_ms > RWMUX_TX_SYNC_MAX_MS) {
		return RWMUX_TX_SYNC_MAX_MS;
	}
	return req_ms;
}

static inline int
rwmux_peer_pid_matches_owner(int pid, uint32_t usb_mode, int open_count, int owner_pid)
{
	if (pid <= 0 || usb_mode != RWMUX_MODE_APPLE || open_count <= 0 || owner_pid <= 0) {
		return 0;
	}
	return (pid == owner_pid) ? 1 : 0;
}
/* ---- End pure Wave-5 /dev/redwood-mux wait helpers ---- */

#if !defined(RWMUX_HOST_TEST) && !defined(RWMUX_USERSPACE)

#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/sched_prim.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <miscfs/devfs/devfs.h>
#include <pexpert/qcom_usb_debug.h>
#include <sys/conf.h>
#include <sys/errno.h>
#include <sys/fcntl.h>
#include <sys/kauth.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <sys/systm.h>
#include <sys/uio.h>
#include <sys/vnode.h>

extern void RedwoodUSBMuxStart(void);
extern void RedwoodUSBMuxNotifyHost(bool connected);
extern int RedwoodUSBMuxIsHostNotified(void);

/*
 * Static lock declarations MUST occupy line numbers distinct from
 * redwood_usb_data.c (36..39), redwood_usb_mtp.h (127..130), and
 * redwood_usb_ncm.h (472..473) because XNU LCK_*_DECLARE expands STARTUP
 * identifiers keyed by __LINE__ within the same translation unit.
 * Acyclic lock order:
 *   1. rwmux_mode_lock (mode switches, serial changes, IOKit notify)
 *   2. rwmux_lock      (open/close state + callback registration)
 *   3. rwmux_rx_lock   (/dev/redwood-mux reads + RX ring flush)
 *   4. rwmux_tx_lock   (/dev/redwood-mux writes + TX sync/ZLP)
 */
static LCK_GRP_DECLARE(rwmux_lck_grp, "redwood-mux");
static LCK_MTX_DECLARE(rwmux_lock, &rwmux_lck_grp);
static LCK_MTX_DECLARE(rwmux_rx_lock, &rwmux_lck_grp);
static LCK_MTX_DECLARE(rwmux_tx_lock, &rwmux_lck_grp);
static LCK_MTX_DECLARE(rwmux_mode_lock, &rwmux_lck_grp);

static volatile int rwmux_open_count;
static volatile int rwmux_owner_pid;
static uint8_t rwmux_rx_bounce[RWMUX_BOUNCE_BYTES];
static uint8_t rwmux_tx_bounce[RWMUX_BOUNCE_BYTES];
static int rwmux_wait_chan;
static int rwmux_mode_settle_chan;
static volatile uint32_t rwmux_io_seq;
static volatile uint32_t rwmux_seen_gen;
static char rwmux_serial_shadow[48] = "000087500000789A00000001";

int redwood_usb_mux_is_owner_pid(int pid);

int
redwood_usb_mux_is_owner_pid(int pid)
{
	int open_cnt = __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE);
	int owner_pid = __atomic_load_n(&rwmux_owner_pid, __ATOMIC_ACQUIRE);
	return rwmux_peer_pid_matches_owner(pid, qcom_usb_get_mode(), open_cnt, owner_pid);
}

static bool
rwmux_mode_write_caller_allowed(void)
{
	char pname[32] = "";

	if (suser(kauth_cred_get(), NULL) == 0) {
		return true;
	}
	proc_selfname(pname, sizeof(pname));
	return strcmp(pname, "SpringBoard") == 0;
}

static void
rwmux_on_io_wakeup(void)
{
	__atomic_add_fetch(&rwmux_io_seq, 1u, __ATOMIC_RELEASE);
	thread_wakeup((event_t)&rwmux_wait_chan);
}

static int
rwmux_switch_mode_locked(uint32_t mode)
{
	uint64_t settle_dl;
	int fin;

	if (mode > RWMUX_MODE_APPLE) {
		return EINVAL;
	}
	lck_mtx_lock(&rwmux_mode_lock);
	RedwoodUSBMuxStart();
	if (qcom_usb_get_mode() == mode) {
		lck_mtx_unlock(&rwmux_mode_lock);
		return 0;
	}
	RedwoodUSBMuxNotifyHost(false);
	if (!qcom_usb_mode_switch_begin()) {
		lck_mtx_unlock(&rwmux_mode_lock);
		return EBUSY;
	}
	clock_interval_to_deadline(RWMUX_MODE_SETTLE_MS, NSEC_PER_MSEC, &settle_dl);
	if (assert_wait_deadline((event_t)&rwmux_mode_settle_chan, THREAD_UNINT, settle_dl) == THREAD_WAITING) {
		(void)thread_block(THREAD_CONTINUE_NULL);
	}
	fin = qcom_usb_mode_switch_finish(mode);
	lck_mtx_unlock(&rwmux_mode_lock);
	rwmux_on_io_wakeup();
	return (fin == 1) ? 0 : EIO;
}

static int
rwmux_set_apple_ncm_locked(uint32_t enable)
{
	uint64_t settle_dl;
	int fin;

	if (enable > 1u) {
		return EINVAL;
	}
	lck_mtx_lock(&rwmux_mode_lock);
	if (qcom_usb_get_apple_ncm() == enable) {
		lck_mtx_unlock(&rwmux_mode_lock);
		return 0;
	}
	qcom_usb_set_apple_ncm(enable);
	if (qcom_usb_get_mode() != RWMUX_MODE_APPLE) {
		lck_mtx_unlock(&rwmux_mode_lock);
		return 0;
	}
	RedwoodUSBMuxNotifyHost(false);
	if (!qcom_usb_mode_switch_begin()) {
		lck_mtx_unlock(&rwmux_mode_lock);
		return 0;
	}
	clock_interval_to_deadline(RWMUX_MODE_SETTLE_MS, NSEC_PER_MSEC, &settle_dl);
	if (assert_wait_deadline((event_t)&rwmux_mode_settle_chan, THREAD_UNINT, settle_dl) == THREAD_WAITING) {
		(void)thread_block(THREAD_CONTINUE_NULL);
	}
	fin = qcom_usb_mode_switch_finish(RWMUX_MODE_APPLE);
	lck_mtx_unlock(&rwmux_mode_lock);
	rwmux_on_io_wakeup();
	return (fin == 1) ? 0 : EIO;
}

static int
rwmux_set_serial_locked(const char *serial)
{
	size_t i = 0;

	if (serial == NULL) {
		return EINVAL;
	}
	while (i < 44u && serial[i] != '\0') {
		unsigned char c = (unsigned char)serial[i];
		if (c < 32u || c > 126u) {
			return EINVAL;
		}
		i++;
	}
	if (i == 0u || serial[i] != '\0') {
		return EINVAL;
	}
	lck_mtx_lock(&rwmux_mode_lock);
	int rc = qcom_usb_set_apple_serial(serial);
	if (rc == 0) {
		strlcpy(rwmux_serial_shadow, serial, sizeof(rwmux_serial_shadow));
	}
	lck_mtx_unlock(&rwmux_mode_lock);
	return (rc == 0) ? 0 : EBUSY;
}

static int
rwmux_open(__unused dev_t dev, int flags, __unused int devtype, struct proc *p)
{
	int opid;

	if ((flags & O_EVTONLY) != 0) {
		return EPERM;
	}

	lck_mtx_lock(&rwmux_mode_lock);
	RedwoodUSBMuxStart();
	lck_mtx_unlock(&rwmux_mode_lock);

	lck_mtx_lock(&rwmux_lock);
	if (rwmux_open_count > 0) {
		lck_mtx_unlock(&rwmux_lock);
		return EBUSY;
	}
	opid = (p != NULL) ? proc_pid(p) : proc_selfpid();
	__atomic_store_n(&rwmux_seen_gen, qcom_usb_mux_generation(), __ATOMIC_RELEASE);
	__atomic_store_n(&rwmux_owner_pid, opid, __ATOMIC_RELEASE);
	__atomic_store_n(&rwmux_open_count, 1, __ATOMIC_RELEASE);
	qcom_usb_mux_set_callbacks(rwmux_on_io_wakeup, qcom_usb_wake_worker);
	lck_mtx_unlock(&rwmux_lock);
	qcom_usb_wake_worker();
	return 0;
}

static int
rwmux_close(__unused dev_t dev, __unused int flags, __unused int devtype, __unused struct proc *p)
{
	lck_mtx_lock(&rwmux_lock);
	__atomic_store_n(&rwmux_open_count, 0, __ATOMIC_RELEASE);
	__atomic_store_n(&rwmux_owner_pid, 0, __ATOMIC_RELEASE);
	qcom_usb_mux_set_callbacks(NULL, qcom_usb_wake_worker);
	lck_mtx_unlock(&rwmux_lock);

	lck_mtx_lock(&rwmux_mode_lock);
	RedwoodUSBMuxNotifyHost(false);
	lck_mtx_unlock(&rwmux_mode_lock);

	lck_mtx_lock(&rwmux_rx_lock);
	qcom_usb_mux_flush();
	lck_mtx_unlock(&rwmux_rx_lock);
	rwmux_on_io_wakeup();
	return 0;
}

static int
rwmux_read(__unused dev_t dev, struct uio *uio, int ioflag)
{
	int error = 0;
	size_t moved = 0;

	lck_mtx_lock(&rwmux_rx_lock);
	while (uio_resid(uio) > 0) {
		uint32_t seq_before = __atomic_load_n(&rwmux_io_seq, __ATOMIC_ACQUIRE);
		uint32_t gen_now = qcom_usb_mux_generation();
		uint32_t gen_seen = __atomic_load_n(&rwmux_seen_gen, __ATOMIC_ACQUIRE);

		if (gen_now != gen_seen) {
			__atomic_store_n(&rwmux_seen_gen, gen_now, __ATOMIC_RELEASE);
			if (moved == 0) {
				error = ECONNRESET;
			}
			break;
		}

		size_t want = (size_t)uio_resid(uio);
		if (want > sizeof(rwmux_rx_bounce)) {
			want = sizeof(rwmux_rx_bounce);
		}
		size_t got = qcom_usb_mux_read(rwmux_rx_bounce, want);
		if (got > 0) {
			error = uiomove((caddr_t)rwmux_rx_bounce, (int)got, uio);
			if (error) {
				break;
			}
			moved += got;
			if (qcom_usb_mux_rx_pending() == 0) {
				break;
			}
			continue;
		}
		if (moved > 0 || __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE) == 0) {
			break;
		}
		if (ioflag & IO_NDELAY) {
			error = EAGAIN;
			break;
		}
		/* Strictly event-driven wait: 0 Hz idle wakeups when unplugged or in Debug mode. */
		wait_result_t wr = assert_wait((event_t)&rwmux_wait_chan, THREAD_ABORTSAFE);
		if (wr == THREAD_WAITING) {
			if (rwmux_read_should_skip_wait(
			    __atomic_load_n(&rwmux_io_seq, __ATOMIC_ACQUIRE),
			    seq_before, qcom_usb_mux_rx_pending(),
			    __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE),
			    qcom_usb_mux_generation(), gen_seen)) {
				clear_wait(current_thread(), THREAD_AWAKENED);
				continue;
			}
			lck_mtx_unlock(&rwmux_rx_lock);
			wr = thread_block(THREAD_CONTINUE_NULL);
			lck_mtx_lock(&rwmux_rx_lock);
		}
		if (wr == THREAD_INTERRUPTED) {
			error = EINTR;
			break;
		}
	}
	lck_mtx_unlock(&rwmux_rx_lock);
	return moved > 0 ? 0 : error;
}

static int
rwmux_write_wait_room(uint32_t seq_before, uint32_t gen_seen)
{
	uint64_t deadline;
	wait_result_t wr;

	clock_interval_to_deadline(RWMUX_WRITE_BACKPRESSURE_MS, NSEC_PER_MSEC, &deadline);
	wr = assert_wait_deadline((event_t)&rwmux_wait_chan, THREAD_ABORTSAFE, deadline);
	if (wr == THREAD_WAITING) {
		if (rwmux_write_should_skip_wait(
		    __atomic_load_n(&rwmux_io_seq, __ATOMIC_ACQUIRE),
		    seq_before, qcom_usb_mux_tx_free(), qcom_usb_mux_active(),
		    __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE),
		    qcom_usb_mux_generation(), gen_seen)) {
			clear_wait(current_thread(), THREAD_AWAKENED);
			return 0;
		}
		lck_mtx_unlock(&rwmux_tx_lock);
		wr = thread_block(THREAD_CONTINUE_NULL);
		lck_mtx_lock(&rwmux_tx_lock);
	}
	return (wr == THREAD_INTERRUPTED) ? EINTR : 0;
}

static int
rwmux_write(__unused dev_t dev, struct uio *uio, int ioflag)
{
	int error = 0;
	size_t moved = 0;

	lck_mtx_lock(&rwmux_tx_lock);
	while (uio_resid(uio) > 0) {
		uint32_t gen_now = qcom_usb_mux_generation();
		uint32_t gen_seen = __atomic_load_n(&rwmux_seen_gen, __ATOMIC_ACQUIRE);

		if (__atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE) == 0 ||
		    !qcom_usb_mux_active()) {
			error = EPIPE;
			break;
		}
		if (gen_now != gen_seen) {
			error = ECONNRESET;
			break;
		}

		uint32_t seq_before = __atomic_load_n(&rwmux_io_seq, __ATOMIC_ACQUIRE);
		size_t room = qcom_usb_mux_tx_free();
		if (room == 0) {
			qcom_usb_wake_worker();
			if (ioflag & IO_NDELAY) {
				error = moved > 0 ? 0 : EAGAIN;
				break;
			}
			error = rwmux_write_wait_room(seq_before, gen_seen);
			if (error) {
				break;
			}
			continue;
		}
		size_t want = (size_t)uio_resid(uio);
		if (want > room) {
			want = room;
		}
		if (want > sizeof(rwmux_tx_bounce)) {
			want = sizeof(rwmux_tx_bounce);
		}
		error = uiomove((caddr_t)rwmux_tx_bounce, (int)want, uio);
		if (error) {
			break;
		}
		size_t off = 0;
		while (off < want) {
			uint32_t wseq = __atomic_load_n(&rwmux_io_seq, __ATOMIC_ACQUIRE);
			size_t put = qcom_usb_mux_write(rwmux_tx_bounce + off, want - off);
			if (put > 0) {
				off += put;
				moved += put;
			} else {
				qcom_usb_wake_worker();
				error = rwmux_write_wait_room(wseq, gen_seen);
				if (error) {
					break;
				}
				if (!qcom_usb_mux_active() ||
				    __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE) == 0) {
					error = EPIPE;
					break;
				}
				if (qcom_usb_mux_generation() != gen_seen) {
					error = ECONNRESET;
					break;
				}
			}
		}
		if (error) {
			break;
		}
	}
	lck_mtx_unlock(&rwmux_tx_lock);
	return moved > 0 && error == 0 ? 0 : error;
}

static int
rwmux_tx_sync_locked(uint32_t send_zlp, uint32_t timeout_ms)
{
	uint32_t clamped_ms = rwmux_clamp_sync_timeout_ms(timeout_ms);
	uint32_t gen_seen = __atomic_load_n(&rwmux_seen_gen, __ATOMIC_ACQUIRE);
	uint64_t end_deadline;

	if (!qcom_usb_mux_active() || __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE) == 0) {
		return EPIPE;
	}
	if (send_zlp) {
		qcom_usb_mux_request_zlp();
	} else {
		qcom_usb_wake_worker();
	}

	clock_interval_to_deadline(clamped_ms, NSEC_PER_MSEC, &end_deadline);
	for (;;) {
		uint32_t seq_before = __atomic_load_n(&rwmux_io_seq, __ATOMIC_ACQUIRE);
		if (qcom_usb_mux_generation() != gen_seen) {
			return ECONNRESET;
		}
		if (!qcom_usb_mux_active() || __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE) == 0) {
			return EPIPE;
		}
		if (qcom_usb_mux_tx_idle()) {
			return 0;
		}
		qcom_usb_wake_worker();
		wait_result_t wr = assert_wait_deadline((event_t)&rwmux_wait_chan,
		                                        THREAD_ABORTSAFE, end_deadline);
		if (wr == THREAD_WAITING) {
			if (rwmux_tx_sync_should_skip_wait(
			    __atomic_load_n(&rwmux_io_seq, __ATOMIC_ACQUIRE),
			    seq_before, qcom_usb_mux_tx_idle(), qcom_usb_mux_active(),
			    __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE),
			    qcom_usb_mux_generation(), gen_seen)) {
				clear_wait(current_thread(), THREAD_AWAKENED);
				continue;
			}
			lck_mtx_unlock(&rwmux_tx_lock);
			wr = thread_block(THREAD_CONTINUE_NULL);
			lck_mtx_lock(&rwmux_tx_lock);
		}
		if (wr == THREAD_INTERRUPTED) {
			return EINTR;
		}
		if (wr == THREAD_TIMED_OUT) {
			return qcom_usb_mux_tx_idle() ? 0 : ETIMEDOUT;
		}
	}
}

static int
rwmux_ioctl(__unused dev_t dev, u_long cmd, caddr_t data, __unused int fflag, __unused struct proc *p)
{
	switch (cmd) {
	case RWMUX_IOC_STATUS: {
		struct rwmux_status *st = (struct rwmux_status *)(void *)data;
		st->mode = qcom_usb_get_mode();
		st->apple_mode = (st->mode == RWMUX_MODE_APPLE) ? 1u : 0u;
		st->enabled = (uint32_t)qcom_usb_mux_enabled();
		st->active = (uint32_t)qcom_usb_mux_active();
		st->max_packet = qcom_usb_mux_max_packet();
		st->generation = qcom_usb_mux_generation();
		st->rx_pending = (uint32_t)qcom_usb_mux_rx_pending();
		st->tx_free = (uint32_t)qcom_usb_mux_tx_free();
		st->tx_pending = (uint32_t)qcom_usb_mux_tx_pending();
		st->tx_idle = (uint32_t)qcom_usb_mux_tx_idle();
		st->host_notified = (uint32_t)RedwoodUSBMuxIsHostNotified();
		return 0;
	}
	case RWMUX_IOC_FLUSH:
		lck_mtx_lock(&rwmux_rx_lock);
		qcom_usb_mux_flush();
		__atomic_store_n(&rwmux_seen_gen, qcom_usb_mux_generation(), __ATOMIC_RELEASE);
		lck_mtx_unlock(&rwmux_rx_lock);
		return 0;
	case RWMUX_IOC_TX_SYNC: {
		const struct rwmux_tx_sync_req *req = (const struct rwmux_tx_sync_req *)(const void *)data;
		int err;
		lck_mtx_lock(&rwmux_tx_lock);
		err = rwmux_tx_sync_locked(req->send_zlp, req->timeout_ms);
		lck_mtx_unlock(&rwmux_tx_lock);
		return err;
	}
	case RWMUX_IOC_SET_SERIAL: {
		const struct rwmux_serial_req *req = (const struct rwmux_serial_req *)(const void *)data;
		char buf[48];
		memcpy(buf, req->serial, sizeof(buf));
		buf[sizeof(buf) - 1u] = '\0';
		return rwmux_set_serial_locked(buf);
	}
	case RWMUX_IOC_SET_MODE: {
		const uint32_t *req_mode = (const uint32_t *)(const void *)data;
		return rwmux_switch_mode_locked(*req_mode);
	}
	case RWMUX_IOC_NOTIFY_HOST: {
		const uint32_t *req_conn = (const uint32_t *)(const void *)data;
		lck_mtx_lock(&rwmux_mode_lock);
		RedwoodUSBMuxNotifyHost(*req_conn != 0u);
		lck_mtx_unlock(&rwmux_mode_lock);
		return 0;
	}
	default:
		return ENOTTY;
	}
}

static const struct cdevsw rwmux_cdevsw = {
	.d_open = rwmux_open,
	.d_close = rwmux_close,
	.d_read = rwmux_read,
	.d_write = rwmux_write,
	.d_ioctl = rwmux_ioctl,
	.d_stop = eno_stop,
	.d_reset = eno_reset,
	.d_select = eno_select,
	.d_mmap = eno_mmap,
	.d_strategy = eno_strat,
	.d_type = 0
};

static int
sysctl_nx789j_usb_mode(__unused struct sysctl_oid *oidp, __unused void *arg1,
                       __unused int arg2, struct sysctl_req *req)
{
	int val = (int)qcom_usb_get_mode();
	int err = sysctl_handle_int(oidp, &val, 0, req);
	if (err != 0 || req->newptr == USER_ADDR_NULL) {
		return err;
	}
	if (!rwmux_mode_write_caller_allowed()) {
		return EPERM;
	}
	if (val < 0 || val > 1) {
		return EINVAL;
	}
	return rwmux_switch_mode_locked((uint32_t)val);
}

SYSCTL_PROC(_hw, OID_AUTO, nx789j_usb_mode, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_usb_mode, "I",
    "NX789J USB-C device personality (0=debug COM6/COM7/NCM/MTP, 1=Apple USBMux 05AC:12A8)");

static int
sysctl_nx789j_usb_apple_ncm(__unused struct sysctl_oid *oidp, __unused void *arg1,
                            __unused int arg2, struct sysctl_req *req)
{
	int val = (int)qcom_usb_get_apple_ncm();
	int err = sysctl_handle_int(oidp, &val, 0, req);
	if (err != 0 || req->newptr == USER_ADDR_NULL) {
		return err;
	}
	if (!rwmux_mode_write_caller_allowed()) {
		return EPERM;
	}
	if (val < 0 || val > 1) {
		return EINVAL;
	}
	return rwmux_set_apple_ncm_locked((uint32_t)val);
}

SYSCTL_PROC(_hw, OID_AUTO, nx789j_usb_apple_ncm, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_usb_apple_ncm, "I",
    "NX789J Apple USB Mode opt-in CDC-NCM Ethernet composite (0=off/Wave-7, 1=PTP+USBMux+NCM)");

static int
sysctl_nx789j_usb_apple_serial(__unused struct sysctl_oid *oidp, __unused void *arg1,
                               __unused int arg2, struct sysctl_req *req)
{
	char val[48];
	int err;

	lck_mtx_lock(&rwmux_mode_lock);
	strlcpy(val, rwmux_serial_shadow, sizeof(val));
	lck_mtx_unlock(&rwmux_mode_lock);

	err = sysctl_handle_string(oidp, val, sizeof(val), req);
	if (err != 0 || req->newptr == USER_ADDR_NULL) {
		return err;
	}
	return rwmux_set_serial_locked(val);
}

SYSCTL_PROC(_hw, OID_AUTO, nx789j_usb_apple_serial, CTLTYPE_STRING | CTLFLAG_RW | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_usb_apple_serial, "A",
    "NX789J Apple USB Device iSerialNumber (UDID without hyphens)");

static int
sysctl_nx789j_usb_mux_stats(__unused struct sysctl_oid *oidp, __unused void *arg1,
                            __unused int arg2, struct sysctl_req *req)
{
	struct qcom_usb_mux_stats st;
	char buf[256];

	bzero(&st, sizeof(st));
	qcom_usb_mux_get_stats(&st);

	int open_cnt = __atomic_load_n(&rwmux_open_count, __ATOMIC_ACQUIRE);
	int owner_pid = __atomic_load_n(&rwmux_owner_pid, __ATOMIC_ACQUIRE);
	int host_notified = RedwoodUSBMuxIsHostNotified();
	int len = snprintf(buf, sizeof(buf),
	    "mode=%u apple=%u en=%u act=%u open=%d host=%d mps=%u gen=%u "
	    "rx_ring=%u tx_ring=%u rx_bytes=%llu tx_bytes=%llu resets=%llu drops=%llu owner=%d",
	    st.mode, st.apple_mode, st.enabled, st.active, open_cnt, host_notified,
	    st.max_packet, st.generation, st.rx_ring_used, st.tx_ring_used,
	    (unsigned long long)st.rx_bytes, (unsigned long long)st.tx_bytes,
	    (unsigned long long)st.resets, (unsigned long long)st.drops, owner_pid);
	if (len < 0) {
		return EINVAL;
	}
	if ((size_t)len >= sizeof(buf)) {
		len = (int)sizeof(buf) - 1;
	}
	return SYSCTL_OUT(req, buf, (size_t)len + 1u);
}

SYSCTL_PROC(_hw, OID_AUTO, nx789j_usb_mux_stats, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_usb_mux_stats, "A",
    "NX789J Apple USB USBMux telemetry (read-only)");

static inline void
redwood_usb_mux_init(void)
{
	int major = cdevsw_add(-1, &rwmux_cdevsw);
	if (major < 0 ||
	    devfs_make_node(makedev(major, 0), DEVFS_CHAR, UID_ROOT, GID_WHEEL, 0600, "redwood-mux") == NULL) {
		printf("redwood-mux: cannot create /dev/redwood-mux\n");
		return;
	}
	qcom_usb_mux_set_callbacks(NULL, qcom_usb_wake_worker);
	RedwoodUSBMuxStart();
	printf("redwood-mux: /dev/redwood-mux ready (Apple USB Device Mode + USBMux)\n");
}

#endif /* !RWMUX_HOST_TEST && !RWMUX_USERSPACE */
#endif /* _REDWOOD_USB_MUX_H_ */
