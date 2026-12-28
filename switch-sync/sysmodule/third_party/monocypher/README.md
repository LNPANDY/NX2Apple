# Vendored Monocypher 4.0.3

- Upstream: `https://github.com/LoupVaillant/Monocypher`
- Tag: `4.0.3`
- Commit: `ab2b16dd619ad5f6979a4fbe69cfa324a6fcc35f`
- License: CC0-1.0 / BSD-2-Clause (`LICENCE.md`)
- Files & SHA-256:
  - `monocypher.c`: `f1f838cdd483bdebe0df0ff5c5ed60535e496f769c6a2f933ac4c0b114207123`
  - `monocypher.h`: `fcaf6ed771358bb4f40fba016f6518ae86ec02b1b877d2cc35ad92d3a26fd7b3`
  - `LICENCE.md`: `a5781770269d2516e52ba4863f790c10a16da4089a1e81823aee19ff1e9026b0`

Used exclusively for standard RFC 7748 X25519 ephemeral key agreement, RFC 8439 ChaCha20-Poly1305 IETF AEAD, and `crypto_wipe` secret zeroization in `NXSYNC1` WarpPoint pairing (interoperating byte-for-byte with Apple `CryptoKit.Curve25519` + `CryptoKit.ChaChaPoly`). Zero dynamic heap allocations.
