#pragma once

#include <cstdint>
#include <string>

namespace nxsync {

// Strict byte limits keep directory listing and unpack path maps within the 256 KiB sysmodule heap budget.
constexpr size_t kMaxDirEnumNameBytes = 48 * 1024;
constexpr size_t kMaxUnpackMetaBytes = 64 * 1024;

enum class DmSyncError {
    None = 0,
    IoError,
    BudgetExceeded,
    CorruptArchive,
    DuplicateOrConflict,
    InvalidGuestName,
    TitleMismatch,
    MissingTargetRoot,
    Aborted,
};

// CR-14: Periodic pump callback during slow disk operations (beacons, pause check, sleep check).
// Returns false when paused or interrupted so disk work aborts safely.
using DmSyncPumpCallback = bool (*)(void *ctx);

struct SizeRecord {
    bool present = false;
    int64_t data_size = 0;
    int64_t journal_size = 0;
    int64_t mtime = 0;
};

struct DmSyncMeta {
    std::string hash;       // 32 lower hex; empty when there are no files
    int64_t saved = 0;      // Unix seconds of newest file or .size record
    uint32_t files = 0;
    uint64_t bytes = 0;
    uint32_t user_files = 0;
    uint64_t user_bytes = 0;
    uint32_t device_files = 0;
    uint64_t device_bytes = 0;
    std::string title_id;
    std::string device;
    bool has_size_record = false;
    bool has_user_entries = false;
    bool has_device_entries = false;
    bool has_guest_names = false;
    SizeRecord save_size{};
    SizeRecord device_size{};
};

// Parses "<size> <journal>" quota text (aligned with engine/dm/host/save_sync.c).
bool dmsync_parse_size_record(const char *buf, size_t len, int64_t &size_out, int64_t &journal_out);

// Validates guest-name is a safe single path segment (non-empty, no slash/colon/NUL, not . or ..).
bool dmsync_is_valid_guest_name(const std::string &name);

// Bounded batch directory clearing with constant low heap usage (avoids 256 KiB heap OOM).
bool dmsync_clear_directory_bounded(const std::string &dir,
                                    DmSyncPumpCallback pump_cb = nullptr,
                                    void *pump_ctx = nullptr,
                                    DmSyncError *out_err = nullptr);

// Scans mounted user save and optional device save, computing hashes and metadata byte-compatible with save_sync.c.
// Fails explicitly on opendir/readdir/budget errors instead of treating them as empty.
bool dmsync_scan_roots(const std::string &save_dir,
                       const std::string &device_dir,
                       const SizeRecord &save_size,
                       const SizeRecord &device_size,
                       DmSyncMeta &out_meta,
                       DmSyncError *out_err = nullptr,
                       size_t enum_name_budget = kMaxDirEnumNameBytes,
                       DmSyncPumpCallback pump_cb = nullptr,
                       void *pump_ctx = nullptr);

// Packs mounted save directories into a DMSYNC1 file (entry types 1/2/3).
// Optional fallback_saved populates the header timestamp when the underlying FS lacks POSIX mtime (does not affect SHA-256).
bool dmsync_pack_roots(const std::string &save_dir,
                       const std::string &device_dir,
                       const SizeRecord &save_size,
                       const SizeRecord &device_size,
                       const std::string &title_id,
                       const std::string &device_name,
                       const std::string &out_bundle_path,
                       DmSyncMeta &out_meta,
                       int64_t fallback_saved = 0,
                       DmSyncError *out_err = nullptr,
                       size_t enum_name_budget = kMaxDirEnumNameBytes,
                       DmSyncPumpCallback pump_cb = nullptr,
                       void *pump_ctx = nullptr);

// Verifies a DMSYNC1 archive (header, path safety, guest mappings/conflicts, types 1/2/3, quotas, DMSYNCE\n, EOF, SHA-256).
// When save_dir / device_dir are non-empty, validates first and then unpacks exclusively.
// allow_partial_unpack permits unpacking one side only during transaction rollback.
bool dmsync_verify_and_unpack(const std::string &bundle_path,
                              const std::string &expected_title_id,
                              const std::string &save_dir,
                              const std::string &device_dir,
                              DmSyncMeta &out_meta,
                              DmSyncError *out_err = nullptr,
                              bool allow_partial_unpack = false,
                              size_t unpack_meta_budget = kMaxUnpackMetaBytes,
                              DmSyncPumpCallback pump_cb = nullptr,
                              void *pump_ctx = nullptr,
                              bool allow_internal_backup_names = false,
                              std::string *out_diag = nullptr);

} // namespace nxsync
