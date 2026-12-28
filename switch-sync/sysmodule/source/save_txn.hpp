#pragma once

#include "dmsync.hpp"
#include "protocol.hpp"

#include <cctype>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <string>
#include <sys/stat.h>

namespace nxsync {

constexpr uint64_t kDualTxnFormatVersion = 2;

// Dual-container (user + device) atomicity, sidecar quota persistence, and crash recovery state machine (libnx-free for host fault-injection tests).
// CR-04:
// - Require an empty global transaction slot so title B never overwrites title A's pending/conflict state.
// - Strictly verify version == 2 and all required fields before touching any directory.
// - Track old/new .size quotas in the journal, compare content-only hashes for half-commit detection, and delete journal before backup.
struct DualTxnRecord {
    uint64_t version = kDualTxnFormatVersion;
    std::string state;      // "preparing" | "committing" | "committing_sidecars" | "committed" | "aborted" | "rolled_back" | "conflict_preserved"
    std::string title_id;
    std::string user_uid;
    std::string backup_hash;
    std::string target_hash;
    // Content-only hash excluding .size sidecar (prevents ambiguity when files and quotas change together across power loss)
    std::string old_user_content_hash;
    std::string old_dev_content_hash;
    std::string new_user_content_hash;
    std::string new_dev_content_hash;
    // Old and new normalized .size quota text ("<data> <journal>", empty when absent)
    std::string old_user_size;
    std::string old_dev_size;
    std::string new_user_size;
    std::string new_dev_size;
    bool had_user_files = false;
    bool had_dev_files = false;
};

enum class TxnProbeStatus {
    NotFound,
    Present,
    IoError,
};

enum class DualTxnPushStatus {
    Committed,
    AbortedBeforeCommit,
    RolledBackAfterDevFailure,
    PartialCommitPendingRecovery,
};

enum class DualTxnRecoverStatus {
    NoPendingTxn,
    CleanedNoop,
    RecoveredToBackup,
    CompletedSidecars,
    ConflictPreserved,
    RecoveryFailed,
    IoError,
};

inline bool txn_is_hex(const std::string &s, size_t expected_len) {
    if (s.size() != expected_len) return false;
    for (unsigned char c : s) {
        if (!std::isxdigit(c)) return false;
    }
    return true;
}

inline std::string txn_format_size_field(const SizeRecord &rec) {
    if (!rec.present || rec.data_size <= 0 || rec.journal_size < 0) return {};
    char buf[64];
    int n = std::snprintf(buf, sizeof(buf), "%lld %lld",
                          static_cast<long long>(rec.data_size),
                          static_cast<long long>(rec.journal_size));
    if (n <= 0 || static_cast<size_t>(n) >= sizeof(buf)) return {};
    return std::string(buf, static_cast<size_t>(n));
}

inline bool txn_parse_size_field(const std::string &text, SizeRecord &out) {
    out = SizeRecord{};
    if (text.empty()) return true;
    int64_t ds = 0, js = 0;
    if (!dmsync_parse_size_record(text.data(), text.size(), ds, js)) return false;
    out.present = true;
    out.data_size = ds;
    out.journal_size = js;
    return true;
}

inline bool txn_is_valid_state(const std::string &st) {
    return st == "preparing" ||
           st == "committing" ||
           st == "committing_sidecars" ||
           st == "committed" ||
           st == "aborted" ||
           st == "rolled_back" ||
           st == "conflict_preserved";
}

// CR-04a: Container quota snapshot shared by production and host tests for expand + refresh + verify.
struct ContainerQuotaState {
    bool exists = false;
    uint64_t save_data_id = 0;
    SizeRecord extra_size{};
};

// Computes a safe minimum physical container quota (1 MiB aligned) when an archive carries no .size record
// (e.g. iOS/Mac DMSYNC1 bundles). Never shrinks an existing container; returns present=false if no extend is needed.
// The returned record must only be used for fsExtendSaveDataFileSystem and never persisted as a .size sidecar.
inline SizeRecord compute_auto_save_quota(uint64_t content_bytes, uint32_t file_count, const SizeRecord &current) {
    SizeRecord req{};
    if (content_bytes == 0) return req;

    constexpr uint64_t kAlign = 1024ULL * 1024ULL;
    constexpr uint64_t kFileOverhead = 64ULL * 1024ULL;
    constexpr uint64_t kMinDataHeadroom = 2ULL * 1024ULL * 1024ULL;
    constexpr uint64_t kMinJournalHeadroom = 4ULL * 1024ULL * 1024ULL;
    constexpr uint64_t kMaxJournalExtraHeadroom = 16ULL * 1024ULL * 1024ULL;
    constexpr uint64_t kMaxQuota = static_cast<uint64_t>(INT64_MAX);

    auto align_up = [](uint64_t v) -> uint64_t {
        uint64_t rem = v % kAlign;
        if (rem == 0) return v;
        uint64_t pad = kAlign - rem;
        return (v > kMaxQuota - pad) ? kMaxQuota : (v + pad);
    };

    uint64_t meta_overhead = static_cast<uint64_t>(file_count) * kFileOverhead;
    uint64_t data_extra = content_bytes / 2ULL;
    if (data_extra < kMinDataHeadroom) data_extra = kMinDataHeadroom;
    uint64_t journal_extra = content_bytes / 2ULL;
    if (journal_extra > kMaxJournalExtraHeadroom) journal_extra = kMaxJournalExtraHeadroom;
    if (journal_extra < kMinJournalHeadroom) journal_extra = kMinJournalHeadroom;

    uint64_t raw_data = (content_bytes > kMaxQuota - data_extra) ? kMaxQuota : (content_bytes + data_extra);
    raw_data = (raw_data > kMaxQuota - meta_overhead) ? kMaxQuota : (raw_data + meta_overhead);
    uint64_t raw_journal = (content_bytes > kMaxQuota - journal_extra) ? kMaxQuota : (content_bytes + journal_extra);
    raw_journal = (raw_journal > kMaxQuota - meta_overhead) ? kMaxQuota : (raw_journal + meta_overhead);

    int64_t need_data = static_cast<int64_t>(align_up(raw_data));
    int64_t need_journal = static_cast<int64_t>(align_up(raw_journal));

    int64_t cur_data = current.present ? current.data_size : 0;
    int64_t cur_journal = current.present ? current.journal_size : 0;
    if (current.present && need_data <= cur_data && need_journal <= cur_journal) {
        return req;
    }

    req.present = true;
    req.data_size = (need_data > cur_data) ? need_data : cur_data;
    req.journal_size = (need_journal > cur_journal) ? need_journal : cur_journal;
    return req;
}

// CR-04a: Expands the target save container as needed and re-queries extra_size (data_size and journal_size)
// instead of keeping the stale pre-expansion snapshot.
template <typename LookupFn, typename ExtendFn>
inline bool ensure_container_quota_and_refresh(ContainerQuotaState &io_info,
                                               const SizeRecord &req,
                                               LookupFn lookup_fn,
                                               ExtendFn extend_fn,
                                               std::string &out_err_msg) {
    if (!req.present) return true;
    if (!io_info.exists || !io_info.extra_size.present) {
        out_err_msg = "Target Switch save container quota metadata is unavailable.";
        return false;
    }
    int64_t cur_data = io_info.extra_size.data_size;
    int64_t cur_journal = io_info.extra_size.journal_size;
    if (req.data_size <= cur_data && req.journal_size <= cur_journal) {
        return true;
    }
    int64_t want_data = (req.data_size > cur_data) ? req.data_size : cur_data;
    int64_t want_journal = (req.journal_size > cur_journal) ? req.journal_size : cur_journal;
    if (!extend_fn(io_info.save_data_id, want_data, want_journal, out_err_msg)) {
        if (out_err_msg.empty()) {
            out_err_msg = "Failed to extend Switch save container quota.";
        }
        return false;
    }
    ContainerQuotaState refreshed{};
    if (!lookup_fn(refreshed) || !refreshed.exists || !refreshed.extra_size.present) {
        out_err_msg = "Extended Switch save container quota, but failed to refresh container metadata.";
        return false;
    }
    if (refreshed.extra_size.data_size < want_data || refreshed.extra_size.journal_size < want_journal) {
        out_err_msg = "Switch save container quota after extend is still smaller than requested.";
        return false;
    }
    io_info = refreshed;
    return true;
}

inline std::string txn_prev_path(const std::string &path) {
    return path + ".prev";
}

// CR-04b: Atomic replacement with no journal-free window:
// 1) Try single-step rename(tmp, path) first.
// 2) If FS rejects overwriting rename (e.g. EEXIST), move old journal to path.prev first, then rename(tmp, path);
//    restore path.prev on step-2 failure so the journal never disappears.
// 3) On power loss after step 1, txn_probe_pending / txn_load_record still detects path.prev.
template <typename RenameFn, typename RemoveFn>
inline bool txn_write_file_atomic_with_ops(const std::string &path,
                                           const std::string &content,
                                           RenameFn rename_fn,
                                           RemoveFn remove_fn) {
    std::string tmp = path + ".tmp";
    FILE *f = std::fopen(tmp.c_str(), "wb");
    if (!f) return false;
    bool write_ok = (content.empty() || std::fwrite(content.data(), 1, content.size(), f) == content.size());
    bool flush_ok = (std::fflush(f) == 0);
    bool close_ok = (std::fclose(f) == 0);
    if (!write_ok || !flush_ok || !close_ok) {
        remove_fn(tmp.c_str());
        return false;
    }
    if (rename_fn(tmp.c_str(), path.c_str()) == 0) {
        remove_fn(txn_prev_path(path).c_str());
        return true;
    }
    // Fallback for filesystems that disallow overwriting rename: park existing journal at .prev first
    std::string prev = txn_prev_path(path);
    struct stat existing_st{};
    bool had_existing = (stat(path.c_str(), &existing_st) == 0);
    if (!had_existing) {
        remove_fn(tmp.c_str());
        return false;
    }
    remove_fn(prev.c_str());
    if (rename_fn(path.c_str(), prev.c_str()) != 0) {
        remove_fn(tmp.c_str());
        return false;
    }
    if (rename_fn(tmp.c_str(), path.c_str()) != 0) {
        // Restore the previous journal immediately if placing the new file fails
        (void)rename_fn(prev.c_str(), path.c_str());
        remove_fn(tmp.c_str());
        return false;
    }
    remove_fn(prev.c_str());
    return true;
}

inline bool txn_write_file_atomic(const std::string &path, const std::string &content) {
    return txn_write_file_atomic_with_ops(
        path,
        content,
        [](const char *a, const char *b) { return std::rename(a, b); },
        [](const char *p) { return std::remove(p); });
}

inline bool txn_read_file(const std::string &path, std::string &out) {
    FILE *f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    out.clear();
    char buf[256];
    while (out.size() < 4096) {
        size_t n = std::fread(buf, 1, sizeof(buf), f);
        if (n == 0) break;
        out.append(buf, n);
    }
    bool read_err = (std::ferror(f) != 0);
    std::fclose(f);
    return !read_err;
}

// CR-06: Read normalized .size sidecar.
// Check physical quota separately (actual >= sidecar) while preserving normalized logical ps/pj
// so pushing a 32 MiB archive onto a 64 MiB container never breaks rescan hash equality.
inline bool load_persisted_size_sidecar(const std::string &path,
                                        const SizeRecord &actual_extra,
                                        SizeRecord &out_rec) {
    out_rec = SizeRecord{};
    FILE *f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    char buf[128] = {};
    size_t got = std::fread(buf, 1, sizeof(buf) - 1, f);
    bool read_err = (std::ferror(f) != 0);
    std::fclose(f);
    if (read_err || got == 0) return false;
    int64_t ps = 0, pj = 0;
    if (!dmsync_parse_size_record(buf, got, ps, pj)) return false;

    if (actual_extra.present &&
        (actual_extra.data_size < ps || actual_extra.journal_size < pj)) {
        return false;
    }

    out_rec.present = true;
    out_rec.data_size = ps;
    out_rec.journal_size = pj;
    out_rec.mtime = actual_extra.mtime;
    return true;
}

// CR-06: Atomically write or remove .size sidecar returning explicit success/failure.
inline bool persist_size_sidecar(const std::string &path, const SizeRecord &rec) {
    if (!rec.present || rec.data_size <= 0 || rec.journal_size < 0) {
        if (std::remove(path.c_str()) != 0 && errno != ENOENT) {
            return false;
        }
        return true;
    }
    char canon[64];
    int n = std::snprintf(canon, sizeof(canon), "%lld %lld\n",
                          static_cast<long long>(rec.data_size),
                          static_cast<long long>(rec.journal_size));
    if (n <= 0 || static_cast<size_t>(n) >= sizeof(canon)) return false;
    return txn_write_file_atomic(path, std::string(canon, static_cast<size_t>(n)));
}

inline bool txn_save_record(const std::string &txn_json_path, const DualTxnRecord &rec) {
    std::string json = "{\n"
                       "  \"version\": " + std::to_string(rec.version) + ",\n"
                       "  \"state\": \"" + json_escape(rec.state) + "\",\n"
                       "  \"title_id\": \"" + json_escape(rec.title_id) + "\",\n"
                       "  \"user_uid\": \"" + json_escape(rec.user_uid) + "\",\n"
                       "  \"backup_hash\": \"" + json_escape(rec.backup_hash) + "\",\n"
                       "  \"target_hash\": \"" + json_escape(rec.target_hash) + "\",\n"
                       "  \"old_user_content_hash\": \"" + json_escape(rec.old_user_content_hash) + "\",\n"
                       "  \"old_dev_content_hash\": \"" + json_escape(rec.old_dev_content_hash) + "\",\n"
                       "  \"new_user_content_hash\": \"" + json_escape(rec.new_user_content_hash) + "\",\n"
                       "  \"new_dev_content_hash\": \"" + json_escape(rec.new_dev_content_hash) + "\",\n"
                       "  \"old_user_size\": \"" + json_escape(rec.old_user_size) + "\",\n"
                       "  \"old_dev_size\": \"" + json_escape(rec.old_dev_size) + "\",\n"
                       "  \"new_user_size\": \"" + json_escape(rec.new_user_size) + "\",\n"
                       "  \"new_dev_size\": \"" + json_escape(rec.new_dev_size) + "\",\n"
                       "  \"had_user_files\": " + std::string(rec.had_user_files ? "true" : "false") + ",\n"
                       "  \"had_dev_files\": " + std::string(rec.had_dev_files ? "true" : "false") + "\n"
                       "}\n";
    return txn_write_file_atomic(txn_json_path, json);
}

// CR-04: Validate journal version, required fields, hash format, quota format, and state combination;
// reject incomplete/corrupt/unknown journals so they never trigger directory wipes.
inline bool txn_load_record(const std::string &txn_json_path, DualTxnRecord &out) {
    std::string json;
    if (!txn_read_file(txn_json_path, json)) {
        // CR-04b: Fall back to retained .prev journal if primary path disappeared during dual-file replacement.
        if (!txn_read_file(txn_prev_path(txn_json_path), json)) {
            return false;
        }
    }
    out = DualTxnRecord{};
    if (!json_get_uint64(json, "version", out.version) || out.version != kDualTxnFormatVersion) return false;
    if (!json_get_string(json, "state", out.state) || !txn_is_valid_state(out.state)) return false;
    if (!json_get_string(json, "title_id", out.title_id) || !txn_is_hex(out.title_id, 16)) return false;
    if (!json_get_string(json, "user_uid", out.user_uid) || !txn_is_hex(out.user_uid, 32)) return false;
    if (!json_get_string(json, "backup_hash", out.backup_hash)) return false;
    if (!json_get_string(json, "target_hash", out.target_hash)) return false;
    if (!json_get_string(json, "old_user_content_hash", out.old_user_content_hash)) return false;
    if (!json_get_string(json, "old_dev_content_hash", out.old_dev_content_hash)) return false;
    if (!json_get_string(json, "new_user_content_hash", out.new_user_content_hash)) return false;
    if (!json_get_string(json, "new_dev_content_hash", out.new_dev_content_hash)) return false;
    if (!json_get_string(json, "old_user_size", out.old_user_size)) return false;
    if (!json_get_string(json, "old_dev_size", out.old_dev_size)) return false;
    if (!json_get_string(json, "new_user_size", out.new_user_size)) return false;
    if (!json_get_string(json, "new_dev_size", out.new_dev_size)) return false;
    if (!json_get_bool(json, "had_user_files", out.had_user_files)) return false;
    if (!json_get_bool(json, "had_dev_files", out.had_dev_files)) return false;

    auto valid_opt_hash = [](const std::string &h) -> bool {
        return h.empty() || txn_is_hex(h, 32);
    };
    if (!valid_opt_hash(out.backup_hash) ||
        !valid_opt_hash(out.target_hash) ||
        !valid_opt_hash(out.old_user_content_hash) ||
        !valid_opt_hash(out.old_dev_content_hash) ||
        !valid_opt_hash(out.new_user_content_hash) ||
        !valid_opt_hash(out.new_dev_content_hash)) {
        return false;
    }

    SizeRecord tmp_sz{};
    if (!txn_parse_size_field(out.old_user_size, tmp_sz) ||
        !txn_parse_size_field(out.old_dev_size, tmp_sz) ||
        !txn_parse_size_field(out.new_user_size, tmp_sz) ||
        !txn_parse_size_field(out.new_dev_size, tmp_sz)) {
        return false;
    }

    // Consistency check: committing / committing_sidecars require non-empty target hashes and backup_hash whenever prior files existed.
    if (out.state == "committing" || out.state == "committing_sidecars") {
        if (!txn_is_hex(out.target_hash, 32)) return false;
        if (out.new_user_content_hash.empty() && out.new_dev_content_hash.empty()) return false;
        if ((out.had_user_files || out.had_dev_files ||
             !out.old_user_content_hash.empty() || !out.old_dev_content_hash.empty()) &&
            !txn_is_hex(out.backup_hash, 32)) {
            return false;
        }
    }
    return true;
}

// CR-04 / CR-04b: Strictly distinguish ENOENT from real IO errors across both primary path and .prev backup.
inline TxnProbeStatus txn_probe_pending(const std::string &txn_json_path) {
    struct stat st{};
    if (stat(txn_json_path.c_str(), &st) == 0) {
        return TxnProbeStatus::Present;
    }
    if (errno != ENOENT) {
        return TxnProbeStatus::IoError;
    }
    std::string prev = txn_prev_path(txn_json_path);
    if (stat(prev.c_str(), &st) == 0) {
        return TxnProbeStatus::Present;
    }
    return (errno == ENOENT) ? TxnProbeStatus::NotFound : TxnProbeStatus::IoError;
}

inline bool txn_has_pending(const std::string &txn_json_path) {
    return txn_probe_pending(txn_json_path) == TxnProbeStatus::Present;
}

// CR-04: Delete journal files (including .prev) before deleting the fixed backup file,
// so power loss between steps leaves only an orphan backup rather than a deadlocked journal.
inline bool txn_cleanup_files(const std::string &txn_json_path, const std::string &fixed_backup_path) {
    if (std::remove(txn_json_path.c_str()) != 0 && errno != ENOENT) {
        return false;
    }
    std::string prev = txn_prev_path(txn_json_path);
    if (std::remove(prev.c_str()) != 0 && errno != ENOENT) {
        return false;
    }
    if (!fixed_backup_path.empty()) {
        std::remove(fixed_backup_path.c_str());
    }
    return true;
}

inline void txn_remove_backup_only(const std::string &fixed_backup_path) {
    if (!fixed_backup_path.empty()) {
        std::remove(fixed_backup_path.c_str());
    }
}

// Execute dual-container write transaction (CR-04 + CR-06 + CR-14):
// 0. Verify global transaction slot is empty (NotFound).
// 1. Scan old content-only hashes and stream user+device backup (with old quotas) to fixed_backup_path.
// 2. Dry-run verify backup restorable within the 64 KiB recovery budget before touching originals.
// 3. Write preparing journal, clear and unpack into both containers (uncommitted), scan new hashes.
// 4. Write committing journal, then commit user and dev sequentially.
// 5. After both commit, persist new quota sidecars and rescan to verify.
// 6. Delete journal first, then delete backup; any failure retains both for reboot recovery.
template <typename CheckAbortFn, typename CommitUserFn, typename CommitDevFn, typename PersistSidecarsFn, typename VerifyPostFn>
DualTxnPushStatus execute_dual_container_push_txn(
    const std::string &txn_json_path,
    const std::string &fixed_backup_path,
    const std::string &title_id,
    const std::string &user_uid,
    const std::string &bundle_path,
    const std::string &target_hash,
    const std::string &user_root,
    const std::string &dev_root,
    const SizeRecord &cur_user_size,
    const SizeRecord &cur_dev_size,
    const SizeRecord &target_user_size,
    const SizeRecord &target_dev_size,
    bool archive_has_guest_names,
    const std::string &expected_canonical_hash,
    CheckAbortFn check_abort,
    CommitUserFn commit_user,
    CommitDevFn commit_dev,
    PersistSidecarsFn persist_sidecars,
    VerifyPostFn verify_post,
    DmSyncMeta &out_meta,
    std::string &out_expected_post_hash,
    std::string &out_err_code,
    std::string &out_err_msg,
    size_t enum_name_budget = kMaxDirEnumNameBytes,
    size_t unpack_meta_budget = kMaxUnpackMetaBytes,
    DmSyncPumpCallback pump_cb = nullptr,
    void *pump_ctx = nullptr) {
    out_expected_post_hash.clear();

    // 0. CR-04: Global transaction slot must be empty (NotFound); never touch an existing journal or backup.
    TxnProbeStatus slot_probe = txn_probe_pending(txn_json_path);
    if (slot_probe != TxnProbeStatus::NotFound) {
        out_err_code = (slot_probe == TxnProbeStatus::Present) ? "ERR_PARTIAL_COMMIT" : "ERR_IO";
        out_err_msg = (slot_probe == TxnProbeStatus::Present)
            ? "Another dual-container recovery journal is still pending; refusing to overwrite global rollback slot."
            : "Failed to inspect dual-container transaction journal slot.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    // 1. Scan content-only hashes for user and device (excluding .size sidecars)
    DmSyncMeta old_user_content{}, old_dev_content{};
    DmSyncError scan_err = DmSyncError::None;
    if (!dmsync_scan_roots(user_root, "", SizeRecord{}, SizeRecord{}, old_user_content, &scan_err, enum_name_budget, pump_cb, pump_ctx) ||
        !dmsync_scan_roots("", dev_root, SizeRecord{}, SizeRecord{}, old_dev_content, &scan_err, enum_name_budget, pump_cb, pump_ctx)) {
        out_err_code = (scan_err == DmSyncError::Aborted) ? "ERR_PAUSED"
                     : (scan_err == DmSyncError::BudgetExceeded ? "ERR_QUOTA_EXCEEDED" : "ERR_IO");
        out_err_msg = (scan_err == DmSyncError::Aborted)
            ? "Sync paused or interrupted during pre-commit scan."
            : "Failed to scan current dual containers before backup.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    // 2. Stream backup of both containers and old quotas using fixed 16 KiB static buffer
    DmSyncMeta backup_meta{};
    DmSyncError pack_err = DmSyncError::None;
    if (!dmsync_pack_roots(user_root, dev_root, cur_user_size, cur_dev_size,
                           title_id, "rollback", fixed_backup_path, backup_meta, 0, &pack_err,
                           enum_name_budget, pump_cb, pump_ctx)) {
        out_err_code = (pack_err == DmSyncError::Aborted) ? "ERR_PAUSED"
                     : (pack_err == DmSyncError::BudgetExceeded ? "ERR_QUOTA_EXCEEDED" : "ERR_IO");
        out_err_msg = (pack_err == DmSyncError::Aborted)
            ? "Sync paused or interrupted while creating rollback backup."
            : (pack_err == DmSyncError::BudgetExceeded
                ? "Switch save directory exceeds memory budget for safe backup."
                : "Failed to persist rollback backup before dual-container commit.");
        txn_remove_backup_only(fixed_backup_path);
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    // 2b. CR-04 / CR-29: Dry-run verify backup fits the 64 KiB recovery budget before modifying originals
    // (internal rollback backups may preserve native entries like ._slot; external archives remain rejected).
    DmSyncMeta verified_backup{};
    DmSyncError verify_backup_err = DmSyncError::None;
    if (!dmsync_verify_and_unpack(fixed_backup_path, title_id, "", "", verified_backup,
                                  &verify_backup_err, false, unpack_meta_budget, pump_cb, pump_ctx, true) ||
        verified_backup.hash != backup_meta.hash) {
        txn_remove_backup_only(fixed_backup_path);
        out_err_code = (verify_backup_err == DmSyncError::Aborted) ? "ERR_PAUSED"
                     : (verify_backup_err == DmSyncError::BudgetExceeded ? "ERR_QUOTA_EXCEEDED" : "ERR_IO");
        out_err_msg = (verify_backup_err == DmSyncError::BudgetExceeded)
            ? "Switch save backup exceeds recovery unpacker memory budget; refusing write."
            : "Rollback backup failed recoverability verification before write.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    DualTxnRecord rec{};
    rec.version = kDualTxnFormatVersion;
    rec.state = "preparing";
    rec.title_id = title_id;
    rec.user_uid = user_uid;
    rec.backup_hash = backup_meta.hash;
    rec.target_hash = target_hash;
    rec.old_user_content_hash = old_user_content.hash;
    rec.old_dev_content_hash = old_dev_content.hash;
    rec.old_user_size = txn_format_size_field(cur_user_size);
    rec.old_dev_size = txn_format_size_field(cur_dev_size);
    rec.new_user_size = txn_format_size_field(target_user_size);
    rec.new_dev_size = txn_format_size_field(target_dev_size);
    rec.had_user_files = backup_meta.has_user_entries;
    rec.had_dev_files = backup_meta.has_device_entries;
    if (!txn_save_record(txn_json_path, rec)) {
        txn_cleanup_files(txn_json_path, fixed_backup_path);
        out_err_code = "ERR_IO";
        out_err_msg = "Failed to persist dual-container transaction state.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    // 3. Clear and unpack target archive into both containers (uncommitted, safe to discard)
    DmSyncError clear_err = DmSyncError::None;
    if (!dmsync_clear_directory_bounded(user_root, pump_cb, pump_ctx, &clear_err) ||
        !dmsync_clear_directory_bounded(dev_root, pump_cb, pump_ctx, &clear_err)) {
        txn_cleanup_files(txn_json_path, fixed_backup_path);
        out_err_code = (clear_err == DmSyncError::Aborted) ? "ERR_PAUSED" : "ERR_IO";
        out_err_msg = (clear_err == DmSyncError::Aborted)
            ? "Sync paused before clearing save directories."
            : "Failed to clear existing save directories.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    DmSyncError unpack_err = DmSyncError::None;
    std::string unpack_diag;
    if (!dmsync_verify_and_unpack(bundle_path, title_id, user_root, dev_root, out_meta,
                                  &unpack_err, false, unpack_meta_budget, pump_cb, pump_ctx, false, &unpack_diag)) {
        txn_cleanup_files(txn_json_path, fixed_backup_path);
        out_err_code = (unpack_err == DmSyncError::Aborted) ? "ERR_PAUSED"
                     : (unpack_err == DmSyncError::BudgetExceeded ? "ERR_QUOTA_EXCEEDED" : "ERR_IO");
        if (unpack_err == DmSyncError::Aborted) {
            out_err_msg = "Sync paused while unpacking archive.";
        } else {
            out_err_msg = "Failed to unpack DMSYNC1 into dual save containers.";
            if (!unpack_diag.empty()) {
                out_err_msg += " (" + unpack_diag + ")";
            } else {
                out_err_msg += " (err=" + std::to_string(static_cast<int>(unpack_err)) + ")";
            }
        }
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    // 3b. CR-06 / CR-06a: Verify non-empty unpacked contents, counts, sizes, and canonical hash before commit;
    // abort before commit on any mismatch leaving original saves untouched.
    DmSyncMeta new_user_content{}, new_dev_content{}, staged_full{};
    if (!dmsync_scan_roots(user_root, "", SizeRecord{}, SizeRecord{}, new_user_content, &scan_err, enum_name_budget, pump_cb, pump_ctx) ||
        !dmsync_scan_roots("", dev_root, SizeRecord{}, SizeRecord{}, new_dev_content, &scan_err, enum_name_budget, pump_cb, pump_ctx) ||
        !dmsync_scan_roots(user_root, dev_root, target_user_size, target_dev_size, staged_full, &scan_err, enum_name_budget, pump_cb, pump_ctx)) {
        txn_cleanup_files(txn_json_path, fixed_backup_path);
        out_err_code = (scan_err == DmSyncError::Aborted) ? "ERR_PAUSED"
                     : (scan_err == DmSyncError::BudgetExceeded ? "ERR_QUOTA_EXCEEDED" : "ERR_IO");
        out_err_msg = "Failed to scan staged dual containers before commit.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }
    if (staged_full.hash.empty() ||
        staged_full.files != out_meta.files ||
        staged_full.bytes != out_meta.bytes) {
        txn_cleanup_files(txn_json_path, fixed_backup_path);
        out_err_code = "ERR_CORRUPT_ARCHIVE";
        out_err_msg = "Staged Switch save is empty or lost entries during native scan before commit.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }
    if (!archive_has_guest_names) {
        if (staged_full.hash != target_hash) {
            txn_cleanup_files(txn_json_path, fixed_backup_path);
            out_err_code = "ERR_IO";
            out_err_msg = "Staged Switch save hash disagreed with uploaded archive before commit.";
            return DualTxnPushStatus::AbortedBeforeCommit;
        }
    } else {
        if (expected_canonical_hash.empty() || staged_full.hash != expected_canonical_hash) {
            txn_cleanup_files(txn_json_path, fixed_backup_path);
            out_err_code = "ERR_CORRUPT_ARCHIVE";
            out_err_msg = "Guest-alias archive canonical hash is missing or disagreed with staged Switch save before commit.";
            return DualTxnPushStatus::AbortedBeforeCommit;
        }
    }
    out_expected_post_hash = staged_full.hash;
    rec.target_hash = staged_full.hash;
    rec.new_user_content_hash = new_user_content.hash;
    rec.new_dev_content_hash = new_dev_content.hash;

    // Final synchronous check for game busy / PM / pause state before commit (CR-14)
    std::string abort_code, abort_msg;
    if (check_abort(abort_code, abort_msg)) {
        txn_cleanup_files(txn_json_path, fixed_backup_path);
        out_err_code = abort_code;
        out_err_msg = abort_msg;
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    // 4. Advance journal to committing with old/new content hashes and quotas before committing user
    rec.state = "committing";
    if (!txn_save_record(txn_json_path, rec)) {
        txn_cleanup_files(txn_json_path, fixed_backup_path);
        out_err_code = "ERR_IO";
        out_err_msg = "Failed to advance dual-container transaction journal.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    if (!commit_user()) {
        rec.state = "aborted";
        (void)txn_save_record(txn_json_path, rec);
        txn_cleanup_files(txn_json_path, fixed_backup_path);
        out_err_code = "ERR_IO";
        out_err_msg = "User save container commit failed; device save untouched.";
        return DualTxnPushStatus::AbortedBeforeCommit;
    }

    if (!commit_dev()) {
        // user committed but device commit failed: immediately attempt rolling back user to match versions.
        bool rolled_back = false;
        if (dmsync_clear_directory_bounded(user_root)) {
            bool unpack_ok = true;
            if (rec.had_user_files) {
                DmSyncMeta rb_meta{};
                unpack_ok = dmsync_verify_and_unpack(fixed_backup_path, title_id, user_root, "", rb_meta,
                                                     nullptr, true, unpack_meta_budget, nullptr, nullptr, true);
            }
            if (unpack_ok && commit_user()) {
                rolled_back = true;
            }
        }
        if (rolled_back) {
            rec.state = "rolled_back";
            (void)txn_save_record(txn_json_path, rec);
            txn_cleanup_files(txn_json_path, fixed_backup_path);
            out_err_code = "ERR_IO";
            out_err_msg = "Device save commit failed; user save was rolled back to previous version.";
            return DualTxnPushStatus::RolledBackAfterDevFailure;
        }
        out_err_code = "ERR_PARTIAL_COMMIT";
        out_err_msg = "Dual-container commit partially succeeded; recovery journal kept for automatic rollback.";
        return DualTxnPushStatus::PartialCommitPendingRecovery;
    }

    // 5. CR-04b / CR-06: Never delete/rewrite pending.json while both sides are committed to avoid a journal-free window.
    // The committing journal already captures old/new hashes and quotas for replay; finish by deleting journal then backup after sidecars verify.
    if (!persist_sidecars(target_user_size, target_dev_size)) {
        out_err_code = "ERR_PARTIAL_COMMIT";
        out_err_msg = "Dual containers committed but persisting .size sidecar failed; recovery journal kept to retry.";
        return DualTxnPushStatus::PartialCommitPendingRecovery;
    }

    std::string post_err;
    if (!verify_post(out_expected_post_hash, post_err)) {
        out_err_code = "ERR_PARTIAL_COMMIT";
        out_err_msg = post_err.empty() ? "Post-commit verification failed; recovery journal kept." : post_err;
        return DualTxnPushStatus::PartialCommitPendingRecovery;
    }

    // 6. Finished: delete journal before removing the fixed backup (no unnecessary terminal rewrite).
    if (!txn_cleanup_files(txn_json_path, fixed_backup_path)) {
        out_err_code = "ERR_PARTIAL_COMMIT";
        out_err_msg = "Dual containers committed but failed to remove pending journal; recovery pending.";
        return DualTxnPushStatus::PartialCommitPendingRecovery;
    }
    return DualTxnPushStatus::Committed;
}

enum class DualTxnRestoreOutcome {
    CleanedNoop,       // Both sides still old with matching old quotas; nothing to overwrite
    CompletedSidecars, // Both sides new; finished/confirmed new quota sidecars
    RestoredToBackup,  // Confirmed known half-commit (user=new, dev=old); rolled back both containers and old quotas
    ConflictPreserved, // Unknown state detected (e.g. player played after power loss); preserve without overwriting
    Failed,            // Mount/verify/write error; retry with backoff
};

// Recover incomplete dual-container transactions at boot or idle (CR-04).
// Always uses fixed_backup_path and validates the journal strictly; incomplete journals never wipe directories.
template <typename RestoreFn>
DualTxnRecoverStatus recover_pending_dual_txn(const std::string &txn_json_path,
                                              const std::string &fixed_backup_path,
                                              RestoreFn restore_fn) {
    TxnProbeStatus probe = txn_probe_pending(txn_json_path);
    if (probe == TxnProbeStatus::NotFound) {
        return DualTxnRecoverStatus::NoPendingTxn;
    }
    if (probe == TxnProbeStatus::IoError) {
        return DualTxnRecoverStatus::IoError;
    }
    DualTxnRecord rec{};
    if (!txn_load_record(txn_json_path, rec)) {
        // CR-04: Never clean or recover from an incomplete/corrupt/unknown-version journal; preserve evidence and report error.
        return DualTxnRecoverStatus::RecoveryFailed;
    }
    if (rec.state == "preparing" || rec.state == "committed" ||
        rec.state == "aborted" || rec.state == "rolled_back") {
        if (!txn_cleanup_files(txn_json_path, fixed_backup_path)) {
            return DualTxnRecoverStatus::RecoveryFailed;
        }
        return DualTxnRecoverStatus::CleanedNoop;
    }
    if (rec.state == "conflict_preserved") {
        return DualTxnRecoverStatus::ConflictPreserved;
    }
    if (rec.state == "committing" || rec.state == "committing_sidecars") {
        DualTxnRestoreOutcome outcome = restore_fn(rec, fixed_backup_path);
        switch (outcome) {
            case DualTxnRestoreOutcome::CleanedNoop:
                return txn_cleanup_files(txn_json_path, fixed_backup_path)
                    ? DualTxnRecoverStatus::CleanedNoop
                    : DualTxnRecoverStatus::RecoveryFailed;
            case DualTxnRestoreOutcome::CompletedSidecars:
                return txn_cleanup_files(txn_json_path, fixed_backup_path)
                    ? DualTxnRecoverStatus::CompletedSidecars
                    : DualTxnRecoverStatus::RecoveryFailed;
            case DualTxnRestoreOutcome::RestoredToBackup:
                return txn_cleanup_files(txn_json_path, fixed_backup_path)
                    ? DualTxnRecoverStatus::RecoveredToBackup
                    : DualTxnRecoverStatus::RecoveryFailed;
            case DualTxnRestoreOutcome::ConflictPreserved:
                rec.state = "conflict_preserved";
                (void)txn_save_record(txn_json_path, rec);
                return DualTxnRecoverStatus::ConflictPreserved;
            case DualTxnRestoreOutcome::Failed:
                return DualTxnRecoverStatus::RecoveryFailed;
        }
    }
    return DualTxnRecoverStatus::RecoveryFailed;
}

// Safely restore dual containers and quota sidecars from fixed backup using content-only hash matrix (CR-04 / CR-04a / CR-06).
// Must pass verify_final_hash (including disk sidecars and actual quotas) before deleting the journal.
template <typename CommitUserFn, typename CommitDevFn, typename PersistSidecarsFn, typename VerifyFinalHashFn>
DualTxnRestoreOutcome restore_dual_containers_from_backup(
    const DualTxnRecord &rec,
    const std::string &fixed_backup_path,
    const std::string &user_root,
    const std::string &dev_root,
    CommitUserFn commit_user,
    CommitDevFn commit_dev,
    PersistSidecarsFn persist_sidecars,
    VerifyFinalHashFn verify_final_hash,
    size_t enum_name_budget = kMaxDirEnumNameBytes,
    size_t unpack_meta_budget = kMaxUnpackMetaBytes) {
    if (user_root.empty() || dev_root.empty() || fixed_backup_path.empty()) {
        return DualTxnRestoreOutcome::Failed;
    }

    SizeRecord old_u_sz{}, old_d_sz{}, new_u_sz{}, new_d_sz{};
    if (!txn_parse_size_field(rec.old_user_size, old_u_sz) ||
        !txn_parse_size_field(rec.old_dev_size, old_d_sz) ||
        !txn_parse_size_field(rec.new_user_size, new_u_sz) ||
        !txn_parse_size_field(rec.new_dev_size, new_d_sz)) {
        return DualTxnRestoreOutcome::Failed;
    }

    // 1. Scan actual content-only hashes (avoids misreading "new files + old quota" as player conflict)
    DmSyncMeta cur_u{}, cur_d{};
    if (!dmsync_scan_roots(user_root, "", SizeRecord{}, SizeRecord{}, cur_u, nullptr, enum_name_budget) ||
        !dmsync_scan_roots("", dev_root, SizeRecord{}, SizeRecord{}, cur_d, nullptr, enum_name_budget)) {
        return DualTxnRestoreOutcome::Failed;
    }

    const bool user_is_old = (cur_u.hash == rec.old_user_content_hash);
    const bool dev_is_old = (cur_d.hash == rec.old_dev_content_hash);
    const bool user_is_new = (cur_u.hash == rec.new_user_content_hash);
    const bool dev_is_new = (cur_d.hash == rec.new_dev_content_hash);

    if (rec.state == "committing_sidecars") {
        // Legacy journal support: replay new quotas and verify final hash when both contents already committed.
        if (user_is_new && dev_is_new) {
            if (!persist_sidecars(new_u_sz, new_d_sz)) {
                return DualTxnRestoreOutcome::Failed;
            }
            if (!verify_final_hash(rec.target_hash, new_u_sz, new_d_sz)) {
                return DualTxnRestoreOutcome::Failed;
            }
            return DualTxnRestoreOutcome::CompletedSidecars;
        }
        return DualTxnRestoreOutcome::ConflictPreserved;
    }

    // state == "committing":
    // Case A: Both sides committed new content -> replay new quota sidecars and verify final hash before deleting journal.
    if (user_is_new && dev_is_new) {
        if (!persist_sidecars(new_u_sz, new_d_sz)) {
            return DualTxnRestoreOutcome::Failed;
        }
        if (!verify_final_hash(rec.target_hash, new_u_sz, new_d_sz)) {
            return DualTxnRestoreOutcome::Failed;
        }
        return DualTxnRestoreOutcome::CompletedSidecars;
    }
    // Case B: Both sides still hold old content (crash before commit_user) -> ensure old quotas match, verify, and clean up.
    if (user_is_old && dev_is_old) {
        if (!persist_sidecars(old_u_sz, old_d_sz)) {
            return DualTxnRestoreOutcome::Failed;
        }
        if (!rec.backup_hash.empty() && !verify_final_hash(rec.backup_hash, old_u_sz, old_d_sz)) {
            return DualTxnRestoreOutcome::Failed;
        }
        return DualTxnRestoreOutcome::CleanedNoop;
    }
    // Case C: Known half-commit (user new, dev old) -> roll back both containers, restore old quotas, and verify.
    if (!(user_is_new && dev_is_old)) {
        return DualTxnRestoreOutcome::ConflictPreserved;
    }

    DmSyncMeta verified{};
    if (!dmsync_verify_and_unpack(fixed_backup_path, rec.title_id, "", "", verified,
                                  nullptr, false, unpack_meta_budget, nullptr, nullptr, true)) {
        return DualTxnRestoreOutcome::Failed;
    }
    if (!rec.backup_hash.empty() && verified.hash != rec.backup_hash) {
        return DualTxnRestoreOutcome::Failed;
    }
    if (!dmsync_clear_directory_bounded(user_root) || !dmsync_clear_directory_bounded(dev_root)) {
        return DualTxnRestoreOutcome::Failed;
    }
    if (verified.files > 0) {
        DmSyncMeta unpacked{};
        if (!dmsync_verify_and_unpack(fixed_backup_path, rec.title_id, user_root, dev_root, unpacked,
                                      nullptr, false, unpack_meta_budget, nullptr, nullptr, true)) {
            return DualTxnRestoreOutcome::Failed;
        }
    }
    if (!commit_user()) return DualTxnRestoreOutcome::Failed;
    if (!commit_dev()) return DualTxnRestoreOutcome::Failed;
    if (!persist_sidecars(old_u_sz, old_d_sz)) return DualTxnRestoreOutcome::Failed;
    if (!rec.backup_hash.empty() && !verify_final_hash(rec.backup_hash, old_u_sz, old_d_sz)) {
        return DualTxnRestoreOutcome::Failed;
    }
    return DualTxnRestoreOutcome::RestoredToBackup;
}

} // namespace nxsync
