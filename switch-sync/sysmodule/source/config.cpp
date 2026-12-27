#include "config.hpp"

#include "crypto.hpp"
#include "protocol.hpp"

#include <switch.h>

#include <cctype>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <sys/stat.h>
#include <unistd.h>

namespace nxsync {

namespace {

constexpr size_t kMaxBootLogBytes = 32 * 1024; // Cap boot.log at 32 KiB

bool read_file_bytes(const char *path, std::string &out, size_t max_len) {
    FILE *f = std::fopen(path, "rb");
    if (!f) return false;
    out.clear();
    char buf[256];
    while (out.size() < max_len) {
        size_t want = sizeof(buf);
        if (max_len - out.size() < want) want = max_len - out.size();
        size_t n = std::fread(buf, 1, want, f);
        if (n == 0) break;
        out.append(buf, n);
    }
    std::fclose(f);
    return true;
}

bool write_file_atomic(const char *path, const void *data, size_t len) {
    std::string tmp = std::string(path) + ".tmp";
    FILE *f = std::fopen(tmp.c_str(), "wb");
    if (!f) return false;
    bool write_ok = (len == 0 || std::fwrite(data, 1, len, f) == len);
    bool flush_ok = (std::fflush(f) == 0);
    bool close_ok = (std::fclose(f) == 0);
    if (!write_ok || !flush_ok || !close_ok) {
        std::remove(tmp.c_str());
        return false;
    }
    std::remove(path);
    if (std::rename(tmp.c_str(), path) != 0) {
        std::remove(tmp.c_str());
        return false;
    }
    return true;
}

std::string trim_ascii(const std::string &s) {
    size_t a = 0;
    while (a < s.size() && std::isspace(static_cast<unsigned char>(s[a]))) ++a;
    size_t b = s.size();
    while (b > a && std::isspace(static_cast<unsigned char>(s[b - 1]))) --b;
    return s.substr(a, b - a);
}

bool is_valid_device_id(const std::string &id) {
    if (id.size() != 16) return false;
    for (char c : id) {
        bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
        if (!ok) return false;
    }
    return true;
}

} // namespace

bool ensure_config_dirs() {
    mkdir("sdmc:/config", 0755);
    mkdir(kConfigDir, 0755);
    mkdir(kTmpDir, 0755);
    mkdir(kTxnDir, 0755);
    mkdir(kSizesDir, 0755);
    struct stat st{};
    return stat(kConfigDir, &st) == 0 && S_ISDIR(st.st_mode);
}

bool load_or_create_config(RuntimeConfig &cfg) {
    ensure_config_dirs();

    // Reset fields overridable by config.json / link.key before reload so removed items never leave stale config
    std::string fallback_device_id = cfg.device_id;
    cfg.device_id.clear();
    cfg.device_name.clear();
    cfg.udp_port = kDefaultUdpPort;
    cfg.tcp_port = kDefaultTcpPort;
    cfg.has_link_key = false;
    std::memset(cfg.link_key, 0, sizeof(cfg.link_key));

    // Load optional config.json first so preset config can serve as fallback before standalone device_id / link.key exist
    std::string json;
    bool has_config_json = read_file_bytes(kConfigJsonPath, json, 8192);

    // 1. Load or generate persistent device_id (16 lower hex): device_id file -> config.json -> in-memory -> random
    std::string id_raw;
    if (read_file_bytes(kDeviceIdPath, id_raw, 64)) {
        std::string trimmed = trim_ascii(id_raw);
        for (char &c : trimmed) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (is_valid_device_id(trimmed)) {
            cfg.device_id = trimmed;
        }
    }
    if (!is_valid_device_id(cfg.device_id) && has_config_json) {
        std::string json_id;
        if (json_get_string(json, "device_id", json_id)) {
            std::string trimmed = trim_ascii(json_id);
            for (char &c : trimmed) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
            if (is_valid_device_id(trimmed)) {
                cfg.device_id = trimmed;
                std::string line = cfg.device_id + "\n";
                write_file_atomic(kDeviceIdPath, line.data(), line.size());
            }
        }
    }
    if (!is_valid_device_id(cfg.device_id) && is_valid_device_id(fallback_device_id)) {
        cfg.device_id = fallback_device_id;
    }
    if (!is_valid_device_id(cfg.device_id)) {
        uint8_t rnd[8] = {};
        randomGet(rnd, sizeof(rnd));
        cfg.device_id = bytes_to_lower_hex(rnd, sizeof(rnd));
        std::string line = cfg.device_id + "\n";
        write_file_atomic(kDeviceIdPath, line.data(), line.size());
    }

    // 2. Load 32-byte pre-shared link.key (64-char hex text or 32 raw bytes)
    std::string key_raw;
    if (read_file_bytes(kLinkKeyPath, key_raw, 256)) {
        if (key_raw.size() == 32) {
            std::memcpy(cfg.link_key, key_raw.data(), 32);
            cfg.has_link_key = true;
        } else {
            std::string trimmed = trim_ascii(key_raw);
            if (hex_to_bytes(trimmed, cfg.link_key, 32)) {
                cfg.has_link_key = true;
            }
        }
    }

    // 3. Parse config.json (name, fallback link_key, ports)
    if (has_config_json) {
        std::string custom_name;
        if (json_get_string(json, "device_name", custom_name) && !custom_name.empty()) {
            cfg.device_name = custom_name;
        }
        if (!cfg.has_link_key) {
            std::string json_key;
            if (json_get_string(json, "link_key", json_key)) {
                std::string trimmed = trim_ascii(json_key);
                if (hex_to_bytes(trimmed, cfg.link_key, 32)) {
                    cfg.has_link_key = true;
                }
            }
        }
        uint64_t udp_p = 0;
        if (json_get_uint64(json, "udp_port", udp_p) && udp_p >= 1024 && udp_p <= 65535) {
            cfg.udp_port = static_cast<uint16_t>(udp_p);
        }
        uint64_t tcp_p = 0;
        if (json_get_uint64(json, "tcp_port", tcp_p) && tcp_p >= 1024 && tcp_p <= 65535) {
            cfg.tcp_port = static_cast<uint16_t>(tcp_p);
        }
    }

    return true;
}

bool write_link_key_file(const uint8_t key[32]) {
    ensure_config_dirs();
    std::string line = bytes_to_lower_hex(key, 32) + "\n";
    return write_file_atomic(kLinkKeyPath, line.data(), line.size());
}

bool write_status_json(const StatusSnapshot &st) {
    char buf[1152];
    int64_t stamp = st.updated_at > 0 ? st.updated_at : static_cast<int64_t>(std::time(nullptr));
    int n = std::snprintf(
        buf,
        sizeof(buf),
        "{\n"
        "  \"running\": %s,\n"
        "  \"online\": %s,\n"
        "  \"listening\": %s,\n"
        "  \"waking_delay\": %s,\n"
        "  \"paused\": %s,\n"
        "  \"has_link_key\": %s,\n"
        "  \"pair_pending\": %s,\n"
        "  \"device_id\": \"%s\",\n"
        "  \"device_name\": \"%s\",\n"
        "  \"model\": \"%s\",\n"
        "  \"ip\": \"%s\",\n"
        "  \"tcp_port\": %u,\n"
        "  \"running_title\": \"%s\",\n"
        "  \"generation\": %llu,\n"
        "  \"last_sync_action\": \"%s\",\n"
        "  \"last_sync_title\": \"%s\",\n"
        "  \"last_sync_result\": \"%s\",\n"
        "  \"sync_phase\": \"%s\",\n"
        "  \"last_sync_time\": %lld,\n"
        "  \"updated_at\": %lld\n"
        "}\n",
        st.running ? "true" : "false",
        st.online ? "true" : "false",
        st.listening ? "true" : "false",
        st.waking_delay ? "true" : "false",
        st.paused ? "true" : "false",
        st.has_link_key ? "true" : "false",
        st.pair_pending ? "true" : "false",
        json_escape(st.device_id).c_str(),
        json_escape(st.device_name).c_str(),
        json_escape(st.model).c_str(),
        json_escape(st.ip_address).c_str(),
        static_cast<unsigned>(st.tcp_port),
        json_escape(st.running_title).c_str(),
        static_cast<unsigned long long>(st.generation),
        json_escape(st.last_sync_action).c_str(),
        json_escape(st.last_sync_title).c_str(),
        json_escape(st.last_sync_result).c_str(),
        json_escape(st.sync_phase).c_str(),
        static_cast<long long>(st.last_sync_time),
        static_cast<long long>(stamp));
    if (n <= 0 || static_cast<size_t>(n) >= sizeof(buf)) return false;
    return write_file_atomic(kStatusJsonPath, buf, static_cast<size_t>(n));
}

bool write_pair_request_json(const PairRequestSnapshot &req) {
    ensure_config_dirs();
    std::string json = "{\n"
                       "  \"request_id\": \"" + json_escape(req.request_id) + "\",\n"
                       "  \"client_name\": \"" + json_escape(req.client_name) + "\",\n"
                       "  \"client_platform\": \"" + json_escape(req.client_platform) + "\",\n"
                       "  \"pin_code\": \"" + json_escape(req.pin_code) + "\",\n"
                       "  \"expires_at\": " + std::to_string(req.expires_at) + ",\n"
                       "  \"ttl_sec\": " + std::to_string(req.ttl_sec) + "\n"
                       "}\n";
    return write_file_atomic(kPairRequestPath, json.data(), json.size());
}

void remove_pair_request_json() {
    std::remove(kPairRequestPath);
}

void remove_pair_response() {
    std::remove(kPairResponsePath);
}

// Dedicated pairing response mailbox (M-6: isolated from sync/pause/resume command file to avoid races).
OverlayRequestDetail poll_pair_response() {
    OverlayRequestDetail detail{};
    std::string raw;
    if (!read_file_bytes(kPairResponsePath, raw, 256)) return detail;
    std::remove(kPairResponsePath);
    std::string cmd = trim_ascii(raw);
    if (cmd.compare(0, 13, "pair_approve:") == 0) {
        detail.type = OverlayRequest::PairApprove;
        detail.request_id = trim_ascii(cmd.substr(13));
    } else if (cmd.compare(0, 12, "pair_reject:") == 0) {
        detail.type = OverlayRequest::PairReject;
        detail.request_id = trim_ascii(cmd.substr(12));
    }
    return detail;
}

OverlayRequestDetail poll_overlay_request_detail() {
    OverlayRequestDetail detail{};
    std::string raw;
    if (!read_file_bytes(kRequestPath, raw, 256)) return detail;
    std::remove(kRequestPath);
    std::string cmd = trim_ascii(raw);
    if (cmd == "sync") {
        detail.type = OverlayRequest::Sync;
    } else if (cmd == "pause") {
        detail.type = OverlayRequest::Pause;
    } else if (cmd == "resume") {
        detail.type = OverlayRequest::Resume;
    } else if (cmd.compare(0, 13, "pair_approve:") == 0) {
        detail.type = OverlayRequest::PairApprove;
        detail.request_id = trim_ascii(cmd.substr(13));
    } else if (cmd.compare(0, 12, "pair_reject:") == 0) {
        detail.type = OverlayRequest::PairReject;
        detail.request_id = trim_ascii(cmd.substr(12));
    }
    return detail;
}

OverlayRequest poll_overlay_request() {
    return poll_overlay_request_detail().type;
}

void append_boot_log(const char *msg) {
    struct stat st{};
    if (stat(kBootLogPath, &st) == 0 && static_cast<size_t>(st.st_size) > kMaxBootLogBytes) {
        std::remove(kBootLogOldPath);
        std::rename(kBootLogPath, kBootLogOldPath);
    }
    FILE *f = std::fopen(kBootLogPath, "a");
    if (!f) return;
    char stamp[32] = "0";
    std::time_t now = std::time(nullptr);
    if (now > 0) {
        std::tm *lt = std::localtime(&now);
        if (lt) std::strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", lt);
    }
    std::fprintf(f, "[%s] %s\n", stamp, msg);
    std::fclose(f);
}

void append_boot_log_rc(const char *what, uint32_t rc) {
    char buf[128];
    if (R_SUCCEEDED(rc)) {
        std::snprintf(buf, sizeof(buf), "%s: ok", what);
    } else {
        std::snprintf(buf, sizeof(buf), "%s: fail %04u-%04u (0x%x)",
                      what, 2000 + R_MODULE(rc), R_DESCRIPTION(rc), rc);
    }
    append_boot_log(buf);
}

} // namespace nxsync
