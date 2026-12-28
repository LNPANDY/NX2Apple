#pragma once

#include <cstdint>
#include <cstring>
#include <string>

namespace nxsync {

constexpr char kConfigDir[] = "sdmc:/config/nxsync";
constexpr char kTmpDir[] = "sdmc:/config/nxsync/tmp";
constexpr char kTxnDir[] = "sdmc:/config/nxsync/txn";
constexpr char kTxnPendingPath[] = "sdmc:/config/nxsync/txn/pending.json";
constexpr char kTxnBackupPath[] = "sdmc:/config/nxsync/txn/backup.dmsync";
constexpr char kSizesDir[] = "sdmc:/config/nxsync/sizes";
constexpr char kDeviceIdPath[] = "sdmc:/config/nxsync/device_id";
constexpr char kLinkKeyPath[] = "sdmc:/config/nxsync/link.key";
constexpr char kConfigJsonPath[] = "sdmc:/config/nxsync/config.json";
constexpr char kStatusJsonPath[] = "sdmc:/config/nxsync/status.json";
constexpr char kPairRequestPath[] = "sdmc:/config/nxsync/pair_request.json";
constexpr char kPairResponsePath[] = "sdmc:/config/nxsync/pair_response";
constexpr char kRequestPath[] = "sdmc:/config/nxsync/request";
constexpr char kBootLogPath[] = "sdmc:/config/nxsync/boot.log";
constexpr char kBootLogOldPath[] = "sdmc:/config/nxsync/boot.old.log";

struct RuntimeConfig {
    std::string device_id;      // 16 lower hex, persistent
    std::string device_name;    // Optional override; defaults to system nickname when empty
    uint16_t udp_port = 45871;
    uint16_t tcp_port = 45872;
    bool has_link_key = false;
    uint8_t link_key[32] = {};

    bool equals(const RuntimeConfig &other) const {
        return device_id == other.device_id &&
               device_name == other.device_name &&
               udp_port == other.udp_port &&
               tcp_port == other.tcp_port &&
               has_link_key == other.has_link_key &&
               std::memcmp(link_key, other.link_key, sizeof(link_key)) == 0;
    }
};

struct StatusSnapshot {
    bool running = true;
    bool online = false;
    bool listening = false;
    bool waking_delay = false;
    bool paused = false;
    bool has_link_key = false;
    bool pair_pending = false;
    std::string device_id;
    std::string device_name;
    std::string model;
    std::string ip_address;
    uint16_t tcp_port = 45872;
    std::string running_title;
    uint64_t generation = 1;
    std::string last_sync_action;
    std::string last_sync_title;
    std::string last_sync_result;
    std::string sync_phase;     // Transient phase (e.g. "backup"); empty when idle; never overwrites last_sync_*
    int64_t last_sync_time = 0;
    int64_t updated_at = 0;
};

struct PairRequestSnapshot {
    std::string request_id;
    std::string client_name;
    std::string client_platform;
    std::string pin_code;
    int64_t expires_at = 0;
    int64_t ttl_sec = 90;
};

enum class OverlayRequest {
    None,
    Sync,
    Pause,
    Resume,
    PairApprove,
    PairReject,
};

struct OverlayRequestDetail {
    OverlayRequest type = OverlayRequest::None;
    std::string request_id;
};

// CR-14: Decouple pending config reload from pause/resume intent so sync -> pause never undoes the trailing pause,
// and pause -> sync still resumes and reloads config.
struct OverlayRequestState {
    bool paused = false;
    bool pending_sync_reload = false;
    bool pending_resume_beacon = false;
};

inline void apply_overlay_request_state(OverlayRequest req, OverlayRequestState &st) {
    switch (req) {
        case OverlayRequest::Pause:
            st.paused = true;
            st.pending_resume_beacon = false;
            break;
        case OverlayRequest::Resume:
            st.paused = false;
            st.pending_resume_beacon = true;
            break;
        case OverlayRequest::Sync:
            st.paused = false;
            st.pending_sync_reload = true;
            st.pending_resume_beacon = true;
            break;
        case OverlayRequest::None:
        case OverlayRequest::PairApprove:
        case OverlayRequest::PairReject:
            break;
    }
}

bool ensure_config_dirs();
bool load_or_create_config(RuntimeConfig &cfg);
bool write_link_key_file(const uint8_t key[32]);
bool write_status_json(const StatusSnapshot &st);
bool write_pair_request_json(const PairRequestSnapshot &req);
void remove_pair_request_json();
OverlayRequestDetail poll_pair_response();
void remove_pair_response();
OverlayRequestDetail poll_overlay_request_detail();
OverlayRequest poll_overlay_request();
void append_boot_log(const char *msg);
void append_boot_log_rc(const char *what, uint32_t rc);

} // namespace nxsync
