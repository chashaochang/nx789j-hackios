/*
 * Minimal OpenSSL SHA-256 shim mapping apfs_lib.c's userland hash call to
 * Apple CommonCrypto (libSystem / libcommonCrypto), zero external dependencies.
 */
#ifndef RW_IOS_SHIM_OPENSSL_SHA_H
#define RW_IOS_SHIM_OPENSSL_SHA_H

#include <CommonCrypto/CommonDigest.h>
#include <stddef.h>

#define SHA256_DIGEST_LENGTH CC_SHA256_DIGEST_LENGTH

static inline unsigned char *
SHA256(const unsigned char *d, size_t n, unsigned char *md)
{
	return CC_SHA256(d, (CC_LONG)n, md);
}

#endif /* RW_IOS_SHIM_OPENSSL_SHA_H */
