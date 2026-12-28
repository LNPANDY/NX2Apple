#pragma once

#include "config.hpp"
#include "protocol.hpp"
#include "switch_save.hpp"

#include <cstdint>
#include <cstdio>
#include <string>

namespace nxsync {

class NetServer {
public:
    NetServer();
    ~NetServer();

    bool start(const RuntimeConfig &cfg,
               const std::string &device_name,
               const std::string &model,
               uint32_t ip_addr,
               uint32_t subnet_mask);
    void stop();

    bool is_listening() const { return tcp_fd_ >= 0 && udp_fd_ >= 0; }
    bool has_active_client() const { return client_.fd >= 0; }
    void set_paused(bool paused) { paused_ = paused; }
    bool is_paused() const { return paused_; }
    void set_running_title(const std::string &title) { cached_running_title_ = title; }
    void force_beacon_now() { last_beacon_ns_ = 0; }

    // WarpPoint v2 mutual pairing confirmation (X25519 + HKDF-SHA256 + ChaCha20-Poly1305 IETF, single session, 90s TTL, transcript-bound SAS, no plaintext fallback).
    bool has_pending_pairing() const;
    bool has_active_pairing() const;
    bool approve_pairing(const std::string &request_id, uint64_t now_ns);
    bool reject_pairing(const std::string &request_id, uint64_t now_ns);
    void clear_pairing_state();

    // CR-14: Optional callback invoked every ~100ms during slow disk ops so the overlay pause flag takes effect promptly.
    using PauseRefreshCallback = void (*)(bool &io_paused, void *ctx);
    void set_pause_refresh_callback(PauseRefreshCallback cb, void *ctx) {
        pause_refresh_cb_ = cb;
        pause_refresh_ctx_ = ctx;
    }

    const RuntimeConfig &active_config() const { return cfg_; }
    const std::string &active_device_name() const { return device_name_; }

    uint64_t generation() const { return generation_; }
    void bump_generation() { ++generation_; }

    const std::string &last_sync_action() const { return last_sync_action_; }
    const std::string &last_sync_title() const { return last_sync_title_; }
    const std::string &last_sync_result() const { return last_sync_result_; }
    const std::string &sync_phase() const { return sync_phase_; }
    int64_t last_sync_time() const { return last_sync_time_; }

    // Single non-blocking poll slice (timeout=0) driving UDP beacons/probes and the active TCP session.
    // Returns false when the listening socket fails (e.g. ENETDOWN / POLLERR) so the caller stops and backs off.
    // out_busy_progress is true when TCP transferred data so the main loop can shorten its yield sleep.
    bool poll_once(uint64_t now_ns, bool *out_busy_progress = nullptr);

#ifdef NXSYNC_HOST_TEST
    void configure_for_host_test(const RuntimeConfig &cfg,
                                 const std::string &device_name,
                                 const std::string &model) {
        cfg_ = cfg;
        device_name_ = device_name;
        model_ = model;
    }
    void attach_test_client_fd(int fd, uint64_t now_ns);
    bool drive_test_client_once(uint64_t now_ns, bool *out_busy_progress = nullptr);
    const std::vector<uint64_t> &test_beacon_timestamps_ns() const { return test_beacon_timestamps_ns_; }
    void clear_test_beacon_timestamps() { test_beacon_timestamps_ns_.clear(); last_beacon_ns_ = 0; }
#endif

private:
    enum class BeaconSendStatus {
        Sent,
        TargetUnreachable,
        FatalSocketError,
    };

    struct ActiveClient {
        int fd = -1;
        uint64_t connected_at_ns = 0;
        uint64_t last_activity_ns = 0;
        bool close_after_tx = false;

        bool authenticated = false;
        bool challenge_issued = false;
        uint8_t client_nonce[32] = {};
        uint8_t server_nonce[32] = {};

        // Non-blocking frame receive state
        uint8_t rx_hdr_raw[16] = {};
        size_t rx_hdr_got = 0;
        FrameHeader rx_hdr{};
        size_t rx_body_got = 0;

        // Non-blocking frame transmit state
        size_t tx_len = 0;
        size_t tx_sent = 0;

        // Pull streaming transmit state
        FILE *pull_file = nullptr;
        uint32_t pull_seq = 0;
        uint64_t pull_total_bytes = 0;
        uint64_t pull_sent_bytes = 0;
        std::string pull_title_id;
        std::string pull_hash;
        bool pull_done_queued = false;
        bool pull_finishing_tx = false;
        bool pull_is_backup = false;
        bool pull_finish_is_backup = false;
        std::string pull_finish_title;
        bool pairing_finishing_tx = false;

        // Push streaming receive state
        bool push_active = false;
        uint64_t push_tid = 0;
        AccountUid push_uid{};
        bool push_include_device = true;
        std::string push_expected_hash;
        std::string push_archive_hash;
        uint64_t push_expected_bytes = 0;
        uint64_t push_received_bytes = 0;
        FILE *push_file = nullptr;
    };

    enum class PairingPhase {
        Idle,
        Pending,
        Approved,
        Rejected,
    };

    struct PairingState {
        PairingPhase phase = PairingPhase::Idle;
        std::string request_id;
        std::string client_name;
        std::string client_platform;
        std::string pin_code;
        uint8_t server_secret_key[32] = {};
        uint8_t server_public_key[32] = {};
        uint8_t client_public_key[32] = {};
        uint8_t transcript_hash[32] = {};
        uint8_t session_enc_key[32] = {};
        uint8_t approved_nonce[12] = {};
        std::string approved_ciphertext_hex;
        uint64_t expires_at_ns = 0;
        uint64_t last_request_ns = 0;
    };

    BeaconSendStatus send_beacon(uint32_t dst_ip, uint16_t dst_port, const std::string &probe_nonce);
    bool maybe_emit_periodic_beacon(uint64_t now_ns);
    void expire_pairing_if_needed(uint64_t now_ns);
    void expire_sync_phase_if_needed(uint64_t now_ns);
    bool handle_pairing_frame(uint16_t type, uint32_t seq, const std::string &payload, uint64_t now_ns);
    bool ensure_link_key_ready();
    bool pump_during_disk_io();
    static bool disk_pump_thunk(void *ctx);
    void handle_udp_packets();
    void accept_client_if_idle(uint64_t now_ns);
    void close_active_client();
    void cleanup_client_push();
    void cleanup_client_pull();

    bool queue_frame(uint16_t type, uint16_t flags, uint32_t seq, const void *payload, uint32_t len);
    bool queue_json(uint16_t type, uint32_t seq, const std::string &json);
    bool queue_error(uint32_t seq, const std::string &code, const std::string &msg, const std::string &current_hash = "");
    bool drive_active_client(uint64_t now_ns, bool &out_made_progress);
    bool flush_client_tx(uint64_t now_ns, bool &out_made_progress);
    bool queue_next_pull_chunk();
    bool process_client_frame(uint64_t now_ns);

    int udp_fd_ = -1;
    int tcp_fd_ = -1;
    RuntimeConfig cfg_;
    std::string device_name_;
    std::string model_;
    uint32_t ip_addr_ = 0;
    uint32_t subnet_mask_ = 0;
    bool paused_ = false;
    uint64_t generation_ = 1;
    uint64_t last_beacon_ns_ = 0;
    int quick_beacons_remaining_ = 0;
    uint64_t last_disk_pump_ns_ = 0;
    PauseRefreshCallback pause_refresh_cb_ = nullptr;
    void *pause_refresh_ctx_ = nullptr;
    std::string cached_running_title_;
    ActiveClient client_{};
    PairingState pairing_{};

#ifdef NXSYNC_HOST_TEST
    std::vector<uint64_t> test_beacon_timestamps_ns_;
#endif

    std::string last_sync_action_;
    std::string last_sync_title_;
    std::string last_sync_result_;
    std::string sync_phase_;
    uint64_t sync_phase_expires_at_ns_ = 0;
    int64_t last_sync_time_ = 0;
};

} // namespace nxsync
