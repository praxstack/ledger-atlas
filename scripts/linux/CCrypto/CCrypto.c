#include "CCrypto.h"

void linux_sha256_init(SHA256_CTX *state) { SHA256_Init(state); }
void linux_sha256_update(SHA256_CTX *state, const void *bytes, size_t count) { SHA256_Update(state, bytes, count); }
void linux_sha256_final(SHA256_CTX *state, unsigned char digest[32]) { SHA256_Final(digest, state); }
