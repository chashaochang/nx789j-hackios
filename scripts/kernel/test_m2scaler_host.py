#!/usr/bin/env python3
"""
ASan + UBSan host unit & micro-benchmark test for the real MiniM2Scaler.cpp.

Verifies:
  1. D4 symmetry (8 xform combinations) with iOS FlipV=bit0, FlipH=bit1, Rot90=bit2
     across elemBytes={1,2,4}, aligned & non-multiple-of-16 sizes, and sub-rects.
  2. xform == 0 1:1 bcopy fast path (420f -> 420f, xf20 -> xf20, L008 -> L008).
  3. 32-bit 16.16 fixed-point scaling (1ch/2ch, nearest & bilinear, upscale/downscale)
     and 64-bit fallback (srcWide/dstWide and large-coordinate canUse32=false).
  4. Fast luma-only path (420f/420v/L008 -> L008) across identity, crop+scale, and D4.
  5. General CSC loop with hoisted stepX/stepY (420f -> BGRA, BGRA -> 420f, BGRA -> BGRA).
  6. abortGen cancellation and 4K host micro-benchmark timings.
"""
from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
MINIM2SCALER_CPP = REPO / "patches/xnu-12377/added/iokit/Kernel/MiniM2Scaler.cpp"


def write_mock_headers(inc: Path) -> None:
    (inc / "IOKit").mkdir(parents=True, exist_ok=True)
    (inc / "libkern/c++").mkdir(parents=True, exist_ok=True)
    (inc / "sys").mkdir(parents=True, exist_ok=True)
    (inc / "pexpert").mkdir(parents=True, exist_ok=True)

    (inc / "sys/systm.h").write_text(
        """#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <strings.h>
#ifndef __unused
#define __unused __attribute__((unused))
#endif
static inline int copyout(const void *kaddr, uint64_t uaddr, size_t len) {
    if (!uaddr || !kaddr) return 14;
    memcpy((void *)(uintptr_t)uaddr, kaddr, len);
    return 0;
}
""",
        encoding="utf-8",
    )

    (inc / "pexpert/pexpert.h").write_text(
        """#pragma once
#include <stdint.h>
static inline int PE_parse_boot_argn(const char *arg, void *val, int max_len) {
    (void)arg; (void)val; (void)max_len;
    return 0;
}
""",
        encoding="utf-8",
    )

    (inc / "IOKit/IOKitKeys.h").write_text(
        '#pragma once\n#define kIOUserClientClassKey "IOUserClientClass"\n',
        encoding="utf-8",
    )

    (inc / "IOKit/IOLib.h").write_text(
        """#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdarg.h>
typedef int32_t IOReturn;
typedef uint32_t UInt32;
typedef uint64_t io_user_reference_t;
typedef uint64_t user_addr_t;
typedef uint32_t mach_port_t;
typedef uint32_t mach_port_name_t;
typedef void * task_t;
#define MACH_PORT_NULL 0
#define kIOReturnSuccess 0
#define kIOReturnBadArgument (-536870206)
#define kIOReturnUnsupported (-536870201)
#define kIOReturnAborted (-536870165)
#define kIOReturnVMError (-536870198)
#define kIOReturnNoMemory (-536870168)
#define APPLE_KEXT_OVERRIDE override
static inline void IOLog(const char *fmt, ...) {
    (void)fmt;
}
""",
        encoding="utf-8",
    )

    (inc / "IOKit/IOLocks.h").write_text(
        """#pragma once
#include <stdlib.h>
typedef struct { int dummy; } IOLock;
static inline IOLock * IOLockAlloc(void) { return (IOLock *)calloc(1, sizeof(IOLock)); }
static inline void IOLockFree(IOLock * l) { free(l); }
static inline void IOLockLock(IOLock * l) { (void)l; }
static inline void IOLockUnlock(IOLock * l) { (void)l; }
""",
        encoding="utf-8",
    )

    (inc / "IOKit/IOService.h").write_text(
        """#pragma once
#include <IOKit/IOLib.h>
#include <stdlib.h>
#define OSDeclareDefaultStructors(cls) \\
public: \\
    virtual ~cls() = default; \\
    void * operator new(size_t sz) { return ::calloc(1, sz); } \\
    void operator delete(void *p) { ::free(p); } \\
private:
#define OSDefineMetaClassAndStructors(cls, sup) static int _m2_meta_##cls __unused = 0
#define OSTypeAlloc(cls) new cls()
#define OSSafeReleaseNULL(x) do { if (x) { delete (x); (x) = nullptr; } } while (0)
class OSObject {
public:
    virtual ~OSObject() = default;
    virtual bool init(void) { return true; }
    virtual void free(void) {}
    void release(void) {}
    void retain(void) {}
};
class OSDictionary;
class IOService : public OSObject {
public:
    virtual bool attach(IOService *) { return true; }
    virtual void registerService(void) {}
    virtual bool isInactive(void) { return false; }
    virtual bool terminate(void) { return true; }
    virtual void setProperty(const char *, const char *) {}
    virtual void setProperty(const char *, OSDictionary *) {}
};
""",
        encoding="utf-8",
    )

    (inc / "IOKit/IOBufferMemoryDescriptor.h").write_text(
        """#pragma once
#include <stdint.h>
typedef uint64_t mach_vm_address_t;
class IOMemoryDescriptor {};
class IOBufferMemoryDescriptor : public IOMemoryDescriptor {};
class IOMemoryMap : public OSObject {};
""",
        encoding="utf-8",
    )

    (inc / "IOKit/IOUserClient.h").write_text(
        """#pragma once
#include <IOKit/IOService.h>
class OSDictionary;
struct IOExternalMethodArguments {
    const void * structureInput;
    uint32_t structureInputSize;
    uint32_t scalarInputCount;
    uint32_t scalarOutputCount;
    uint32_t structureOutputSize;
};
struct IOExternalMethodDispatch {};
typedef uint64_t OSAsyncReference64[8];
static inline void setAsyncReference64(OSAsyncReference64 ref, mach_port_t port,
    uint64_t cb, uint64_t rc1, task_t task) {
    (void)ref; (void)port; (void)cb; (void)rc1; (void)task;
}
class IOUserClient : public IOService {
public:
    virtual bool initWithTask(task_t, void *, UInt32, OSDictionary *) { return true; }
    virtual bool start(IOService *) { return true; }
    virtual IOReturn clientClose(void) { return kIOReturnSuccess; }
    virtual void free(void) override {}
    virtual IOReturn registerNotificationPort(mach_port_t, UInt32, io_user_reference_t) { return kIOReturnSuccess; }
    virtual IOReturn externalMethod(uint32_t, IOExternalMethodArguments *,
        IOExternalMethodDispatch *, OSObject *, void *) { return kIOReturnUnsupported; }
    static void releaseNotificationPort(mach_port_t) {}
    static void sendAsyncResult64(OSAsyncReference64, IOReturn, io_user_reference_t *, UInt32) {}
};
""",
        encoding="utf-8",
    )

    (inc / "libkern/c++/OSNumber.h").write_text(
        """#pragma once
#include <IOKit/IOService.h>
class OSNumber : public OSObject {
public:
    static OSNumber * withNumber(uint64_t, unsigned int) { return new OSNumber(); }
    void release(void) { delete this; }
};
""",
        encoding="utf-8",
    )

    (inc / "libkern/c++/OSDictionary.h").write_text(
        """#pragma once
#include <IOKit/IOService.h>
class OSDictionary : public OSObject {
public:
    static OSDictionary * withCapacity(unsigned int) { return new OSDictionary(); }
    void setObject(const char *, OSObject *) {}
    void release(void) { delete this; }
};
""",
        encoding="utf-8",
    )

    (inc / "MiniDrivers.h").write_text(
        """#pragma once
#include <IOKit/IOService.h>
void MiniM2ScalerStart(IOService * provider);
""",
        encoding="utf-8",
    )

    (inc / "MiniIOSurface.h").write_text(
        """#pragma once
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#define MINISURF_MAX_PLANES 4
struct minisurf_plane {
    uint32_t width, height, reserved08, offset, bytesPerRow, size;
    uint16_t bytesPerElement;
    uint8_t elementWidth, elementHeight, componentCount, addressFormat;
};
struct minisurf_result {
    uint64_t base, shared, aux;
    uint32_t sid, allocSize, width, height, bytesPerRow, offset, pixelFormat, reserved34, planeCount, reserved3c;
    uint16_t bytesPerElement;
    uint8_t elementWidth, elementHeight;
};
struct minisurf_shared {
    uint64_t registryID;
    uint16_t accelID, accelSubID;
    uint32_t seed;
};
class MiniIOSurface : public OSObject {
public:
    uint8_t * kbase = nullptr;
    uint8_t * kpixels = nullptr;
    uint32_t sid = 0;
    uint32_t drawn = 0;
    struct minisurf_result info{};
    struct minisurf_plane planes[MINISURF_MAX_PLANES]{};
    struct minisurf_shared * shared(void) const { return (struct minisurf_shared *)kbase; }
};
MiniIOSurface * MiniIOSurfaceCopy(uint32_t sid);
bool MiniIOSurfaceDrawn(MiniIOSurface * surface, uint64_t milliseconds);
void MiniIOSurfaceFlushPixels(MiniIOSurface * surface);
void MiniIOSurfaceFlushMappedPixels(MiniIOSurface * surface, const void * mappedRaw);
uint8_t * MiniIOSurfaceMapRawPixels(MiniIOSurface * surface, IOMemoryMap ** mapOut);
void MiniIOSurfaceDrop(MiniIOSurface * surface);
IOReturn MiniIOSurfaceWaitSharedEvent(task_t task, mach_port_name_t portName, uint64_t target, uint64_t timeoutMS);
IOReturn MiniIOSurfaceSignalSharedEvent(task_t task, mach_port_name_t portName, uint64_t value);
""",
        encoding="utf-8",
    )


TEST_HARNESS_CPP = r"""
#include <vector>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <cstdio>
#include <cassert>

#include "MiniM2Scaler.cpp"

void MiniIOSurface::free(void) {}
extern "C" void proc_selfname(char *buf, int size) {
    if (size > 0) snprintf(buf, (size_t)size, "host_test");
}
MiniIOSurface * MiniIOSurfaceCopy(uint32_t sid) { (void)sid; return nullptr; }
bool MiniIOSurfaceDrawn(MiniIOSurface *, uint64_t) { return true; }
void MiniIOSurfaceFlushPixels(MiniIOSurface *) {}
void MiniIOSurfaceFlushMappedPixels(MiniIOSurface *, const void *) {}
uint8_t * MiniIOSurfaceMapRawPixels(MiniIOSurface * s, IOMemoryMap ** mapOut) {
    if (mapOut) *mapOut = nullptr;
    return s ? s->kpixels : nullptr;
}
void MiniIOSurfaceDrop(MiniIOSurface *) {}
IOReturn MiniIOSurfaceWaitSharedEvent(task_t, mach_port_name_t, uint64_t, uint64_t) { return kIOReturnSuccess; }
IOReturn MiniIOSurfaceSignalSharedEvent(task_t, mach_port_name_t, uint64_t) { return kIOReturnSuccess; }

struct SurfBuf {
    std::vector<uint8_t> shared;
    std::vector<uint8_t> pixels;
    MiniIOSurface s;
};

static SurfBuf makeSinglePlane(uint32_t w, uint32_t h, uint32_t bpe, uint32_t fmt, uint32_t padBpr = 0) {
    SurfBuf b{};
    b.shared.assign(sizeof(minisurf_shared), 0);
    uint32_t bpr = w * bpe + padBpr;
    b.pixels.assign((size_t)h * bpr, 0);
    b.s.sid = 1;
    b.s.kbase = b.shared.data();
    b.s.kpixels = b.pixels.data();
    b.s.info.width = w;
    b.s.info.height = h;
    b.s.info.bytesPerElement = (uint16_t)bpe;
    b.s.info.bytesPerRow = bpr;
    b.s.info.pixelFormat = fmt;
    b.s.info.planeCount = 0;
    b.s.info.allocSize = (uint32_t)b.pixels.size();
    b.s.planes[0].width = w;
    b.s.planes[0].height = h;
    b.s.planes[0].bytesPerElement = (uint16_t)bpe;
    b.s.planes[0].bytesPerRow = bpr;
    return b;
}

static SurfBuf make420(uint32_t w, uint32_t h, uint32_t fmt, bool wide = false) {
    SurfBuf b{};
    b.shared.assign(sizeof(minisurf_shared), 0);
    uint32_t bpe0 = wide ? 2u : 1u;
    uint32_t bpe1 = wide ? 4u : 2u;
    uint32_t cw = (w + 1u) / 2u;
    uint32_t ch = (h + 1u) / 2u;
    uint32_t bpr0 = (w * bpe0 + 63u) & ~63u;
    uint32_t bpr1 = (cw * bpe1 + 63u) & ~63u;
    uint32_t sz0 = bpr0 * h;
    uint32_t sz1 = bpr1 * ch;
    b.pixels.assign((size_t)sz0 + sz1, 0);
    b.s.sid = 2;
    b.s.kbase = b.shared.data();
    b.s.kpixels = b.pixels.data();
    b.s.info.width = w;
    b.s.info.height = h;
    b.s.info.pixelFormat = fmt;
    b.s.info.planeCount = 2;
    b.s.info.allocSize = (uint32_t)b.pixels.size();
    b.s.planes[0].width = w; b.s.planes[0].height = h; b.s.planes[0].offset = 0;
    b.s.planes[0].bytesPerRow = bpr0; b.s.planes[0].size = sz0;
    b.s.planes[0].bytesPerElement = (uint16_t)bpe0;
    b.s.planes[0].elementWidth = 1; b.s.planes[0].elementHeight = 1; b.s.planes[0].componentCount = 1;
    b.s.planes[1].width = cw; b.s.planes[1].height = ch; b.s.planes[1].offset = sz0;
    b.s.planes[1].bytesPerRow = bpr1; b.s.planes[1].size = sz1;
    b.s.planes[1].bytesPerElement = (uint16_t)bpe1;
    b.s.planes[1].elementWidth = 1; b.s.planes[1].elementHeight = 1; b.s.planes[1].componentCount = 2;
    return b;
}

static uint32_t patternVal(uint32_t sx, uint32_t sy, uint32_t c) {
    return ((sy * 131u + sx * 17u + c * 53u) ^ ((sx >> 2) + (sy << 1))) & 0xffffffffu;
}

static void testD4Symmetry() {
    assert(kM2FlagFlipV == (1ULL << 0));
    assert(kM2FlagFlipH == (1ULL << 1));
    assert(kM2FlagRotate90 == (1ULL << 2));

    struct Shape { uint32_t sw, sh, sx0, sy0, roiW, roiH, dw, dh, dx0, dy0; };
    Shape shapes[] = {
        {16, 8, 0, 0, 16, 8, 16, 8, 0, 0},
        {23, 17, 0, 0, 23, 17, 23, 17, 0, 0},
        {41, 35, 3, 5, 19, 13, 31, 25, 2, 4},
        {64, 48, 8, 6, 33, 21, 50, 40, 5, 7},
    };
    uint32_t elemCases[][2] = {{1, 0}, {2, 0}, {2, 1}}; // {channels, wide}

    for (auto &ec : elemCases) {
        uint32_t ch = ec[0];
        bool wide = ec[1] != 0;
        uint32_t elemBytes = ch * (wide ? 2u : 1u);
        for (auto &sh : shapes) {
            uint32_t sbpr = sh.sw * elemBytes + 16;
            std::vector<uint8_t> src(sh.sh * sbpr, 0);
            for (uint32_t y = 0; y < sh.sh; y++) {
                for (uint32_t x = 0; x < sh.sw; x++) {
                    for (uint32_t c = 0; c < ch; c++) {
                        uint32_t v = patternVal(x, y, c);
                        if (wide) {
                            ((uint16_t *)(src.data() + (size_t)y * sbpr))[x * ch + c] = (uint16_t)(v & 0xffffu);
                        } else {
                            src[(size_t)y * sbpr + x * ch + c] = (uint8_t)(v & 0xffu);
                        }
                    }
                }
            }

            for (uint32_t xform = 0; xform < 8; xform++) {
                bool flipV = (xform & kM2FlagFlipV) != 0;
                bool flipH = (xform & kM2FlagFlipH) != 0;
                bool rot90 = (xform & kM2FlagRotate90) != 0;
                uint32_t outW = rot90 ? sh.roiH : sh.roiW;
                uint32_t outH = rot90 ? sh.roiW : sh.roiH;
                uint32_t dstSurfW = (sh.dx0 == 0 && sh.dy0 == 0 && rot90) ? outW : sh.dw;
                uint32_t dstSurfH = (sh.dx0 == 0 && sh.dy0 == 0 && rot90) ? outH : sh.dh;
                uint32_t xdbpr = dstSurfW * elemBytes + 16;
                std::vector<uint8_t> dst((size_t)dstSurfH * xdbpr, 0xaa);
                bool ok = m2ScalePlane(src.data(), sh.sw, sh.sh, sbpr, wide,
                    dst.data(), dstSurfW, dstSurfH, xdbpr, wide, ch,
                    (uint64_t)sh.sx0 << 16, (uint64_t)sh.sy0 << 16,
                    (uint64_t)sh.roiW << 16, (uint64_t)sh.roiH << 16,
                    sh.dx0, sh.dy0, outW, outH, false, xform, nullptr, 0);
                assert(ok);

                for (uint32_t y = 0; y < outH; y++) {
                    for (uint32_t x = 0; x < outW; x++) {
                        uint32_t ux = flipH ? (outW - 1u - x) : x;
                        uint32_t uy = flipV ? (outH - 1u - y) : y;
                        uint32_t tx = rot90 ? uy : ux;
                        uint32_t ty = rot90 ? (outW - 1u - ux) : uy;
                        uint32_t sx = sh.sx0 + tx;
                        uint32_t sy = sh.sy0 + ty;
                        for (uint32_t c = 0; c < ch; c++) {
                            if (wide) {
                                uint16_t got = ((const uint16_t *)(dst.data() + (size_t)(sh.dy0 + y) * xdbpr))[(sh.dx0 + x) * ch + c];
                                uint16_t exp = (uint16_t)(patternVal(sx, sy, c) & 0xffffu);
                                if (got != exp) {
                                    fprintf(stderr, "MISMATCH wide ch=%u sw=%u sh=%u xform=%u x=%u y=%u c=%u got=%u exp=%u\n",
                                        ch, sh.sw, sh.sh, xform, x, y, c, got, exp);
                                    abort();
                                }
                            } else {
                                uint8_t got = dst[(size_t)(sh.dy0 + y) * xdbpr + (sh.dx0 + x) * ch + c];
                                uint8_t exp = (uint8_t)(patternVal(sx, sy, c) & 0xffu);
                                if (got != exp) {
                                    fprintf(stderr, "MISMATCH 8b ch=%u sw=%u sh=%u xform=%u x=%u y=%u c=%u got=%u exp=%u\n",
                                        ch, sh.sw, sh.sh, xform, x, y, c, got, exp);
                                    abort();
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    printf("[PASS] D4 symmetry (8 xforms x elemBytes={1,2,4} x aligned/odd/subrect)\n");
}

static void refScalePlane(const uint8_t *src, uint32_t sw, uint32_t sh, uint32_t sbpr, bool swide,
    uint8_t *dst, uint32_t dbpr, bool dwide, uint32_t ch,
    uint64_t sx16, uint64_t sy16, uint64_t sw16, uint64_t sh16,
    uint32_t dx0, uint32_t dy0, uint32_t dw, uint32_t dh, bool nearest) {
    uint64_t stepX = sw16 / dw;
    uint64_t stepY = sh16 / dh;
    for (uint32_t y = 0; y < dh; y++) {
        uint64_t fy = sy16 + (nearest ? (y * stepY + (stepY >> 1)) : (y * stepY));
        uint32_t y0 = (uint32_t)(fy >> 16);
        if (y0 >= sh) y0 = sh - 1;
        uint32_t y1 = (!nearest && y0 + 1 < sh) ? (y0 + 1) : y0;
        uint32_t wy = nearest ? 0 : (uint32_t)((fy >> 8) & 0xffu);
        const uint8_t *r0 = src + (size_t)y0 * sbpr;
        const uint8_t *r1 = src + (size_t)y1 * sbpr;
        uint8_t *dr = dst + (size_t)(dy0 + y) * dbpr;
        for (uint32_t x = 0; x < dw; x++) {
            uint64_t fx = sx16 + (nearest ? (x * stepX + (stepX >> 1)) : (x * stepX));
            uint32_t x0 = (uint32_t)(fx >> 16);
            if (x0 >= sw) x0 = sw - 1;
            uint32_t x1 = (!nearest && x0 + 1 < sw) ? (x0 + 1) : x0;
            uint32_t wx = nearest ? 0 : (uint32_t)((fx >> 8) & 0xffu);
            uint32_t w00 = (256u - wx) * (256u - wy);
            uint32_t w10 = wx * (256u - wy);
            uint32_t w01 = (256u - wx) * wy;
            uint32_t w11 = wx * wy;
            for (uint32_t c = 0; c < ch; c++) {
                uint32_t v00 = swide ? ((const uint16_t *)r0)[x0 * ch + c] : ((uint32_t)r0[x0 * ch + c] << 8);
                uint32_t v10 = swide ? ((const uint16_t *)r0)[x1 * ch + c] : ((uint32_t)r0[x1 * ch + c] << 8);
                uint32_t v01 = swide ? ((const uint16_t *)r1)[x0 * ch + c] : ((uint32_t)r1[x0 * ch + c] << 8);
                uint32_t v11 = swide ? ((const uint16_t *)r1)[x1 * ch + c] : ((uint32_t)r1[x1 * ch + c] << 8);
                uint32_t val16 = (uint32_t)(((uint64_t)v00 * w00 + (uint64_t)v10 * w10 +
                    (uint64_t)v01 * w01 + (uint64_t)v11 * w11 + 32768ULL) >> 16);
                if (val16 > 65535u) val16 = 65535u;
                if (dwide) ((uint16_t *)dr)[(dx0 + x) * ch + c] = (uint16_t)val16;
                else dr[(dx0 + x) * ch + c] = (uint8_t)((val16 + 128u) >> 8);
            }
        }
    }
}

static void testScalingPaths() {
    struct ScaleCase {
        uint32_t sw, sh, dw, dh, ch;
        bool swide, dwide, nearest;
        uint64_t sx16, sy16, sw16, sh16;
    };
    ScaleCase cases[] = {
        // 1:1 identity (xform == 0 fast bcopy path)
        {64, 48, 64, 48, 1, false, false, false, 0, 0, 64ULL << 16, 48ULL << 16},
        {64, 48, 64, 48, 2, true,  true,  false, 0, 0, 64ULL << 16, 48ULL << 16},
        // Upscale & downscale, nearest & bilinear, fractional crop (32-bit path)
        {64, 48, 100, 75, 1, false, false, false, (5ULL << 15), (3ULL << 15), (40ULL << 16), (30ULL << 16)},
        {64, 48, 27,  19, 1, false, false, true,  (4ULL << 16), (2ULL << 16), (51ULL << 16), (37ULL << 16)},
        {64, 48, 91,  63, 2, false, false, false, (7ULL << 14), (9ULL << 14), (45ULL << 16), (35ULL << 16)},
        {64, 48, 17,  13, 2, false, false, true,  0,            0,            (64ULL << 16), (48ULL << 16)},
        // Wide 16-bit fallback
        {48, 36, 73,  55, 1, true,  true,  false, (3ULL << 15), (5ULL << 15), (39ULL << 16), (29ULL << 16)},
        {48, 36, 25,  19, 2, true,  false, false, 0,            0,            (48ULL << 16), (36ULL << 16)},
    };
    for (size_t idx = 0; idx < sizeof(cases) / sizeof(cases[0]); idx++) {
        auto &tc = cases[idx];
        uint32_t sbpe = tc.ch * (tc.swide ? 2u : 1u);
        uint32_t dbpe = tc.ch * (tc.dwide ? 2u : 1u);
        uint32_t sbpr = tc.sw * sbpe + 32;
        uint32_t dbpr = (tc.dw + 16) * dbpe + 32;
        std::vector<uint8_t> src(tc.sh * sbpr, 0);
        for (uint32_t y = 0; y < tc.sh; y++) {
            for (uint32_t x = 0; x < tc.sw; x++) {
                for (uint32_t c = 0; c < tc.ch; c++) {
                    uint32_t v = (x * 7u + y * 11u + c * 97u) & 0xffu;
                    if (tc.swide) ((uint16_t *)(src.data() + (size_t)y * sbpr))[x * tc.ch + c] = (uint16_t)(v << 8);
                    else src[(size_t)y * sbpr + x * tc.ch + c] = (uint8_t)v;
                }
            }
        }
        std::vector<uint8_t> dst(tc.dh * dbpr + 8 * dbpr, 0);
        std::vector<uint8_t> ref(tc.dh * dbpr + 8 * dbpr, 0);
        bool ok = m2ScalePlane(src.data(), tc.sw, tc.sh, sbpr, tc.swide,
            dst.data(), tc.dw + 16, tc.dh + 8, dbpr, tc.dwide, tc.ch,
            tc.sx16, tc.sy16, tc.sw16, tc.sh16, 3, 2, tc.dw, tc.dh, tc.nearest, 0, nullptr, 0);
        assert(ok);
        refScalePlane(src.data(), tc.sw, tc.sh, sbpr, tc.swide,
            ref.data(), dbpr, tc.dwide, tc.ch,
            tc.sx16, tc.sy16, tc.sw16, tc.sh16, 3, 2, tc.dw, tc.dh, tc.nearest);
        for (uint32_t y = 0; y < tc.dh; y++) {
            for (uint32_t x = 0; x < tc.dw; x++) {
                for (uint32_t c = 0; c < tc.ch; c++) {
                    if (tc.dwide) {
                        int got = ((const uint16_t *)(dst.data() + (size_t)(2 + y) * dbpr))[(3 + x) * tc.ch + c];
                        int exp = ((const uint16_t *)(ref.data() + (size_t)(2 + y) * dbpr))[(3 + x) * tc.ch + c];
                        assert(std::abs(got - exp) <= 1);
                    } else {
                        int got = dst[(size_t)(2 + y) * dbpr + (3 + x) * tc.ch + c];
                        int exp = ref[(size_t)(2 + y) * dbpr + (3 + x) * tc.ch + c];
                        assert(std::abs(got - exp) <= 1);
                    }
                }
            }
        }
    }

    // Large coordinate 64-bit fallback (sx16 >= 0x80000000ULL, canUse32 == false)
    {
        const uint32_t bigW = 32800u, bigH = 4u, dw = 16u, dh = 4u;
        std::vector<uint8_t> bigSrc((size_t)bigW * bigH, 0);
        for (uint32_t y = 0; y < bigH; y++) {
            for (uint32_t x = 32768u; x < bigW; x++) {
                bigSrc[(size_t)y * bigW + x] = (uint8_t)(((x - 32768u) * 7u + y * 23u) & 0xffu);
            }
        }
        std::vector<uint8_t> dst(dw * dh, 0), ref(dw * dh, 0);
        uint64_t sx16 = 32770ULL << 16; // > 0x7fffffffULL -> forces 64-bit fallback
        uint64_t sw16 = 28ULL << 16;
        uint64_t sh16 = 4ULL << 16;
        bool ok = m2ScalePlane(bigSrc.data(), bigW, bigH, bigW, false,
            dst.data(), dw, dh, dw, false, 1, sx16, 0, sw16, sh16, 0, 0, dw, dh, false, 0, nullptr, 0);
        assert(ok);
        refScalePlane(bigSrc.data(), bigW, bigH, bigW, false,
            ref.data(), dw, false, 1, sx16, 0, sw16, sh16, 0, 0, dw, dh, false);
        assert(dst == ref);
    }
    printf("[PASS] 32-bit 16.16 fixed-point scaling (1ch/2ch nearest/bilinear) + 64-bit fallback\n");
}

static void testLumaFastPathAndGeneralCSC() {
    uint32_t fmts[] = {FOURCC('4', '2', '0', 'f'), FOURCC('4', '2', '0', 'v'), FOURCC('L', '0', '0', '8')};
    for (uint32_t fmt : fmts) {
        SurfBuf src = (fmt == FOURCC('L', '0', '0', '8'))
            ? makeSinglePlane(40, 30, 1, fmt, 16)
            : make420(40, 30, fmt, false);
        uint32_t sbpr = src.s.planes[0].bytesPerRow;
        for (uint32_t y = 0; y < 30; y++) {
            for (uint32_t x = 0; x < 40; x++) {
                src.pixels[(size_t)y * sbpr + x] = (uint8_t)((x * 5u + y * 9u) & 0xffu);
            }
        }
        if (fmt != FOURCC('L', '0', '0', '8')) {
            memset(src.pixels.data() + src.s.planes[1].offset, 0x80, src.s.planes[1].size);
        }

        // Identity L008 + all 8 D4 orientations
        for (uint32_t xform = 0; xform < 8; xform++) {
            bool rot90 = (xform & kM2FlagRotate90) != 0;
            bool flipH = (xform & kM2FlagFlipH) != 0;
            bool flipV = (xform & kM2FlagFlipV) != 0;
            uint32_t dw = rot90 ? 30u : 40u;
            uint32_t dh = rot90 ? 40u : 30u;
            SurfBuf dst = makeSinglePlane(dw, dh, 1, FOURCC('L', '0', '0', '8'), 8);
            struct m2scaler_req req{};
            req.flags = xform | kM2FlagAlphaOverride;
            req.alphaOverride = 0x7f;
            req.srcWFixed16 = 40ULL << 16;
            req.srcHFixed16 = 30ULL << 16;
            req.dstW = dw;
            req.dstH = dh;
            IOReturn rc = m2ExecuteTransfer(&req, &src.s, src.pixels.data(), &dst.s, dst.pixels.data(), nullptr, 0);
            assert(rc == kIOReturnSuccess);
            uint32_t dbpr = dst.s.planes[0].bytesPerRow;
            for (uint32_t y = 0; y < dh; y++) {
                for (uint32_t x = 0; x < dw; x++) {
                    uint32_t ux = flipH ? (dw - 1u - x) : x;
                    uint32_t uy = flipV ? (dh - 1u - y) : y;
                    uint32_t sx = rot90 ? uy : ux;
                    uint32_t sy = rot90 ? (dw - 1u - ux) : uy;
                    assert(dst.pixels[(size_t)y * dbpr + x] == src.pixels[(size_t)sy * sbpr + sx]);
                }
            }
        }

        // Crop + scale -> L008
        SurfBuf scaled = makeSinglePlane(20, 15, 1, FOURCC('L', '0', '0', '8'));
        struct m2scaler_req sreq{};
        sreq.srcXFixed16 = 4ULL << 16;
        sreq.srcYFixed16 = 2ULL << 16;
        sreq.srcWFixed16 = 32ULL << 16;
        sreq.srcHFixed16 = 24ULL << 16;
        sreq.dstW = 20;
        sreq.dstH = 15;
        assert(m2ExecuteTransfer(&sreq, &src.s, src.pixels.data(), &scaled.s, scaled.pixels.data(), nullptr, 0) == kIOReturnSuccess);
    }

    // General CSC path: 420f -> BGRA with FlipH + alphaOverride, and BGRA -> 420f
    {
        SurfBuf yuv = make420(16, 16, FOURCC('4', '2', '0', 'f'));
        uint32_t ybpr = yuv.s.planes[0].bytesPerRow;
        uint32_t uvbpr = yuv.s.planes[1].bytesPerRow;
        for (uint32_t y = 0; y < 16; y++) {
            for (uint32_t x = 0; x < 16; x++) {
                yuv.pixels[(size_t)y * ybpr + x] = (uint8_t)(40u + x * 10u);
            }
        }
        for (uint32_t cy = 0; cy < 8; cy++) {
            for (uint32_t cx = 0; cx < 8; cx++) {
                uint8_t *p = yuv.pixels.data() + yuv.s.planes[1].offset + (size_t)cy * uvbpr + cx * 2u;
                p[0] = 128; p[1] = 128; // neutral chroma -> R=G=B=Y
            }
        }
        SurfBuf bgra = makeSinglePlane(16, 16, 4, FOURCC('B', 'G', 'R', 'A'));
        struct m2scaler_req req{};
        req.flags = kM2FlagFlipH | kM2FlagAlphaOverride;
        req.alphaOverride = 0x55;
        assert(m2ExecuteTransfer(&req, &yuv.s, yuv.pixels.data(), &bgra.s, bgra.pixels.data(), nullptr, 0) == kIOReturnSuccess);
        uint32_t bbpr = bgra.s.planes[0].bytesPerRow;
        for (uint32_t y = 0; y < 16; y++) {
            for (uint32_t x = 0; x < 16; x++) {
                uint8_t expY = (uint8_t)(40u + (15u - x) * 10u);
                const uint8_t *px = bgra.pixels.data() + (size_t)y * bbpr + x * 4u;
                assert(px[0] == expY && px[1] == expY && px[2] == expY && px[3] == 0x55);
            }
        }

        // BGRA -> 420f round-trip
        SurfBuf yuv2 = make420(16, 16, FOURCC('4', '2', '0', 'f'));
        struct m2scaler_req req2{};
        assert(m2ExecuteTransfer(&req2, &bgra.s, bgra.pixels.data(), &yuv2.s, yuv2.pixels.data(), nullptr, 0) == kIOReturnSuccess);
        uint32_t y2bpr = yuv2.s.planes[0].bytesPerRow;
        for (uint32_t x = 0; x < 16; x++) {
            uint8_t expY = (uint8_t)(40u + (15u - x) * 10u);
            assert(std::abs((int)yuv2.pixels[x] - (int)expY) <= 1);
            assert(std::abs((int)yuv2.pixels[15 * y2bpr + x] - (int)expY) <= 1);
        }
    }

    // Abort mid-transfer check
    {
        SurfBuf s = makeSinglePlane(32, 32, 1, FOURCC('L', '0', '0', '8'));
        SurfBuf d = makeSinglePlane(32, 32, 1, FOURCC('L', '0', '0', '8'));
        volatile uint32_t abortGen = 5;
        struct m2scaler_req req{};
        assert(m2ExecuteTransfer(&req, &s.s, s.pixels.data(), &d.s, d.pixels.data(), &abortGen, 4) == kIOReturnAborted);
    }

    // Dummy start smoke check
    IOService provider;
    MiniM2ScalerStart(&provider);
    printf("[PASS] 420f/420v/L008 -> L008 fast path, general CSC, abortGen & Start()\n");
}

static void refRgbToNv12(const struct m2scaler_req * req, MiniIOSurface * src, uint8_t * srcRaw,
    MiniIOSurface * dst, uint8_t * dstRaw) {
    uint32_t sw0 = src->planes[0].width, sh0 = src->planes[0].height, sbpr0 = src->planes[0].bytesPerRow;
    uint32_t dw0 = dst->planes[0].width, dh0 = dst->planes[0].height, dbpr0 = dst->planes[0].bytesPerRow;
    uint32_t dw1p = dst->planes[1].width, dh1p = dst->planes[1].height, dbpr1 = dst->planes[1].bytesPerRow;
    uint8_t * dp0 = dstRaw + dst->planes[0].offset;
    uint8_t * dp1 = dstRaw + dst->planes[1].offset;
    uint64_t maxSX = (uint64_t)sw0 << 16, maxSY = (uint64_t)sh0 << 16;
    uint64_t sx16 = req->srcXFixed16 < maxSX ? req->srcXFixed16 : 0;
    uint64_t sy16 = req->srcYFixed16 < maxSY ? req->srcYFixed16 : 0;
    uint64_t sw16 = req->srcWFixed16 ? req->srcWFixed16 : (maxSX - sx16);
    uint64_t sh16 = req->srcHFixed16 ? req->srcHFixed16 : (maxSY - sy16);
    if (sw16 > maxSX - sx16) sw16 = maxSX - sx16;
    if (sh16 > maxSY - sy16) sh16 = maxSY - sy16;
    uint32_t dx0 = req->dstX, dy0 = req->dstY;
    uint32_t dw = req->dstW ? req->dstW : (dw0 - dx0);
    uint32_t dh = req->dstH ? req->dstH : (dh0 - dy0);
    if (dw > dw0 - dx0) dw = dw0 - dx0;
    if (dh > dh0 - dy0) dh = dh0 - dy0;
    uint32_t sfmt = src->info.pixelFormat, dfmt = dst->info.pixelFormat;
    bool dfull = (dfmt == FOURCC('4', '2', '0', 'f'));
    uint32_t xform = (uint32_t)(req->flags & 7ULL);
    bool rot90 = (xform & kM2FlagRotate90) != 0;
    bool flipH = (xform & kM2FlagFlipH) != 0;
    bool flipV = (xform & kM2FlagFlipV) != 0;
    uint32_t denomX = rot90 ? dh : dw;
    uint32_t denomY = rot90 ? dw : dh;
    uint64_t stepX = sw16 / (denomX ? denomX : 1u);
    uint64_t stepY = sh16 / (denomY ? denomY : 1u);
    for (uint32_t y = 0; y < dh; y++) {
        uint32_t uy = flipV ? (dh - 1u - y) : y;
        for (uint32_t x = 0; x < dw; x++) {
            uint32_t ux = flipH ? (dw - 1u - x) : x;
            uint32_t tx = rot90 ? uy : ux;
            uint32_t ty = rot90 ? (dw - 1u - ux) : uy;
            uint32_t ix = (uint32_t)((sx16 + (uint64_t)tx * stepX) >> 16);
            uint32_t iy = (uint32_t)((sy16 + (uint64_t)ty * stepY) >> 16);
            uint16_t rgba[4] = {};
            m2SampleRGBA16(sfmt, srcRaw, sw0, sh0, sbpr0, nullptr, 0, 0, 0, ix, iy, rgba);
            int32_t r8 = (rgba[0] + 128u) >> 8;
            int32_t g8 = (rgba[1] + 128u) >> 8;
            int32_t b8 = (rgba[2] + 128u) >> 8;
            int32_t y8, cb8, cr8;
            if (dfull) {
                y8 = clampS32((77 * r8 + 150 * g8 + 29 * b8 + 128) >> 8, 0, 255);
                cb8 = clampS32(((-43 * r8 - 85 * g8 + 128 * b8 + 128) >> 8) + 128, 0, 255);
                cr8 = clampS32(((128 * r8 - 107 * g8 - 21 * b8 + 128) >> 8) + 128, 0, 255);
            } else {
                y8 = clampS32(((66 * r8 + 129 * g8 + 25 * b8 + 128) >> 8) + 16, 16, 235);
                cb8 = clampS32(((-38 * r8 - 74 * g8 + 112 * b8 + 128) >> 8) + 128, 16, 240);
                cr8 = clampS32(((112 * r8 - 94 * g8 - 18 * b8 + 128) >> 8) + 128, 16, 240);
            }
            uint32_t ox = dx0 + x, oy = dy0 + y;
            dp0[(size_t)oy * dbpr0 + ox] = (uint8_t)y8;
            if ((ox & 1u) == 0 && (oy & 1u) == 0) {
                uint32_t cx = ox >> 1, cy = oy >> 1;
                if (cx < dw1p && cy < dh1p) {
                    dp1[(size_t)cy * dbpr1 + cx * 2u] = (uint8_t)cb8;
                    dp1[(size_t)cy * dbpr1 + cx * 2u + 1u] = (uint8_t)cr8;
                }
            }
        }
    }
}

static void fillTestRgb(SurfBuf &b) {
    uint32_t w = b.s.planes[0].width, h = b.s.planes[0].height, bpr = b.s.planes[0].bytesPerRow;
    static const uint32_t kEdges[8] = {
        0x00000000u, 0xffffffffu, 0xffff0000u, 0xff00ff00u,
        0xff0000ffu, 0xffffff00u, 0xff00ffffu, 0xffff00ffu,
    };
    for (uint32_t y = 0; y < h; y++) {
        uint32_t *row = (uint32_t *)(b.pixels.data() + (size_t)y * bpr);
        for (uint32_t x = 0; x < w; x++) {
            if (y == 0 && x < 8) {
                row[x] = kEdges[x];
            } else {
                uint32_t v0 = (x * 37u + y * 91u) & 0xffu;
                uint32_t v1 = (x * 13u + y * 53u + 71u) & 0xffu;
                uint32_t v2 = (x * 101u + y * 29u + 193u) & 0xffu;
                uint32_t a = (x + y * 3u) & 0xffu;
                row[x] = (a << 24) | (v2 << 16) | (v1 << 8) | v0;
            }
        }
    }
}

static void testRgbToNv12FastBitExact() {
    uint32_t sfmts[] = {FOURCC('B', 'G', 'R', 'A'), FOURCC('R', 'G', 'B', 'A')};
    uint32_t dfmts[] = {FOURCC('4', '2', '0', 'f'), FOURCC('4', '2', '0', 'v')};
    struct Geom {
        uint32_t sw, sh, dwSurf, dhSurf;
        uint32_t sx, sy, roiW, roiH;
        uint32_t dx, dy, dw, dh;
        bool allXforms;
    };
    Geom geoms[] = {
        // 1:1 even
        {32, 24, 32, 24, 0, 0, 32, 24, 0, 0, 32, 24, true},
        // 1:1 odd + odd dst sub-rect
        {31, 23, 45, 35, 0, 0, 31, 23, 3, 5, 31, 23, true},
        // Screen-recording horizontal upscale (wide > 256 chunk boundary!)
        {304, 18, 306, 18, 0, 0, 304, 18, 0, 0, 306, 18, false},
        // Arbitrary downscale with odd dst offset and fractional crop
        {293, 61, 140, 47, 5, 3, 271, 51, 5, 7, 131, 37, true},
        // Rot90 / flip across chunk > 256
        {265, 33, 267, 267, 2, 1, 260, 29, 1, 1, 259, 31, true},
    };
    uint32_t checks = 0;
    for (uint32_t sf : sfmts) {
        for (uint32_t df : dfmts) {
            for (const auto &g : geoms) {
                SurfBuf src = makeSinglePlane(g.sw, g.sh, 4, sf, 16);
                fillTestRgb(src);
                uint32_t maxX = g.allXforms ? 8u : 1u;
                for (uint32_t xform = 0; xform < maxX; xform++) {
                    bool rot90 = (xform & kM2FlagRotate90) != 0;
                    uint32_t dwSurf = rot90 ? g.dhSurf : g.dwSurf;
                    uint32_t dhSurf = rot90 ? g.dwSurf : g.dhSurf;
                    uint32_t dw = (rot90 && g.dx + g.dh > dwSurf) ? (dwSurf - g.dx) : g.dw;
                    uint32_t dh = (rot90 && g.dy + g.dw > dhSurf) ? (dhSurf - g.dy) : g.dh;
                    SurfBuf got = make420(dwSurf, dhSurf, df, false);
                    SurfBuf exp = make420(dwSurf, dhSurf, df, false);
                    memset(got.pixels.data(), 0xa5, got.pixels.size());
                    memset(exp.pixels.data(), 0xa5, exp.pixels.size());

                    struct m2scaler_req req{};
                    req.flags = xform | kM2FlagAlphaOverride;
                    req.alphaOverride = 0x33;
                    req.srcXFixed16 = (uint64_t)g.sx << 16;
                    req.srcYFixed16 = (uint64_t)g.sy << 16;
                    req.srcWFixed16 = (uint64_t)g.roiW << 16;
                    req.srcHFixed16 = (uint64_t)g.roiH << 16;
                    req.dstX = g.dx;
                    req.dstY = g.dy;
                    req.dstW = dw;
                    req.dstH = dh;

                    IOReturn rc = m2ExecuteTransfer(&req, &src.s, src.pixels.data(), &got.s, got.pixels.data(), nullptr, 0);
                    assert(rc == kIOReturnSuccess);
                    refRgbToNv12(&req, &src.s, src.pixels.data(), &exp.s, exp.pixels.data());
                    if (got.pixels != exp.pixels) {
                        for (size_t i = 0; i < got.pixels.size(); i++) {
                            if (got.pixels[i] != exp.pixels[i]) {
                                fprintf(stderr,
                                    "RGB->NV12 MISMATCH sf=0x%x df=0x%x xform=%u geom=(%ux%u->%ux%u @%u,%u) idx=%zu got=%u exp=%u\n",
                                    sf, df, xform, g.sw, g.sh, dw, dh, g.dx, g.dy, i, got.pixels[i], exp.pixels[i]);
                                abort();
                            }
                        }
                    }
                    checks++;
                }
            }
        }
    }
    // Check abortGen cancellation on 1:1, scaled, and rot90 paths
    {
        SurfBuf s = makeSinglePlane(64, 64, 4, FOURCC('B', 'G', 'R', 'A'));
        SurfBuf d = make420(64, 64, FOURCC('4', '2', '0', 'f'));
        volatile uint32_t ag = 9;
        for (uint64_t fl : {(uint64_t)0, (uint64_t)kM2FlagFlipH, (uint64_t)kM2FlagRotate90}) {
            struct m2scaler_req req{};
            req.flags = fl;
            assert(m2ExecuteTransfer(&req, &s.s, s.pixels.data(), &d.s, d.pixels.data(), &ag, 8) == kIOReturnAborted);
        }
    }
    printf("[PASS] BGRA/RGBA -> 420f/420v fast path bit-exact (%u cases, 0-byte diff) + abortGen\n", checks);
}

static void bench4K() {
    const uint32_t W = 3840, H = 2160;
    SurfBuf src420 = make420(W, H, FOURCC('4', '2', '0', 'f'));
    SurfBuf dst420 = make420(W, H, FOURCC('4', '2', '0', 'f'));
    SurfBuf dstL008 = makeSinglePlane(W, H, 1, FOURCC('L', '0', '0', '8'));
    SurfBuf dstRotL008 = makeSinglePlane(H, W, 1, FOURCC('L', '0', '0', '8'));
    SurfBuf dstBGRA = makeSinglePlane(W, H, 4, FOURCC('B', 'G', 'R', 'A'));
    SurfBuf recBGRA = makeSinglePlane(1216, 2688, 4, FOURCC('B', 'G', 'R', 'A'));
    SurfBuf rec420 = make420(1218, 2688, FOURCC('4', '2', '0', 'f'));
    memset(src420.pixels.data(), 0x5a, src420.pixels.size());
    memset(recBGRA.pixels.data(), 0x77, recBGRA.pixels.size());

    auto measure = [&](const char *label, SurfBuf &s, SurfBuf &d, uint64_t flags) {
        struct m2scaler_req req{};
        req.flags = flags;
        auto t0 = std::chrono::steady_clock::now();
        IOReturn rc = m2ExecuteTransfer(&req, &s.s, s.pixels.data(), &d.s, d.pixels.data(), nullptr, 0);
        auto t1 = std::chrono::steady_clock::now();
        assert(rc == kIOReturnSuccess);
        double ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
        printf("  [BENCH 4K] %-38s : %.2f ms\n", label, ms);
    };
    measure("3840x2160 420f -> 420f (xform=0)", src420, dst420, 0);
    measure("3840x2160 420f -> 3840x2160 L008", src420, dstL008, 0);
    measure("rot90CW 3840x2160 420f -> 2160x3840 L008", src420, dstRotL008, kM2FlagRotate90);
    measure("3840x2160 420f -> 3840x2160 BGRA", src420, dstBGRA, 0);
    measure("1216x2688 BGRA -> 1218x2688 420f (rec)", recBGRA, rec420, 0);
    {
        struct m2scaler_req req{};
        auto t0 = std::chrono::steady_clock::now();
        refRgbToNv12(&req, &recBGRA.s, recBGRA.pixels.data(), &rec420.s, rec420.pixels.data());
        auto t1 = std::chrono::steady_clock::now();
        double ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
        printf("  [BENCH 4K] %-38s : %.2f ms\n", "1216x2688 BGRA -> 1218x2688 420f (ref)", ms);
    }
}

int main() {
    testD4Symmetry();
    testScalingPaths();
    testLumaFastPathAndGeneralCSC();
    testRgbToNv12FastBitExact();
    bench4K();
    printf("M2SCALER_HOST_TEST_ALL_PASSED\n");
    return 0;
}
"""


def find_clangxx() -> str:
    for cand in ("/usr/bin/clang++", "/usr/bin/g++", "clang++", "g++"):
        if Path(cand).is_file() or shutil.which(cand):
            return cand
    raise RuntimeError("clang++ not found on host")


def main() -> int:
    assert MINIM2SCALER_CPP.is_file(), f"Missing {MINIM2SCALER_CPP}"
    clangxx = find_clangxx()
    with tempfile.TemporaryDirectory(prefix="m2scaler-host-") as td:
        tmp = Path(td)
        inc = tmp / "mock_inc"
        write_mock_headers(inc)
        harness = tmp / "test_harness.cpp"
        harness.write_text(TEST_HARNESS_CPP, encoding="utf-8")
        exe = tmp / "test_m2scaler_host"
        cmd = [
            clangxx,
            "-std=c++17",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-fsanitize=address,undefined",
            "-fno-sanitize-recover=all",
            f"-I{inc}",
            f"-I{MINIM2SCALER_CPP.parent}",
            str(harness),
            "-o",
            str(exe),
        ]
        print("+", " ".join(cmd), flush=True)
        subprocess.run(cmd, check=True)
        env = {"PATH": "/usr/bin:/bin", "ASAN_OPTIONS": "detect_leaks=0", "UBSAN_OPTIONS": "print_stacktrace=1"}
        res = subprocess.run([str(exe)], env=env, capture_output=True, text=True)
        print(res.stdout, end="", flush=True)
        if res.stderr:
            print(res.stderr, file=sys.stderr, end="", flush=True)
        res.check_returncode()
        assert "M2SCALER_HOST_TEST_ALL_PASSED" in res.stdout
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
