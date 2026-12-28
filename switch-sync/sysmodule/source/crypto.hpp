#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace nxsync {

struct Sha256Context {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t data[64];
    size_t datalen;
};

void sha256_init(Sha256Context &ctx);
void sha256_update(Sha256Context &ctx, const void *data, size_t len);
void sha256_final(Sha256Context &ctx, uint8_t out[32]);

void hmac_sha256(const uint8_t *key, size_t key_len,
                 const uint8_t *msg, size_t msg_len,
                 uint8_t out[32]);

// RFC 5869 HKDF-SHA256 (single-block output <= 32 bytes, built on RFC 2104 hmac_sha256).
bool hkdf_sha256_one_block(const uint8_t *salt, size_t salt_len,
                           const uint8_t *ikm, size_t ikm_len,
                           const uint8_t *info, size_t info_len,
                           uint8_t *out, size_t out_len);

// Constant-time byte comparison to avoid MAC timing side channels.
bool constant_time_eq(const uint8_t *a, const uint8_t *b, size_t len);

std::string bytes_to_lower_hex(const uint8_t *bytes, size_t len);
bool hex_to_bytes(const std::string &hex, uint8_t *out, size_t expected_bytes);

} // namespace nxsync
