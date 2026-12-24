#ifndef AUDIO_PLUGIN_HOST_SHIM_H
#define AUDIO_PLUGIN_HOST_SHIM_H

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#ifndef __unused
#define __unused __attribute__((unused))
#endif

typedef uint32_t UInt32;
typedef int32_t SInt32;
typedef uint64_t UInt64;
typedef float Float32;
typedef double Float64;
typedef uint8_t Boolean;
typedef int32_t OSStatus;
typedef int32_t HRESULT;
typedef uint32_t ULONG;
typedef void *LPVOID;

typedef const char *CFStringRef;
typedef const void *CFAllocatorRef;
typedef const void *CFDictionaryRef;
typedef const void *CFPropertyListRef;
typedef struct { uint8_t b[16]; } CFUUIDBytes;
typedef CFUUIDBytes REFIID;
typedef const CFUUIDBytes *CFUUIDRef;

#define CFSTR(s) (s)
#define kCFStringEncodingUTF8 0
#define S_OK 0
#define E_NOINTERFACE ((HRESULT)0x80004002)

static inline const char *CFStringGetCStringPtr(CFStringRef s, int enc) { (void)enc; return s; }
static inline void CFRetain(CFStringRef s) { (void)s; }
static inline void CFRelease(const void *p) { (void)p; }
static inline Boolean CFEqual(const void *a, const void *b) {
	if (a == b) return 1;
	if (!a || !b) return 0;
	return strcmp((const char *)a, (const char *)b) == 0;
}
static inline CFUUIDRef CFUUIDCreateFromUUIDBytes(CFAllocatorRef al, CFUUIDBytes b) {
	static CFUUIDBytes tmp; (void)al; tmp = b; return &tmp;
}
static inline CFUUIDRef CFUUIDGetConstantUUIDWithBytes(CFAllocatorRef al,
    uint8_t b0, uint8_t b1, uint8_t b2, uint8_t b3, uint8_t b4, uint8_t b5, uint8_t b6, uint8_t b7,
    uint8_t b8, uint8_t b9, uint8_t b10, uint8_t b11, uint8_t b12, uint8_t b13, uint8_t b14, uint8_t b15) {
	(void)al; (void)b0;(void)b1;(void)b2;(void)b3;(void)b4;(void)b5;(void)b6;(void)b7;
	(void)b8;(void)b9;(void)b10;(void)b11;(void)b12;(void)b13;(void)b14;(void)b15;
	static const CFUUIDBytes k = {{0}};
	return &k;
}
#define IUnknownUUID CFUUIDGetConstantUUIDWithBytes(NULL,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)

typedef struct {
	Float64 mSampleRate;
	UInt32 mFormatID, mFormatFlags, mBytesPerPacket, mFramesPerPacket, mBytesPerFrame, mChannelsPerFrame, mBitsPerChannel, mReserved;
} AudioStreamBasicDescription;
typedef struct { Float64 mMinimum, mMaximum; } AudioValueRange;
typedef struct { Float64 mSampleTime; UInt64 mHostTime; Float64 mRateScalar; UInt64 mWordClockTime; UInt32 mFlags; } AudioTimeStamp;
enum {
	kAudioFormatLinearPCM = 'lpcm',
	kAudioFormatFlagIsSignedInteger = (1u << 2),
	kAudioFormatFlagIsPacked = (1u << 3),
};

typedef struct { uint32_t numer, denom; } mach_timebase_info_data_t;
extern void host_mach_timebase_info(mach_timebase_info_data_t *info);
extern UInt64 host_mach_absolute_time(void);
#define mach_timebase_info host_mach_timebase_info
#define mach_absolute_time host_mach_absolute_time

#define REDWOOD_AUDIO_DEVICE "/dev/redwood-audio"
#define REDWOOD_AUDIO_RATE 48000
#define REDWOOD_AUDIO_CHANNELS 2
#define REDWOOD_AUDIO_FRAME 4
struct redwood_audio_volume { uint32_t below; uint32_t muted; };
#define REDWOOD_AUDIO_SET_VOLUME _IOW('r', 1, struct redwood_audio_volume)

extern int host_open(const char *path, int flags);
extern int host_close(int fd);
extern ssize_t host_read(int fd, void *buf, size_t n);
extern ssize_t host_write(int fd, const void *buf, size_t n);
extern int host_ioctl(int fd, unsigned long req, ...);
extern int host_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen);
extern int host_access(const char *path, int mode);

#define open(p, f) host_open((p), (f))
#define close(fd) host_close((fd))
#define read(fd, b, n) host_read((fd), (b), (n))
#define write(fd, b, n) host_write((fd), (b), (n))
#define ioctl host_ioctl
#define sysctlbyname host_sysctlbyname
#define access(p, m) host_access((p), (m))

#endif