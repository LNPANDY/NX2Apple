#include "config.hpp"
#include "net_server.hpp"
#include "protocol.hpp"
#include "switch_save.hpp"

#include <switch.h>

#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>

extern "C" {

void __libnx_init_time(void);

// B18: Refresh system time and POSIX TZ (clear old TZ before __libnx_init_time so runtime TZ changes apply).
static bool g_time_init_failed_logged = false;
static bool refresh_system_time_and_tz(void) {
    Result rc = timeInitialize();
    if (R_FAILED(rc)) {
        if (!g_time_init_failed_logged) {
            g_time_init_failed_logged = true;
            nxsync::append_boot_log_rc("time:u", rc);
        }
        return false;
    }
    unsetenv("TZ");
    __libnx_init_time();
    tzset();
    timeExit();
    g_time_init_failed_logged = false;
    return true;
}

// Minimal low-memory sysmodule config for Firmware 20.0.0~23.0.1:
// 256 KiB static heap (~92 KiB socket transfer memory, streaming buffers in .bss), 1 FS session, no Applet.
u32 __nx_applet_type = AppletType_None;
u32 __nx_fs_num_sessions = 1;

#define INNER_HEAP_SIZE 0x40000
size_t nx_inner_heap_size = INNER_HEAP_SIZE;
alignas(0x1000) char nx_inner_heap[INNER_HEAP_SIZE];

static bool g_have_pm_dmnt = false;
static bool g_have_pm_info = false;
static bool g_have_nifm = false;
static bool g_have_socket = false;

void __libnx_initheap(void) {
    extern char *fake_heap_start;
    extern char *fake_heap_end;
    fake_heap_start = nx_inner_heap;
    fake_heap_end = nx_inner_heap + nx_inner_heap_size;
}

void __appInit(void) {
    Result rc = smInitialize();
    if (R_FAILED(rc)) diagAbortWithResult(MAKERESULT(Module_Libnx, LibnxError_InitFail_SM));

    // Set HOS firmware version so libnx uses the right IPC path on 20.0.0~23.0.0; close setsys immediately afterward.
    if (R_SUCCEEDED(setsysInitialize())) {
        SetSysFirmwareVersion fw{};
        if (R_SUCCEEDED(setsysGetFirmwareVersion(&fw))) {
            hosversionSet(MAKEHOSVERSION(fw.major, fw.minor, fw.micro));
        }
        setsysExit();
    }

    rc = fsInitialize();
    if (R_FAILED(rc)) diagAbortWithResult(MAKERESULT(Module_Libnx, LibnxError_InitFail_FS));
    fsdevMountSdmc();

    // Sync clock/TZ into newlib and close time:u immediately instead of holding a persistent session.
    (void)refresh_system_time_and_tz();
}

void __appExit(void) {
    if (g_have_socket) { socketExit(); g_have_socket = false; }
    if (g_have_nifm) { nifmExit(); g_have_nifm = false; }
    if (g_have_pm_info) { pminfoExit(); g_have_pm_info = false; }
    if (g_have_pm_dmnt) { pmdmntExit(); g_have_pm_dmnt = false; }
    fsdevUnmountAll();
    fsExit();
    smExit();
}

} // extern "C"

namespace {

constexpr uint64_t kWakeSettleDelayNs = 4000000000ULL;       // Wait 4s after wake or reconnect before restarting listeners
constexpr uint64_t kOfflineStatusDelayNs = 2000000000ULL;    // Wait 2s before publishing offline snapshot (zero sleep write pressure)
constexpr uint64_t kSleepWakeThresholdNs = 5000000000ULL;    // Treat single sleep elapsed > 5s as system wake
constexpr uint64_t kPollAuxIntervalNs = 1000000000ULL;       // Check network, foreground game, and overlay commands every 1s
constexpr uint64_t kPairingPollIntervalNs = 250000000ULL;    // Poll pairing mailbox every 250ms while a request is pending
constexpr uint64_t kStatusCheckIntervalNs = 2000000000ULL;   // Check status changes every 2s
constexpr uint64_t kTimeRefreshIntervalNs = 30000000000ULL;  // Refresh system time/TZ every 30s and after wake (B18)
constexpr uint64_t kServiceRetryMinNs = 2000000000ULL;       // Initial service retry backoff 2s
constexpr uint64_t kServiceRetryMaxNs = 30000000000ULL;      // Max service retry backoff 30s
constexpr uint64_t kActiveTransferSleepNs = 2000000ULL;      // Yield 2ms per slice during active TCP transfers
constexpr uint64_t kActiveLoopSleepNs = 50000000ULL;         // Sleep 50ms per slice when listening idle
constexpr uint64_t kIdleLoopSleepNs = 500000000ULL;          // Sleep 500ms when offline or backing off

struct ServiceRetryState {
    uint64_t next_try_ns = 0;
    uint64_t backoff_ns = kServiceRetryMinNs;
    int fail_count = 0;

    void record_failure(uint64_t now_ns, const char *name, Result rc) {
        ++fail_count;
        if (fail_count == 1 || fail_count % 10 == 0) {
            nxsync::append_boot_log_rc(name, rc);
        }
        next_try_ns = now_ns + backoff_ns;
        if (backoff_ns < kServiceRetryMaxNs) {
            backoff_ns *= 2;
            if (backoff_ns > kServiceRetryMaxNs) backoff_ns = kServiceRetryMaxNs;
        }
    }

    void record_success(const char *name) {
        if (fail_count > 0) {
            std::string msg = std::string(name) + ": recovered ok";
            nxsync::append_boot_log(msg.c_str());
        } else {
            nxsync::append_boot_log_rc(name, 0);
        }
        fail_count = 0;
        backoff_ns = kServiceRetryMinNs;
        next_try_ns = 0;
    }
};

uint64_t monotonic_ns() {
    return armTicksToNs(armGetSystemTick());
}

bool try_init_socket(uint64_t now_ns, ServiceRetryState &retry) {
    if (g_have_socket) return true;
    if (now_ns < retry.next_try_ns) return false;
    SocketInitConfig cfg = {
        .tcp_tx_buf_size = 0x4000,
        .tcp_rx_buf_size = 0x4000,
        .tcp_tx_buf_max_size = 0x8000,
        .tcp_rx_buf_max_size = 0x8000,
        .udp_tx_buf_size = 0x2400,
        .udp_rx_buf_size = 0x4000,
        .sb_efficiency = 1,
        .num_bsd_sessions = 1,
        .bsd_service_type = BsdServiceType_User,
    };
    Result rc = socketInitialize(&cfg);
    if (R_SUCCEEDED(rc)) {
        g_have_socket = true;
        retry.record_success("socket(bsd:u)");
        return true;
    }
    retry.record_failure(now_ns, "socket(bsd:u)", rc);
    return false;
}

void try_init_runtime_services(uint64_t now_ns,
                               ServiceRetryState &pm_dmnt_retry,
                               ServiceRetryState &pm_info_retry,
                               ServiceRetryState &nifm_retry) {
    if (!g_have_pm_dmnt && now_ns >= pm_dmnt_retry.next_try_ns) {
        Result rc = pmdmntInitialize();
        if (R_SUCCEEDED(rc)) {
            g_have_pm_dmnt = true;
            pm_dmnt_retry.record_success("pm:dmnt");
        } else {
            pm_dmnt_retry.record_failure(now_ns, "pm:dmnt", rc);
        }
    }
    if (!g_have_pm_info && now_ns >= pm_info_retry.next_try_ns) {
        Result rc = pminfoInitialize();
        if (R_SUCCEEDED(rc)) {
            g_have_pm_info = true;
            pm_info_retry.record_success("pm:info");
        } else {
            pm_info_retry.record_failure(now_ns, "pm:info", rc);
        }
    }
    nxsync::set_pm_services_ready(g_have_pm_dmnt && g_have_pm_info);

    if (!g_have_nifm && now_ns >= nifm_retry.next_try_ns) {
        Result rc = nifmInitialize(NifmServiceType_User);
        if (R_SUCCEEDED(rc)) {
            g_have_nifm = true;
            nifm_retry.record_success("nifm:u");
        } else {
            nifm_retry.record_failure(now_ns, "nifm:u", rc);
        }
    }
}

bool query_network_ready(uint32_t &out_ip, uint32_t &out_mask, std::string &out_ip_str) {
    out_ip = 0;
    out_mask = 0;
    out_ip_str.clear();
    if (!g_have_nifm) return false;

    NifmInternetConnectionType conn_type = NifmInternetConnectionType_WiFi;
    u32 wifi_strength = 0;
    NifmInternetConnectionStatus status = NifmInternetConnectionStatus_ConnectingUnknown1;
    if (R_FAILED(nifmGetInternetConnectionStatus(&conn_type, &wifi_strength, &status))) {
        return false;
    }
    if (status != NifmInternetConnectionStatus_Connected) {
        return false;
    }

    u32 ip = 0, mask = 0, gw = 0, dns1 = 0, dns2 = 0;
    if (R_FAILED(nifmGetCurrentIpConfigInfo(&ip, &mask, &gw, &dns1, &dns2)) || ip == 0) {
        return false;
    }

    out_ip = ip;
    out_mask = mask;
    struct in_addr addr{};
    addr.s_addr = ip;
    char buf[INET_ADDRSTRLEN] = {};
    if (inet_ntop(AF_INET, &addr, buf, sizeof(buf)) != nullptr) {
        out_ip_str = buf;
    }
    return true;
}

} // namespace

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;

    nxsync::ensure_config_dirs();
    {
        char hdr[128];
        u32 hv = hosversionGet();
        std::snprintf(hdr, sizeof(hdr), "nxsync-sys starting (HOS %u.%u.%u, heap=%uKB)",
                      HOSVER_MAJOR(hv), HOSVER_MINOR(hv), HOSVER_MICRO(hv),
                      static_cast<unsigned>(INNER_HEAP_SIZE / 1024));
        nxsync::append_boot_log(hdr);
    }

    // 1. Load persistent config and system identity
    nxsync::RuntimeConfig cfg;
    nxsync::load_or_create_config(cfg);
    std::string sys_name = cfg.device_name.empty() ? nxsync::query_system_device_name() : cfg.device_name;
    std::string model = nxsync::query_system_model();

    // 2. Initialize runtime services (retried with backoff in main loop on failure - CR-22)
    ServiceRetryState pm_dmnt_retry{}, pm_info_retry{}, nifm_retry{}, socket_retry{};
    try_init_runtime_services(monotonic_ns(), pm_dmnt_retry, pm_info_retry, nifm_retry);

    nxsync::NetServer server;
    nxsync::remove_pair_request_json();
    nxsync::remove_pair_response();

    // Attempt recovery of any pending dual-container transaction on boot (CR-04)
    {
        bool recovered = false;
        (void)nxsync::recover_pending_switch_txn(recovered);
        if (recovered) server.bump_generation();
    }

    nxsync::OverlayRequestState ovl_state{};
    // CR-14: Inject overlay command callback into NetServer to decouple pending config reload from pause/resume intent:
    // receiving sync then pause during slow disk work never undoes the trailing pause.
    server.set_pause_refresh_callback(
        [](bool &io_paused, void *ctx) {
            auto *st = static_cast<nxsync::OverlayRequestState *>(ctx);
            nxsync::OverlayRequest req = nxsync::poll_overlay_request();
            if (req == nxsync::OverlayRequest::None || !st) return;
            nxsync::apply_overlay_request_state(req, *st);
            io_paused = st->paused;
            switch (req) {
                case nxsync::OverlayRequest::Pause:
                    nxsync::append_boot_log("request: pause (during disk io)");
                    break;
                case nxsync::OverlayRequest::Resume:
                    nxsync::append_boot_log("request: resume (during disk io)");
                    break;
                case nxsync::OverlayRequest::Sync:
                    nxsync::append_boot_log("request: sync deferred from disk io");
                    break;
                default:
                    break;
            }
        },
        &ovl_state);
    bool was_online = false;
    bool cached_online = false;
    uint32_t cached_ip = 0;
    uint32_t cached_mask = 0;
    std::string cached_ip_str;
    std::string cached_running_title;
    uint32_t active_ip = 0;
    uint32_t active_mask = 0;
    uint64_t wake_ready_at_ns = 0;
    uint64_t next_aux_ns = 0;
    uint64_t next_pair_poll_ns = 0;
    uint64_t next_status_ns = 0;
    uint64_t next_time_refresh_ns = monotonic_ns() + kTimeRefreshIntervalNs;
    uint64_t offline_status_flush_at_ns = 0; // Non-zero schedules an offline status snapshot 2s after disconnect
    bool has_written_status = false;
    bool suppress_offline_disk_write = false;
    nxsync::StatusSnapshot last_snap{};

    auto status_equal = [](const nxsync::StatusSnapshot &a, const nxsync::StatusSnapshot &b) -> bool {
        return a.running == b.running &&
               a.online == b.online &&
               a.listening == b.listening &&
               a.waking_delay == b.waking_delay &&
               a.paused == b.paused &&
               a.has_link_key == b.has_link_key &&
               a.pair_pending == b.pair_pending &&
               a.device_id == b.device_id &&
               a.device_name == b.device_name &&
               a.model == b.model &&
               a.ip_address == b.ip_address &&
               a.tcp_port == b.tcp_port &&
               a.running_title == b.running_title &&
               a.generation == b.generation &&
               a.last_sync_action == b.last_sync_action &&
               a.last_sync_title == b.last_sync_title &&
               a.last_sync_result == b.last_sync_result &&
               a.sync_phase == b.sync_phase &&
               a.last_sync_time == b.last_sync_time;
    };

    auto handle_pair_response_detail = [&](const nxsync::OverlayRequestDetail &detail, uint64_t now_ns) {
        if (detail.type == nxsync::OverlayRequest::PairApprove) {
            if (server.approve_pairing(detail.request_id, now_ns)) {
                cfg = server.active_config();
                next_status_ns = 0;
            }
        } else if (detail.type == nxsync::OverlayRequest::PairReject) {
            if (server.reject_pairing(detail.request_id, now_ns)) {
                next_status_ns = 0;
            }
        }
    };

    // H-6: Handle Pause / Resume / Sync in one place so every polling path preserves generation, beacon, and log side effects.
    auto handle_overlay_control_request = [&](nxsync::OverlayRequest ovl_req) {
        bool prev_paused = server.is_paused();
        if (ovl_req != nxsync::OverlayRequest::None) {
            nxsync::apply_overlay_request_state(ovl_req, ovl_state);
        }
        bool paused = ovl_state.paused;
        if (paused != prev_paused || ovl_req == nxsync::OverlayRequest::Pause || ovl_req == nxsync::OverlayRequest::Resume) {
            server.set_paused(paused);
            server.bump_generation();
            if (!paused && ovl_state.pending_resume_beacon) {
                server.force_beacon_now();
                ovl_state.pending_resume_beacon = false;
            }
            next_status_ns = 0;
            if (ovl_req == nxsync::OverlayRequest::Pause) {
                nxsync::append_boot_log("request: pause");
            } else if (ovl_req == nxsync::OverlayRequest::Resume) {
                nxsync::append_boot_log("request: resume");
            }
        }
    };

    nxsync::append_boot_log("entering main loop");

    while (true) {
        uint64_t now_ns = monotonic_ns();

        // 0. Poll dedicated pair_response mailbox every 250ms while pairing is pending (M-6: isolated from request mailbox).
        if (server.has_pending_pairing() && now_ns >= next_pair_poll_ns) {
            next_pair_poll_ns = now_ns + kPairingPollIntervalNs;
            handle_pair_response_detail(nxsync::poll_pair_response(), now_ns);
        }

        // 1 & 2. Every 1s check service retries, overlay commands, foreground game, and network state
        if (now_ns >= next_aux_ns) {
            next_aux_ns = now_ns + kPollAuxIntervalNs;
            if (now_ns >= next_time_refresh_ns) {
                next_time_refresh_ns = now_ns + kTimeRefreshIntervalNs;
                (void)refresh_system_time_and_tz();
            }

            try_init_runtime_services(now_ns, pm_dmnt_retry, pm_info_retry, nifm_retry);

            // Support legacy pairing replies while consuming the dedicated mailbox
            handle_pair_response_detail(nxsync::poll_pair_response(), now_ns);
            nxsync::OverlayRequestDetail ovl_detail = nxsync::poll_overlay_request_detail();
            if (ovl_detail.type == nxsync::OverlayRequest::PairApprove ||
                ovl_detail.type == nxsync::OverlayRequest::PairReject) {
                handle_pair_response_detail(ovl_detail, now_ns);
                handle_overlay_control_request(nxsync::OverlayRequest::None);
            } else {
                handle_overlay_control_request(ovl_detail.type);
            }
            if (ovl_state.pending_sync_reload) {
                ovl_state.pending_sync_reload = false;
                // CR-14: Reload config only while preserving ovl_state.paused (never undo a later pause)
                nxsync::load_or_create_config(cfg);
                sys_name = cfg.device_name.empty() ? nxsync::query_system_device_name() : cfg.device_name;
                // CR-16: Restart listener safely when link.key, port, or device name changed
                if (server.is_listening() &&
                    (!cfg.equals(server.active_config()) || sys_name != server.active_device_name())) {
                    server.stop();
                    if (server.start(cfg, sys_name, model, cached_ip, cached_mask)) {
                        server.set_paused(ovl_state.paused);
                        server.set_running_title(cached_running_title);
                        nxsync::append_boot_log("request: sync reloaded config and restarted listener");
                    } else {
                        wake_ready_at_ns = now_ns + kWakeSettleDelayNs;
                        nxsync::append_boot_log("request: sync restart failed, retrying in 4s");
                    }
                } else {
                    server.set_paused(ovl_state.paused);
                    server.bump_generation();
                    if (!ovl_state.paused) {
                        server.force_beacon_now();
                    }
                    nxsync::append_boot_log("request: sync");
                }
                ovl_state.pending_resume_beacon = false;
                next_status_ns = 0;
            }

            // Query foreground title (CR-22: separate no-app from PM errors; retry pending dual-container recovery while idle)
            nxsync::RunningTitleCheck pm_chk = nxsync::query_running_title_checked();
            std::string cur_running = (pm_chk.state == nxsync::RunningTitleState::Running) ? pm_chk.title_hex : std::string();
            if (pm_chk.state == nxsync::RunningTitleState::Idle) {
                bool recovered = false;
                if (nxsync::recover_pending_switch_txn(recovered, 0, now_ns) && recovered) {
                    server.bump_generation();
                    server.force_beacon_now();
                    next_status_ns = 0;
                }
            }
            if (!cached_running_title.empty() && cur_running != cached_running_title) {
                server.bump_generation();
                server.force_beacon_now();
                next_status_ns = 0;
            }
            cached_running_title = cur_running;
            server.set_running_title(cached_running_title);

            cached_online = query_network_ready(cached_ip, cached_mask, cached_ip_str);
            if (!cached_online) {
                if (was_online || server.is_listening()) {
                    server.stop();
                    was_online = false;
                    active_ip = 0;
                    active_mask = 0;
                    wake_ready_at_ns = 0;
                    // CR-16: Avoid writing on immediate sleep transition, but publish offline snapshot if still awake offline 2s later
                    suppress_offline_disk_write = true;
                    offline_status_flush_at_ns = now_ns + kOfflineStatusDelayNs;
                } else if (suppress_offline_disk_write && offline_status_flush_at_ns != 0 && now_ns >= offline_status_flush_at_ns) {
                    suppress_offline_disk_write = false;
                    offline_status_flush_at_ns = 0;
                    next_status_ns = 0;
                }
            } else {
                suppress_offline_disk_write = false;
                offline_status_flush_at_ns = 0;
                (void)try_init_socket(now_ns, socket_retry);
                if (!was_online || cached_ip != active_ip || cached_mask != active_mask) {
                    server.stop();
                    was_online = true;
                    active_ip = cached_ip;
                    active_mask = cached_mask;
                    wake_ready_at_ns = now_ns + kWakeSettleDelayNs;
                    next_status_ns = 0;
                    std::string msg = "network online (" + cached_ip_str + ") gen=" + std::to_string(server.generation()) + ": settling 4s";
                    nxsync::append_boot_log(msg.c_str());
                } else if (g_have_socket && !server.is_listening() && wake_ready_at_ns != 0 && now_ns >= wake_ready_at_ns) {
                    wake_ready_at_ns = 0;
                    nxsync::load_or_create_config(cfg);
                    sys_name = cfg.device_name.empty() ? nxsync::query_system_device_name() : cfg.device_name;
                    if (server.start(cfg, sys_name, model, cached_ip, cached_mask)) {
                        server.set_paused(ovl_state.paused);
                        server.set_running_title(cached_running_title);
                        std::string msg = "listening on " + cached_ip_str + ":" + std::to_string(cfg.tcp_port) + " gen=" + std::to_string(server.generation());
                        nxsync::append_boot_log(msg.c_str());
                    } else {
                        wake_ready_at_ns = now_ns + kWakeSettleDelayNs;
                        nxsync::append_boot_log("server.start failed: retrying in 4s");
                    }
                    next_status_ns = 0;
                }
            }
        }

        // 3. Write sdmc:/config/nxsync/status.json only when state changed outside immediate sleep disconnect
        // CR-16: While listening, source status from server.active_config() to match the live service.
        if (!suppress_offline_disk_write && now_ns >= next_status_ns) {
            next_status_ns = now_ns + kStatusCheckIntervalNs;
            const nxsync::RuntimeConfig &effective_cfg = server.is_listening() ? server.active_config() : cfg;
            const std::string &effective_name = server.is_listening() ? server.active_device_name() : sys_name;

            nxsync::StatusSnapshot snap;
            snap.running = true;
            snap.online = cached_online;
            snap.listening = server.is_listening();
            snap.waking_delay = (cached_online && !server.is_listening() && wake_ready_at_ns > now_ns);
            snap.paused = ovl_state.paused;
            snap.has_link_key = effective_cfg.has_link_key;
            snap.pair_pending = server.has_pending_pairing();
            snap.device_id = effective_cfg.device_id;
            snap.device_name = effective_name;
            snap.model = model;
            snap.ip_address = cached_online ? cached_ip_str : std::string();
            snap.tcp_port = effective_cfg.tcp_port;
            snap.running_title = cached_running_title;
            snap.generation = server.generation();
            snap.last_sync_action = server.last_sync_action();
            snap.last_sync_title = server.last_sync_title();
            snap.last_sync_result = server.last_sync_result();
            snap.sync_phase = server.sync_phase();
            snap.last_sync_time = server.last_sync_time();
            snap.updated_at = static_cast<int64_t>(std::time(nullptr));
            if (!has_written_status || !status_equal(snap, last_snap)) {
                if (nxsync::write_status_json(snap)) {
                    last_snap = snap;
                    has_written_status = true;
                }
            }
        }

        // 4. Non-blocking time-slice poll: yield 2ms active, 50ms idle, 500ms offline to keep Core 3 free.
        uint64_t sleep_duration_ns = kIdleLoopSleepNs;
        if (server.is_listening()) {
            bool busy_progress = false;
            if (server.poll_once(now_ns, &busy_progress)) {
                sleep_duration_ns = busy_progress ? kActiveTransferSleepNs : kActiveLoopSleepNs;
            } else {
                server.stop();
                was_online = false;
                cached_online = false;
                active_ip = 0;
                active_mask = 0;
                wake_ready_at_ns = 0;
                suppress_offline_disk_write = true;
                offline_status_flush_at_ns = now_ns + kOfflineStatusDelayNs;
                next_aux_ns = now_ns + 2 * kPollAuxIntervalNs;
                sleep_duration_ns = kIdleLoopSleepNs;
            }
        }

        uint64_t sleep_start = monotonic_ns();
        svcSleepThread(sleep_duration_ns);
        uint64_t sleep_end = monotonic_ns();
        if (sleep_end > sleep_start && (sleep_end - sleep_start) > kSleepWakeThresholdNs) {
            server.stop();
            was_online = false;
            cached_online = false;
            active_ip = 0;
            active_mask = 0;
            wake_ready_at_ns = sleep_end + kWakeSettleDelayNs;
            suppress_offline_disk_write = false;
            offline_status_flush_at_ns = 0;
            server.bump_generation();
            next_aux_ns = 0;
            next_status_ns = 0;
            next_time_refresh_ns = 0; // Refresh system time/TZ immediately after wake (B18)
            uint64_t sleep_ms = (sleep_end - sleep_start) / 1000000ULL;
            std::string msg = "system woke from sleep (slept_ms=" + std::to_string(sleep_ms) +
                              " gen=" + std::to_string(server.generation()) + "): settling 4s";
            nxsync::append_boot_log(msg.c_str());
        }
    }

    return 0;
}
