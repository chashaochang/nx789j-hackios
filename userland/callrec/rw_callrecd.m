/*
 * rw_callrecd.m -- Low-priority background auto call-recording daemon (Phase 1 pure userland)
 *
 * Links ONLY public Apple frameworks: Foundation, AudioToolbox, CallKit.
 * ZERO PrivateFrameworks. ZERO third-party app injection.
 * Compliance default: disabled (enabled=0 in /private/var/hakios/callrec.conf).
 *
 * Audio source: lock-free SPSC shared-memory ring buffer mapped at
 *   /private/var/tmp/rw_callrec_shm.bin
 * fed by RedwoodAudio.driver's RT-safe Speaker/Receiver (RX) and Codec (TX) taps.
 *
 * Output format: AAC-LC .m4a via ExtAudioFile in /private/var/mobile/Media/CallRecordings/
 *   - Stereo mode (default): L = TX (self), R = RX (remote)
 *   - Mono mode: (TX + RX) / 2
 */
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CallKit/CallKit.h>

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

#include "rw_callrec_ring.h"
#include "rw_callrec_core.h"

#define RW_POLL_INTERVAL_US        20000u    /* 20 ms tick (50 Hz) */
#define RW_IDLE_POLL_INTERVAL_US   200000u   /* 200 ms tick when enabled & bright idle (5 Hz) */
#define RW_DARK_IDLE_POLL_INTERVAL_US 1000000u /* 1 s tick when enabled & screen off (1 Hz) */
#define RW_DISABLED_POLL_INTERVAL_US  2000000u /* 2 s tick when disabled & idle (0.5 Hz) */
#define RW_CONF_CHECK_INTERVAL_MS  1000u    /* 1 Hz config mtime check */
#define RW_GC_INTERVAL_MS          600000u  /* 10 min retention GC when idle */
#define RW_DRAIN_CHUNK_FRAMES      4800u    /* 100 ms staging buffer @ 48 kHz */

static volatile sig_atomic_t g_should_exit = 0;
static volatile sig_atomic_t g_reload_conf = 0;

static void
handle_sigterm(int sig)
{
	(void)sig;
	g_should_exit = 1;
}

static void
handle_sighup(int sig)
{
	(void)sig;
	g_reload_conf = 1;
}

static uint64_t
now_monotonic_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000u);
}

static void
log_msg(const char *fmt, ...)
{
	char buf[512];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (n < 0) {
		return;
	}
	if (n >= (int)sizeof(buf)) {
		n = (int)sizeof(buf) - 1;
	}
	time_t t = time(NULL);
	struct tm tm_v;
	localtime_r(&t, &tm_v);
	fprintf(stderr, "%04d-%02d-%02d %02d:%02d:%02d [rw-callrecd] %.*s\n",
	    tm_v.tm_year + 1900, tm_v.tm_mon + 1, tm_v.tm_mday,
	    tm_v.tm_hour, tm_v.tm_min, tm_v.tm_sec, n, buf);
	fflush(stderr);
}

@interface RWCallMonitor : NSObject <CXCallObserverDelegate>
@property (nonatomic, strong) CXCallObserver *observer;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) BOOL hasConnectedCall;
@property (nonatomic, assign) BOOL hasAnyCall;
@property (nonatomic, assign) BOOL isOutgoing;
@end

@implementation RWCallMonitor {
	BOOL _connected;
	BOOL _any;
	BOOL _outgoing;
}

- (instancetype)init {
	self = [super init];
	if (self) {
		_queue = dispatch_queue_create("com.redwood.callrecd.callkit", DISPATCH_QUEUE_SERIAL);
		_observer = [[CXCallObserver alloc] init];
		[_observer setDelegate:self queue:_queue];
		[self refreshCallsLocked:_observer.calls];
	}
	return self;
}

- (void)refreshCallsLocked:(NSArray<CXCall *> *)calls {
	BOOL any = NO;
	BOOL connected = NO;
	BOOL outgoing = NO;
	for (CXCall *c in calls) {
		if (!c.hasEnded) {
			any = YES;
			if (c.hasConnected && !c.onHold) {
				connected = YES;
				outgoing = c.outgoing;
			} else if (c.hasConnected && !connected) {
				connected = YES;
				outgoing = c.outgoing;
			}
		}
	}
	@synchronized(self) {
		_any = any;
		_connected = connected;
		_outgoing = outgoing;
	}
}

- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
	(void)call;
	[self refreshCallsLocked:callObserver.calls];
}

- (void)snapshotConnected:(bool *)connectedOut outgoing:(bool *)outgoingOut {
	@synchronized(self) {
		if (connectedOut) *connectedOut = _connected ? true : false;
		if (outgoingOut) *outgoingOut = _outgoing ? true : false;
	}
}

@end

struct rw_encoder {
	ExtAudioFileRef file;
	int channels;
	char tmp_path[512];
	char final_path[512];
	uint64_t frames_written;
	bool require_rx_activity;
	uint64_t rx_frames_received;
	uint64_t rx_nonzero_frames;
	int16_t rx_stage[RW_DRAIN_CHUNK_FRAMES];
	int16_t tx_stage[RW_DRAIN_CHUNK_FRAMES];
	uint32_t rx_len;
	uint32_t tx_len;
	int16_t interleave[RW_DRAIN_CHUNK_FRAMES * 2u];
};

static bool
ensure_dir_exists(const char *dir_path)
{
	if (dir_path == NULL || dir_path[0] != '/') {
		return false;
	}
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *ns = [NSString stringWithUTF8String:dir_path];
	if (ns == nil) {
		return false;
	}
	NSError *err = nil;
	BOOL ok = [fm createDirectoryAtPath:ns
	    withIntermediateDirectories:YES
	                     attributes:nil
	                          error:&err];
	if (!ok) {
		log_msg("failed to create output dir %s: %s",
		    dir_path, err.localizedDescription.UTF8String ?: "unknown");
		return false;
	}
	(void)chmod(dir_path, 0775);
	(void)chown(dir_path, 501, 501);
	return true;
}

static bool
rw_encoder_open(struct rw_encoder *enc, const struct rw_callrec_config *cfg,
    const char *source, const char *label)
{
	memset(enc, 0, sizeof(*enc));
	enc->channels = cfg->stereo ? 2 : 1;

	const char *dir = cfg->output_dir[0] ? cfg->output_dir : RW_CALLREC_DEFAULT_DIR;
	if (!ensure_dir_exists(dir)) {
		return false;
	}

	time_t t = time(NULL);
	struct tm tm_v;
	localtime_r(&t, &tm_v);
	char base_tmp[160];
	char base_fin[160];
	if (rw_callrec_format_filename(base_tmp, sizeof(base_tmp), &tm_v, source, label, true) < 0 ||
	    rw_callrec_format_filename(base_fin, sizeof(base_fin), &tm_v, source, label, false) < 0) {
		return false;
	}
	int nt = snprintf(enc->tmp_path, sizeof(enc->tmp_path), "%s/%s", dir, base_tmp);
	int nf = snprintf(enc->final_path, sizeof(enc->final_path), "%s/%s", dir, base_fin);
	if (nt <= 0 || (size_t)nt >= sizeof(enc->tmp_path) ||
	    nf <= 0 || (size_t)nf >= sizeof(enc->final_path)) {
		return false;
	}

	NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:enc->tmp_path]];
	if (url == nil) {
		return false;
	}

	AudioStreamBasicDescription dst_fmt;
	memset(&dst_fmt, 0, sizeof(dst_fmt));
	dst_fmt.mSampleRate = (Float64)RW_CALLREC_SAMPLE_RATE;
	dst_fmt.mFormatID = kAudioFormatMPEG4AAC;
	dst_fmt.mChannelsPerFrame = (UInt32)enc->channels;

	ExtAudioFileRef f = NULL;
	OSStatus st = ExtAudioFileCreateWithURL((__bridge CFURLRef)url,
	    kAudioFileM4AType, &dst_fmt, NULL, kAudioFileFlags_EraseFile, &f);
	if (st != noErr || f == NULL) {
		log_msg("ExtAudioFileCreateWithURL failed: %d (%s)", (int)st, enc->tmp_path);
		return false;
	}

	AudioStreamBasicDescription cli_fmt;
	memset(&cli_fmt, 0, sizeof(cli_fmt));
	cli_fmt.mSampleRate = (Float64)RW_CALLREC_SAMPLE_RATE;
	cli_fmt.mFormatID = kAudioFormatLinearPCM;
	cli_fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
	cli_fmt.mBitsPerChannel = 16;
	cli_fmt.mChannelsPerFrame = (UInt32)enc->channels;
	cli_fmt.mFramesPerPacket = 1;
	cli_fmt.mBytesPerFrame = (UInt32)(2 * enc->channels);
	cli_fmt.mBytesPerPacket = cli_fmt.mBytesPerFrame;

	st = ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat,
	    sizeof(cli_fmt), &cli_fmt);
	if (st != noErr) {
		log_msg("ExtAudioFileSetProperty(ClientDataFormat) failed: %d", (int)st);
		ExtAudioFileDispose(f);
		unlink(enc->tmp_path);
		return false;
	}

	UInt32 bitrate = (enc->channels == 2) ? 96000u : 64000u;
	AudioConverterRef conv = NULL;
	UInt32 csz = sizeof(conv);
	if (ExtAudioFileGetProperty(f, kExtAudioFileProperty_AudioConverter, &csz, &conv) == noErr &&
	    conv != NULL) {
		(void)AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate,
		    sizeof(bitrate), &bitrate);
	}

	enc->file = f;
	log_msg("recording started: %s (%s, %dch)", base_fin, source, enc->channels);
	return true;
}

static void
rw_encoder_write_frames(struct rw_encoder *enc, uint32_t frames)
{
	if (enc->file == NULL || frames == 0u) {
		return;
	}
	if (enc->channels == 2) {
		for (uint32_t i = 0u; i < frames; i++) {
			int16_t tx = (i < enc->tx_len) ? enc->tx_stage[i] : 0;
			int16_t rx = (i < enc->rx_len) ? enc->rx_stage[i] : 0;
			/* L = TX (self), R = RX (remote) */
			enc->interleave[2u * i] = tx;
			enc->interleave[2u * i + 1u] = rx;
		}
	} else {
		for (uint32_t i = 0u; i < frames; i++) {
			int32_t tx = (i < enc->tx_len) ? (int32_t)enc->tx_stage[i] : 0;
			int32_t rx = (i < enc->rx_len) ? (int32_t)enc->rx_stage[i] : 0;
			int32_t mix = (tx + rx) >> 1;
			if (mix > 32767) mix = 32767;
			if (mix < -32768) mix = -32768;
			enc->interleave[i] = (int16_t)mix;
		}
	}

	AudioBufferList abl;
	abl.mNumberBuffers = 1;
	abl.mBuffers[0].mNumberChannels = (UInt32)enc->channels;
	abl.mBuffers[0].mDataByteSize = frames * (UInt32)(enc->channels * 2);
	abl.mBuffers[0].mData = enc->interleave;

	OSStatus st = ExtAudioFileWrite(enc->file, frames, &abl);
	if (st != noErr) {
		log_msg("ExtAudioFileWrite error: %d", (int)st);
	} else {
		enc->frames_written += frames;
	}

	uint32_t tx_used = (frames <= enc->tx_len) ? frames : enc->tx_len;
	uint32_t rx_used = (frames <= enc->rx_len) ? frames : enc->rx_len;
	if (tx_used < enc->tx_len) {
		memmove(enc->tx_stage, enc->tx_stage + tx_used,
		    (size_t)(enc->tx_len - tx_used) * sizeof(int16_t));
	}
	if (rx_used < enc->rx_len) {
		memmove(enc->rx_stage, enc->rx_stage + rx_used,
		    (size_t)(enc->rx_len - rx_used) * sizeof(int16_t));
	}
	enc->tx_len -= tx_used;
	enc->rx_len -= rx_used;
}

static void
rw_encoder_drain(struct rw_encoder *enc, struct rw_callrec_shm *shm, bool flush_all)
{
	if (enc->file == NULL || shm == NULL) {
		return;
	}
	for (;;) {
		if (enc->rx_len < RW_DRAIN_CHUNK_FRAMES) {
			uint32_t got = rw_callrec_read_rx(shm, enc->rx_stage + enc->rx_len,
			    RW_DRAIN_CHUNK_FRAMES - enc->rx_len);
			if (got > 0u) {
				const int16_t *p = enc->rx_stage + enc->rx_len;
				enc->rx_frames_received += got;
				for (uint32_t i = 0u; i < got; i++) {
					int32_t s = (int32_t)p[i];
					if (s > RW_CALLREC_RX_SILENCE_THRESH || s < -RW_CALLREC_RX_SILENCE_THRESH) {
						enc->rx_nonzero_frames++;
					}
				}
				enc->rx_len += got;
			}
		}
		if (enc->tx_len < RW_DRAIN_CHUNK_FRAMES) {
			uint32_t got = rw_callrec_read_tx(shm, enc->tx_stage + enc->tx_len,
			    RW_DRAIN_CHUNK_FRAMES - enc->tx_len);
			enc->tx_len += got;
		}

		uint32_t both = (enc->rx_len < enc->tx_len) ? enc->rx_len : enc->tx_len;
		if (both > 0u) {
			rw_encoder_write_frames(enc, both);
			continue;
		}
		uint32_t either = (enc->rx_len > enc->tx_len) ? enc->rx_len : enc->tx_len;
		if (either == 0u) {
			break;
		}
		if (flush_all || either >= RW_DRAIN_CHUNK_FRAMES) {
			rw_encoder_write_frames(enc, either);
			continue;
		}
		break;
	}
}

static void
rw_encoder_close(struct rw_encoder *enc, struct rw_callrec_shm *shm, bool keep)
{
	if (enc->file == NULL) {
		return;
	}
	if (shm != NULL) {
		rw_encoder_drain(enc, shm, true);
	}
	OSStatus st = ExtAudioFileDispose(enc->file);
	enc->file = NULL;
	double dur_s = (double)enc->frames_written / (double)RW_CALLREC_SAMPLE_RATE;

	bool no_rx_audio = false;
	if (keep && enc->require_rx_activity &&
	    !rw_callrec_voip_has_rx_activity(enc->rx_frames_received, enc->rx_nonzero_frames)) {
		keep = false;
		no_rx_audio = true;
	}

	if (keep && st == noErr && enc->frames_written > 0u) {
		if (rename(enc->tmp_path, enc->final_path) == 0) {
			(void)chmod(enc->final_path, 0664);
			(void)chown(enc->final_path, 501, 501);
			log_msg("recording saved: %s (%.1f s)", enc->final_path, dur_s);
		} else {
			log_msg("rename failed (%s -> %s): %s",
			    enc->tmp_path, enc->final_path, strerror(errno));
		}
	} else {
		unlink(enc->tmp_path);
		if (no_rx_audio) {
			log_msg("recording discarded (no remote RX audio: rx_frames=%llu rx_nz=%llu, %.1f s)",
			    (unsigned long long)enc->rx_frames_received,
			    (unsigned long long)enc->rx_nonzero_frames, dur_s);
		} else {
			log_msg("recording discarded (%.1f s, keep=%d, status=%d)",
			    dur_s, keep ? 1 : 0, (int)st);
		}
	}
}

static void
run_retention_gc(const struct rw_callrec_config *cfg)
{
	if (cfg == NULL || cfg->retention_days == 0u) {
		return;
	}
	const char *dir = cfg->output_dir[0] ? cfg->output_dir : RW_CALLREC_DEFAULT_DIR;
	DIR *dp = opendir(dir);
	if (dp == NULL) {
		return;
	}
	int64_t now_s = (int64_t)time(NULL);
	struct dirent *de;
	unsigned removed = 0u;
	while ((de = readdir(dp)) != NULL) {
		if (!rw_callrec_is_safe_basename(de->d_name)) {
			continue;
		}
		char full[512];
		int n = snprintf(full, sizeof(full), "%s/%s", dir, de->d_name);
		if (n <= 0 || (size_t)n >= sizeof(full)) {
			continue;
		}
		struct stat st;
		if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) {
			continue;
		}
		if (rw_callrec_gc_should_delete(de->d_name, (int64_t)st.st_mtime,
		    now_s, cfg->retention_days)) {
			if (unlink(full) == 0) {
				removed++;
			}
		}
	}
	closedir(dp);
	if (removed > 0u) {
		log_msg("retention GC removed %u expired recording(s) (>%u days)",
		    removed, cfg->retention_days);
	}
}

static struct rw_callrec_shm *
open_or_create_shm(void)
{
	int fd = open(RW_CALLREC_SHM_PATH, O_RDWR | O_CREAT, 0666);
	if (fd < 0) {
		log_msg("open(%s) failed: %s", RW_CALLREC_SHM_PATH, strerror(errno));
		return NULL;
	}
	(void)fchmod(fd, 0666);
	if (ftruncate(fd, (off_t)RW_CALLREC_SHM_SIZE) != 0) {
		log_msg("ftruncate(%s) failed: %s", RW_CALLREC_SHM_PATH, strerror(errno));
		close(fd);
		return NULL;
	}
	void *m = mmap(NULL, RW_CALLREC_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	close(fd);
	if (m == MAP_FAILED) {
		log_msg("mmap(%s) failed: %s", RW_CALLREC_SHM_PATH, strerror(errno));
		return NULL;
	}
	struct rw_callrec_shm *shm = (struct rw_callrec_shm *)m;
	if (!rw_callrec_shm_valid(shm)) {
		rw_callrec_shm_init(shm);
	} else {
		/* Ensure safe idle state on daemon restart */
		rw_callrec_shm_disarm(shm);
	}
	return shm;
}

static uint32_t
query_sysctl_voice_mode(void)
{
	int vm = 0;
	size_t sz = sizeof(vm);
	if (sysctlbyname("hw.nx789j_voice_mode", &vm, &sz, NULL, 0) == 0 && vm >= 0 && vm <= 2) {
		return (uint32_t)vm;
	}
	return RW_VOICE_NORMAL;
}

static enum rw_callrec_app
detect_active_voip_app(void)
{
	int mib[3] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL };
	size_t sz = 0;
	if (sysctl(mib, 3, NULL, &sz, NULL, 0) != 0 || sz == 0) {
		return RW_APP_NONE;
	}
	sz += sz / 8 + sizeof(struct kinfo_proc) * 8;
	struct kinfo_proc *procs = (struct kinfo_proc *)malloc(sz);
	if (procs == NULL) {
		return RW_APP_NONE;
	}
	enum rw_callrec_app best = RW_APP_NONE;
	uint32_t best_cpu = 0;
	if (sysctl(mib, 3, procs, &sz, NULL, 0) == 0) {
		size_t count = sz / sizeof(struct kinfo_proc);
		for (size_t i = 0; i < count; i++) {
			enum rw_callrec_app app = rw_callrec_match_proc_comm(procs[i].kp_proc.p_comm);
			if (app == RW_APP_NONE) {
				continue;
			}
			uint32_t cpu = (uint32_t)procs[i].kp_proc.p_pctcpu;
			if (best == RW_APP_NONE || cpu > best_cpu) {
				best = app;
				best_cpu = cpu;
			}
		}
	}
	free(procs);
	return best;
}

static bool
query_panel_dark(void)
{
	int val = 1;
	size_t len = sizeof(val);
	return (sysctlbyname("hw.nx789j_panel_power", &val, &len, NULL, 0) == 0 && val == 0);
}

static void
write_live_state_file(bool recording, bool manual, enum rw_callrec_app app,
    time_t started_epoch, uint64_t frames)
{
	char tmp[256];
	char buf[256];
	int n = snprintf(buf, sizeof(buf),
	    "recording=%d\nmanual=%d\napp=%s\nstarted_epoch=%lld\nframes=%llu\n",
	    recording ? 1 : 0,
	    manual ? 1 : 0,
	    rw_callrec_app_name(app),
	    (long long)started_epoch,
	    (unsigned long long)frames);
	if (n <= 0 || (size_t)n >= sizeof(buf)) {
		return;
	}
	snprintf(tmp, sizeof(tmp), "%s.tmp", RW_CALLREC_LIVE_STATE_PATH);
	int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) {
		return;
	}
	ssize_t w = write(fd, buf, (size_t)n);
	close(fd);
	if (w == n) {
		(void)rename(tmp, RW_CALLREC_LIVE_STATE_PATH);
	} else {
		unlink(tmp);
	}
}

int
main(int argc, const char *argv[])
{
	(void)argc;
	(void)argv;

	@autoreleasepool {
		/* Keep background daemon low-priority so audio/UI threads are never impacted. */
		(void)setpriority(PRIO_PROCESS, 0, 10);

		signal(SIGTERM, handle_sigterm);
		signal(SIGINT, handle_sigterm);
		signal(SIGHUP, handle_sighup);
		signal(SIGPIPE, SIG_IGN);

		struct rw_callrec_config cfg;
		rw_callrec_config_default(&cfg);
		time_t last_conf_mtime = 0;
		struct stat cst;
		if (rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH) &&
		    stat(RW_CALLREC_CONF_PATH, &cst) == 0) {
			last_conf_mtime = cst.st_mtime;
		}
		log_msg("starting (enabled=%d mode=%s min_s=%u ret_d=%u)",
		    cfg.enabled, cfg.stereo ? "stereo" : "mono",
		    cfg.min_duration_s, cfg.retention_days);

		struct rw_callrec_shm *shm = open_or_create_shm();
		if (shm == NULL) {
			return 1;
		}

		RWCallMonitor *monitor = [[RWCallMonitor alloc] init];
		struct rw_callrec_fsm fsm;
		rw_callrec_fsm_init(&fsm);
		struct rw_encoder enc;
		memset(&enc, 0, sizeof(enc));

		uint64_t last_conf_check_ms = now_monotonic_ms();
		uint64_t last_gc_ms = 0u;
		uint64_t last_live_write_ms = 0u;
		bool manual_active = false;
		enum rw_callrec_app manual_app = RW_APP_MANUAL;
		time_t rec_started_epoch = 0;
		__atomic_store_n(&shm->manual_req, 0u, __ATOMIC_RELEASE);
		__atomic_store_n(&shm->live_state, (uint32_t)RW_FSM_IDLE, __ATOMIC_RELEASE);
		write_live_state_file(false, false, RW_APP_NONE, 0, 0u);

		while (!g_should_exit) {
			@autoreleasepool {
				uint64_t now_ms = now_monotonic_ms();

				/* Hot-reload config on SIGHUP or mtime change (1 Hz). */
				if (g_reload_conf || (now_ms - last_conf_check_ms >= RW_CONF_CHECK_INTERVAL_MS)) {
					g_reload_conf = 0;
					last_conf_check_ms = now_ms;
					if (stat(RW_CALLREC_CONF_PATH, &cst) == 0) {
						if (cst.st_mtime != last_conf_mtime) {
							last_conf_mtime = cst.st_mtime;
							rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
							log_msg("config reloaded (enabled=%d mode=%s mask=0x%x)",
							    cfg.enabled, cfg.stereo ? "stereo" : "mono", cfg.app_mask);
						}
					}
				}

				/* Handle explicit manual recording requests (bypasses enabled=0 & min_duration_s). */
				uint32_t mreq = __atomic_load_n(&shm->manual_req, __ATOMIC_ACQUIRE);
				if (mreq == 1u && !manual_active && enc.file == NULL) {
					manual_app = RW_APP_MANUAL;
					if (rw_encoder_open(&enc, &cfg, "manual", "rec")) {
						enc.require_rx_activity = false;
						rw_callrec_shm_arm(shm);
						manual_active = true;
						rec_started_epoch = time(NULL);
						last_live_write_ms = now_ms;
						__atomic_store_n(&shm->live_state, (uint32_t)RW_FSM_RECORDING, __ATOMIC_RELEASE);
						write_live_state_file(true, true, manual_app, rec_started_epoch, 0u);
					} else {
						__atomic_store_n(&shm->manual_req, 0u, __ATOMIC_RELEASE);
						rw_callrec_shm_disarm(shm);
					}
				} else if (mreq == 0u && manual_active) {
					manual_active = false;
					rw_callrec_shm_disarm(shm);
					rw_encoder_close(&enc, shm, true);
					rec_started_epoch = 0;
					__atomic_store_n(&shm->live_state, (uint32_t)RW_FSM_IDLE, __ATOMIC_RELEASE);
					write_live_state_file(false, false, RW_APP_NONE, 0, 0u);
				}

				if (!manual_active && !cfg.enabled && enc.file == NULL && fsm.state == RW_FSM_IDLE) {
					/* Disabled & idle: skip CallKit/sysctl/FSM polling entirely. */
					if (now_ms - last_gc_ms >= RW_GC_INTERVAL_MS) {
						last_gc_ms = now_ms;
						run_retention_gc(&cfg);
					}
					__atomic_fetch_add(&shm->consumer_heartbeat, 1u, __ATOMIC_RELEASE);
					usleep(RW_DISABLED_POLL_INTERVAL_US);
					continue;
				}

				if (!manual_active) {
					/* Collect audio + CallKit state signals. */
					bool ck_connected = false;
					bool ck_outgoing = false;
					[monitor snapshotConnected:&ck_connected outgoing:&ck_outgoing];

					uint32_t vm_shm = __atomic_load_n(&shm->active_voice_mode, __ATOMIC_ACQUIRE);
					uint32_t vm_sys = query_sysctl_voice_mode();
					uint32_t rx_r = __atomic_load_n(&shm->rx_running, __ATOMIC_ACQUIRE);
					uint32_t tx_r = __atomic_load_n(&shm->tx_running, __ATOMIC_ACQUIRE);
					uint32_t tx_d = __atomic_load_n(&shm->tx_decim, __ATOMIC_ACQUIRE);
					bool siri_s = __atomic_load_n(&shm->siri_suspended, __ATOMIC_ACQUIRE) != 0u;
					uint32_t vm_eff = (vm_shm != RW_VOICE_NORMAL) ? vm_shm : vm_sys;

					enum rw_callrec_app det = RW_APP_NONE;
					if (ck_connected) {
						det = RW_APP_PHONE;
					} else if (cfg.enabled && rx_r > 0u && tx_r > 0u && !siri_s) {
						det = detect_active_voip_app();
					}

					struct rw_callrec_signals sig;
					memset(&sig, 0, sizeof(sig));
					sig.now_ms = now_ms;
					sig.callkit_active = ck_connected;
					sig.detected_app = det;
					sig.voice_mode = vm_eff;
					sig.rx_running = rx_r;
					sig.tx_running = tx_r;
					sig.tx_decim = tx_d;
					sig.siri_suspended = siri_s;
					sig.rx_ref_active = __atomic_load_n(&shm->rx_ref_active, __ATOMIC_ACQUIRE) != 0u;
					sig.active_route = __atomic_load_n(&shm->active_route, __ATOMIC_ACQUIRE);

					enum rw_callrec_action act = rw_callrec_fsm_step(&fsm, &cfg, &sig);
					if (act == RW_FSM_ACT_START) {
						const char *src = rw_callrec_app_name(fsm.active_app);
						const char *lbl = ck_connected ? (ck_outgoing ? "out" : "in") : "call";
						if (rw_encoder_open(&enc, &cfg, src, lbl)) {
							enc.require_rx_activity = !fsm.started_via_callkit;
							rw_callrec_shm_arm(shm);
							rec_started_epoch = time(NULL);
							last_live_write_ms = now_ms;
							write_live_state_file(true, false, fsm.active_app, rec_started_epoch, 0u);
						} else {
							rw_callrec_shm_disarm(shm);
							rw_callrec_fsm_init(&fsm);
						}
					} else if (act == RW_FSM_ACT_STOP_KEEP || act == RW_FSM_ACT_STOP_DISCARD) {
						rw_callrec_shm_disarm(shm);
						rw_encoder_close(&enc, shm, act == RW_FSM_ACT_STOP_KEEP);
						rec_started_epoch = 0;
						write_live_state_file(false, false, RW_APP_NONE, 0, 0u);
					}
					__atomic_store_n(&shm->live_state,
					    (enc.file != NULL) ? (uint32_t)RW_FSM_RECORDING : (uint32_t)fsm.state,
					    __ATOMIC_RELEASE);
				}

				if (enc.file != NULL) {
					rw_encoder_drain(&enc, shm, false);
					if (now_ms - last_live_write_ms >= 1000u) {
						last_live_write_ms = now_ms;
						write_live_state_file(true, manual_active,
						    manual_active ? manual_app : fsm.active_app,
						    rec_started_epoch, enc.frames_written);
					}
				} else if (now_ms - last_gc_ms >= RW_GC_INTERVAL_MS) {
					last_gc_ms = now_ms;
					run_retention_gc(&cfg);
				}

				__atomic_fetch_add(&shm->consumer_heartbeat, 1u, __ATOMIC_RELEASE);
				if (enc.file != NULL || fsm.state != RW_FSM_IDLE || manual_active) {
					usleep(RW_POLL_INTERVAL_US);
				} else {
					usleep(query_panel_dark() ? RW_DARK_IDLE_POLL_INTERVAL_US : RW_IDLE_POLL_INTERVAL_US);
				}
			}
		}

		/* Graceful shutdown: disarm and finalize any in-progress recording. */
		rw_callrec_shm_disarm(shm);
		__atomic_store_n(&shm->manual_req, 0u, __ATOMIC_RELEASE);
		__atomic_store_n(&shm->live_state, (uint32_t)RW_FSM_IDLE, __ATOMIC_RELEASE);
		write_live_state_file(false, false, RW_APP_NONE, 0, 0u);
		if (enc.file != NULL) {
			bool keep = manual_active ||
			    ((now_monotonic_ms() - fsm.rec_start_ms) >= (uint64_t)cfg.min_duration_s * 1000u);
			rw_encoder_close(&enc, shm, keep);
		}
		munmap(shm, RW_CALLREC_SHM_SIZE);
		log_msg("stopped cleanly");
	}
	return 0;
}
