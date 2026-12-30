#import <Foundation/Foundation.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

int
main(int argc, char **argv)
{
	const char *mode = (argc >= 2) ? argv[1] : "all";
	BOOL doLA = (strcmp(mode, "all") == 0 || strcmp(mode, "la") == 0);
	BOOL doBkInfo = (strcmp(mode, "all") == 0 || strcmp(mode, "bk-info") == 0);
	BOOL doBkOps = (strcmp(mode, "all") == 0 || strcmp(mode, "bk-ops") == 0);

	@autoreleasepool {
		printf("MODE=%s\n", mode);
		if (doLA) {
			LAContext *ctx = [[LAContext alloc] init];
			NSError *err = nil;
			BOOL canBio = [ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&err];
			printf("LA_PROBE can_bio=%d biometry_type=%ld err_code=%ld desc=%s\n",
			    (int)canBio, (long)ctx.biometryType, err ? (long)err.code : 0L,
			    err ? (err.localizedDescription.UTF8String ?: "") : "");
			fflush(stdout);
		}
		if (doBkInfo || doBkOps) {
			dlopen("/System/Library/PrivateFrameworks/BiometricKit.framework/BiometricKit", RTLD_LAZY | RTLD_LOCAL);
			Class mgrCls = NSClassFromString(@"BKDeviceManager");
			NSArray *devs = ((NSArray *(*)(id, SEL))objc_msgSend)(mgrCls, sel_registerName("availableDevices"));
			printf("BK_PROBE available_count=%lu\n", (unsigned long)devs.count);
			for (id desc in devs) {
				Class devCls = NSClassFromString(@"BKDevice");
				NSError *derr = nil;
				id dev = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
				    devCls, sel_registerName("deviceWithDescriptor:error:"), desc, &derr);
				printf("  dev=%s desc_type=%ld err=%ld\n",
				    dev ? class_getName([dev class]) : "nil",
				    (long)((NSInteger (*)(id, SEL))objc_msgSend)(desc, sel_registerName("type")),
				    derr ? (long)derr.code : 0L);
				if (!dev) continue;
				if (doBkInfo) {
					if ([dev respondsToSelector:sel_registerName("maxIdentityCountWithError:")]) {
						NSError *merr = nil;
						NSNumber *maxN = ((NSNumber *(*)(id, SEL, NSError **))objc_msgSend)(
						    dev, sel_registerName("maxIdentityCountWithError:"), &merr);
						printf("  maxIdentityCount => %s err=%ld\n",
						    maxN ? maxN.description.UTF8String : "nil", merr ? (long)merr.code : 0L);
					}
					if ([dev respondsToSelector:sel_registerName("freeIdentityCountForUser:error:")]) {
						NSError *ferr = nil;
						NSNumber *freeN = ((NSNumber *(*)(id, SEL, uint32_t, NSError **))objc_msgSend)(
						    dev, sel_registerName("freeIdentityCountForUser:error:"), 501u, &ferr);
						printf("  freeIdentityCount(501) => %s err=%ld\n",
						    freeN ? freeN.description.UTF8String : "nil", ferr ? (long)ferr.code : 0L);
					}
				}
				if (doBkOps) {
					if ([dev respondsToSelector:sel_registerName("createEnrollOperationWithError:")]) {
						NSError *eerr = nil;
						id eop = ((id (*)(id, SEL, NSError **))objc_msgSend)(
						    dev, sel_registerName("createEnrollOperationWithError:"), &eerr);
						printf("  createEnrollOperation => %s err=%ld\n",
						    eop ? class_getName([eop class]) : "nil", eerr ? (long)eerr.code : 0L);
					}
					if ([dev respondsToSelector:sel_registerName("createMatchOperationWithError:")]) {
						NSError *eerr = nil;
						id mop = ((id (*)(id, SEL, NSError **))objc_msgSend)(
						    dev, sel_registerName("createMatchOperationWithError:"), &eerr);
						printf("  createMatchOperation => %s err=%ld\n",
						    mop ? class_getName([mop class]) : "nil", eerr ? (long)eerr.code : 0L);
					}
				}
			}
			fflush(stdout);
		}
	}
	return 0;
}
