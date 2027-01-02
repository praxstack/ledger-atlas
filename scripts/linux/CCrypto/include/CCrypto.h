// Linux only: SHA-256 from the system's OpenSSL (package libssl-dev).
#ifndef LEDGER_LINUX_CCRYPTO_H
#define LEDGER_LINUX_CCRYPTO_H
#define OPENSSL_SUPPRESS_DEPRECATED 1
#include <openssl/sha.h>
#include <stddef.h>

void linux_sha256_init(SHA256_CTX *state);
void linux_sha256_update(SHA256_CTX *state, const void *bytes, size_t count);
void linux_sha256_final(SHA256_CTX *state, unsigned char digest[32]);
#endif
