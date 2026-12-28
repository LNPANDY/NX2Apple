#include "switch_save.hpp"

#include "config.hpp"
#include "crypto.hpp"
#include "save_txn.hpp"

#include <cctype>
#include <cstdio>
#include <cstring>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>

namespace nxsync {

namespace {

constexpr char kUserMount[] = "nxsave";
constexpr char kDevMount[] = "nxdev";
constexpr u32 kPmModuleId = 15;
constexpr u32 kPmDescProcessNotFound = 1; // 2015-0001 (0x20F): pm::ResultProcessNotFound
constexpr uint64_t kMinFreeSdHeadroomBytes = 4ULL * 1024ULL * 1024ULL; // Keep at least 4 MiB free SD headroom for dual backups

bool g_pm_services_ready = false;
uint64_t g_txn_next_retry_ns = 0;
uint32_t g_txn_fail_streak = 0;

struct SaveContainerInfo {
    bool exists = false;
    u64 save_data_id = 0;
    SizeRecord extra_size{};
};

std::string user_size_sidecar_path(uint64_t tid, const AccountUid &uid) {
    return std::string(kSizesDir) + "/" + format_account_uid(uid) + "_" + format_title_id(tid) + ".save.size";
}

std::string dev_size_sidecar_path(uint64_t tid) {
    return std::string(kSizesDir) + "/" + format_title_id(tid) + ".save_device.size";
}

// B11: Persist (uid, tid) content-hash -> logical save time mapping so missing POSIX mtime never drifts to commit time.
// Reused only when meta.hash matches identically so modified saves never inherit stale timestamps.
std::string logical_ts_sidecar_path(uint64_t tid, const AccountUid &uid) {
    return std::string(kSizesDir) + "/" + format_account_uid(uid) + "_" + format_title_id(tid) + ".logical_ts";
}

bool load_logical_ts_sidecar(uint64_t tid, const AccountUid &uid, const std::string &expected_hash, int64_t &out_saved) {
    out_saved = 0;
    if (expected_hash.size() != 32) return false;
    FILE *f = std::fopen(logical_ts_sidecar_path(tid, uid).c_str(), "rb");
    if (!f) return false;
    char buf[128] = {};
    size_t n = std::fread(buf, 1, sizeof(buf) - 1, f);
    std::fclose(f);
    if (n == 0) return false;
    char hash_buf[40] = {};
    long long ts = 0;
    if (std::sscanf(buf, "%32s %lld", hash_buf, &ts) != 2) return false;
    if (expected_hash != hash_buf || ts <= 0) return false;
    out_saved = static_cast<int64_t>(ts);
    return true;
}

void save_logical_ts_sidecar(uint64_t tid, const AccountUid &uid, const std::string &hash, int64_t saved) {
    std::string path = logical_ts_sidecar_path(tid, uid);
    if (hash.size() != 32 || saved <= 0) {
        std::remove(path.c_str());
        return;
    }
    ensure_config_dirs();
    std::string tmp = path + ".tmp";
    FILE *f = std::fopen(tmp.c_str(), "wb");
    if (!f) return;
    int n = std::fprintf(f, "%s %lld\n", hash.c_str(), static_cast<long long>(saved));
    bool ok = (n > 0 && std::fflush(f) == 0);
    bool close_ok = (std::fclose(f) == 0);
    if (!ok || !close_ok) {
        std::remove(tmp.c_str());
        return;
    }
    std::remove(path.c_str());
    if (std::rename(tmp.c_str(), path.c_str()) != 0) {
        std::remove(tmp.c_str());
    }
}

bool persist_size_sidecar_ensured(const std::string &path, const SizeRecord &rec) {
    ensure_config_dirs();
    return persist_size_sidecar(path, rec);
}

bool lookup_save_container_info(uint64_t tid,
                                FsSaveDataType save_type,
                                const AccountUid *uid,
                                SaveContainerInfo &out_info) {
    out_info = SaveContainerInfo{};

    FsSaveDataInfoReader reader;
    if (R_FAILED(fsOpenSaveDataInfoReader(&reader, FsSaveDataSpaceId_User))) {
        return false;
    }

    FsSaveDataInfo infos[8];
    s64 total = 0;
    for (;;) {
        Result rc = fsSaveDataInfoReaderRead(&reader, infos, 8, &total);
        if (R_FAILED(rc)) {
            fsSaveDataInfoReaderClose(&reader);
            return false;
        }
        if (total <= 0) break;

        for (s64 i = 0; i < total; ++i) {
            const FsSaveDataInfo &info = infos[i];
            if (info.application_id != tid) continue;
            if (info.save_data_type != static_cast<u8>(save_type)) continue;
            if (save_type == FsSaveDataType_Account && uid != nullptr) {
                if (info.uid.uid[0] != uid->uid[0] || info.uid.uid[1] != uid->uid[1]) continue;
            }
            out_info.exists = true;
            out_info.save_data_id = info.save_data_id;
            FsSaveDataExtraData extra{};
            if (R_SUCCEEDED(fsReadSaveDataFileSystemExtraDataBySaveDataSpaceId(
                    &extra, sizeof(extra), FsSaveDataSpaceId_User, info.save_data_id))) {
                if (extra.timestamp > 0) {
                    out_info.extra_size.mtime = static_cast<int64_t>(extra.timestamp);
                }
                if (extra.data_size > 0 && extra.journal_size >= 0) {
                    out_info.extra_size.present = true;
                    out_info.extra_size.data_size = extra.data_size;
                    out_info.extra_size.journal_size = extra.journal_size;
                }
            }
            fsSaveDataInfoReaderClose(&reader);
            return true;
        }
    }

    fsSaveDataInfoReaderClose(&reader);
    return true;
}

bool ensure_container_quota_for_size_record(uint64_t tid,
                                            FsSaveDataType type,
                                            const AccountUid *uid,
                                            SaveContainerInfo &io_info,
                                            const SizeRecord &req,
                                            std::string &out_err_msg) {
    ContainerQuotaState st{};
    st.exists = io_info.exists;
    st.save_data_id = io_info.save_data_id;
    st.extra_size = io_info.extra_size;

    bool ok = ensure_container_quota_and_refresh(
        st,
        req,
        [tid, type, uid](ContainerQuotaState &refreshed) -> bool {
            SaveContainerInfo next{};
            if (!lookup_save_container_info(tid, type, uid, next)) return false;
            refreshed.exists = next.exists;
            refreshed.save_data_id = next.save_data_id;
            refreshed.extra_size = next.extra_size;
            return true;
        },
        [](uint64_t save_data_id, int64_t want_data, int64_t want_journal, std::string &err_out) -> bool {
            Result rc = fsExtendSaveDataFileSystem(FsSaveDataSpaceId_User, save_data_id, want_data, want_journal);
            if (R_FAILED(rc)) {
                char msg[160];
                std::snprintf(msg, sizeof(msg),
                              "Target Switch save quota extend to (%lld/%lld) failed (0x%x).",
                              static_cast<long long>(want_data), static_cast<long long>(want_journal), rc);
                err_out = msg;
                return false;
            }
            return true;
        },
        out_err_msg);
    if (!ok) return false;
    io_info.exists = st.exists;
    io_info.save_data_id = st.save_data_id;
    io_info.extra_size = st.extra_size;
    return true;
}

// CR-04a: Strictly load and validate expected .size sidecars instead of silently skipping them.
bool load_expected_size_sidecar(const std::string &path,
                                const SizeRecord &actual_extra,
                                const SizeRecord &expected_rec,
                                SizeRecord &out_rec) {
    out_rec = SizeRecord{};
    if (!expected_rec.present) {
        struct stat st{};
        if (stat(path.c_str(), &st) == 0) {
            return false;
        }
        return errno == ENOENT;
    }
    if (!load_persisted_size_sidecar(path, actual_extra, out_rec)) {
        return false;
    }
    return out_rec.present &&
           out_rec.data_size == expected_rec.data_size &&
           out_rec.journal_size == expected_rec.journal_size;
}

bool has_enough_sd_space(uint64_t needed_bytes) {
    struct statvfs st{};
    if (statvfs("sdmc:/", &st) != 0) return true; // Do not reject when statvfs fails; let write errors catch out-of-space
    uint64_t avail = static_cast<uint64_t>(st.f_bavail) * static_cast<uint64_t>(st.f_frsize);
    return avail >= needed_bytes + kMinFreeSdHeadroomBytes;
}

} // namespace

void set_pm_services_ready(bool ready) {
    g_pm_services_ready = ready;
}

bool are_pm_services_ready() {
    return g_pm_services_ready;
}

bool parse_title_id(const std::string &hex, uint64_t &out_tid) {
    if (hex.size() != 16) return false;
    uint64_t val = 0;
    for (char c : hex) {
        val <<= 4;
        if (c >= '0' && c <= '9') val |= static_cast<uint64_t>(c - '0');
        else if (c >= 'a' && c <= 'f') val |= static_cast<uint64_t>(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') val |= static_cast<uint64_t>(c - 'A' + 10);
        else return false;
    }
    out_tid = val;
    return val != 0;
}

std::string format_title_id(uint64_t tid) {
    if (tid == 0) return {};
    char buf[17];
    std::snprintf(buf, sizeof(buf), "%016llX", static_cast<unsigned long long>(tid));
    return std::string(buf);
}

std::string format_account_uid(const AccountUid &uid) {
    char buf[33];
    std::snprintf(buf, sizeof(buf), "%016llx%016llx",
                  static_cast<unsigned long long>(uid.uid[0]),
                  static_cast<unsigned long long>(uid.uid[1]));
    return std::string(buf);
}

bool parse_account_uid(const std::string &hex, AccountUid &out_uid) {
    out_uid = AccountUid{};
    if (hex.size() != 32) return false;
    uint64_t hi = 0, lo = 0;
    for (int i = 0; i < 16; ++i) {
        char c = hex[i];
        hi <<= 4;
        if (c >= '0' && c <= '9') hi |= static_cast<uint64_t>(c - '0');
        else if (c >= 'a' && c <= 'f') hi |= static_cast<uint64_t>(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') hi |= static_cast<uint64_t>(c - 'A' + 10);
        else return false;
    }
    for (int i = 16; i < 32; ++i) {
        char c = hex[i];
        lo <<= 4;
        if (c >= '0' && c <= '9') lo |= static_cast<uint64_t>(c - '0');
        else if (c >= 'a' && c <= 'f') lo |= static_cast<uint64_t>(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') lo |= static_cast<uint64_t>(c - 'A' + 10);
        else return false;
    }
    out_uid.uid[0] = hi;
    out_uid.uid[1] = lo;
    return accountUidIsValid(&out_uid);
}

std::string query_system_device_name() {
    std::string out = "Nintendo Switch";
    if (R_SUCCEEDED(setsysInitialize())) {
        SetSysDeviceNickName nick{};
        if (R_SUCCEEDED(setsysGetDeviceNickname(&nick)) && nick.nickname[0] != '\0') {
            nick.nickname[sizeof(nick.nickname) - 1] = '\0';
            out = std::string(nick.nickname);
        }
        setsysExit();
    }
    return out;
}

std::string query_system_model() {
    std::string out = "Switch";
    if (R_SUCCEEDED(setsysInitialize())) {
        SetSysProductModel model = SetSysProductModel_Invalid;
        if (R_SUCCEEDED(setsysGetProductModel(&model))) {
            switch (model) {
                case SetSysProductModel_Nx: out = "Switch"; break;
                case SetSysProductModel_Iowa: out = "Switch Mariko"; break;
                case SetSysProductModel_Hoag: out = "Switch Lite"; break;
                case SetSysProductModel_Aula: out = "Switch OLED"; break;
                default: out = "Switch"; break;
            }
        }
        setsysExit();
    }
    return out;
}

std::vector<SwitchUserInfo> list_switch_users() {
    std::vector<SwitchUserInfo> out;
    if (R_FAILED(accountInitialize(AccountServiceType_System))) {
        return out;
    }
    AccountUid uids[ACC_USER_LIST_SIZE] = {};
    s32 total = 0;
    if (R_FAILED(accountListAllUsers(uids, ACC_USER_LIST_SIZE, &total)) || total <= 0) {
        accountExit();
        return out;
    }
    for (s32 i = 0; i < total && i < ACC_USER_LIST_SIZE; ++i) {
        if (!accountUidIsValid(&uids[i])) continue;
        SwitchUserInfo info;
        info.index = static_cast<int>(i);
        info.uid = uids[i];
        info.uid_hex = format_account_uid(uids[i]);
        info.name = "User " + std::to_string(i + 1);

        AccountProfile prof{};
        if (R_SUCCEEDED(accountGetProfile(&prof, uids[i]))) {
            AccountProfileBase base{};
            if (R_SUCCEEDED(accountProfileGet(&prof, nullptr, &base)) && base.nickname[0] != '\0') {
                base.nickname[sizeof(base.nickname) - 1] = '\0';
                info.name = base.nickname;
            }
            accountProfileClose(&prof);
        }
        out.push_back(info);
    }
    accountExit();
    return out;
}

bool resolve_user_uid(const std::string &uid_hex, AccountUid &out_uid) {
    if (!uid_hex.empty()) {
        return parse_account_uid(uid_hex, out_uid);
    }
    auto users = list_switch_users();
    if (users.empty()) return false;
    out_uid = users[0].uid;
    return true;
}

RunningTitleCheck query_running_title_checked() {
    RunningTitleCheck out;
    if (!g_pm_services_ready) {
        out.state = RunningTitleState::ServiceUnavailable;
        return out;
    }
    u64 pid = 0;
    Result rc = pmdmntGetApplicationProcessId(&pid);
    if (R_FAILED(rc)) {
        // Distinguish PM "no running app" (2015-0001 / 0x20F) from real IPC errors
        if (R_MODULE(rc) == kPmModuleId && R_DESCRIPTION(rc) == kPmDescProcessNotFound) {
            out.state = RunningTitleState::Idle;
            return out;
        }
        out.state = RunningTitleState::IpcError;
        return out;
    }
    if (pid == 0) {
        out.state = RunningTitleState::Idle;
        return out;
    }
    u64 program_id = 0;
    Result rc_info = pminfoGetProgramId(&program_id, pid);
    if (R_FAILED(rc_info) || program_id == 0) {
        out.state = RunningTitleState::IpcError;
        return out;
    }
    out.state = RunningTitleState::Running;
    out.title_id = program_id;
    out.title_hex = format_title_id(program_id);
    return out;
}

std::string query_running_title_id(uint64_t *out_tid) {
    if (out_tid) *out_tid = 0;
    RunningTitleCheck chk = query_running_title_checked();
    if (chk.state == RunningTitleState::Running) {
        if (out_tid) *out_tid = chk.title_id;
        return chk.title_hex;
    }
    return {};
}

bool is_game_busy(uint64_t target_tid) {
    (void)target_tid;
    RunningTitleCheck chk = query_running_title_checked();
    return chk.state == RunningTitleState::Running;
}

bool recover_pending_switch_txn(bool &out_recovered, uint64_t target_tid, uint64_t now_ns) {
    out_recovered = false;
    TxnProbeStatus probe = txn_probe_pending(kTxnPendingPath);
    if (probe == TxnProbeStatus::NotFound) {
        g_txn_fail_streak = 0;
        g_txn_next_retry_ns = 0;
        return true;
    }
    if (probe == TxnProbeStatus::IoError) {
        append_boot_log("dual-txn probe io error");
        return false;
    }

    // Block only the affected title so one recovery failure never blocks other titles (CR-04)
    DualTxnRecord peek{};
    if (target_tid != 0 && txn_load_record(kTxnPendingPath, peek)) {
        std::string target_hex = format_title_id(target_tid);
        if (!peek.title_id.empty() && peek.title_id != target_hex) {
            return true;
        }
        if (peek.state == "conflict_preserved") {
            return false;
        }
    }

    // Exponential backoff on idle recovery failures (5s -> 15s -> 60s) to avoid looping every 1s
    if (target_tid == 0 && now_ns != 0 && g_txn_next_retry_ns != 0 && now_ns < g_txn_next_retry_ns) {
        return false;
    }

    RunningTitleCheck pm = query_running_title_checked();
    if (pm.state != RunningTitleState::Idle) {
        return false;
    }

    auto st = recover_pending_dual_txn(
        kTxnPendingPath,
        kTxnBackupPath,
        [](const DualTxnRecord &rec, const std::string &fixed_backup_path) -> DualTxnRestoreOutcome {
            uint64_t tid = 0;
            AccountUid uid{};
            if (!parse_title_id(rec.title_id, tid) || !parse_account_uid(rec.user_uid, uid)) {
                return DualTxnRestoreOutcome::Failed;
            }
            SaveContainerInfo user_info{}, dev_info{};
            if (!lookup_save_container_info(tid, FsSaveDataType_Account, &uid, user_info) ||
                !lookup_save_container_info(tid, FsSaveDataType_Device, nullptr, dev_info) ||
                !user_info.exists || !dev_info.exists) {
                return DualTxnRestoreOutcome::Failed;
            }
            bool mounted_user = R_SUCCEEDED(fsdevMountSaveData(kUserMount, tid, uid));
            bool mounted_dev = R_SUCCEEDED(fsdevMountDeviceSaveData(kDevMount, tid));
            if (!mounted_user || !mounted_dev) {
                if (mounted_dev) fsdevUnmountDevice(kDevMount);
                if (mounted_user) fsdevUnmountDevice(kUserMount);
                return DualTxnRestoreOutcome::Failed;
            }
            DualTxnRestoreOutcome outcome = restore_dual_containers_from_backup(
                rec,
                fixed_backup_path,
                std::string(kUserMount) + ":/",
                std::string(kDevMount) + ":/",
                []() { return R_SUCCEEDED(fsdevCommitDevice(kUserMount)); },
                []() { return R_SUCCEEDED(fsdevCommitDevice(kDevMount)); },
                [tid, uid](const SizeRecord &u_sz, const SizeRecord &d_sz) {
                    return persist_size_sidecar_ensured(user_size_sidecar_path(tid, uid), u_sz) &&
                           persist_size_sidecar_ensured(dev_size_sidecar_path(tid), d_sz);
                },
                [tid, uid, &user_info, &dev_info](const std::string &want_hash,
                                                  const SizeRecord &expect_u,
                                                  const SizeRecord &expect_d) -> bool {
                    // CR-04a: Reload sidecars with latest container quotas and verify final/backup hash before deleting journal
                    SizeRecord loaded_u{}, loaded_d{};
                    if (!load_expected_size_sidecar(user_size_sidecar_path(tid, uid), user_info.extra_size, expect_u, loaded_u) ||
                        !load_expected_size_sidecar(dev_size_sidecar_path(tid), dev_info.extra_size, expect_d, loaded_d)) {
                        return false;
                    }
                    DmSyncMeta check_meta{};
                    if (!dmsync_scan_roots(std::string(kUserMount) + ":/", std::string(kDevMount) + ":/",
                                           loaded_u, loaded_d, check_meta, nullptr, kMaxDirEnumNameBytes)) {
                        return false;
                    }
                    return check_meta.hash == want_hash;
                });
            fsdevUnmountDevice(kDevMount);
            fsdevUnmountDevice(kUserMount);
            return outcome;
        });

    if (st == DualTxnRecoverStatus::RecoveredToBackup || st == DualTxnRecoverStatus::CompletedSidecars) {
        out_recovered = true;
        g_txn_fail_streak = 0;
        g_txn_next_retry_ns = 0;
        append_boot_log(st == DualTxnRecoverStatus::CompletedSidecars
                            ? "dual-txn recovery: completed pending .size sidecars"
                            : "dual-txn recovery: restored previous save version");
        return true;
    }
    if (st == DualTxnRecoverStatus::NoPendingTxn || st == DualTxnRecoverStatus::CleanedNoop) {
        g_txn_fail_streak = 0;
        g_txn_next_retry_ns = 0;
        return true;
    }
    if (st == DualTxnRecoverStatus::ConflictPreserved) {
        g_txn_fail_streak = 3;
        if (now_ns != 0) g_txn_next_retry_ns = now_ns + 60000000000ULL;
        append_boot_log("dual-txn recovery: conflict preserved (player modified save after power loss)");
        return false;
    }
    ++g_txn_fail_streak;
    if (now_ns != 0) {
        uint64_t delay_ns = (g_txn_fail_streak <= 1) ? 5000000000ULL
                          : (g_txn_fail_streak == 2) ? 15000000000ULL
                          : 60000000000ULL;
        g_txn_next_retry_ns = now_ns + delay_ns;
    }
    append_boot_log("dual-txn recovery: failed, backing off");
    return false;
}

SaveQueryResult query_title_save(uint64_t tid,
                                 const AccountUid &uid,
                                 bool include_device,
                                 DmSyncPumpCallback pump_cb,
                                 void *pump_ctx) {
    SaveQueryResult res;
    res.title_id = format_title_id(tid);

    RunningTitleCheck pm = query_running_title_checked();
    if (pm.state == RunningTitleState::Running) {
        res.busy = true;
        return res;
    }
    if (pm.state != RunningTitleState::Idle) {
        res.error = "pm_unavailable";
        return res;
    }

    bool recovered = false;
    if (!recover_pending_switch_txn(recovered, tid)) {
        res.error = "pending_txn_recovery";
        return res;
    }

    SaveContainerInfo user_info{}, dev_info{};
    if (!lookup_save_container_info(tid, FsSaveDataType_Account, &uid, user_info)) {
        res.error = "reader_failed";
        return res;
    }
    if (include_device) {
        if (!lookup_save_container_info(tid, FsSaveDataType_Device, nullptr, dev_info)) {
            res.error = "reader_failed";
            return res;
        }
    }
    res.has_device_save = dev_info.exists;

    if (!user_info.exists && !dev_info.exists) {
        res.exists = false;
        return res;
    }

    bool mounted_user = false;
    bool mounted_dev = false;
    std::string user_root, dev_root;

    if (user_info.exists) {
        if (R_SUCCEEDED(fsdevMountSaveDataReadOnly(kUserMount, tid, uid))) {
            mounted_user = true;
            user_root = std::string(kUserMount) + ":/";
        } else {
            res.error = "mount_failed";
            return res;
        }
    }
    if (dev_info.exists) {
        if (R_SUCCEEDED(fsdevMountDeviceSaveData(kDevMount, tid))) {
            mounted_dev = true;
            dev_root = std::string(kDevMount) + ":/";
        } else {
            if (mounted_user) fsdevUnmountDevice(kUserMount);
            res.error = "mount_failed";
            return res;
        }
    }

    SizeRecord user_sz{}, dev_sz{};
    if (user_info.exists) {
        (void)load_persisted_size_sidecar(user_size_sidecar_path(tid, uid), user_info.extra_size, user_sz);
    }
    if (dev_info.exists) {
        (void)load_persisted_size_sidecar(dev_size_sidecar_path(tid), dev_info.extra_size, dev_sz);
    }

    DmSyncMeta meta{};
    DmSyncError scan_err = DmSyncError::None;
    bool ok = dmsync_scan_roots(user_root, dev_root, user_sz, dev_sz, meta, &scan_err,
                                kMaxDirEnumNameBytes, pump_cb, pump_ctx);

    if (mounted_dev) fsdevUnmountDevice(kDevMount);
    if (mounted_user) fsdevUnmountDevice(kUserMount);

    if (!ok) {
        res.error = (scan_err == DmSyncError::Aborted) ? "paused"
                  : (scan_err == DmSyncError::BudgetExceeded ? "budget_exceeded" : "scan_failed");
        return res;
    }

    res.exists = (meta.files > 0);
    res.hash = meta.hash;
    // B11: extra.timestamp is container write time; check content-hash logical time sidecar first when POSIX mtime is absent,
    // falling back to extra_ts only when no matching logical record exists.
    int64_t logical_saved = 0;
    if (meta.files > 0 && meta.saved <= 0 && load_logical_ts_sidecar(tid, uid, meta.hash, logical_saved)) {
        res.saved = logical_saved;
    } else {
        int64_t extra_ts = (user_info.extra_size.mtime > dev_info.extra_size.mtime)
            ? user_info.extra_size.mtime : dev_info.extra_size.mtime;
        res.saved = (meta.files > 0 && meta.saved <= 0 && extra_ts > 0) ? extra_ts : meta.saved;
    }
    res.size = meta.bytes;
    res.files = meta.files;
    res.has_size_record = meta.has_size_record;
    return res;
}

bool pull_title_save_to_bundle(uint64_t tid,
                               const AccountUid &uid,
                               bool include_device,
                               const std::string &device_name,
                               const std::string &out_bundle_path,
                               DmSyncMeta &out_meta,
                               std::string &out_err_code,
                               std::string &out_err_msg,
                               DmSyncPumpCallback pump_cb,
                               void *pump_ctx) {
    RunningTitleCheck pm = query_running_title_checked();
    if (pm.state == RunningTitleState::Running) {
        out_err_code = "ERR_GAME_BUSY";
        out_err_msg = "A game is currently running on Switch.";
        return false;
    }
    if (pm.state != RunningTitleState::Idle) {
        out_err_code = "ERR_IO";
        out_err_msg = "PM service unavailable; refusing save access.";
        return false;
    }

    bool recovered = false;
    if (!recover_pending_switch_txn(recovered, tid)) {
        out_err_code = "ERR_PARTIAL_COMMIT";
        out_err_msg = "Pending dual-container rollback has not completed yet.";
        return false;
    }

    SaveContainerInfo user_info{}, dev_info{};
    if (!lookup_save_container_info(tid, FsSaveDataType_Account, &uid, user_info)) {
        out_err_code = "ERR_IO";
        out_err_msg = "Failed to query Switch save metadata.";
        return false;
    }
    if (include_device) {
        if (!lookup_save_container_info(tid, FsSaveDataType_Device, nullptr, dev_info)) {
            out_err_code = "ERR_IO";
            out_err_msg = "Failed to query Switch device save metadata.";
            return false;
        }
    }
    if (!user_info.exists && !dev_info.exists) {
        out_err_code = "ERR_NOT_FOUND";
        out_err_msg = "Save data not found on Switch.";
        return false;
    }

    bool mounted_user = false;
    bool mounted_dev = false;
    std::string user_root, dev_root;

    if (user_info.exists) {
        if (R_SUCCEEDED(fsdevMountSaveDataReadOnly(kUserMount, tid, uid))) {
            mounted_user = true;
            user_root = std::string(kUserMount) + ":/";
        } else {
            out_err_code = "ERR_IO";
            out_err_msg = "Failed to mount Switch user save data.";
            return false;
        }
    }
    if (dev_info.exists) {
        if (R_SUCCEEDED(fsdevMountDeviceSaveData(kDevMount, tid))) {
            mounted_dev = true;
            dev_root = std::string(kDevMount) + ":/";
        } else {
            if (mounted_user) fsdevUnmountDevice(kUserMount);
            out_err_code = "ERR_IO";
            out_err_msg = "Failed to mount Switch device save data.";
            return false;
        }
    }

    SizeRecord user_sz{}, dev_sz{};
    if (user_info.exists) {
        (void)load_persisted_size_sidecar(user_size_sidecar_path(tid, uid), user_info.extra_size, user_sz);
    }
    if (dev_info.exists) {
        (void)load_persisted_size_sidecar(dev_size_sidecar_path(tid), dev_info.extra_size, dev_sz);
    }

    // B11: Look up logical save time sidecar by content hash before falling back to container write time.
    int64_t fallback_ts = (user_info.extra_size.mtime > dev_info.extra_size.mtime)
        ? user_info.extra_size.mtime : dev_info.extra_size.mtime;
    DmSyncError pack_err = DmSyncError::None;
    bool ok = dmsync_pack_roots(user_root, dev_root, user_sz, dev_sz,
                                format_title_id(tid), device_name, out_bundle_path, out_meta, 0, &pack_err,
                                kMaxDirEnumNameBytes, pump_cb, pump_ctx);
    if (ok && out_meta.files > 0 && out_meta.saved <= 0) {
        int64_t logical_saved = 0;
        int64_t chosen_saved = load_logical_ts_sidecar(tid, uid, out_meta.hash, logical_saved)
            ? logical_saved
            : fallback_ts;
        if (chosen_saved > 0) {
            out_meta.saved = chosen_saved;
            FILE *hf = std::fopen(out_bundle_path.c_str(), "r+b");
            if (hf) {
                uint8_t ts_le[8];
                uint64_t uv = static_cast<uint64_t>(chosen_saved);
                for (int i = 0; i < 8; ++i) ts_le[i] = static_cast<uint8_t>((uv >> (i * 8)) & 0xFF);
                if (std::fseek(hf, 48, SEEK_SET) == 0 && std::fwrite(ts_le, 1, 8, hf) == 8) {
                    (void)std::fflush(hf);
                }
                (void)std::fclose(hf);
            }
        }
    }

    if (mounted_dev) fsdevUnmountDevice(kDevMount);
    if (mounted_user) fsdevUnmountDevice(kUserMount);

    if (!ok) {
        out_err_code = (pack_err == DmSyncError::Aborted) ? "ERR_PAUSED"
                     : (pack_err == DmSyncError::BudgetExceeded ? "ERR_QUOTA_EXCEEDED" : "ERR_IO");
        out_err_msg = (pack_err == DmSyncError::Aborted)
            ? "Sync is paused on Switch."
            : (pack_err == DmSyncError::BudgetExceeded
                ? "Switch save directory exceeds memory budget."
                : "Failed to pack DMSYNC1 archive.");
        return false;
    }
    if (out_meta.files == 0 || out_meta.hash.empty()) {
        std::remove(out_bundle_path.c_str());
        out_err_code = "ERR_NOT_FOUND";
        out_err_msg = "Switch save container has no files.";
        return false;
    }
    return true;
}

bool push_bundle_to_title_save(uint64_t tid,
                               const AccountUid &uid,
                               bool include_device,
                               const std::string &expected_hash,
                               const std::string &expected_archive_hash,
                               const std::string &expected_canonical_hash,
                               const std::string &bundle_path,
                               DmSyncMeta &out_meta,
                               std::string &out_err_code,
                               std::string &out_err_msg,
                               std::string &out_current_hash,
                               bool &out_partial_commit,
                               DmSyncPumpCallback pump_cb,
                               void *pump_ctx) {
    out_current_hash.clear();
    out_partial_commit = false;

    RunningTitleCheck pm = query_running_title_checked();
    if (pm.state == RunningTitleState::Running) {
        out_err_code = "ERR_GAME_BUSY";
        out_err_msg = "A game is currently running on Switch.";
        return false;
    }
    if (pm.state != RunningTitleState::Idle) {
        out_err_code = "ERR_IO";
        out_err_msg = "PM service unavailable; refusing write.";
        return false;
    }

    bool recovered = false;
    if (!recover_pending_switch_txn(recovered, tid)) {
        out_err_code = "ERR_PARTIAL_COMMIT";
        out_err_msg = "Pending dual-container rollback has not completed yet.";
        return false;
    }

    // 1. Fully validate archive (guest maps, collisions, heap budget, .size) before mounting saves
    DmSyncMeta verified{};
    DmSyncError verify_err = DmSyncError::None;
    if (!dmsync_verify_and_unpack(bundle_path, format_title_id(tid), "", "", verified, &verify_err,
                                  false, kMaxUnpackMetaBytes, pump_cb, pump_ctx)) {
        out_err_code = (verify_err == DmSyncError::Aborted) ? "ERR_PAUSED"
                     : (verify_err == DmSyncError::BudgetExceeded ? "ERR_QUOTA_EXCEEDED" : "ERR_CORRUPT_ARCHIVE");
        out_err_msg = (verify_err == DmSyncError::Aborted)
            ? "Sync is paused on Switch."
            : (verify_err == DmSyncError::BudgetExceeded
                ? "Archive exceeds sysmodule path/memory budget."
                : "DMSYNC1 archive verification failed or TitleID mismatched.");
        return false;
    }
    if (verified.files == 0 || verified.hash.empty()) {
        out_err_code = "ERR_CORRUPT_ARCHIVE";
        out_err_msg = "Refusing to overwrite Switch save with an empty archive.";
        return false;
    }
    if (!expected_archive_hash.empty() && verified.hash != expected_archive_hash) {
        out_err_code = "ERR_CORRUPT_ARCHIVE";
        out_err_msg = "DMSYNC1 archive hash does not match commit request.";
        return false;
    }

    // 2. Re-verify Switch save hash (CAS) and running state
    SaveQueryResult current = query_title_save(tid, uid, include_device, pump_cb, pump_ctx);
    if (current.busy) {
        out_err_code = "ERR_GAME_BUSY";
        out_err_msg = "A game started before commit.";
        return false;
    }
    if (!current.error.empty()) {
        out_err_code = "ERR_IO";
        out_err_msg = "Unable to inspect current Switch save before write.";
        return false;
    }
    out_current_hash = current.hash;
    if (current.hash != expected_hash) {
        out_err_code = "ERR_HASH_MISMATCH";
        out_err_msg = "Switch save changed since expected_hash.";
        return false;
    }

    // 3. Check container existence and .size quota before mounting (never drop .size silently)
    SaveContainerInfo user_info{}, dev_info{};
    if (!lookup_save_container_info(tid, FsSaveDataType_Account, &uid, user_info)) {
        out_err_code = "ERR_IO";
        out_err_msg = "Failed to inspect target Switch user save container.";
        return false;
    }
    if (include_device) {
        if (!lookup_save_container_info(tid, FsSaveDataType_Device, nullptr, dev_info)) {
            out_err_code = "ERR_IO";
            out_err_msg = "Failed to inspect target Switch device save container.";
            return false;
        }
    }
    if (!user_info.exists && !dev_info.exists) {
        out_err_code = "ERR_NOT_FOUND";
        out_err_msg = "Target Switch save container does not exist.";
        return false;
    }
    if ((verified.has_user_entries && !user_info.exists) ||
        (verified.has_device_entries && !dev_info.exists)) {
        out_err_code = "ERR_NOT_FOUND";
        out_err_msg = verified.has_device_entries && !dev_info.exists
            ? "Target Switch device save container is unavailable."
            : "Target Switch user save container is unavailable.";
        return false;
    }

    if (verified.save_size.present) {
        std::string quota_msg;
        if (!ensure_container_quota_for_size_record(tid, FsSaveDataType_Account, &uid, user_info, verified.save_size, quota_msg)) {
            out_err_code = "ERR_QUOTA_EXCEEDED";
            out_err_msg = quota_msg;
            return false;
        }
    } else if (user_info.exists && verified.user_bytes > 0) {
        // iOS/Mac DMSYNC1 bundles omit type=3 .size records; extend physical container quota (data + journal)
        // when needed without mutating verified.save_size so no synthetic .size sidecar is written.
        SizeRecord auto_user_req = compute_auto_save_quota(verified.user_bytes, verified.user_files, user_info.extra_size);
        if (auto_user_req.present) {
            std::string quota_msg;
            if (!ensure_container_quota_for_size_record(tid, FsSaveDataType_Account, &uid, user_info, auto_user_req, quota_msg)) {
                out_err_code = "ERR_QUOTA_EXCEEDED";
                out_err_msg = quota_msg;
                return false;
            }
        }
    }
    if (verified.device_size.present) {
        std::string quota_msg;
        if (!ensure_container_quota_for_size_record(tid, FsSaveDataType_Device, nullptr, dev_info, verified.device_size, quota_msg)) {
            out_err_code = "ERR_QUOTA_EXCEEDED";
            out_err_msg = quota_msg;
            return false;
        }
    } else if (dev_info.exists && verified.device_bytes > 0) {
        SizeRecord auto_dev_req = compute_auto_save_quota(verified.device_bytes, verified.device_files, dev_info.extra_size);
        if (auto_dev_req.present) {
            std::string quota_msg;
            if (!ensure_container_quota_for_size_record(tid, FsSaveDataType_Device, nullptr, dev_info, auto_dev_req, quota_msg)) {
                out_err_code = "ERR_QUOTA_EXCEEDED";
                out_err_msg = quota_msg;
                return false;
            }
        }
    }

    // Read currently persisted sidecars so dual-container backups keep old quotas
    SizeRecord cur_user_sz{}, cur_dev_sz{};
    if (user_info.exists) {
        (void)load_persisted_size_sidecar(user_size_sidecar_path(tid, uid), user_info.extra_size, cur_user_sz);
    }
    if (dev_info.exists) {
        (void)load_persisted_size_sidecar(dev_size_sidecar_path(tid), dev_info.extra_size, cur_dev_sz);
    }

    // 4. Mount target container read-write
    bool mounted_user = false;
    bool mounted_dev = false;
    std::string user_root, dev_root;

    if (user_info.exists) {
        if (R_SUCCEEDED(fsdevMountSaveData(kUserMount, tid, uid))) {
            mounted_user = true;
            user_root = std::string(kUserMount) + ":/";
        } else {
            out_err_code = "ERR_IO";
            out_err_msg = "Failed to mount Switch user save container for write.";
            return false;
        }
    }
    if (dev_info.exists) {
        if (R_SUCCEEDED(fsdevMountDeviceSaveData(kDevMount, tid))) {
            mounted_dev = true;
            dev_root = std::string(kDevMount) + ":/";
        } else {
            if (mounted_user) fsdevUnmountDevice(kUserMount);
            out_err_code = "ERR_IO";
            out_err_msg = "Failed to mount Switch device save container for write.";
            return false;
        }
    }

    auto check_abort_before_commit = [pump_cb, pump_ctx](std::string &code, std::string &msg) -> bool {
        if (pump_cb && !pump_cb(pump_ctx)) {
            code = "ERR_PAUSED";
            msg = "Sync is paused on Switch; aborting without commit.";
            return true;
        }
        if (query_running_title_checked().state != RunningTitleState::Idle) {
            code = "ERR_GAME_BUSY";
            msg = "Game launched or PM unavailable during write; aborting without commit.";
            return true;
        }
        return false;
    };

    bool ok = false;
    std::string expected_post_hash;
    bool dual_txn_handled_sidecars = false;
    SaveQueryResult post{};

    if (mounted_user && mounted_dev) {
        // CR-04: Confirm global transaction slot is empty before dual-container writes so other pending/conflict backups are untouched.
        if (txn_probe_pending(kTxnPendingPath) != TxnProbeStatus::NotFound) {
            fsdevUnmountDevice(kDevMount);
            fsdevUnmountDevice(kUserMount);
            out_err_code = "ERR_PARTIAL_COMMIT";
            out_err_msg = "Another dual-container recovery journal is pending; refusing write to preserve existing backup.";
            return false;
        }
        if (!has_enough_sd_space(current.size + 1024 * 1024)) {
            fsdevUnmountDevice(kDevMount);
            fsdevUnmountDevice(kUserMount);
            out_err_code = "ERR_QUOTA_EXCEEDED";
            out_err_msg = "Insufficient SD card space for dual-container rollback backup.";
            return false;
        }
        ensure_config_dirs();
        auto txn_res = execute_dual_container_push_txn(
            kTxnPendingPath,
            kTxnBackupPath,
            format_title_id(tid),
            format_account_uid(uid),
            bundle_path,
            verified.hash,
            user_root,
            dev_root,
            cur_user_sz,
            cur_dev_sz,
            verified.save_size,
            verified.device_size,
            verified.has_guest_names,
            expected_canonical_hash,
            check_abort_before_commit,
            []() { return R_SUCCEEDED(fsdevCommitDevice(kUserMount)); },
            []() { return R_SUCCEEDED(fsdevCommitDevice(kDevMount)); },
            [tid, uid](const SizeRecord &u_sz, const SizeRecord &d_sz) {
                return persist_size_sidecar_ensured(user_size_sidecar_path(tid, uid), u_sz) &&
                       persist_size_sidecar_ensured(dev_size_sidecar_path(tid), d_sz);
            },
            [&](const std::string &want_hash, std::string &err_out) {
                // CR-04a: Load expected sidecars using refreshed post-expansion user_info/dev_info.extra_size
                SizeRecord loaded_u{}, loaded_d{};
                if (!load_expected_size_sidecar(user_size_sidecar_path(tid, uid), user_info.extra_size, verified.save_size, loaded_u) ||
                    !load_expected_size_sidecar(dev_size_sidecar_path(tid), dev_info.extra_size, verified.device_size, loaded_d)) {
                    err_out = "Persisted .size sidecar failed validation against refreshed container quota.";
                    return false;
                }
                DmSyncMeta check_meta{};
                if (!dmsync_scan_roots(user_root, dev_root, loaded_u, loaded_d, check_meta, nullptr,
                                       kMaxDirEnumNameBytes, pump_cb, pump_ctx)) {
                    err_out = "Post-commit verification scan failed.";
                    return false;
                }
                if (check_meta.hash != want_hash) {
                    err_out = "Post-commit verification hash mismatch.";
                    return false;
                }
                post.hash = check_meta.hash;
                post.files = check_meta.files;
                post.size = check_meta.bytes;
                int64_t extra_ts = (user_info.extra_size.mtime > dev_info.extra_size.mtime)
                    ? user_info.extra_size.mtime : dev_info.extra_size.mtime;
                // B11: Preserve logical check_meta.saved after commit; fall back to extra_ts only when unset.
                post.saved = (check_meta.files > 0 && check_meta.saved <= 0 && extra_ts > 0) ? extra_ts : check_meta.saved;
                post.has_size_record = check_meta.has_size_record;
                return true;
            },
            out_meta,
            expected_post_hash,
            out_err_code,
            out_err_msg,
            kMaxDirEnumNameBytes,
            kMaxUnpackMetaBytes,
            pump_cb,
            pump_ctx);
        if (txn_res == DualTxnPushStatus::Committed) {
            ok = true;
            dual_txn_handled_sidecars = true;
        } else if (txn_res == DualTxnPushStatus::PartialCommitPendingRecovery) {
            out_partial_commit = true;
        }
    } else {
        // Single-container commit: fsdevCommitDevice is atomic; skipping commit discards changes cleanly.
        ok = true;
        DmSyncError step_err = DmSyncError::None;
        if (mounted_user && !dmsync_clear_directory_bounded(user_root, pump_cb, pump_ctx, &step_err)) {
            ok = false;
            out_err_code = (step_err == DmSyncError::Aborted) ? "ERR_PAUSED" : "ERR_IO";
            out_err_msg = "Failed to clear existing user save directory.";
        }
        if (ok && mounted_dev && !dmsync_clear_directory_bounded(dev_root, pump_cb, pump_ctx, &step_err)) {
            ok = false;
            out_err_code = (step_err == DmSyncError::Aborted) ? "ERR_PAUSED" : "ERR_IO";
            out_err_msg = "Failed to clear existing device save directory.";
        }
        if (ok) {
            DmSyncError unpack_err = DmSyncError::None;
            std::string unpack_diag;
            if (!dmsync_verify_and_unpack(bundle_path, format_title_id(tid), user_root, dev_root, out_meta,
                                          &unpack_err, false, kMaxUnpackMetaBytes, pump_cb, pump_ctx, false, &unpack_diag)) {
                ok = false;
                out_err_code = (unpack_err == DmSyncError::Aborted) ? "ERR_PAUSED"
                             : (unpack_err == DmSyncError::BudgetExceeded ? "ERR_QUOTA_EXCEEDED" : "ERR_IO");
                out_err_msg = "Failed to unpack DMSYNC1 into Switch save.";
                if (!unpack_diag.empty()) {
                    out_err_msg += " (" + unpack_diag + ")";
                } else {
                    out_err_msg += " (err=" + std::to_string(static_cast<int>(unpack_err)) + ")";
                }
            }
        }
        // CR-06 / CR-06a: Verify non-empty staged rescan, counts, sizes, and canonical hash before commit;
        // guest archives must match the client-supplied canonical_hash or abort before commit.
        if (ok) {
            DmSyncMeta staged_meta{};
            DmSyncError scan_err = DmSyncError::None;
            if (!dmsync_scan_roots(user_root, dev_root,
                                   mounted_user ? verified.save_size : SizeRecord{},
                                   mounted_dev ? verified.device_size : SizeRecord{},
                                   staged_meta, &scan_err, kMaxDirEnumNameBytes, pump_cb, pump_ctx)) {
                ok = false;
                out_err_code = (scan_err == DmSyncError::Aborted) ? "ERR_PAUSED" : "ERR_IO";
                out_err_msg = "Failed to scan staged save before commit.";
            } else if (staged_meta.hash.empty() ||
                       staged_meta.files != out_meta.files ||
                       staged_meta.bytes != out_meta.bytes) {
                ok = false;
                out_err_code = "ERR_CORRUPT_ARCHIVE";
                out_err_msg = "Staged Switch save is empty or lost entries during native scan before commit.";
            } else if (!verified.has_guest_names && staged_meta.hash != verified.hash) {
                ok = false;
                out_err_code = "ERR_IO";
                out_err_msg = "Staged Switch save hash disagreed with uploaded archive before commit.";
            } else if (verified.has_guest_names &&
                       (expected_canonical_hash.empty() || staged_meta.hash != expected_canonical_hash)) {
                ok = false;
                out_err_code = "ERR_CORRUPT_ARCHIVE";
                out_err_msg = "Guest-alias archive canonical hash is missing or disagreed with staged Switch save before commit.";
            } else {
                expected_post_hash = staged_meta.hash;
            }
        }
        if (ok && check_abort_before_commit(out_err_code, out_err_msg)) {
            ok = false;
        }
        if (ok) {
            Result rc = mounted_user ? fsdevCommitDevice(kUserMount) : fsdevCommitDevice(kDevMount);
            if (R_FAILED(rc)) {
                ok = false;
                char msg[96];
                std::snprintf(msg, sizeof(msg), "fsdevCommitDevice failed (0x%x).", rc);
                out_err_code = "ERR_IO";
                out_err_msg = msg;
            }
        }
    }

    if (mounted_dev) fsdevUnmountDevice(kDevMount);
    if (mounted_user) fsdevUnmountDevice(kUserMount);

    if (!ok) return false;

    if (!dual_txn_handled_sidecars) {
        // Single-container: persist .size sidecars and rescan to confirm expected_post_hash
        bool sidecar_ok = true;
        if (user_info.exists && !persist_size_sidecar_ensured(user_size_sidecar_path(tid, uid), verified.save_size)) {
            sidecar_ok = false;
        }
        if (sidecar_ok && dev_info.exists && !persist_size_sidecar_ensured(dev_size_sidecar_path(tid), verified.device_size)) {
            sidecar_ok = false;
        }
        if (!sidecar_ok) {
            out_err_code = "ERR_IO";
            out_err_msg = "Failed to persist .size sidecar metadata after save commit.";
            return false;
        }

        post = query_title_save(tid, uid, include_device, pump_cb, pump_ctx);
        if (!post.error.empty() || post.busy || post.hash.empty()) {
            out_err_code = "ERR_IO";
            out_err_msg = "Post-commit verification scan failed.";
            return false;
        }
        if (post.hash != expected_post_hash) {
            out_err_code = "ERR_IO";
            out_err_msg = "Post-commit Switch save hash disagreed with staged canonical hash.";
            return false;
        }
    }

    // B11: Record archive header logical save time keyed by new content hash after commit.
    save_logical_ts_sidecar(tid, uid, post.hash, verified.saved);
    out_meta.hash = post.hash;
    out_meta.files = post.files;
    out_meta.bytes = post.size;
    out_meta.saved = (verified.saved > 0) ? verified.saved : post.saved;
    out_meta.has_size_record = post.has_size_record;
    return true;
}

} // namespace nxsync
