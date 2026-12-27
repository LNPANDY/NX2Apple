#pragma once

#include "dmsync.hpp"

#ifdef NXSYNC_HOST_TEST
#include <cstdint>
struct AccountUid {
    uint64_t uid[2] = {0, 0};
};
#else
#include <switch.h>
#endif

#include <cstdint>
#include <string>
#include <vector>

namespace nxsync {

struct SwitchUserInfo {
    int index = 0;
    AccountUid uid = {};
    std::string uid_hex;
    std::string name;
};

struct SaveQueryResult {
    std::string title_id;
    bool exists = false;
    bool busy = false;
    std::string hash;
    int64_t saved = 0;
    uint64_t size = 0;
    uint32_t files = 0;
    bool has_device_save = false;
    bool has_size_record = false;
    std::string error;
};

enum class RunningTitleState {
    Idle,
    Running,
    ServiceUnavailable,
    IpcError,
};

struct RunningTitleCheck {
    RunningTitleState state = RunningTitleState::ServiceUnavailable;
    uint64_t title_id = 0;
    std::string title_hex;
};

// Updates pm:dmnt / pm:info readiness (called by main.cpp after init and backoff retries)
void set_pm_services_ready(bool ready);
bool are_pm_services_ready();

// Parses and formats TitleID (16 upper hex) and AccountUid (32 lower hex)
bool parse_title_id(const std::string &hex, uint64_t &out_tid);
std::string format_title_id(uint64_t tid);
std::string format_account_uid(const AccountUid &uid);
bool parse_account_uid(const std::string &hex, AccountUid &out_uid);

// Reads system nickname, model, and user list
std::string query_system_device_name();
std::string query_system_model();
std::vector<SwitchUserInfo> list_switch_users();
bool resolve_user_uid(const std::string &uid_hex, AccountUid &out_uid);

// Distinguishes no foreground app / running app / PM unavailable / real IPC error
RunningTitleCheck query_running_title_checked();
std::string query_running_title_id(uint64_t *out_tid = nullptr);
bool is_game_busy(uint64_t target_tid);

// Recovers pending dual-container transactions at boot/idle (isolated per target_tid with failure backoff).
bool recover_pending_switch_txn(bool &out_recovered, uint64_t target_tid = 0, uint64_t now_ns = 0);

// Queries save status for a TitleID (marks busy when running; reports errors explicitly instead of faking empty saves)
SaveQueryResult query_title_save(uint64_t tid,
                                 const AccountUid &uid,
                                 bool include_device,
                                 DmSyncPumpCallback pump_cb = nullptr,
                                 void *pump_ctx = nullptr);

// Atomically pulls and packs into out_bundle_path (fails when running or paused)
bool pull_title_save_to_bundle(uint64_t tid,
                               const AccountUid &uid,
                               bool include_device,
                               const std::string &device_name,
                               const std::string &out_bundle_path,
                               DmSyncMeta &out_meta,
                               std::string &out_err_code,
                               std::string &out_err_msg,
                               DmSyncPumpCallback pump_cb = nullptr,
                               void *pump_ctx = nullptr);

// Atomic write with expected_hash CAS, busy/pause double check, .size quota check, and dual-container rollback;
// validates canonical hash before commit and rescans after commit.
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
                               DmSyncPumpCallback pump_cb = nullptr,
                               void *pump_ctx = nullptr);

} // namespace nxsync
