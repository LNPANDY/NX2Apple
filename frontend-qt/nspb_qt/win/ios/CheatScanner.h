// Objective-C port of dm/ios/Sources/GameMenuCheats.swift's Memory Value Scanner
// for Windows cross-compilation (no Swift toolchain; compiled into both DmIOS
// standalone apps and DmShellGame frameworks).
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    NSPB_SCAN_U8 = 1,
    NSPB_SCAN_U16 = 2,
    NSPB_SCAN_U32 = 3,
    NSPB_SCAN_U64 = 4,
    NSPB_SCAN_F32 = 5,
} NspbScanValueType;

typedef enum {
    NSPB_SCAN_CMP_EQ = 0,
    NSPB_SCAN_CMP_NE = 1,
    NSPB_SCAN_CMP_GT = 2,
    NSPB_SCAN_CMP_LT = 3,
    NSPB_SCAN_CMP_INCREASED = 4,
    NSPB_SCAN_CMP_DECREASED = 5,
    NSPB_SCAN_CMP_UNCHANGED = 6,
    NSPB_SCAN_CMP_CHANGED = 7,
} NspbScanCompareMode;

// Pure value codec helpers (also exercised directly by native unit tests).
bool nspb_scan_encode_value(const char *raw_text, int type, uint64_t *out_bits);
void nspb_scan_decode_value(uint64_t raw_bits, int type, char *out, int cap);
void nspb_scan_format_address(uint8_t region, uint64_t offset, char *out, int cap);

// In-game memory scanner panel lifecycle (called from Launcher.m).
void nspb_cheat_scanner_open(void);
void nspb_cheat_scanner_teardown(void);

#ifdef __cplusplus
}
#endif
