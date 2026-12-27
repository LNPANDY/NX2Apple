#include "net_server.hpp"

#include "crypto.hpp"
#include "dmsync.hpp"
#include "monocypher.h"
#include "protocol.hpp"
#include "switch_save.hpp"

#ifndef NXSYNC_HOST_TEST
#include <switch.h>
#endif

#include <arpa/inet.h>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace nxsync {

#ifdef NXSYNC_HOST_TEST
extern uint64_t host_test_monotonic_ns();
extern std::string host_test_tmp_dir();
extern void host_test_random_bytes(void *buf, size_t len);
#endif

namespace {

constexpr uint64_t kBeaconIntervalNs = 3000000000ULL;      // Broadcast beacon every 3s
constexpr uint64_t kQuickBeaconIntervalNs = 1000000000ULL; // First 3 beacons after start/reconnect run at 1s
constexpr uint64_t kPairingTtlNs = 90000000000ULL;         // Pairing request expires after 90s
constexpr uint64_t kPairingApprovedGraceNs = 30000000000ULL; // Keep approved credentials up to 30s for pickup
constexpr uint64_t kSyncPhaseTimeoutNs = 30000000000ULL;     // Cap transient backup phase at 30s before reverting to last_sync_*
constexpr uint64_t kDiskPumpThrottleNs = 100000000ULL;     // CR-14: Pump beacons and pause checks every 100ms during slow disk ops
constexpr uint64_t kSessionIdleTimeoutNs = 15000000000ULL; // Drop session after 15s of pure network idle (excludes disk commit time)
constexpr uint64_t kSessionMaxDurationNs = 300000000000ULL;// Hard session deadline 300s
constexpr uint64_t kTimeSliceBudgetNs = 20000000ULL;       // 20ms slice budget so beacons/pause/sleep checks never starve
constexpr int kMaxStepsPerSlice = 16;

// Single-connection static frame and streaming buffers avoid runtime heap allocations and fragmentation.
uint8_t g_rx_frame_buf[kMaxFramePayload];
uint8_t g_tx_frame_buf[16 + kMaxFramePayload];
uint8_t g_tx_chunk_buf[kChunkSize];

#ifdef NXSYNC_HOST_TEST
uint64_t server_monotonic_ns() {
    return host_test_monotonic_ns();
}
void server_random_bytes(void *buf, size_t len) {
    host_test_random_bytes(buf, len);
}
std::string active_tmp_dir() {
    return host_test_tmp_dir();
}
#else
uint64_t server_monotonic_ns() {
    return armTicksToNs(armGetSystemTick());
}
void server_random_bytes(void *buf, size_t len) {
    randomGet(buf, len);
}
std::string active_tmp_dir() {
    return std::string(kTmpDir);
}
#endif

std::string redact_hash_prefix(const std::string &h) {
    if (h.size() <= 12) return h;
    return h.substr(0, 12) + "..";
}

void log_sync_event(const char *action, const std::string &tid, const std::string &code, const std::string &msg) {
    std::string line = std::string(action) + " " + tid + " -> " + code + ": " + msg;
    append_boot_log(line.c_str());
}

bool set_nonblocking(int fd, bool nb) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return false;
    if (nb) flags |= O_NONBLOCK;
    else flags &= ~O_NONBLOCK;
    return fcntl(fd, F_SETFL, flags) == 0;
}

void put_le16(uint8_t *dst, uint16_t v) {
    dst[0] = static_cast<uint8_t>(v & 0xff);
    dst[1] = static_cast<uint8_t>((v >> 8) & 0xff);
}
void put_le32(uint8_t *dst, uint32_t v) {
    for (int i = 0; i < 4; ++i) dst[i] = static_cast<uint8_t>((v >> (i * 8)) & 0xff);
}
uint16_t get_le16(const uint8_t *src) {
    return static_cast<uint16_t>(src[0]) | (static_cast<uint16_t>(src[1]) << 8);
}
uint32_t get_le32(const uint8_t *src) {
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) v |= static_cast<uint32_t>(src[i]) << (i * 8);
    return v;
}

void compute_auth_mac(const uint8_t key[32],
                      const char *prefix,
                      const uint8_t first_nonce[32],
                      const uint8_t second_nonce[32],
                      const std::string &device_id,
                      uint8_t out[32]) {
    const size_t plen = std::strlen(prefix);
    const size_t id_len = device_id.size();
    const size_t total = plen + 64 + id_len;
    uint8_t stack_buf[256];
    std::vector<uint8_t> heap_buf;
    uint8_t *dst = stack_buf;
    if (total > sizeof(stack_buf)) {
        heap_buf.resize(total);
        dst = heap_buf.data();
    }
    std::memcpy(dst, prefix, plen);
    std::memcpy(dst + plen, first_nonce, 32);
    std::memcpy(dst + plen + 32, second_nonce, 32);
    if (id_len > 0) std::memcpy(dst + plen + 64, device_id.data(), id_len);
    hmac_sha256(key, 32, dst, total, out);
}

std::string push_tmp_path() {
    return active_tmp_dir() + "/push.dmsync.part";
}

std::string pull_tmp_path() {
    return active_tmp_dir() + "/pull.dmsync.part";
}

bool is_valid_request_id(const std::string &id) {
    if (id.size() < 16 || id.size() > 64) return false;
    for (unsigned char c : id) {
        bool ok = (c >= '0' && c <= '9') ||
                  (c >= 'a' && c <= 'z') ||
                  (c >= 'A' && c <= 'Z') ||
                  c == '-' || c == '_';
        if (!ok) return false;
    }
    return true;
}

bool is_all_zero(const uint8_t *buf, size_t len) {
    uint8_t acc = 0;
    for (size_t i = 0; i < len; ++i) acc |= buf[i];
    return acc == 0;
}

std::string sanitize_label(const std::string &in, size_t max_bytes, const char *fallback) {
    std::string out;
    out.reserve(in.size() < max_bytes ? in.size() : max_bytes);
    for (unsigned char c : in) {
        // B-2: Strip control chars, quotes, and backslashes so display and transcript hashes stay clean and injection-free
        if (c < 0x20 || c == 0x7f || c == '"' || c == '\\') continue;
        if (out.size() >= max_bytes) break;
        out.push_back(static_cast<char>(c));
    }
    // Avoid cutting inside a multi-byte UTF-8 character
    while (!out.empty() && (static_cast<unsigned char>(out.back()) & 0xC0) == 0x80) {
        out.pop_back();
    }
    if (!out.empty() && (static_cast<unsigned char>(out.back()) & 0x80) != 0) {
        // Drop trailing orphan UTF-8 lead byte
        unsigned char lead = static_cast<unsigned char>(out.back());
        if ((lead & 0xE0) == 0xC0 || (lead & 0xF0) == 0xE0 || (lead & 0xF8) == 0xF0) {
            out.pop_back();
        }
    }
    while (!out.empty() && out.back() == ' ') out.pop_back();
    size_t start = 0;
    while (start < out.size() && out[start] == ' ') ++start;
    if (start > 0) out.erase(0, start);
    if (out.empty()) return fallback;
    return out;
}

std::string to_lower_ascii(std::string s) {
    for (char &c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

// H-4: Compute SHA-256 over the full handshake transcript (byte-compatible with Swift CryptoKit)
void compute_pair_transcript_hash(const std::string &request_id,
                                  const std::string &device_id,
                                  const uint8_t client_pk[32],
                                  const uint8_t server_pk[32],
                                  const std::string &client_name,
                                  const std::string &client_platform,
                                  uint8_t out_hash[32]) {
    static constexpr char kDomain[] = "NXSYNC1-PAIR-V2";
    const uint8_t sep = 0;
    std::string req_lower = to_lower_ascii(request_id);
    std::string dev_lower = to_lower_ascii(device_id);
    Sha256Context ctx;
    sha256_init(ctx);
    sha256_update(ctx, kDomain, sizeof(kDomain) - 1);
    sha256_update(ctx, &sep, 1);
    sha256_update(ctx, req_lower.data(), req_lower.size());
    sha256_update(ctx, &sep, 1);
    sha256_update(ctx, dev_lower.data(), dev_lower.size());
    sha256_update(ctx, &sep, 1);
    sha256_update(ctx, client_pk, 32);
    sha256_update(ctx, server_pk, 32);
    sha256_update(ctx, client_name.data(), client_name.size());
    sha256_update(ctx, &sep, 1);
    sha256_update(ctx, client_platform.data(), client_platform.size());
    sha256_final(ctx, out_hash);
}

std::string derive_pair_sas_pin(const uint8_t shared_secret[32], const uint8_t transcript_hash[32]) {
    static constexpr char kSasInfo[] = "NXSYNC1-PAIR-SAS-V2";
    uint8_t sas[4] = {};
    if (!hkdf_sha256_one_block(transcript_hash, 32, shared_secret, 32,
                               reinterpret_cast<const uint8_t *>(kSasInfo), sizeof(kSasInfo) - 1,
                               sas, sizeof(sas))) {
        return {};
    }
    uint32_t v = (static_cast<uint32_t>(sas[0]) << 24) |
                 (static_cast<uint32_t>(sas[1]) << 16) |
                 (static_cast<uint32_t>(sas[2]) << 8) |
                 static_cast<uint32_t>(sas[3]);
    char buf[8];
    std::snprintf(buf, sizeof(buf), "%06u", static_cast<unsigned>(v % 1000000U));
    crypto_wipe(sas, sizeof(sas));
    return std::string(buf);
}

bool generate_nonzero_random(uint8_t *buf, size_t len) {
    for (int i = 0; i < 8; ++i) {
        server_random_bytes(buf, len);
        if (!is_all_zero(buf, len)) return true;
    }
    return false;
}

} // namespace

NetServer::NetServer() = default;

NetServer::~NetServer() {
    stop();
}

bool NetServer::start(const RuntimeConfig &cfg,
                      const std::string &device_name,
                      const std::string &model,
                      uint32_t ip_addr,
                      uint32_t subnet_mask) {
    stop();
    cfg_ = cfg;
    device_name_ = device_name;
    model_ = model;
    ip_addr_ = ip_addr;
    subnet_mask_ = subnet_mask;
    last_beacon_ns_ = 0;
    quick_beacons_remaining_ = 3;

    // 1. Bind UDP discovery port (check all setsockopt / fcntl return values)
    udp_fd_ = socket(AF_INET, SOCK_DGRAM, 0);
    if (udp_fd_ < 0) return false;
    int yes = 1;
    if (setsockopt(udp_fd_, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) != 0 ||
        setsockopt(udp_fd_, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes)) != 0 ||
        !set_nonblocking(udp_fd_, true)) {
        append_boot_log("udp socket option setup failed");
        stop();
        return false;
    }

    struct sockaddr_in uaddr{};
    uaddr.sin_family = AF_INET;
    uaddr.sin_port = htons(cfg_.udp_port);
    uaddr.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(udp_fd_, reinterpret_cast<struct sockaddr *>(&uaddr), sizeof(uaddr)) != 0) {
        stop();
        return false;
    }

    // 2. Bind TCP RPC port
    tcp_fd_ = socket(AF_INET, SOCK_STREAM, 0);
    if (tcp_fd_ < 0) {
        stop();
        return false;
    }
    if (setsockopt(tcp_fd_, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) != 0 ||
        !set_nonblocking(tcp_fd_, true)) {
        append_boot_log("tcp socket option setup failed");
        stop();
        return false;
    }

    struct sockaddr_in taddr{};
    taddr.sin_family = AF_INET;
    taddr.sin_port = htons(cfg_.tcp_port);
    taddr.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(tcp_fd_, reinterpret_cast<struct sockaddr *>(&taddr), sizeof(taddr)) != 0 ||
        listen(tcp_fd_, 4) != 0) {
        stop();
        return false;
    }

    ++generation_;
    return true;
}

void NetServer::stop() {
    clear_pairing_state();
    close_active_client();
    if (udp_fd_ >= 0) {
        close(udp_fd_);
        udp_fd_ = -1;
    }
    if (tcp_fd_ >= 0) {
        close(tcp_fd_);
        tcp_fd_ = -1;
    }
}

void NetServer::cleanup_client_push() {
    if (client_.push_file) {
        // Never short-circuit: always close FILE/FD regardless of flush result
        (void)std::fclose(client_.push_file);
        client_.push_file = nullptr;
    }
    std::remove(push_tmp_path().c_str());
    client_.push_active = false;
    client_.push_tid = 0;
    client_.push_expected_bytes = 0;
    client_.push_received_bytes = 0;
    client_.push_expected_hash.clear();
    client_.push_archive_hash.clear();
}

void NetServer::cleanup_client_pull() {
    if (client_.pull_file) {
        (void)std::fclose(client_.pull_file);
        client_.pull_file = nullptr;
    }
    std::remove(pull_tmp_path().c_str());
    client_.pull_seq = 0;
    client_.pull_total_bytes = 0;
    client_.pull_sent_bytes = 0;
    client_.pull_title_id.clear();
    client_.pull_hash.clear();
    client_.pull_done_queued = false;
    client_.pull_is_backup = false;
}

void NetServer::close_active_client() {
    cleanup_client_push();
    cleanup_client_pull();
    if (client_.fd >= 0) {
        close(client_.fd);
        client_.fd = -1;
    }
    client_ = ActiveClient{};
}

NetServer::BeaconSendStatus NetServer::send_beacon(uint32_t dst_ip, uint16_t dst_port, const std::string &probe_nonce) {
    if (udp_fd_ < 0) return BeaconSendStatus::FatalSocketError;
    const std::string &running = cached_running_title_;
    std::string msg = "{\"magic\":\"NXSYNCB1\",\"proto\":" + std::to_string(kProtocolVersion) +
                      ",\"tcp_port\":" + std::to_string(static_cast<unsigned>(cfg_.tcp_port)) +
                      ",\"device_id\":\"" + json_escape(cfg_.device_id) +
                      "\",\"device_name\":\"" + json_escape(device_name_) +
                      "\",\"model\":\"" + json_escape(model_) +
                      "\",\"running_title\":\"" + json_escape(running) +
                      "\",\"generation\":" + std::to_string(generation_) +
                      ",\"paused\":" + std::string(paused_ ? "true" : "false");
    if (!probe_nonce.empty()) {
        msg += ",\"probe_nonce\":\"" + json_escape(probe_nonce) + "\"";
    }
    msg += "}";
    if (msg.size() > 1000) return BeaconSendStatus::Sent;

    struct sockaddr_in dst{};
    dst.sin_family = AF_INET;
    dst.sin_port = htons(dst_port);
    dst.sin_addr.s_addr = dst_ip;
    ssize_t sent = sendto(udp_fd_, msg.data(), msg.size(), 0,
                          reinterpret_cast<struct sockaddr *>(&dst), sizeof(dst));
    if (sent < 0) {
        int e = errno;
        if (e == ENETDOWN || e == EBADF || e == EIO) {
            return BeaconSendStatus::FatalSocketError;
        }
        if (e == ENETUNREACH || e == EHOSTUNREACH) {
            return BeaconSendStatus::TargetUnreachable;
        }
    }
    return BeaconSendStatus::Sent;
}

bool NetServer::maybe_emit_periodic_beacon(uint64_t now_ns) {
    if (paused_) return true;
    const uint64_t interval = quick_beacons_remaining_ > 0 ? kQuickBeaconIntervalNs : kBeaconIntervalNs;
    if (last_beacon_ns_ != 0 && (now_ns < last_beacon_ns_ || now_ns - last_beacon_ns_ < interval)) {
        return true;
    }
    last_beacon_ns_ = now_ns;
    if (quick_beacons_remaining_ > 0) --quick_beacons_remaining_;
#ifdef NXSYNC_HOST_TEST
    test_beacon_timestamps_ns_.push_back(now_ns);
    if (udp_fd_ < 0) return true;
#endif
    bool any_sent = false;
    auto st_global = send_beacon(htonl(INADDR_BROADCAST), cfg_.udp_port, "");
    if (st_global == BeaconSendStatus::FatalSocketError) return false;
    if (st_global == BeaconSendStatus::Sent) any_sent = true;

    if (ip_addr_ != 0 && subnet_mask_ != 0) {
        uint32_t sub_bcast = (ip_addr_ & subnet_mask_) | (~subnet_mask_);
        if (sub_bcast != htonl(INADDR_BROADCAST)) {
            auto st_sub = send_beacon(sub_bcast, cfg_.udp_port, "");
            if (st_sub == BeaconSendStatus::FatalSocketError) return false;
            if (st_sub == BeaconSendStatus::Sent) any_sent = true;
        }
    }
    return any_sent;
}

// CR-14: Pump UDP beacons, non-blocking UDP probes, and pause flag during slow disk operations.
bool NetServer::pump_during_disk_io() {
    uint64_t now_ns = server_monotonic_ns();
    if (last_disk_pump_ns_ != 0 && now_ns >= last_disk_pump_ns_ &&
        now_ns - last_disk_pump_ns_ < kDiskPumpThrottleNs) {
        return !paused_;
    }
    last_disk_pump_ns_ = now_ns;
    if (now_ns > client_.last_activity_ns) {
        client_.last_activity_ns = now_ns;
    }
    if (pause_refresh_cb_) {
        pause_refresh_cb_(paused_, pause_refresh_ctx_);
    }
    if (paused_) {
        return false;
    }
    if (udp_fd_ >= 0) {
        handle_udp_packets();
    }
    (void)maybe_emit_periodic_beacon(now_ns);
    return !paused_;
}

bool NetServer::disk_pump_thunk(void *ctx) {
    return ctx ? static_cast<NetServer *>(ctx)->pump_during_disk_io() : true;
}

void NetServer::handle_udp_packets() {
    for (int count = 0; count < 8; ++count) {
        char buf[512];
        struct sockaddr_in from{};
        socklen_t from_len = sizeof(from);
        ssize_t n = recvfrom(udp_fd_, buf, sizeof(buf) - 1, 0,
                             reinterpret_cast<struct sockaddr *>(&from), &from_len);
        if (n <= 0) break;
        buf[n] = '\0';
        std::string msg(buf, static_cast<size_t>(n));

        std::string magic;
        if (!json_get_string(msg, "magic", magic) || magic != "NXSYNCP1") continue;
        std::string nonce;
        json_get_string(msg, "probe_nonce", nonce);
        if (nonce.size() > 64) nonce.resize(64);
        (void)send_beacon(from.sin_addr.s_addr, ntohs(from.sin_port), nonce);
    }
}

void NetServer::accept_client_if_idle(uint64_t now_ns) {
    if (client_.fd >= 0 || tcp_fd_ < 0) return;
    struct sockaddr_in caddr{};
    socklen_t clen = sizeof(caddr);
    int cfd = accept(tcp_fd_, reinterpret_cast<struct sockaddr *>(&caddr), &clen);
    if (cfd < 0) return;
    if (!set_nonblocking(cfd, true)) {
        close(cfd);
        append_boot_log("client socket set_nonblocking failed");
        return;
    }
    client_ = ActiveClient{};
    client_.fd = cfd;
    client_.connected_at_ns = now_ns;
    client_.last_activity_ns = now_ns;
}

bool NetServer::queue_frame(uint16_t type, uint16_t flags, uint32_t seq, const void *payload, uint32_t len) {
    if (len > kMaxFramePayload) return false;
    std::memcpy(g_tx_frame_buf, kFrameMagic, 4);
    put_le16(g_tx_frame_buf + 4, type);
    put_le16(g_tx_frame_buf + 6, flags);
    put_le32(g_tx_frame_buf + 8, seq);
    put_le32(g_tx_frame_buf + 12, len);
    if (len > 0 && payload != nullptr) {
        std::memcpy(g_tx_frame_buf + 16, payload, len);
    }
    client_.tx_len = 16 + len;
    client_.tx_sent = 0;
    return true;
}

bool NetServer::queue_json(uint16_t type, uint32_t seq, const std::string &json) {
    return queue_frame(type, kFlagNone, seq, json.data(), static_cast<uint32_t>(json.size()));
}

bool NetServer::queue_error(uint32_t seq, const std::string &code, const std::string &msg, const std::string &current_hash) {
    std::string body = "{\"code\":\"" + json_escape(code) + "\",\"message\":\"" + json_escape(msg) + "\"";
    if (!current_hash.empty()) {
        body += ",\"current_hash\":\"" + json_escape(current_hash) + "\"";
    }
    body += "}";
    return queue_json(kMsgError, seq, body);
}

bool NetServer::flush_client_tx(uint64_t now_ns, bool &out_made_progress) {
    while (client_.tx_sent < client_.tx_len) {
        ssize_t n = send(client_.fd,
                         g_tx_frame_buf + client_.tx_sent,
                         client_.tx_len - client_.tx_sent,
                         0);
        if (n < 0) {
            int e = errno;
            if (e == EINTR) continue;
            if (e == EAGAIN || e == EWOULDBLOCK) return true;
            return false;
        }
        if (n == 0) return false;
        client_.tx_sent += static_cast<size_t>(n);
        uint64_t live_now = server_monotonic_ns();
        client_.last_activity_ns = (live_now > now_ns) ? live_now : now_ns;
        out_made_progress = true;
    }
    if (client_.tx_sent >= client_.tx_len) {
        client_.tx_len = 0;
        client_.tx_sent = 0;
        // CR-23: Record pull success only after PULL_SAVE_DONE is completely sent to the socket.
        // B19: For purpose=="backup", keep sync_phase_="backup" without overwriting last_sync_*.
        if (client_.pull_finishing_tx) {
            client_.pull_finishing_tx = false;
            if (client_.pull_finish_is_backup) {
                uint64_t ts_now = server_monotonic_ns();
                sync_phase_ = "backup";
                sync_phase_expires_at_ns_ = ((ts_now > now_ns) ? ts_now : now_ns) + kSyncPhaseTimeoutNs;
            } else {
                sync_phase_.clear();
                sync_phase_expires_at_ns_ = 0;
                last_sync_action_ = "pull";
                last_sync_title_ = client_.pull_finish_title;
                last_sync_result_ = "ok";
                last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
            }
            client_.pull_finish_is_backup = false;
            client_.pull_finish_title.clear();
        }
        // M-5: Destroy pairing session keys and ciphertext only after the encrypted response finishes sending.
        if (client_.pairing_finishing_tx) {
            client_.pairing_finishing_tx = false;
            clear_pairing_state();
        }
    }
    return true;
}

bool NetServer::queue_next_pull_chunk() {
    if (!client_.pull_file) return true;
    // CR-14: Abort any incomplete pull stream immediately on pause without reporting success.
    if (paused_) {
        cleanup_client_pull();
        return false;
    }
    if (client_.pull_sent_bytes < client_.pull_total_bytes) {
        uint64_t remaining = client_.pull_total_bytes - client_.pull_sent_bytes;
        size_t want = remaining < sizeof(g_tx_chunk_buf) ? static_cast<size_t>(remaining) : sizeof(g_tx_chunk_buf);
        size_t got = std::fread(g_tx_chunk_buf, 1, want, client_.pull_file);
        if (got == 0) {
            cleanup_client_pull();
            return false;
        }
        client_.pull_sent_bytes += got;
        uint16_t flags = (client_.pull_sent_bytes >= client_.pull_total_bytes) ? kFlagEndOfStream : kFlagNone;
        return queue_frame(kMsgDataChunk, flags, client_.pull_seq, g_tx_chunk_buf, static_cast<uint32_t>(got));
    }
    if (!client_.pull_done_queued) {
        // CR-23: Capture pull request seq and metadata before cleaning temp files and queuing PULL_SAVE_DONE with done_seq.
        const uint32_t done_seq = client_.pull_seq;
        const std::string done_title = client_.pull_title_id;
        const std::string done_hash = client_.pull_hash;
        const bool done_is_backup = client_.pull_is_backup;
        const uint64_t total_bytes = client_.pull_total_bytes;
        std::string done_json = "{\"hash\":\"" + json_escape(done_hash) +
                                "\",\"archive_bytes\":" + std::to_string(total_bytes) +
                                ",\"generation\":" + std::to_string(generation_) + "}";
        cleanup_client_pull();
        if (!queue_json(kMsgPullSaveDone, done_seq, done_json)) {
            return false;
        }
        client_.pull_finishing_tx = true;
        client_.pull_finish_is_backup = done_is_backup;
        client_.pull_finish_title = done_title;
        return true;
    }
    return true;
}

bool NetServer::has_pending_pairing() const {
    return pairing_.phase == PairingPhase::Pending;
}

bool NetServer::has_active_pairing() const {
    return pairing_.phase != PairingPhase::Idle;
}

void NetServer::clear_pairing_state() {
    crypto_wipe(pairing_.server_secret_key, sizeof(pairing_.server_secret_key));
    crypto_wipe(pairing_.server_public_key, sizeof(pairing_.server_public_key));
    crypto_wipe(pairing_.client_public_key, sizeof(pairing_.client_public_key));
    crypto_wipe(pairing_.transcript_hash, sizeof(pairing_.transcript_hash));
    crypto_wipe(pairing_.session_enc_key, sizeof(pairing_.session_enc_key));
    crypto_wipe(pairing_.approved_nonce, sizeof(pairing_.approved_nonce));
    if (!pairing_.approved_ciphertext_hex.empty()) {
        crypto_wipe(pairing_.approved_ciphertext_hex.data(), pairing_.approved_ciphertext_hex.size());
    }
    pairing_ = PairingState{};
    remove_pair_request_json();
    remove_pair_response();
}

void NetServer::expire_pairing_if_needed(uint64_t now_ns) {
    if (pairing_.phase == PairingPhase::Idle) return;
    if (pairing_.expires_at_ns != 0 && now_ns >= pairing_.expires_at_ns) {
        clear_pairing_state();
    }
}

void NetServer::expire_sync_phase_if_needed(uint64_t now_ns) {
    if (sync_phase_.empty()) return;
    if (sync_phase_expires_at_ns_ != 0 && now_ns >= sync_phase_expires_at_ns_) {
        sync_phase_.clear();
        sync_phase_expires_at_ns_ = 0;
    }
}

bool NetServer::approve_pairing(const std::string &request_id, uint64_t now_ns) {
    expire_pairing_if_needed(now_ns);
    if (pairing_.phase != PairingPhase::Pending || pairing_.request_id != request_id) {
        return false;
    }
    if (!ensure_link_key_ready()) {
        append_boot_log("pairing approve failed: could not persist link.key");
        return false;
    }
    if (!generate_nonzero_random(pairing_.approved_nonce, sizeof(pairing_.approved_nonce))) {
        append_boot_log("pairing approve failed: CSPRNG returned zero nonce");
        return false;
    }

    // H-4: Encrypt pairing credentials using Monocypher 4.0.3 ChaCha20-Poly1305 IETF + AAD(TH), no plaintext fallback
    std::string key_hex = bytes_to_lower_hex(cfg_.link_key, 32);
    std::string plaintext = "{\"device_id\":\"" + json_escape(cfg_.device_id) +
                            "\",\"device_name\":\"" + json_escape(device_name_) +
                            "\",\"model\":\"" + json_escape(model_) +
                            "\",\"tcp_port\":" + std::to_string(static_cast<unsigned>(cfg_.tcp_port)) +
                            ",\"link_key_hex\":\"" + key_hex + "\"}";
    crypto_wipe(key_hex.data(), key_hex.size());

    std::vector<uint8_t> ct(plaintext.size() + 16);
    uint8_t mac[16] = {};
    crypto_aead_ctx aead{};
    crypto_aead_init_ietf(&aead, pairing_.session_enc_key, pairing_.approved_nonce);
    crypto_aead_write(&aead, ct.data(), mac,
                      pairing_.transcript_hash, sizeof(pairing_.transcript_hash),
                      reinterpret_cast<const uint8_t *>(plaintext.data()), plaintext.size());
    crypto_wipe(&aead, sizeof(aead));
    crypto_wipe(plaintext.data(), plaintext.size());
    std::memcpy(ct.data() + plaintext.size(), mac, 16);
    crypto_wipe(mac, sizeof(mac));

    pairing_.approved_ciphertext_hex = bytes_to_lower_hex(ct.data(), ct.size());
    crypto_wipe(ct.data(), ct.size());
    crypto_wipe(pairing_.server_secret_key, sizeof(pairing_.server_secret_key));
    crypto_wipe(pairing_.session_enc_key, sizeof(pairing_.session_enc_key));

    pairing_.phase = PairingPhase::Approved;
    pairing_.expires_at_ns = now_ns + kPairingApprovedGraceNs;
    remove_pair_request_json();
    append_boot_log("pairing approved by user on Switch overlay (AEAD encrypted)");
    return true;
}

bool NetServer::reject_pairing(const std::string &request_id, uint64_t now_ns) {
    expire_pairing_if_needed(now_ns);
    if (pairing_.phase != PairingPhase::Pending || pairing_.request_id != request_id) {
        return false;
    }
    crypto_wipe(pairing_.server_secret_key, sizeof(pairing_.server_secret_key));
    crypto_wipe(pairing_.session_enc_key, sizeof(pairing_.session_enc_key));
    pairing_.phase = PairingPhase::Rejected;
    pairing_.expires_at_ns = now_ns + kPairingApprovedGraceNs;
    remove_pair_request_json();
    append_boot_log("pairing rejected by user on Switch overlay");
    return true;
}

bool NetServer::ensure_link_key_ready() {
    if (cfg_.has_link_key && !is_all_zero(cfg_.link_key, 32)) return true;
    uint8_t new_key[32] = {};
    if (!generate_nonzero_random(new_key, sizeof(new_key))) {
        return false;
    }
    if (!write_link_key_file(new_key)) {
        crypto_wipe(new_key, sizeof(new_key));
        return false;
    }
    std::memcpy(cfg_.link_key, new_key, 32);
    crypto_wipe(new_key, sizeof(new_key));
    cfg_.has_link_key = true;
    ++generation_;
    return true;
}

bool NetServer::handle_pairing_frame(uint16_t type, uint32_t seq, const std::string &payload, uint64_t now_ns) {
    expire_pairing_if_needed(now_ns);
    std::string req_id;
    if (!json_get_string(payload, "request_id", req_id) || !is_valid_request_id(req_id)) {
        client_.close_after_tx = true;
        return queue_error(seq, "ERR_PROTOCOL", "Invalid pairing request_id.");
    }

    if (type == kMsgPairRequest) {
        // H-5: Protect the active request_id across Pending / Approved / Rejected unexpired stages against new requests
        if (pairing_.phase != PairingPhase::Idle && pairing_.request_id != req_id) {
            client_.close_after_tx = true;
            uint64_t rem = pairing_.expires_at_ns > now_ns ? (pairing_.expires_at_ns - now_ns) / 1000000000ULL : 0ULL;
            std::string busy = "{\"status\":\"busy\",\"protocol\":2,\"expires_in_sec\":" + std::to_string(rem) + "}";
            return queue_json(kMsgPairRequestResp, seq, busy);
        }
        if (pairing_.phase == PairingPhase::Pending && pairing_.request_id == req_id) {
            uint64_t rem = pairing_.expires_at_ns > now_ns ? (pairing_.expires_at_ns - now_ns) / 1000000000ULL : 0ULL;
            std::string resp = "{\"status\":\"pending\",\"protocol\":2,\"server_pubkey_hex\":\"" +
                               bytes_to_lower_hex(pairing_.server_public_key, 32) +
                               "\",\"device_id\":\"" + json_escape(cfg_.device_id) +
                               "\",\"device_name\":\"" + json_escape(device_name_) +
                               "\",\"model\":\"" + json_escape(model_) +
                               "\",\"tcp_port\":" + std::to_string(static_cast<unsigned>(cfg_.tcp_port)) +
                               ",\"expires_in_sec\":" + std::to_string(rem) + "}";
            client_.close_after_tx = true;
            return queue_json(kMsgPairRequestResp, seq, resp);
        }
        if (pairing_.phase != PairingPhase::Idle && pairing_.request_id == req_id) {
            client_.close_after_tx = true;
            return queue_json(kMsgPairRequestResp, seq, "{\"status\":\"busy\",\"protocol\":2,\"expires_in_sec\":0}");
        }

        // H-4: Require X25519 public key (no plaintext fallback)
        std::string client_pk_hex;
        uint8_t client_pk[32] = {};
        if (!json_get_string(payload, "client_pubkey_hex", client_pk_hex) ||
            !hex_to_bytes(client_pk_hex, client_pk, 32) ||
            is_all_zero(client_pk, 32)) {
            client_.close_after_tx = true;
            return queue_error(seq, "ERR_PROTOCOL", "Missing or invalid client X25519 public key.");
        }

        // M-4: Strictly verify CSPRNG output and non-zero shared secret
        uint8_t server_sk[32] = {};
        uint8_t server_pk[32] = {};
        uint8_t shared[32] = {};
        if (!generate_nonzero_random(server_sk, sizeof(server_sk))) {
            client_.close_after_tx = true;
            return queue_error(seq, "ERR_IO", "CSPRNG unavailable.");
        }
        crypto_x25519_public_key(server_pk, server_sk);
        crypto_x25519(shared, server_sk, client_pk);
        if (is_all_zero(shared, 32)) {
            crypto_wipe(server_sk, sizeof(server_sk));
            crypto_wipe(shared, sizeof(shared));
            client_.close_after_tx = true;
            return queue_error(seq, "ERR_PROTOCOL", "Rejected low-order client X25519 public key.");
        }

        std::string raw_name, raw_platform;
        json_get_string(payload, "client_name", raw_name);
        json_get_string(payload, "client_platform", raw_platform);
        std::string clean_name = sanitize_label(raw_name, 64, "NX2Apple Device");
        std::string clean_platform = sanitize_label(raw_platform, 32, "Apple");

        uint8_t th[32] = {};
        compute_pair_transcript_hash(req_id, cfg_.device_id, client_pk, server_pk, clean_name, clean_platform, th);

        static constexpr char kEncInfo[] = "NXSYNC1-PAIR-ENC-V2";
        uint8_t enc_key[32] = {};
        std::string pin = derive_pair_sas_pin(shared, th);
        bool hkdf_ok = !pin.empty() &&
                       hkdf_sha256_one_block(th, 32, shared, 32,
                                             reinterpret_cast<const uint8_t *>(kEncInfo), sizeof(kEncInfo) - 1,
                                             enc_key, sizeof(enc_key));
        crypto_wipe(shared, sizeof(shared));
        if (!hkdf_ok) {
            crypto_wipe(server_sk, sizeof(server_sk));
            crypto_wipe(enc_key, sizeof(enc_key));
            client_.close_after_tx = true;
            return queue_error(seq, "ERR_IO", "Key derivation failed.");
        }

        clear_pairing_state();
        pairing_.phase = PairingPhase::Pending;
        pairing_.request_id = req_id;
        pairing_.client_name = clean_name;
        pairing_.client_platform = clean_platform;
        pairing_.pin_code = pin;
        std::memcpy(pairing_.server_secret_key, server_sk, 32);
        std::memcpy(pairing_.server_public_key, server_pk, 32);
        std::memcpy(pairing_.client_public_key, client_pk, 32);
        std::memcpy(pairing_.transcript_hash, th, 32);
        std::memcpy(pairing_.session_enc_key, enc_key, 32);
        pairing_.last_request_ns = now_ns;
        pairing_.expires_at_ns = now_ns + kPairingTtlNs;

        crypto_wipe(server_sk, sizeof(server_sk));
        crypto_wipe(enc_key, sizeof(enc_key));

        PairRequestSnapshot snap{};
        snap.request_id = pairing_.request_id;
        snap.client_name = pairing_.client_name;
        snap.client_platform = pairing_.client_platform;
        snap.pin_code = pairing_.pin_code;
        snap.ttl_sec = static_cast<int64_t>(kPairingTtlNs / 1000000000ULL);
        snap.expires_at = static_cast<int64_t>(std::time(nullptr)) + snap.ttl_sec;
        (void)write_pair_request_json(snap);
        append_boot_log(("pairing v2 requested by " + pairing_.client_name).c_str());

        // Never include pin_code or link_key_hex in the response; client derives SAS independently via X25519 + HKDF.
        std::string resp = "{\"status\":\"pending\",\"protocol\":2,\"server_pubkey_hex\":\"" +
                           bytes_to_lower_hex(pairing_.server_public_key, 32) +
                           "\",\"device_id\":\"" + json_escape(cfg_.device_id) +
                           "\",\"device_name\":\"" + json_escape(device_name_) +
                           "\",\"model\":\"" + json_escape(model_) +
                           "\",\"tcp_port\":" + std::to_string(static_cast<unsigned>(cfg_.tcp_port)) +
                           ",\"expires_in_sec\":" + std::to_string(kPairingTtlNs / 1000000000ULL) + "}";
        client_.close_after_tx = true;
        return queue_json(kMsgPairRequestResp, seq, resp);
    }

    if (type == kMsgPairStatus) {
        client_.close_after_tx = true;
        if (pairing_.phase == PairingPhase::Idle || pairing_.request_id != req_id) {
            return queue_json(kMsgPairStatusResp, seq, "{\"status\":\"expired\",\"protocol\":2}");
        }
        if (pairing_.phase == PairingPhase::Pending) {
            uint64_t rem = pairing_.expires_at_ns > now_ns ? (pairing_.expires_at_ns - now_ns) / 1000000000ULL : 0ULL;
            std::string resp = "{\"status\":\"pending\",\"protocol\":2,\"expires_in_sec\":" + std::to_string(rem) + "}";
            return queue_json(kMsgPairStatusResp, seq, resp);
        }
        if (pairing_.phase == PairingPhase::Rejected) {
            clear_pairing_state();
            return queue_json(kMsgPairStatusResp, seq, "{\"status\":\"rejected\",\"protocol\":2}");
        }
        if (pairing_.phase == PairingPhase::Approved) {
            if (pairing_.approved_ciphertext_hex.empty()) {
                clear_pairing_state();
                return queue_error(seq, "ERR_IO", "Encrypted pairing payload is unavailable.");
            }
            // M-5: Return AEAD ciphertext only and destroy session state after flush_client_tx finishes
            std::string resp = "{\"status\":\"approved\",\"protocol\":2,\"device_id\":\"" + json_escape(cfg_.device_id) +
                               "\",\"nonce_hex\":\"" + bytes_to_lower_hex(pairing_.approved_nonce, sizeof(pairing_.approved_nonce)) +
                               "\",\"ciphertext_hex\":\"" + pairing_.approved_ciphertext_hex + "\"}";
            client_.pairing_finishing_tx = true;
            return queue_json(kMsgPairStatusResp, seq, resp);
        }
        return queue_json(kMsgPairStatusResp, seq, "{\"status\":\"expired\",\"protocol\":2}");
    }

    if (type == kMsgPairCancel) {
        client_.close_after_tx = true;
        if (pairing_.request_id == req_id && pairing_.phase != PairingPhase::Idle) {
            clear_pairing_state();
            append_boot_log("pairing cancelled by client");
        }
        return queue_json(kMsgPairCancelResp, seq, "{\"status\":\"cancelled\",\"protocol\":2}");
    }

    client_.close_after_tx = true;
    return queue_error(seq, "ERR_PROTOCOL", "Unknown pairing command.");
}

bool NetServer::process_client_frame(uint64_t now_ns) {
    const FrameHeader &hdr = client_.rx_hdr;

    auto payload_str = [&]() -> std::string {
        return std::string(reinterpret_cast<const char *>(g_rx_frame_buf), hdr.payload_len);
    };

    // Allow only the 3 WarpPoint pairing frames before auth or link.key setup
    if (!client_.authenticated &&
        (hdr.type == kMsgPairRequest || hdr.type == kMsgPairStatus || hdr.type == kMsgPairCancel)) {
        return handle_pairing_frame(hdr.type, hdr.seq, payload_str(), now_ns);
    }

    if (!cfg_.has_link_key) {
        client_.close_after_tx = true;
        return queue_error(hdr.seq, "ERR_UNAUTHORIZED", "Switch link.key is not configured.");
    }

    if (!client_.authenticated) {
        if (hdr.type == kMsgHello && !client_.challenge_issued) {
            std::string payload = payload_str();
            std::string cnonce_hex;
            if (!json_get_string(payload, "client_nonce", cnonce_hex) ||
                !hex_to_bytes(cnonce_hex, client_.client_nonce, 32)) {
                client_.close_after_tx = true;
                return queue_error(hdr.seq, "ERR_PROTOCOL", "Invalid client_nonce.");
            }
            if (!generate_nonzero_random(client_.server_nonce, sizeof(client_.server_nonce))) {
                client_.close_after_tx = true;
                return queue_error(hdr.seq, "ERR_IO", "Failed to generate server nonce.");
            }
            client_.challenge_issued = true;
            std::string running = query_running_title_id();
            std::string resp = "{\"protocol\":" + std::to_string(kProtocolVersion) +
                               ",\"auth_alg\":\"hmac-sha256\",\"server_nonce\":\"" +
                               bytes_to_lower_hex(client_.server_nonce, 32) +
                               "\",\"device_id\":\"" + json_escape(cfg_.device_id) +
                               "\",\"device_name\":\"" + json_escape(device_name_) +
                               "\",\"model\":\"" + json_escape(model_) +
                               "\",\"running_title\":\"" + json_escape(running) +
                               "\",\"generation\":" + std::to_string(generation_) + "}";
            return queue_json(kMsgChallenge, hdr.seq, resp);
        }
        if (hdr.type == kMsgAuth && client_.challenge_issued) {
            std::string payload = payload_str();
            std::string mac_hex;
            uint8_t got_mac[32] = {};
            if (!json_get_string(payload, "client_mac", mac_hex) ||
                !hex_to_bytes(mac_hex, got_mac, 32)) {
                client_.close_after_tx = true;
                return queue_error(hdr.seq, "ERR_UNAUTHORIZED", "Invalid client_mac.");
            }
            uint8_t expect_mac[32] = {};
            compute_auth_mac(cfg_.link_key, kAuthPrefixC2S, client_.client_nonce, client_.server_nonce, cfg_.device_id, expect_mac);
            if (!constant_time_eq(got_mac, expect_mac, 32)) {
                client_.close_after_tx = true;
                return queue_error(hdr.seq, "ERR_UNAUTHORIZED", "HMAC authentication failed.");
            }
            client_.authenticated = true;
            uint8_t server_mac[32] = {};
            compute_auth_mac(cfg_.link_key, kAuthPrefixS2C, client_.server_nonce, client_.client_nonce, cfg_.device_id, server_mac);
            char resp[256];
            std::snprintf(
                resp, sizeof(resp),
                "{\"server_mac\":\"%s\",\"device_id\":\"%s\",\"generation\":%llu}",
                bytes_to_lower_hex(server_mac, 32).c_str(),
                json_escape(cfg_.device_id).c_str(),
                static_cast<unsigned long long>(generation_));
            return queue_json(kMsgAuthOk, hdr.seq, resp);
        }
        client_.close_after_tx = true;
        return queue_error(hdr.seq, "ERR_UNAUTHORIZED", "Authentication required.");
    }

    // Authenticated RPC commands
    if (hdr.type == kMsgGetInfo) {
        std::string running = query_running_title_id();
        auto users = list_switch_users();
        std::string json = "{";
        json += "\"device_id\":\"" + json_escape(cfg_.device_id) + "\",";
        json += "\"device_name\":\"" + json_escape(device_name_) + "\",";
        json += "\"model\":\"" + json_escape(model_) + "\",";
        json += "\"running_title\":\"" + json_escape(running) + "\",";
        json += "\"generation\":" + std::to_string(generation_) + ",";
        json += "\"paused\":" + std::string(paused_ ? "true" : "false") + ",";
        json += "\"protocol\":" + std::to_string(kProtocolVersion) + ",";
        json += "\"max_archive_bytes\":" + std::to_string(kMaxArchiveBytes) + ",";
        json += "\"users\":[";
        for (size_t i = 0; i < users.size(); ++i) {
            if (i > 0) json += ",";
            json += "{\"index\":" + std::to_string(users[i].index) +
                    ",\"uid\":\"" + json_escape(users[i].uid_hex) +
                    "\",\"name\":\"" + json_escape(users[i].name) + "\"}";
        }
        json += "]}";
        return queue_json(kMsgInfoResp, hdr.seq, json);
    }

    if (hdr.type == kMsgQuerySaves) {
        std::string payload = payload_str();
        std::string uid_hex;
        json_get_string(payload, "user_uid", uid_hex);
        bool include_dev = true;
        json_get_bool(payload, "include_device", include_dev);
        std::vector<std::string> tids;
        bool limit_exceeded = false;
        // CR-12: Bound title_ids count (<=64) and length (<=32) while parsing to prevent 256+ KiB response OOM
        if (!json_get_string_array(payload, "title_ids", tids, kMaxQueryTitleIds, kMaxQueryTitleIdLen, &limit_exceeded)) {
            if (limit_exceeded) {
                return queue_error(hdr.seq, "ERR_QUOTA_EXCEEDED", "Too many or oversized title_ids in QUERY_SAVES.");
            }
            return queue_error(hdr.seq, "ERR_PROTOCOL", "Missing title_ids array.");
        }
        AccountUid uid{};
        if (!resolve_user_uid(uid_hex, uid)) {
            return queue_error(hdr.seq, "ERR_NOT_FOUND", "Switch user not found.");
        }
        std::string items_json;
        for (size_t i = 0; i < tids.size(); ++i) {
            uint64_t tid = 0;
            SaveQueryResult item;
            if (!parse_title_id(tids[i], tid)) {
                item.title_id = tids[i];
                item.error = "invalid_title_id";
            } else {
                item = query_title_save(tid, uid, include_dev, &NetServer::disk_pump_thunk, this);
            }
            std::string entry;
            if (i > 0) entry.push_back(',');
            entry += "{\"title_id\":\"" + json_escape(item.title_id) +
                     "\",\"exists\":" + (item.exists ? "true" : "false") +
                     ",\"busy\":" + (item.busy ? "true" : "false") +
                     ",\"hash\":\"" + json_escape(item.hash) +
                     "\",\"saved\":" + std::to_string(item.saved) +
                     ",\"size\":" + std::to_string(item.size) +
                     ",\"files\":" + std::to_string(item.files) +
                     ",\"has_device_save\":" + (item.has_device_save ? "true" : "false") +
                     ",\"has_size_record\":" + (item.has_size_record ? "true" : "false") +
                     ",\"error\":\"" + json_escape(item.error) + "\"}";
            if (items_json.size() + entry.size() + 192 > kMaxFramePayload) {
                return queue_error(hdr.seq, "ERR_QUOTA_EXCEEDED", "QUERY_SAVES response exceeds frame budget.");
            }
            items_json += entry;
        }
        // CR-14: Refresh paused_ and running_title after scanning so responses never return a stale paused:false.
        if (pause_refresh_cb_) {
            pause_refresh_cb_(paused_, pause_refresh_ctx_);
        }
        std::string running = query_running_title_id();
        std::string json = "{\"running_title\":\"" + json_escape(running) +
                           "\",\"generation\":" + std::to_string(generation_) +
                           ",\"paused\":" + std::string(paused_ ? "true" : "false") +
                           ",\"items\":[" + items_json + "]}";
        if (json.size() > kMaxFramePayload) {
            return queue_error(hdr.seq, "ERR_QUOTA_EXCEEDED", "QUERY_SAVES response exceeds frame budget.");
        }
        return queue_json(kMsgQuerySavesResp, hdr.seq, json);
    }

    if (hdr.type == kMsgPullSave) {
        cleanup_client_pull();
        client_.pull_finishing_tx = false;
        client_.pull_finish_is_backup = false;
        client_.pull_finish_title.clear();
        std::string payload = payload_str();
        if (paused_) {
            return queue_error(hdr.seq, "ERR_PAUSED", "Sync is paused on Switch.");
        }
        std::string tid_str, uid_hex, pull_purpose;
        bool include_dev = true;
        json_get_string(payload, "title_id", tid_str);
        json_get_string(payload, "user_uid", uid_hex);
        json_get_bool(payload, "include_device", include_dev);
        json_get_string(payload, "purpose", pull_purpose);
        const bool is_backup_pull = (pull_purpose == "backup");
        uint64_t tid = 0;
        AccountUid uid{};
        if (!parse_title_id(tid_str, tid) || !resolve_user_uid(uid_hex, uid)) {
            return queue_error(hdr.seq, "ERR_PROTOCOL", "Invalid title_id or user_uid.");
        }

        if (is_backup_pull) {
            sync_phase_ = "backup";
            sync_phase_expires_at_ns_ = now_ns + kSyncPhaseTimeoutNs;
        }

        DmSyncMeta meta{};
        std::string err_code, err_msg;
        std::string ptmp = pull_tmp_path();
        if (!pull_title_save_to_bundle(tid, uid, include_dev, device_name_, ptmp, meta, err_code, err_msg,
                                       &NetServer::disk_pump_thunk, this)) {
            sync_phase_.clear();
            sync_phase_expires_at_ns_ = 0;
            last_sync_action_ = is_backup_pull ? "backup" : "pull";
            last_sync_title_ = format_title_id(tid);
            last_sync_result_ = err_code;
            last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
            log_sync_event(is_backup_pull ? "backup_pull" : "pull", tid_str, err_code, err_msg);
            return queue_error(hdr.seq, err_code, err_msg);
        }

        struct stat sb{};
        if (stat(ptmp.c_str(), &sb) != 0) {
            std::remove(ptmp.c_str());
            sync_phase_.clear();
            sync_phase_expires_at_ns_ = 0;
            last_sync_action_ = is_backup_pull ? "backup" : "pull";
            last_sync_title_ = format_title_id(tid);
            last_sync_result_ = "ERR_IO";
            last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
            return queue_error(hdr.seq, "ERR_IO", "Packed bundle missing.");
        }
        FILE *f = std::fopen(ptmp.c_str(), "rb");
        if (!f) {
            std::remove(ptmp.c_str());
            sync_phase_.clear();
            sync_phase_expires_at_ns_ = 0;
            last_sync_action_ = is_backup_pull ? "backup" : "pull";
            last_sync_title_ = format_title_id(tid);
            last_sync_result_ = "ERR_IO";
            last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
            return queue_error(hdr.seq, "ERR_IO", "Failed to open packed bundle.");
        }

        uint64_t archive_bytes = static_cast<uint64_t>(sb.st_size);
        client_.pull_file = f;
        client_.pull_seq = hdr.seq;
        client_.pull_total_bytes = archive_bytes;
        client_.pull_sent_bytes = 0;
        client_.pull_title_id = meta.title_id;
        client_.pull_hash = meta.hash;
        client_.pull_done_queued = false;
        client_.pull_is_backup = is_backup_pull;

        std::string meta_json = "{\"title_id\":\"" + json_escape(meta.title_id) +
                                "\",\"hash\":\"" + json_escape(meta.hash) +
                                "\",\"saved\":" + std::to_string(meta.saved) +
                                ",\"files\":" + std::to_string(meta.files) +
                                ",\"archive_bytes\":" + std::to_string(archive_bytes) + "}";
        return queue_json(kMsgPullSaveMeta, hdr.seq, meta_json);
    }

    if (hdr.type == kMsgPushSaveBegin) {
        cleanup_client_push();
        std::string payload = payload_str();
        if (paused_) {
            return queue_error(hdr.seq, "ERR_PAUSED", "Sync is paused on Switch.");
        }
        std::string tid_str, uid_hex;
        json_get_string(payload, "title_id", tid_str);
        json_get_string(payload, "user_uid", uid_hex);
        client_.push_include_device = true;
        json_get_bool(payload, "include_device", client_.push_include_device);
        client_.push_expected_hash.clear();
        json_get_string(payload, "expected_hash", client_.push_expected_hash);
        client_.push_archive_hash.clear();
        json_get_string(payload, "archive_hash", client_.push_archive_hash);
        client_.push_expected_bytes = 0;
        if (!parse_title_id(tid_str, client_.push_tid) ||
            !resolve_user_uid(uid_hex, client_.push_uid) ||
            !json_get_uint64(payload, "archive_bytes", client_.push_expected_bytes)) {
            return queue_error(hdr.seq, "ERR_PROTOCOL", "Invalid push begin payload.");
        }
        if (client_.push_expected_bytes == 0 || client_.push_expected_bytes > kMaxArchiveBytes + 1024 * 1024) {
            return queue_error(hdr.seq, "ERR_QUOTA_EXCEEDED", "Archive exceeds quota.");
        }

        SaveQueryResult cur = query_title_save(client_.push_tid, client_.push_uid, client_.push_include_device,
                                               &NetServer::disk_pump_thunk, this);
        if (cur.busy) {
            sync_phase_.clear();
            sync_phase_expires_at_ns_ = 0;
            last_sync_action_ = "push";
            last_sync_title_ = format_title_id(client_.push_tid);
            last_sync_result_ = "ERR_GAME_BUSY";
            last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
            return queue_error(hdr.seq, "ERR_GAME_BUSY", "A game is currently running on Switch.");
        }
        if (!cur.error.empty()) {
            sync_phase_.clear();
            sync_phase_expires_at_ns_ = 0;
            last_sync_action_ = "push";
            last_sync_title_ = format_title_id(client_.push_tid);
            last_sync_result_ = "ERR_IO";
            last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
            log_sync_event("push_begin", tid_str, "ERR_IO", cur.error);
            return queue_error(hdr.seq, "ERR_IO", "Cannot inspect Switch save.");
        }
        if (cur.hash != client_.push_expected_hash) {
            sync_phase_.clear();
            sync_phase_expires_at_ns_ = 0;
            last_sync_action_ = "push";
            last_sync_title_ = format_title_id(client_.push_tid);
            last_sync_result_ = "ERR_HASH_MISMATCH";
            last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
            log_sync_event("push_begin", tid_str, "ERR_HASH_MISMATCH",
                           "expected=" + redact_hash_prefix(client_.push_expected_hash) +
                           " actual=" + redact_hash_prefix(cur.hash));
            return queue_error(hdr.seq, "ERR_HASH_MISMATCH", "Switch save does not match expected_hash.", cur.hash);
        }

        ensure_config_dirs();
        client_.push_file = std::fopen(push_tmp_path().c_str(), "wb");
        if (!client_.push_file) {
            log_sync_event("push_begin", tid_str, "ERR_IO", "fopen staging failed");
            return queue_error(hdr.seq, "ERR_IO", "Failed to open temporary push staging file.");
        }
        client_.push_received_bytes = 0;
        client_.push_active = true;

        std::string ready_json = "{\"chunk_size\":" + std::to_string(kChunkSize) + "}";
        return queue_json(kMsgPushSaveReady, hdr.seq, ready_json);
    }

    if (hdr.type == kMsgDataChunk) {
        if (!client_.push_active || !client_.push_file) {
            return queue_error(hdr.seq, "ERR_PROTOCOL", "Unexpected DATA_CHUNK.");
        }
        if (client_.push_received_bytes + hdr.payload_len > client_.push_expected_bytes) {
            cleanup_client_push();
            return queue_error(hdr.seq, "ERR_QUOTA_EXCEEDED", "Received more bytes than archive_bytes.");
        }
        if (hdr.payload_len > 0 &&
            std::fwrite(g_rx_frame_buf, 1, hdr.payload_len, client_.push_file) != hdr.payload_len) {
            std::string tid_str = format_title_id(client_.push_tid);
            cleanup_client_push();
            log_sync_event("push_chunk", tid_str, "ERR_IO", "fwrite failed");
            return queue_error(hdr.seq, "ERR_IO", "Failed to write push chunk.");
        }
        client_.push_received_bytes += hdr.payload_len;
        return true;
    }

    if (hdr.type == kMsgPushSaveCommit) {
        std::string payload = payload_str();
        if (!client_.push_active || !client_.push_file) {
            return queue_error(hdr.seq, "ERR_PROTOCOL", "No active push session.");
        }
        // CR-14: Refresh pause state immediately before commit so mid-op overlay pauses take effect.
        if (pause_refresh_cb_) {
            pause_refresh_cb_(paused_, pause_refresh_ctx_);
        }
        if (paused_) {
            cleanup_client_push();
            return queue_error(hdr.seq, "ERR_PAUSED", "Sync is paused on Switch.");
        }
        // CR-15: Never skip fclose when fflush fails to avoid leaking FILE/FD.
        bool flush_ok = (std::fflush(client_.push_file) == 0);
        bool close_ok = (std::fclose(client_.push_file) == 0);
        client_.push_file = nullptr;
        if (!flush_ok || !close_ok || client_.push_received_bytes != client_.push_expected_bytes) {
            std::string tid_str = format_title_id(client_.push_tid);
            cleanup_client_push();
            log_sync_event("push_commit", tid_str, "ERR_CORRUPT_ARCHIVE", "incomplete upload or flush/close failure");
            return queue_error(hdr.seq, "ERR_CORRUPT_ARCHIVE", "Incomplete upload stream.");
        }

        uint64_t commit_bytes = 0;
        if (json_get_uint64(payload, "archive_bytes", commit_bytes) && commit_bytes != client_.push_expected_bytes) {
            std::string tid_str = format_title_id(client_.push_tid);
            cleanup_client_push();
            log_sync_event("push_commit", tid_str, "ERR_CORRUPT_ARCHIVE", "archive_bytes mismatch");
            return queue_error(hdr.seq, "ERR_CORRUPT_ARCHIVE", "Commit archive_bytes mismatch.");
        }
        std::string commit_hash;
        if (json_get_string(payload, "archive_hash", commit_hash)) {
            if (!client_.push_archive_hash.empty() && commit_hash != client_.push_archive_hash) {
                std::string tid_str = format_title_id(client_.push_tid);
                cleanup_client_push();
                log_sync_event("push_commit", tid_str, "ERR_CORRUPT_ARCHIVE", "archive_hash mismatch");
                return queue_error(hdr.seq, "ERR_CORRUPT_ARCHIVE", "Commit archive_hash disagrees with begin.");
            }
        } else {
            commit_hash = client_.push_archive_hash;
        }

        std::string canonical_hash;
        json_get_string(payload, "canonical_hash", canonical_hash);

        DmSyncMeta meta{};
        std::string err_code, err_msg, current_hash;
        bool partial_commit = false;
        uint64_t tid_copy = client_.push_tid;
        bool ok = push_bundle_to_title_save(
            client_.push_tid, client_.push_uid, client_.push_include_device,
            client_.push_expected_hash, commit_hash, canonical_hash, push_tmp_path(),
            meta, err_code, err_msg, current_hash, partial_commit,
            &NetServer::disk_pump_thunk, this);
        cleanup_client_push();

        if (!ok) {
            if (partial_commit) {
                ++generation_;
            }
            sync_phase_.clear();
            sync_phase_expires_at_ns_ = 0;
            last_sync_action_ = "push";
            last_sync_title_ = format_title_id(tid_copy);
            last_sync_result_ = err_code;
            last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
            log_sync_event("push_commit", last_sync_title_, err_code, err_msg);
            return queue_error(hdr.seq, err_code, err_msg, current_hash);
        }

        ++generation_;
        sync_phase_.clear();
        sync_phase_expires_at_ns_ = 0;
        last_sync_action_ = "push";
        last_sync_title_ = meta.title_id;
        last_sync_result_ = "ok";
        last_sync_time_ = static_cast<int64_t>(std::time(nullptr));
        log_sync_event("push_commit", meta.title_id, "ok",
                       "hash=" + redact_hash_prefix(meta.hash) +
                       " bytes=" + std::to_string(meta.bytes) +
                       " gen=" + std::to_string(generation_));

        std::string ok_json = "{\"hash\":\"" + json_escape(meta.hash) +
                              "\",\"generation\":" + std::to_string(generation_) + "}";
        return queue_json(kMsgPushSaveOk, hdr.seq, ok_json);
    }

    return queue_error(hdr.seq, "ERR_PROTOCOL", "Unknown command.");
}

bool NetServer::drive_active_client(uint64_t now_ns, bool &out_made_progress) {
    out_made_progress = false;
    if (client_.fd < 0) return true;

    uint64_t live_now = server_monotonic_ns();
    uint64_t eff_now = (live_now > now_ns) ? live_now : now_ns;

    // CR-14: Flush queued response frames right after slow disk work before enforcing the 15s network idle timeout.
    if (client_.tx_sent < client_.tx_len) {
        bool progressed = false;
        if (!flush_client_tx(eff_now, progressed)) {
            close_active_client();
            return true;
        }
        if (progressed) out_made_progress = true;
        if (client_.tx_sent >= client_.tx_len && client_.close_after_tx) {
            close_active_client();
            return true;
        }
    }

    // Overall deadline and pure network idle timeout guard (CR-14)
    live_now = server_monotonic_ns();
    eff_now = (live_now > eff_now) ? live_now : eff_now;
    if ((eff_now >= client_.connected_at_ns && eff_now - client_.connected_at_ns > kSessionMaxDurationNs) ||
        (eff_now >= client_.last_activity_ns && eff_now - client_.last_activity_ns > kSessionIdleTimeoutNs)) {
        close_active_client();
        return true;
    }

    uint64_t slice_start = eff_now;
    for (int step = 0; step < kMaxStepsPerSlice; ++step) {
        if (client_.fd < 0) break;

        // 1. Flush queued response frames first
        if (client_.tx_sent < client_.tx_len) {
            bool progressed = false;
            if (!flush_client_tx(eff_now, progressed)) {
                close_active_client();
                break;
            }
            if (progressed) out_made_progress = true;
            if (client_.tx_sent < client_.tx_len) break; // Socket send buffer full, yield slice
            if (client_.close_after_tx) {
                close_active_client();
                break;
            }
        }

        // 2. Fill next data chunk or PULL_DONE while streaming PULL
        if (client_.pull_file != nullptr) {
            if (!queue_next_pull_chunk()) {
                close_active_client();
                break;
            }
            out_made_progress = true;
            if (server_monotonic_ns() - slice_start >= kTimeSliceBudgetNs) break;
            continue;
        }

        // 3. Non-blocking read of 16-byte frame header
        if (client_.rx_hdr_got < 16) {
            ssize_t n = recv(client_.fd, client_.rx_hdr_raw + client_.rx_hdr_got, 16 - client_.rx_hdr_got, 0);
            if (n < 0) {
                int e = errno;
                if (e == EINTR) continue;
                if (e == EAGAIN || e == EWOULDBLOCK) break;
                close_active_client();
                break;
            }
            if (n == 0) {
                close_active_client();
                break;
            }
            client_.rx_hdr_got += static_cast<size_t>(n);
            live_now = server_monotonic_ns();
            client_.last_activity_ns = (live_now > eff_now) ? live_now : eff_now;
            out_made_progress = true;
            if (client_.rx_hdr_got < 16) break;

            if (std::memcmp(client_.rx_hdr_raw, kFrameMagic, 4) != 0) {
                close_active_client();
                break;
            }
            std::memcpy(client_.rx_hdr.magic, client_.rx_hdr_raw, 4);
            client_.rx_hdr.type = get_le16(client_.rx_hdr_raw + 4);
            client_.rx_hdr.flags = get_le16(client_.rx_hdr_raw + 6);
            client_.rx_hdr.seq = get_le32(client_.rx_hdr_raw + 8);
            client_.rx_hdr.payload_len = get_le32(client_.rx_hdr_raw + 12);
            if (client_.rx_hdr.payload_len > kMaxFramePayload) {
                close_active_client();
                break;
            }
            client_.rx_body_got = 0;
        }

        // 4. Non-blocking read of frame payload
        if (client_.rx_body_got < client_.rx_hdr.payload_len) {
            size_t want = client_.rx_hdr.payload_len - client_.rx_body_got;
            ssize_t n = recv(client_.fd, g_rx_frame_buf + client_.rx_body_got, want, 0);
            if (n < 0) {
                int e = errno;
                if (e == EINTR) continue;
                if (e == EAGAIN || e == EWOULDBLOCK) break;
                close_active_client();
                break;
            }
            if (n == 0) {
                close_active_client();
                break;
            }
            client_.rx_body_got += static_cast<size_t>(n);
            live_now = server_monotonic_ns();
            client_.last_activity_ns = (live_now > eff_now) ? live_now : eff_now;
            out_made_progress = true;
            if (client_.rx_body_got < client_.rx_hdr.payload_len) break;
        }

        // 5. Complete frame arrived; dispatch and reset network idle start with current clock (CR-14)
        bool ok = process_client_frame(eff_now);
        client_.rx_hdr_got = 0;
        client_.rx_body_got = 0;
        if (!ok) {
            close_active_client();
            break;
        }
        uint64_t after_proc_ns = server_monotonic_ns();
        if (after_proc_ns > client_.last_activity_ns) {
            client_.last_activity_ns = after_proc_ns;
        }
        eff_now = (after_proc_ns > eff_now) ? after_proc_ns : eff_now;
        out_made_progress = true;
        if (after_proc_ns >= slice_start && after_proc_ns - slice_start >= kTimeSliceBudgetNs) break;
    }

    return true;
}

#ifdef NXSYNC_HOST_TEST
void NetServer::attach_test_client_fd(int fd, uint64_t now_ns) {
    close_active_client();
    (void)set_nonblocking(fd, true);
    client_ = ActiveClient{};
    client_.fd = fd;
    client_.connected_at_ns = now_ns;
    client_.last_activity_ns = now_ns;
}

bool NetServer::drive_test_client_once(uint64_t now_ns, bool *out_busy_progress) {
    bool progressed = false;
    bool ok = drive_active_client(now_ns, progressed);
    if (out_busy_progress) *out_busy_progress = progressed;
    return ok;
}
#endif

bool NetServer::poll_once(uint64_t now_ns, bool *out_busy_progress) {
    if (out_busy_progress) *out_busy_progress = false;
    if (!is_listening()) return false;

    // Periodically expire stale pairing files and timed-out backup phases
    expire_pairing_if_needed(now_ns);
    expire_sync_phase_if_needed(now_ns);

    // 1. Broadcast UDP beacons on schedule even during long TCP sessions (CR-14)
    if (!maybe_emit_periodic_beacon(now_ns)) {
        return false;
    }

    struct pollfd pfds[3] = {};
    nfds_t nfds = 2;
    pfds[0].fd = udp_fd_;
    pfds[0].events = POLLIN;
    pfds[1].fd = tcp_fd_;
    pfds[1].events = POLLIN;
    if (client_.fd >= 0) {
        pfds[2].fd = client_.fd;
        pfds[2].events = POLLIN | ((client_.tx_sent < client_.tx_len || client_.pull_file != nullptr) ? POLLOUT : 0);
        nfds = 3;
    }

    // Use non-blocking poll(..., 0) to avoid stalling sleep on HOS bsdsockets
    int rc = poll(pfds, nfds, 0);
    if (rc < 0) {
        if (errno == EINTR || errno == EAGAIN) return true;
        return false;
    }

    const short bad_mask = POLLERR | POLLHUP | POLLNVAL;
    if ((pfds[0].revents & bad_mask) || (pfds[1].revents & bad_mask)) {
        return false;
    }

    // 2. Always answer UDP probes promptly regardless of TCP traffic
    if (pfds[0].revents & POLLIN) {
        handle_udp_packets();
    }

    // 3. Close hung-up clients or advance the state machine within a bounded slice
    if (nfds == 3 && (pfds[2].revents & (POLLERR | POLLNVAL))) {
        close_active_client();
    } else if (client_.fd >= 0) {
        bool progressed = false;
        drive_active_client(now_ns, progressed);
        if (out_busy_progress) *out_busy_progress = progressed;
    }

    // 4. Accept a new connection when idle and immediately run one slice
    if (client_.fd < 0 && (pfds[1].revents & POLLIN)) {
        accept_client_if_idle(now_ns);
        if (client_.fd >= 0) {
            bool progressed = false;
            drive_active_client(now_ns, progressed);
            if (out_busy_progress) *out_busy_progress = (*out_busy_progress || progressed);
        }
    }

    return true;
}

} // namespace nxsync
