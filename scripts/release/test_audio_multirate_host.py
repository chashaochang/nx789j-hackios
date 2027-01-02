#!/usr/bin/env python3
"""Host ASan+UBSan+Werror verification suite for multi-rate (16/24/48 kHz) RedwoodAudio Codec input."""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

REPO = Path(__file__).resolve().parents[2]

HARNESS_C = r"""
#include "audio_plugin_host_shim.h"
#include <assert.h>
#include <math.h>
#include <stdarg.h>

typedef UInt32 AudioObjectID;
typedef struct { UInt32 mSelector, mScope, mElement; } AudioObjectPropertyAddress;
typedef struct { AudioStreamBasicDescription mFormat; AudioValueRange mSampleRateRange; } AudioStreamRangedDescription;
typedef struct {
	UInt32 mClientID; pid_t mProcessID; Boolean mIsNativeEndian; CFStringRef mBundleID;
} AudioServerPlugInClientInfo;
typedef struct {
	UInt64 mIOCycleCounter; UInt32 mNominalIOBufferFrameSize;
	AudioTimeStamp mCurrentTime, mInputTime, mOutputTime;
	Float64 mMasterHostTicksPerFrame, mDeviceHostTicksPerFrame;
} AudioServerPlugInIOCycleInfo;
typedef struct AudioServerPlugInHostInterface AudioServerPlugInHostInterface;
typedef const AudioServerPlugInHostInterface *AudioServerPlugInHostRef;
struct AudioServerPlugInHostInterface {
	OSStatus (*PropertiesChanged)(AudioServerPlugInHostRef, AudioObjectID, UInt32, const AudioObjectPropertyAddress *);
	OSStatus (*CopyFromStorage)(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef *);
	OSStatus (*WriteToStorage)(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef);
	OSStatus (*DeleteFromStorage)(AudioServerPlugInHostRef, CFStringRef);
	OSStatus (*RequestDeviceConfigurationChange)(AudioServerPlugInHostRef, AudioObjectID, UInt64, void *);
};
typedef struct AudioServerPlugInDriverInterface AudioServerPlugInDriverInterface;
typedef AudioServerPlugInDriverInterface **AudioServerPlugInDriverRef;
struct AudioServerPlugInDriverInterface {
	void *_reserved;
	HRESULT (*QueryInterface)(void *, REFIID, LPVOID *);
	ULONG (*AddRef)(void *);
	ULONG (*Release)(void *);
	OSStatus (*Initialize)(AudioServerPlugInDriverRef, AudioServerPlugInHostRef);
	OSStatus (*CreateDevice)(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo *, AudioObjectID *);
	OSStatus (*DestroyDevice)(AudioServerPlugInDriverRef, AudioObjectID);
	OSStatus (*AddDeviceClient)(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
	OSStatus (*RemoveDeviceClient)(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
	OSStatus (*PerformDeviceConfigurationChange)(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
	OSStatus (*AbortDeviceConfigurationChange)(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
	Boolean (*HasProperty)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *);
	OSStatus (*IsPropertySettable)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, Boolean *);
	OSStatus (*GetPropertyDataSize)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
	OSStatus (*GetPropertyData)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, UInt32 *, void *);
	OSStatus (*SetPropertyData)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
	OSStatus (*StartIO)(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
	OSStatus (*StopIO)(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
	OSStatus (*GetZeroTimeStamp)(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64 *, UInt64 *, UInt64 *);
	OSStatus (*WillDoIOOperation)(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, Boolean *, Boolean *);
	OSStatus (*BeginIOOperation)(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);
	OSStatus (*DoIOOperation)(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *, void *, void *);
	OSStatus (*EndIOOperation)(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);
};

extern AudioServerPlugInDriverRef redwood_audio_test_driver(void);
extern void redwood_audio_test_reset(void);
extern void redwood_audio_test_poll_bt(void);

struct redwood_mic_config {
	uint32_t mode, channels, primary_amic, secondary_amic, aec_enable, reserved;
};
#define REDWOOD_AUDIO_SET_VOICE_MODE _IOW('r', 5, uint32_t)
#define REDWOOD_AUDIO_SET_ROUTE      _IOW('r', 7, uint32_t)
#define REDWOOD_AUDIO_SET_MIC_CONFIG _IOW('r', 9, struct redwood_mic_config)

enum {
	OBJ_PLUGIN = 1,
	OBJ_SPEAKER, OBJ_SPEAKER_OUT, OBJ_SPEAKER_IN,
	OBJ_HAWKING, OBJ_HAWKING_IN,
	OBJ_ACTUATOR, OBJ_ACTUATOR_OUT,
	OBJ_CODEC, OBJ_CODEC_IN,
	OBJ_SPEAKER_VOL,
	OBJ_CODEC_SRC,
	OBJ_SPEAKER_SRC,
	OBJ_RECEIVER, OBJ_RECEIVER_OUT, OBJ_RECEIVER_IN,
	OBJ_RECEIVER_VOL,
};

static uint64_t g_clock = 1000000ULL;
static int g_next_fd = 10;
static int g_mic_fd = -1;
static struct redwood_mic_config g_mic_cfg = { 0, 1, 0, 0, 0, 0 };

/* Scripted PCM sample stream for /dev/redwood-mic reads */
static int16_t g_scripted_pcm[8192];
static size_t g_scripted_total_samples = 0;
static size_t g_scripted_pos = 0;
static size_t g_scripted_max_bytes_per_read = 65536;

/* Track PropertiesChanged & RequestDeviceConfigurationChange events */
static uint32_t g_prop_changed_calls = 0;
static uint32_t g_prop_changed_codec = 0;
static uint32_t g_prop_changed_codec_in = 0;
static AudioServerPlugInDriverRef g_test_drv = NULL;
static int g_defer_cfg_change = 0;
static UInt32 g_cfg_req_count = 0;
static AudioObjectID g_pending_cfg_obj = 0;
static UInt64 g_pending_cfg_action = 0;
static void *g_pending_cfg_info = NULL;

static int g_force_4ch_sentinel = 0;
void host_mach_timebase_info(mach_timebase_info_data_t *info) { info->numer = 125; info->denom = 3; }
UInt64 host_mach_absolute_time(void) { return __atomic_load_n(&g_clock, __ATOMIC_ACQUIRE); }
int host_access(const char *path, int mode) {
	(void)mode;
	if (g_force_4ch_sentinel && path != NULL && strcmp(path, "/var/jb/.audio_codec_4ch") == 0) {
		return 0;
	}
	return -1;
}

int host_open(const char *path, int flags) {
	(void)flags;
	if (strcmp(path, "/dev/redwood-audio") == 0) return g_next_fd++;
	if (strcmp(path, "/dev/redwood-mic") == 0) {
		g_mic_fd = g_next_fd++;
		return g_mic_fd;
	}
	errno = ENOENT;
	return -1;
}
int host_close(int fd) {
	if (fd == g_mic_fd) g_mic_fd = -1;
	return 0;
}
ssize_t host_read(int fd, void *buf, size_t n) {
	if (fd != g_mic_fd) { errno = EBADF; return -1; }
	if (g_scripted_pos >= g_scripted_total_samples) return 0;
	size_t max_bytes = n < g_scripted_max_bytes_per_read ? n : g_scripted_max_bytes_per_read;
	size_t want_samples = max_bytes / sizeof(int16_t);
	size_t avail = g_scripted_total_samples - g_scripted_pos;
	if (want_samples > avail) want_samples = avail;
	if (want_samples == 0) return 0;
	memcpy(buf, &g_scripted_pcm[g_scripted_pos], want_samples * sizeof(int16_t));
	g_scripted_pos += want_samples;
	return (ssize_t)(want_samples * sizeof(int16_t));
}
ssize_t host_write(int fd, const void *buf, size_t n) {
	(void)buf;
	if (fd == 2) return (ssize_t)n;
	return (ssize_t)n;
}
int host_ioctl(int fd, unsigned long req, ...) {
	va_list ap;
	va_start(ap, req);
	void *arg = va_arg(ap, void *);
	va_end(ap);
	(void)fd;
	if (req == REDWOOD_AUDIO_SET_MIC_CONFIG) {
		g_mic_cfg = *(const struct redwood_mic_config *)arg;
		return 0;
	}
	if (req == REDWOOD_AUDIO_SET_VOICE_MODE || req == REDWOOD_AUDIO_SET_ROUTE) {
		return 0;
	}
	errno = ENOTTY;
	return -1;
}
int host_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
	(void)oldp; (void)oldlenp; (void)newp; (void)newlen;
	if (strcmp(name, "hw.nx789j_voice_mode") == 0 || strcmp(name, "hw.nx789j_audio_route") == 0) return 0;
	errno = ENOENT;
	return -1;
}

static OSStatus mock_props_changed(AudioServerPlugInHostRef h, AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress *addr) {
	(void)h; (void)addr;
	g_prop_changed_calls += n;
	if (obj == OBJ_CODEC) g_prop_changed_codec += n;
	if (obj == OBJ_CODEC_IN) g_prop_changed_codec_in += n;
	return 0;
}
static OSStatus mock_request_config_change(AudioServerPlugInHostRef h, AudioObjectID obj, UInt64 action, void *info) {
	(void)h;
	g_cfg_req_count++;
	if (g_defer_cfg_change) {
		g_pending_cfg_obj = obj;
		g_pending_cfg_action = action;
		g_pending_cfg_info = info;
		return 0;
	}
	return (*g_test_drv)->PerformDeviceConfigurationChange(g_test_drv, obj, action, info);
}
static AudioServerPlugInHostInterface g_host = { mock_props_changed, NULL, NULL, NULL, mock_request_config_change };

static UInt32 get_u32(AudioServerPlugInDriverRef drv, AudioObjectID obj, UInt32 sel, UInt32 scope) {
	AudioObjectPropertyAddress a = { sel, scope, 0 };
	UInt32 v = 0, sz = 0;
	assert((*drv)->GetPropertyData(drv, obj, 0, &a, 0, NULL, sizeof(v), &sz, &v) == 0);
	assert(sz == sizeof(v));
	return v;
}

static Float64 get_f64(AudioServerPlugInDriverRef drv, AudioObjectID obj, UInt32 sel, UInt32 scope) {
	AudioObjectPropertyAddress a = { sel, scope, 0 };
	Float64 v = 0.0;
	UInt32 sz = 0;
	assert((*drv)->GetPropertyData(drv, obj, 0, &a, 0, NULL, sizeof(v), &sz, &v) == 0);
	assert(sz == sizeof(v));
	return v;
}

static AudioStreamBasicDescription get_fmt(AudioServerPlugInDriverRef drv, AudioObjectID obj, UInt32 sel) {
	AudioObjectPropertyAddress a = { sel, 'glob', 0 };
	AudioStreamBasicDescription f;
	UInt32 sz = 0;
	memset(&f, 0, sizeof(f));
	assert((*drv)->GetPropertyData(drv, obj, 0, &a, 0, NULL, sizeof(f), &sz, &f) == 0);
	assert(sz == sizeof(f));
	return f;
}

extern bool redwood_audio_test_should_suspend_passive_siri_mic(bool game_active, UInt32 codec_running, uint32_t codec_decim_val, bool opt_out);
extern bool redwood_audio_test_should_suspend_passive_siri_mic_ex(bool game_active, bool panel_dark, UInt32 codec_running, uint32_t codec_decim_val, bool game_opt_out, bool dark_opt_out);
static void test_siri_game_gate_w22(void) {
	/* Passive 16 kHz Siri (1 client, decim=3) in active game -> suspend */
	assert(redwood_audio_test_should_suspend_passive_siri_mic(true, 1u, 3u, false) == true);
	/* Game not active -> never suspend */
	assert(redwood_audio_test_should_suspend_passive_siri_mic(false, 1u, 3u, false) == false);
	/* Opt-out sentinel present -> never suspend */
	assert(redwood_audio_test_should_suspend_passive_siri_mic(true, 1u, 3u, true) == false);
	/* Second concurrent client (voice chat in game) -> resume immediately */
	assert(redwood_audio_test_should_suspend_passive_siri_mic(true, 2u, 3u, false) == false);
	/* 0 clients -> false */
	assert(redwood_audio_test_should_suspend_passive_siri_mic(true, 0u, 3u, false) == false);
	/* 48 kHz (decim=1) or 24 kHz (decim=2) active capture -> never suspend */
	assert(redwood_audio_test_should_suspend_passive_siri_mic(true, 1u, 1u, false) == false);
	assert(redwood_audio_test_should_suspend_passive_siri_mic(true, 1u, 2u, false) == false);
	assert(redwood_audio_test_should_suspend_passive_siri_mic(true, 2u, 1u, false) == false);
	/* Extended gate: panel dark suspends sole 16 kHz client unless dark_opt_out */
	assert(redwood_audio_test_should_suspend_passive_siri_mic_ex(false, true, 1u, 3u, false, false) == true);
	assert(redwood_audio_test_should_suspend_passive_siri_mic_ex(false, true, 1u, 3u, false, true) == false);
	assert(redwood_audio_test_should_suspend_passive_siri_mic_ex(false, false, 1u, 3u, false, false) == false);
	assert(redwood_audio_test_should_suspend_passive_siri_mic_ex(false, true, 2u, 3u, false, false) == false);
	assert(redwood_audio_test_should_suspend_passive_siri_mic_ex(false, true, 1u, 1u, false, false) == false);
	assert(redwood_audio_test_should_suspend_passive_siri_mic_ex(false, true, 1u, 2u, false, false) == false);
	assert(redwood_audio_test_should_suspend_passive_siri_mic_ex(true, true, 1u, 3u, true, false) == true);
	printf("  [PASS] w22+dark passive Siri mic suspend gate (15 cases)\n");
}

int main(void) {
	AudioServerPlugInDriverRef drv = redwood_audio_test_driver();
	g_test_drv = drv;
	assert((*drv)->Initialize(drv, &g_host) == 0);

	/* 1. Default 48 kHz + 3-entry AvailableNominalSampleRates / Formats + partial truncation */
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 48000.0);
	assert(get_u32(drv, OBJ_CODEC, 'ring', 'glob') == 1920u);
	assert(get_u32(drv, OBJ_CODEC, 'ltnc', 'inpt') == 1920u);
	assert(get_u32(drv, OBJ_CODEC, 'saft', 'inpt') == 480u);
	assert(get_u32(drv, OBJ_CODEC_IN, 'ltnc', 'glob') == 480u);

	AudioObjectPropertyAddress nsr_a = { 'nsr#', 'glob', 0 };
	UInt32 sz = 0;
	assert((*drv)->GetPropertyDataSize(drv, OBJ_CODEC, 0, &nsr_a, 0, NULL, &sz) == 0);
	assert(sz == 3u * sizeof(AudioValueRange));
	AudioValueRange ranges[4];
	memset(ranges, 0, sizeof(ranges));
	assert((*drv)->GetPropertyData(drv, OBJ_CODEC, 0, &nsr_a, 0, NULL, sizeof(ranges), &sz, ranges) == 0);
	assert(sz == 3u * sizeof(AudioValueRange));
	assert(ranges[0].mMinimum == 48000.0 && ranges[0].mMaximum == 48000.0);
	assert(ranges[1].mMinimum == 24000.0 && ranges[1].mMaximum == 24000.0);
	assert(ranges[2].mMinimum == 16000.0 && ranges[2].mMaximum == 16000.0);

	/* Partial room truncation on AvailableNominalSampleRates */
	memset(ranges, 0, sizeof(ranges));
	assert((*drv)->GetPropertyData(drv, OBJ_CODEC, 0, &nsr_a, 0, NULL, sizeof(AudioValueRange) + 8u, &sz, ranges) == 0);
	assert(sz == sizeof(AudioValueRange) && ranges[0].mMinimum == 48000.0);

	/* Non-codec Speaker still advertises strictly 48000.0 (1 entry) */
	assert((*drv)->GetPropertyDataSize(drv, OBJ_SPEAKER, 0, &nsr_a, 0, NULL, &sz) == 0);
	assert(sz == sizeof(AudioValueRange));

	/* 3-entry AvailableVirtualFormats / AvailablePhysicalFormats on OBJECT_CODEC_INPUT */
	for (int k = 0; k < 2; k++) {
		AudioObjectPropertyAddress fa = { k ? 'pfta' : 'sfma', 'glob', 0 };
		AudioStreamRangedDescription rds[4];
		memset(rds, 0, sizeof(rds));
		assert((*drv)->GetPropertyDataSize(drv, OBJ_CODEC_IN, 0, &fa, 0, NULL, &sz) == 0);
		assert(sz == 3u * sizeof(AudioStreamRangedDescription));
		assert((*drv)->GetPropertyData(drv, OBJ_CODEC_IN, 0, &fa, 0, NULL, sizeof(rds), &sz, rds) == 0);
		assert(sz == 3u * sizeof(AudioStreamRangedDescription));
		assert(rds[0].mFormat.mSampleRate == 48000.0 && rds[1].mFormat.mSampleRate == 24000.0 && rds[2].mFormat.mSampleRate == 16000.0);
		assert(rds[2].mSampleRateRange.mMinimum == 16000.0 && rds[2].mSampleRateRange.mMaximum == 16000.0);
		assert(rds[2].mFormat.mChannelsPerFrame == 1u && rds[2].mFormat.mBytesPerFrame == 2u && rds[2].mFormat.mBitsPerChannel == 16u);
		/* Element-aligned partial truncation */
		assert((*drv)->GetPropertyData(drv, OBJ_CODEC_IN, 0, &fa, 0, NULL, 2u * sizeof(AudioStreamRangedDescription) + 4u, &sz, rds) == 0);
		assert(sz == 2u * sizeof(AudioStreamRangedDescription));
	}
	printf("  [PASS] AvailableNominalSampleRates & AvailableFormats (48k/24k/16k) + truncation\n");

	/* 2. Switch rates via NominalSampleRate AND VirtualFormat / PhysicalFormat + clock + rejections */
	AudioObjectPropertyAddress sr_a = { 'nsrt', 'glob', 0 };
	Float64 sr16 = 16000.0, sr24 = 24000.0, sr48 = 48000.0;
	Float64 bad_rates[] = { 8000.0, 44100.0, 96000.0 };
	for (size_t i = 0; i < 3; i++) {
		assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(Float64), &bad_rates[i]) == '!dat');
	}
	assert((*drv)->SetPropertyData(drv, OBJ_SPEAKER, 0, &sr_a, 0, NULL, sizeof(Float64), &sr16) == '!dat');
	assert((*drv)->SetPropertyData(drv, OBJ_RECEIVER, 0, &sr_a, 0, NULL, sizeof(Float64), &sr24) == '!dat');

	g_prop_changed_codec = g_prop_changed_codec_in = 0;
	Float64 st0 = 0.0; UInt64 ht0 = 0, seed0 = 0;
	assert((*drv)->GetZeroTimeStamp(drv, OBJ_CODEC, 1, &st0, &ht0, &seed0) == 0);
	assert(seed0 == 1u);

	/* Switch to 16 kHz (decim=3) via NominalSampleRate (routes through RequestDeviceConfigurationChange) */
	UInt32 req_before = g_cfg_req_count;
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr16), &sr16) == 0);
	assert(g_cfg_req_count == req_before + 1u);
	assert(g_prop_changed_codec == 4u && g_prop_changed_codec_in == 3u);
	/* Repeating same sample rate must be a no-op (no config change request) */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr16), &sr16) == 0);
	assert(g_cfg_req_count == req_before + 1u);
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 16000.0);
	assert(get_fmt(drv, OBJ_CODEC_IN, 'sfmt').mSampleRate == 16000.0);
	assert(get_fmt(drv, OBJ_CODEC_IN, 'pft ').mSampleRate == 16000.0);
	assert(get_u32(drv, OBJ_CODEC, 'ring', 'glob') == 640u);
	assert(get_u32(drv, OBJ_CODEC, 'ltnc', 'inpt') == 640u);
	assert(get_u32(drv, OBJ_CODEC, 'saft', 'inpt') == 160u);
	assert(get_u32(drv, OBJ_CODEC_IN, 'ltnc', 'glob') == 160u);

	/* Deferred RequestDeviceConfigurationChange + Perform + Abort contract */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr48), &sr48) == 0);
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 48000.0);
	UInt64 seed_pre_defer = 0; Float64 st_pre_defer = 0.0; UInt64 ht_pre_defer = 0;
	assert((*drv)->GetZeroTimeStamp(drv, OBJ_CODEC, 1, &st_pre_defer, &ht_pre_defer, &seed_pre_defer) == 0);
	g_defer_cfg_change = 1;
	g_prop_changed_codec = g_prop_changed_codec_in = 0;
	req_before = g_cfg_req_count;
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr24), &sr24) == 0);
	assert(g_cfg_req_count == req_before + 1u);
	/* Before Abort/Perform: rate, props, seed unchanged */
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 48000.0);
	assert(g_prop_changed_codec == 0u && g_prop_changed_codec_in == 0u);
	assert((*drv)->AbortDeviceConfigurationChange(drv, g_pending_cfg_obj, g_pending_cfg_action, g_pending_cfg_info) == 0);
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 48000.0);
	/* Defer 48 -> 16 kHz and commit via PerformDeviceConfigurationChange */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr16), &sr16) == 0);
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 48000.0);
	assert((*drv)->PerformDeviceConfigurationChange(drv, g_pending_cfg_obj, g_pending_cfg_action, g_pending_cfg_info) == 0);
	g_defer_cfg_change = 0;
	assert(g_prop_changed_codec == 4u && g_prop_changed_codec_in == 3u);
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 16000.0);
	Float64 st_post = 0.0; UInt64 ht_post = 0, seed_post = 0;
	assert((*drv)->GetZeroTimeStamp(drv, OBJ_CODEC, 1, &st_post, &ht_post, &seed_post) == 0);
	assert(seed_post > seed_pre_defer);

	/* Check ZeroTimeStamp progression @ 16 kHz (one 40 ms period = 640 samples) */
	Float64 st1 = 0.0, st2 = 0.0; UInt64 ht1 = 0, ht2 = 0, seed1 = 0, seed2 = 0;
	assert((*drv)->GetZeroTimeStamp(drv, OBJ_CODEC, 1, &st1, &ht1, &seed1) == 0);
	assert(seed1 > seed0 && st1 == 0.0);
	/* Advance 1920 frames @ 48 kHz = 40 ms = 1920 * 500 ticks */
	g_clock += 1920ULL * 500ULL + 10ULL;
	assert((*drv)->GetZeroTimeStamp(drv, OBJ_CODEC, 1, &st2, &ht2, &seed2) == 0);
	assert(st2 == 640.0 && ht2 > ht1 && ht2 <= g_clock);

	/* Switch to 24 kHz (decim=2) via VirtualFormat */
	AudioObjectPropertyAddress vfmt_a = { 'sfmt', 'glob', 0 };
	AudioStreamBasicDescription fmt24 = get_fmt(drv, OBJ_CODEC_IN, 'sfmt');
	fmt24.mSampleRate = 24000.0;
	g_prop_changed_codec = g_prop_changed_codec_in = 0;
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC_IN, 0, &vfmt_a, 0, NULL, sizeof(fmt24), &fmt24) == 0);
	assert(g_prop_changed_codec == 4u && g_prop_changed_codec_in == 3u);
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 24000.0);
	assert(get_u32(drv, OBJ_CODEC, 'ring', 'glob') == 960u);
	assert(get_u32(drv, OBJ_CODEC, 'ltnc', 'inpt') == 960u);
	assert(get_u32(drv, OBJ_CODEC, 'saft', 'inpt') == 240u);
	assert(get_u32(drv, OBJ_CODEC_IN, 'ltnc', 'glob') == 240u);

	/* Switch to 48 kHz via PhysicalFormat, then check voice mode scaled latency */
	AudioObjectPropertyAddress pfmt_a = { 'pft ', 'glob', 0 };
	AudioStreamBasicDescription fmt48 = fmt24;
	fmt48.mSampleRate = 48000.0;
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC_IN, 0, &pfmt_a, 0, NULL, sizeof(fmt48), &fmt48) == 0);
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 48000.0);
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr16), &sr16) == 0);
	assert((*drv)->StartIO(drv, OBJ_SPEAKER, 1) == 0);
	assert((*drv)->StartIO(drv, OBJ_CODEC, 1) == 0);
	/* Passive 16 kHz sole Codec client (Hey Siri) + Speaker + ref read stays normal (1920/3 = 640 dev) */
	assert(get_u32(drv, OBJ_CODEC, 'ltnc', 'inpt') == 640u);
	int16_t mr_ref_buf[480 * 2] = { 0 };
	assert((*drv)->DoIOOperation(drv, OBJ_SPEAKER, OBJ_SPEAKER_IN, 1, 'read', 480, NULL, mr_ref_buf, NULL) == 0);
	redwood_audio_test_poll_bt();
	assert(get_u32(drv, OBJ_CODEC, 'ltnc', 'inpt') == 640u);
	/* 2nd concurrent Codec client @ 16 kHz -> Voice mode @ 16 kHz: 960/3 = 320 dev, 480/3 = 160 safety & stream */
	assert((*drv)->StartIO(drv, OBJ_CODEC, 2) == 0);
	assert(get_u32(drv, OBJ_CODEC, 'ltnc', 'inpt') == 320u);
	assert(get_u32(drv, OBJ_CODEC, 'saft', 'inpt') == 160u);
	assert(get_u32(drv, OBJ_CODEC_IN, 'ltnc', 'glob') == 160u);
	assert((*drv)->StopIO(drv, OBJ_CODEC, 2) == 0);
	assert(get_u32(drv, OBJ_CODEC, 'ltnc', 'inpt') == 640u);
	assert((*drv)->StopIO(drv, OBJ_CODEC, 1) == 0);
	assert((*drv)->StopIO(drv, OBJ_SPEAKER, 1) == 0);
	printf("  [PASS] Rate switches (NominalSampleRate + Virtual/PhysicalFormat), clock period & latency scaling\n");

	/* 3. Decimation math (mono + stereo, -32768 safe, chunked reads, short tail zero-fill) */
	redwood_audio_test_reset();
	AudioObjectPropertyAddress csrc_a = { 'scci', 'glob', 0 };
	UInt32 imic = 'imic', ster = 'ster';

	/* 3a: Mono 16 kHz (decim=3) including -32768 extreme triplet & chunk splitting across >170 frames */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC_SRC, 0, &csrc_a, 0, NULL, sizeof(imic), &imic) == 0);
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr16), &sr16) == 0);
	for (size_t f = 0; f < 400u; f++) {
		g_scripted_pcm[3u * f + 0u] = (int16_t)(100 + (int)(f % 50u));
		g_scripted_pcm[3u * f + 1u] = (int16_t)(200 + (int)(f % 50u));
		g_scripted_pcm[3u * f + 2u] = (int16_t)(300 + (int)(f % 50u));
	}
	/* Override first frame with -32768 triplet (tests int32 sum + /3 without UB) */
	g_scripted_pcm[0] = -32768;
	g_scripted_pcm[1] = -32768;
	g_scripted_pcm[2] = -32768;
	g_scripted_total_samples = 400u * 3u;
	g_scripted_pos = 0;
	g_scripted_max_bytes_per_read = 65536;

	assert((*drv)->StartIO(drv, OBJ_CODEC, 1) == 0);
	int16_t out_mono[512];
	memset(out_mono, 0x55, sizeof(out_mono));
	/* Request 512 frames (> max_out_chunk = 341): tests multi-iteration chunking + EOF zero-fill on frames 400..511 */
	assert((*drv)->DoIOOperation(drv, OBJ_CODEC, OBJ_CODEC_IN, 1, 'read', 512, NULL, out_mono, NULL) == 0);
	assert(out_mono[0] == -32768);
	for (size_t f = 1; f < 400u; f++) {
		int16_t exp_s = (int16_t)((100 + (int)(f % 50u) + 200 + (int)(f % 50u) + 300 + (int)(f % 50u)) / 3);
		assert(out_mono[f] == exp_s);
	}
	for (size_t f = 400u; f < 512u; f++) {
		assert(out_mono[f] == 0);
	}
	assert((*drv)->StopIO(drv, OBJ_CODEC, 1) == 0);

	/* 3b: Stereo 24 kHz (decim=2) downmixed cleanly to 1ch mono with chunk boundary (> max_out_chunk = 256) */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC_SRC, 0, &csrc_a, 0, NULL, sizeof(ster), &ster) == 0);
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr24), &sr24) == 0);
	for (size_t f = 0; f < 320u; f++) {
		/* Pair 0: L = 1000, R = -3000; Pair 1: L = 2000, R = -1000 -> avg L=1500, R=-2000 -> mono=-250 */
		g_scripted_pcm[4u * f + 0u] = 1000;
		g_scripted_pcm[4u * f + 1u] = -3000;
		g_scripted_pcm[4u * f + 2u] = 2000;
		g_scripted_pcm[4u * f + 3u] = -1000;
	}
	g_scripted_total_samples = 320u * 4u;
	g_scripted_pos = 0;
	assert((*drv)->StartIO(drv, OBJ_CODEC, 1) == 0);
	int16_t out_ster[320];
	memset(out_ster, 0, sizeof(out_ster));
	assert((*drv)->DoIOOperation(drv, OBJ_CODEC, OBJ_CODEC_IN, 1, 'read', 320, NULL, out_ster, NULL) == 0);
	for (size_t f = 0; f < 320u; f++) {
		assert(out_ster[f] == -250);
	}
	assert((*drv)->StopIO(drv, OBJ_CODEC, 1) == 0);

	/* 3c: Stereo 16 kHz (decim=3, max_out_chunk = 170) downmixed to mono with partial tail (hw_got not divisible by 3) */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr16), &sr16) == 0);
	for (size_t i = 0; i < 605u; i++) {
		g_scripted_pcm[2u * i + 0u] = -900;
		g_scripted_pcm[2u * i + 1u] = 1800;
	}
	g_scripted_total_samples = 605u * 2u; /* 605 hw frames -> 201 whole 3:1 frames + 2 leftover hw frames */
	g_scripted_pos = 0;
	assert((*drv)->StartIO(drv, OBJ_CODEC, 1) == 0);
	int16_t out_part[220];
	memset(out_part, 0x77, sizeof(out_part));
	assert((*drv)->DoIOOperation(drv, OBJ_CODEC, OBJ_CODEC_IN, 1, 'read', 220, NULL, out_part, NULL) == 0);
	for (size_t f = 0; f < 201u; f++) {
		assert(out_part[f] == 450);
	}
	for (size_t f = 201u; f < 220u; f++) {
		assert(out_part[f] == 0);
	}
	assert((*drv)->StopIO(drv, OBJ_CODEC, 1) == 0);
	printf("  [PASS] Mono (default 1ch) & stereo-downmix boxcar decimation (3:1/2:1/chunked/tail-zero/-32768) verified\n");

	/* 3d: Opt-in 4ch mode via /var/jb/.audio_codec_4ch sentinel */
	g_force_4ch_sentinel = 1;
	redwood_audio_test_reset();
	assert((*drv)->Initialize(drv, &g_host) == 0);
	{
		AudioStreamBasicDescription f4 = get_fmt(drv, OBJ_CODEC_IN, 'sfmt');
		assert(f4.mChannelsPerFrame == 4u && f4.mBytesPerFrame == 8u && f4.mBitsPerChannel == 16u);
		AudioStreamBasicDescription p4 = get_fmt(drv, OBJ_CODEC_IN, 'pft ');
		assert(p4.mChannelsPerFrame == 4u && p4.mBytesPerFrame == 8u);
	}
	/* 4ch mono replication [s,s,s,s] */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC_SRC, 0, &csrc_a, 0, NULL, sizeof(imic), &imic) == 0);
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr48), &sr48) == 0);
	for (size_t f = 0; f < 16u; f++) {
		g_scripted_pcm[f] = (int16_t)(1000 + (int)f);
	}
	g_scripted_total_samples = 16u;
	g_scripted_pos = 0;
	assert((*drv)->StartIO(drv, OBJ_CODEC, 1) == 0);
	int16_t out_4m[16 * 4];
	memset(out_4m, 0x55, sizeof(out_4m));
	assert((*drv)->DoIOOperation(drv, OBJ_CODEC, OBJ_CODEC_IN, 1, 'read', 16, NULL, out_4m, NULL) == 0);
	for (size_t f = 0; f < 16u; f++) {
		int16_t exp_s = (int16_t)(1000 + (int)f);
		assert(out_4m[4u * f + 0u] == exp_s && out_4m[4u * f + 1u] == exp_s &&
		       out_4m[4u * f + 2u] == exp_s && out_4m[4u * f + 3u] == exp_s);
	}
	assert((*drv)->StopIO(drv, OBJ_CODEC, 1) == 0);
	/* 4ch stereo [L,R,L,R] */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC_SRC, 0, &csrc_a, 0, NULL, sizeof(ster), &ster) == 0);
	for (size_t f = 0; f < 8u; f++) {
		g_scripted_pcm[2u * f + 0u] = -500;
		g_scripted_pcm[2u * f + 1u] = 1200;
	}
	g_scripted_total_samples = 16u;
	g_scripted_pos = 0;
	assert((*drv)->StartIO(drv, OBJ_CODEC, 1) == 0);
	int16_t out_4s[8 * 4];
	memset(out_4s, 0, sizeof(out_4s));
	assert((*drv)->DoIOOperation(drv, OBJ_CODEC, OBJ_CODEC_IN, 1, 'read', 8, NULL, out_4s, NULL) == 0);
	for (size_t f = 0; f < 8u; f++) {
		assert(out_4s[4u * f + 0u] == -500 && out_4s[4u * f + 1u] == 1200 &&
		       out_4s[4u * f + 2u] == -500 && out_4s[4u * f + 3u] == 1200);
	}
	assert((*drv)->StopIO(drv, OBJ_CODEC, 1) == 0);
	g_force_4ch_sentinel = 0;
	redwood_audio_test_reset();
	assert((*drv)->Initialize(drv, &g_host) == 0);
	assert(get_fmt(drv, OBJ_CODEC_IN, 'sfmt').mChannelsPerFrame == 1u);
	printf("  [PASS] /var/jb/.audio_codec_4ch opt-in 4ch mode (mono [s,s,s,s] & stereo [L,R,L,R]) verified\n");

	/* Back to 48 kHz sanity */
	assert((*drv)->SetPropertyData(drv, OBJ_CODEC, 0, &sr_a, 0, NULL, sizeof(sr48), &sr48) == 0);
	assert(get_f64(drv, OBJ_CODEC, 'nsrt', 'glob') == 48000.0);
	test_siri_game_gate_w22();
	printf("ALL_AUDIO_MULTIRATE_HOST_TESTS_PASS\n");
	return 0;
}
"""

def extract_plugin_shim_h() -> str:
    return Path(__file__).with_name("audio_plugin_host_shim.h").read_text()

def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path,
                        default=REPO / "userland/audio_plugin.c")
    args = parser.parse_args()
    if not args.source.is_file():
        parser.error("supply --source for the multi-rate audio source or run inside a plugin review export")
    cc = shutil.which("/usr/bin/clang") or shutil.which("clang")
    if not cc:
        parser.error("clang not found")
    with tempfile.TemporaryDirectory(prefix="audio_mr_") as td:
        td_p = Path(td)
        (td_p / "audio_plugin_host_shim.h").write_text(extract_plugin_shim_h(), encoding="utf-8")
        h_c = td_p / "mr_test.c"
        h_c.write_text(HARNESS_C, encoding="utf-8")
        exe = td_p / "mr_test"
        cmd = [
            cc, "-std=gnu11", "-O1", "-g", "-pthread",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=undefined",
            "-fno-omit-frame-pointer",
            "-Wall", "-Wextra", "-Werror", "-Wno-multichar",
            "-DHAKIOS_AUDIO_PLUGIN_HOST_TEST=1",
            f"-I{td_p}",
            str(args.source.resolve()), str(h_c), "-lm", "-o", str(exe),
        ]
        subprocess.run(cmd, check=True)
        res = subprocess.run([str(exe)], capture_output=True, text=True)
        if res.stderr:
            print(res.stderr)
        res.check_returncode()
        print(res.stdout, end="")
        assert "ALL_AUDIO_MULTIRATE_HOST_TESTS_PASS" in res.stdout

if __name__ == "__main__":
    main()
