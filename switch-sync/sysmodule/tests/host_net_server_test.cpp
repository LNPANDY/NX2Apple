// Host regression tests for the real C++ NetServer state machine (compiled directly with source/net_server.cpp):
// Covers:
// - CR-23: single-chunk, multi-chunk (>40 KiB), EAGAIN partial sends, and back-to-back PULLs verifying
//          PULL_SAVE_DONE seq matches request seq (never 0) and last_sync_result="ok" is recorded only after DONE finishes sending.
// - CR-12: QUERY_SAVES with >64 title_ids returns ERR_QUOTA_EXCEEDED immediately.
// - CR-14: 16s local pack/commit (>15s idle threshold) never drops PULL_SAVE_META / PUSH_SAVE_OK;
//          mid-op pause aborts PUSH_SAVE_COMMIT with ERR_PAUSED.

#define NXSYNC_HOST_TEST 1

#include "../source/crypto.hpp"
#include "../source/dmsync.hpp"
#include "../source/net_server.hpp"
#include "../source/protocol.hpp"
#include "../source/switch_save.hpp"
#include "../third_party/monocypher/monocypher.h"

#include <cassert>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace nxsync {

namespace {

uint64_t g_fake_now_ns = 1000000000ULL;
std::string g_tmp_dir;
uint64_t g_pull_delay_ns = 0;
uint64_t g_push_delay_ns = 0;
bool g_trigger_pause_mid_disk = false;
bool g_external_pause_flag = false;
std::string g_next_pull_payload;
std::string g_next_pull_hash = "0123456789abcdef0123456789abcdef";
std::string g_next_pull_error_code;
std::string g_next_push_error_code;
int g_push_commit_calls = 0;

} // namespace

uint64_t host_test_monotonic_ns() {
    return g_fake_now_ns;
}

std::string host_test_tmp_dir() {
    return g_tmp_dir;
}

void host_test_random_bytes(void *buf, size_t len) {
    uint8_t *p = static_cast<uint8_t *>(buf);
    for (size_t i = 0; i < len; ++i) p[i] = static_cast<uint8_t>(0xA5 ^ (i * 17));
}

bool ensure_config_dirs() {
    mkdir(g_tmp_dir.c_str(), 0755);
    return true;
}

int g_write_link_key_calls = 0;
uint8_t g_saved_link_key[32] = {};
int g_pair_file_writes = 0;
int g_pair_file_removes = 0;
std::string g_last_pair_pin;

bool write_link_key_file(const uint8_t key[32]) {
    ++g_write_link_key_calls;
    std::memcpy(g_saved_link_key, key, 32);
    return true;
}

bool write_pair_request_json(const PairRequestSnapshot &snap) {
    ++g_pair_file_writes;
    g_last_pair_pin = snap.pin_code;
    return true;
}

void remove_pair_request_json() {
    ++g_pair_file_removes;
}

void remove_pair_response() {}

void append_boot_log(const char *) {}

bool parse_title_id(const std::string &hex, uint64_t &out_tid) {
    if (hex.size() != 16) return false;
    uint64_t v = 0;
    for (char c : hex) {
        v <<= 4;
        if (c >= '0' && c <= '9') v |= static_cast<uint64_t>(c - '0');
        else if (c >= 'a' && c <= 'f') v |= static_cast<uint64_t>(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= static_cast<uint64_t>(c - 'A' + 10);
        else return false;
    }
    out_tid = v;
    return v != 0;
}

std::string format_title_id(uint64_t tid) {
    char buf[17];
    std::snprintf(buf, sizeof(buf), "%016llX", static_cast<unsigned long long>(tid));
    return std::string(buf);
}

std::string query_running_title_id(uint64_t *out_tid) {
    if (out_tid) *out_tid = 0;
    return {};
}

std::vector<SwitchUserInfo> list_switch_users() {
    SwitchUserInfo u{};
    u.index = 0;
    u.uid.uid[0] = 0x0123456789abcdefULL;
    u.uid.uid[1] = 0x0123456789abcdefULL;
    u.uid_hex = "0123456789abcdef0123456789abcdef";
    u.name = "HostTestUser";
    return {u};
}

bool resolve_user_uid(const std::string &, AccountUid &out_uid) {
    out_uid.uid[0] = 0x0123456789abcdefULL;
    out_uid.uid[1] = 0x0123456789abcdefULL;
    return true;
}

SaveQueryResult query_title_save(uint64_t tid, const AccountUid &, bool, DmSyncPumpCallback pump_cb, void *pump_ctx) {
    if (pump_cb && !pump_cb(pump_ctx)) {
        SaveQueryResult r;
        r.title_id = format_title_id(tid);
        r.error = "paused";
        return r;
    }
    SaveQueryResult r;
    r.title_id = format_title_id(tid);
    r.exists = true;
    r.hash = g_next_pull_hash;
    r.files = 1;
    r.size = g_next_pull_payload.size();
    r.saved = 1760000000;
    return r;
}

bool pull_title_save_to_bundle(uint64_t tid,
                               const AccountUid &,
                               bool,
                               const std::string &,
                               const std::string &out_bundle_path,
                               DmSyncMeta &out_meta,
                               std::string &out_err_code,
                               std::string &out_err_msg,
                               DmSyncPumpCallback pump_cb,
                               void *pump_ctx) {
    // Simulate 16s slow disk packing: advance virtual clock every 200ms and invoke pump callback
    if (g_pull_delay_ns > 0) {
        const uint64_t step_ns = 200000000ULL;
        uint64_t elapsed = 0;
        while (elapsed < g_pull_delay_ns) {
            g_fake_now_ns += step_ns;
            elapsed += step_ns;
            if (g_trigger_pause_mid_disk && elapsed >= g_pull_delay_ns / 2) {
                g_external_pause_flag = true;
            }
            if (pump_cb && !pump_cb(pump_ctx)) {
                out_err_code = "ERR_PAUSED";
                out_err_msg = "Sync is paused on Switch.";
                return false;
            }
        }
    }
    if (!g_next_pull_error_code.empty()) {
        out_err_code = g_next_pull_error_code;
        out_err_msg = "mock pull failure";
        return false;
    }
    FILE *f = std::fopen(out_bundle_path.c_str(), "wb");
    if (!f) {
        out_err_code = "ERR_IO";
        out_err_msg = "open failed";
        return false;
    }
    if (!g_next_pull_payload.empty()) {
        assert(std::fwrite(g_next_pull_payload.data(), 1, g_next_pull_payload.size(), f) == g_next_pull_payload.size());
    }
    assert(std::fclose(f) == 0);
    out_meta = DmSyncMeta{};
    out_meta.title_id = format_title_id(tid);
    out_meta.hash = g_next_pull_hash;
    out_meta.files = 1;
    out_meta.bytes = g_next_pull_payload.size();
    out_meta.saved = 1760000000;
    return true;
}

bool push_bundle_to_title_save(uint64_t tid,
                               const AccountUid &,
                               bool,
                               const std::string &,
                               const std::string &expected_archive_hash,
                               const std::string &expected_canonical_hash,
                               const std::string &,
                               DmSyncMeta &out_meta,
                               std::string &out_err_code,
                               std::string &out_err_msg,
                               std::string &,
                               bool &out_partial_commit,
                               DmSyncPumpCallback pump_cb,
                               void *pump_ctx) {
    (void)expected_canonical_hash;
    out_partial_commit = false;
    if (g_push_delay_ns > 0) {
        const uint64_t step_ns = 200000000ULL;
        uint64_t elapsed = 0;
        while (elapsed < g_push_delay_ns) {
            g_fake_now_ns += step_ns;
            elapsed += step_ns;
            if (g_trigger_pause_mid_disk && elapsed >= g_push_delay_ns / 2) {
                g_external_pause_flag = true;
            }
            if (pump_cb && !pump_cb(pump_ctx)) {
                out_err_code = "ERR_PAUSED";
                out_err_msg = "Sync paused during slow disk write.";
                return false;
            }
        }
    }
    if (!g_next_push_error_code.empty()) {
        out_err_code = g_next_push_error_code;
        out_err_msg = "mock push failure";
        return false;
    }
    ++g_push_commit_calls;
    out_meta = DmSyncMeta{};
    out_meta.title_id = format_title_id(tid);
    out_meta.hash = expected_archive_hash.empty() ? g_next_pull_hash : expected_archive_hash;
    out_meta.files = 1;
    out_meta.bytes = 128;
    out_meta.saved = 1760000001;
    return true;
}

} // namespace nxsync

namespace {

struct WireFrame {
    uint16_t type = 0;
    uint16_t flags = 0;
    uint32_t seq = 0;
    std::string payload;
};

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

void write_all_client(int fd, const void *data, size_t len, nxsync::NetServer &srv) {
    const uint8_t *p = static_cast<const uint8_t *>(data);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n > 0) {
            sent += static_cast<size_t>(n);
        } else {
            assert(errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR);
            srv.drive_test_client_once(nxsync::g_fake_now_ns);
        }
    }
}

void send_frame_client(int fd, uint16_t type, uint16_t flags, uint32_t seq, const std::string &payload, nxsync::NetServer &srv) {
    uint8_t hdr[16];
    std::memcpy(hdr, nxsync::kFrameMagic, 4);
    put_le16(hdr + 4, type);
    put_le16(hdr + 6, flags);
    put_le32(hdr + 8, seq);
    put_le32(hdr + 12, static_cast<uint32_t>(payload.size()));
    write_all_client(fd, hdr, 16, srv);
    if (!payload.empty()) {
        write_all_client(fd, payload.data(), payload.size(), srv);
    }
}

bool try_read_frame_client(int fd, std::string &rx_buf, WireFrame &out) {
    uint8_t tmp[4096];
    for (;;) {
        ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
        if (n > 0) {
            rx_buf.append(reinterpret_cast<const char *>(tmp), static_cast<size_t>(n));
        } else {
            break;
        }
    }
    if (rx_buf.size() < 16) return false;
    assert(std::memcmp(rx_buf.data(), nxsync::kFrameMagic, 4) == 0);
    const uint8_t *raw = reinterpret_cast<const uint8_t *>(rx_buf.data());
    uint32_t plen = get_le32(raw + 12);
    if (rx_buf.size() < 16 + plen) return false;
    out.type = get_le16(raw + 4);
    out.flags = get_le16(raw + 6);
    out.seq = get_le32(raw + 8);
    out.payload = rx_buf.substr(16, plen);
    rx_buf.erase(0, 16 + plen);
    return true;
}

WireFrame pump_until_frame(int client_fd, std::string &rx_buf, nxsync::NetServer &srv) {
    WireFrame f;
    for (int i = 0; i < 200; ++i) {
        if (try_read_frame_client(client_fd, rx_buf, f)) return f;
        srv.drive_test_client_once(nxsync::g_fake_now_ns);
        if (try_read_frame_client(client_fd, rx_buf, f)) return f;
    }
    assert(false && "timed out waiting for NetServer response frame");
    return f;
}

void authenticate_client(int client_fd,
                         std::string &rx_buf,
                         nxsync::NetServer &srv,
                         const nxsync::RuntimeConfig &cfg) {
    uint8_t cnonce[32];
    for (int i = 0; i < 32; ++i) cnonce[i] = static_cast<uint8_t>(i + 1);
    std::string cnonce_hex = nxsync::bytes_to_lower_hex(cnonce, 32);
    send_frame_client(client_fd, nxsync::kMsgHello, 0, 1,
                      "{\"client_name\":\"TestMac\",\"client_nonce\":\"" + cnonce_hex + "\"}", srv);
    WireFrame ch = pump_until_frame(client_fd, rx_buf, srv);
    assert(ch.type == nxsync::kMsgChallenge);
    assert(ch.seq == 1);

    std::string snonce_hex;
    assert(nxsync::json_get_string(ch.payload, "server_nonce", snonce_hex));
    uint8_t snonce[32]{};
    assert(nxsync::hex_to_bytes(snonce_hex, snonce, 32));

    std::string mac_input = std::string(nxsync::kAuthPrefixC2S);
    mac_input.append(reinterpret_cast<const char *>(cnonce), 32);
    mac_input.append(reinterpret_cast<const char *>(snonce), 32);
    mac_input += cfg.device_id;
    uint8_t cmac[32]{};
    nxsync::hmac_sha256(cfg.link_key, 32,
                        reinterpret_cast<const uint8_t *>(mac_input.data()), mac_input.size(), cmac);
    send_frame_client(client_fd, nxsync::kMsgAuth, 0, 2,
                      "{\"client_mac\":\"" + nxsync::bytes_to_lower_hex(cmac, 32) + "\"}", srv);
    WireFrame ok = pump_until_frame(client_fd, rx_buf, srv);
    assert(ok.type == nxsync::kMsgAuthOk);
    assert(ok.seq == 2);
}

void run_pull_and_verify(int client_fd,
                         std::string &rx_buf,
                         nxsync::NetServer &srv,
                         uint32_t req_seq,
                         const std::string &expected_payload,
                         const std::string &expected_hash) {
    nxsync::g_next_pull_payload = expected_payload;
    nxsync::g_next_pull_hash = expected_hash;
    send_frame_client(client_fd, nxsync::kMsgPullSave, 0, req_seq,
                      "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true}", srv);

    WireFrame meta = pump_until_frame(client_fd, rx_buf, srv);
    assert(meta.type == nxsync::kMsgPullSaveMeta);
    assert(meta.seq == req_seq);

    std::string got_bytes;
    for (;;) {
        WireFrame chunk = pump_until_frame(client_fd, rx_buf, srv);
        assert(chunk.type == nxsync::kMsgDataChunk);
        assert(chunk.seq == req_seq);
        got_bytes += chunk.payload;
        if (chunk.flags & nxsync::kFlagEndOfStream) break;
    }
    assert(got_bytes == expected_payload);

    WireFrame done = pump_until_frame(client_fd, rx_buf, srv);
    assert(done.type == nxsync::kMsgPullSaveDone);
    // CR-23 core assertion: PULL_SAVE_DONE seq must equal request seq, never 0
    assert(done.seq == req_seq);
    assert(done.seq != 0);
    std::string done_hash;
    assert(nxsync::json_get_string(done.payload, "hash", done_hash));
    assert(done_hash == expected_hash);
    assert(srv.last_sync_action() == "pull");
    assert(srv.last_sync_result() == "ok");
}

} // namespace

int main() {
    char tpl[] = "/tmp/nxsync_net_test_XXXXXX";
    char *dir = mkdtemp(tpl);
    assert(dir != nullptr);
    nxsync::g_tmp_dir = dir;

    nxsync::RuntimeConfig cfg;
    cfg.device_id = "91711d68b265b52a";
    cfg.has_link_key = true;
    for (int i = 0; i < 32; ++i) cfg.link_key[i] = static_cast<uint8_t>(0x10 + i);

    int fds[2] = {-1, -1};
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
    // Shrink send/recv buffers to trigger real EAGAIN partial sends
    int small_buf = 4096;
    (void)setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &small_buf, sizeof(small_buf));
    (void)setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &small_buf, sizeof(small_buf));
    int fl = fcntl(fds[1], F_GETFL, 0);
    assert(fl >= 0 && fcntl(fds[1], F_SETFL, fl | O_NONBLOCK) == 0);

    nxsync::NetServer srv;
    srv.configure_for_host_test(cfg, "Switch Lite", "Switch Lite");
    srv.set_pause_refresh_callback(
        [](bool &io_paused, void *) {
            if (nxsync::g_external_pause_flag) io_paused = true;
        },
        nullptr);
    srv.attach_test_client_fd(fds[0], nxsync::g_fake_now_ns);

    std::string rx_buf;
    authenticate_client(fds[1], rx_buf, srv, cfg);

    // 1. CR-23: Single-chunk PULL (seq=3)
    run_pull_and_verify(fds[1], rx_buf, srv, 3, "single-chunk-archive-bytes", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

    // 2. CR-23 + CR-14: Multi-chunk PULL (52 KiB across 4 x 16 KiB chunks) + 16s slow pack (>15s idle)
    //    Verify beacons fire <=3.5s apart, PULL_SAVE_META is not dropped, and DONE seq == 4
    std::string multi_payload(52 * 1024 + 321, 'M');
    for (size_t i = 0; i < multi_payload.size(); i += 1024) {
        multi_payload[i] = static_cast<char>('A' + ((i / 1024) % 26));
    }
    srv.clear_test_beacon_timestamps();
    nxsync::g_pull_delay_ns = 16000000000ULL; // 16s > kSessionIdleTimeoutNs(15s)
    run_pull_and_verify(fds[1], rx_buf, srv, 4, multi_payload, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
    nxsync::g_pull_delay_ns = 0;
    assert(srv.has_active_client());
    {
        const auto &ts = srv.test_beacon_timestamps_ns();
        assert(ts.size() >= 5);
        for (size_t i = 1; i < ts.size(); ++i) {
            uint64_t gap = ts[i] - ts[i - 1];
            assert(gap <= 3500000000ULL); // CR-14: Max beacon gap during 16s slow pack <= 3.5s
        }
    }

    // 3. CR-23: Third PULL on same connection (seq=9) verifying last_sync_result="ok" is not recorded before DONE finishes
    //    Verify initial PULL on a new connection does not record ok while sending
    {
        int fds2[2] = {-1, -1};
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds2) == 0);
        int tiny = 2048;
        (void)setsockopt(fds2[0], SOL_SOCKET, SO_SNDBUF, &tiny, sizeof(tiny));
        (void)setsockopt(fds2[1], SOL_SOCKET, SO_RCVBUF, &tiny, sizeof(tiny));
        int fl2 = fcntl(fds2[1], F_GETFL, 0);
        assert(fl2 >= 0 && fcntl(fds2[1], F_SETFL, fl2 | O_NONBLOCK) == 0);

        nxsync::NetServer srv2;
        srv2.configure_for_host_test(cfg, "Switch Lite", "Switch Lite");
        srv2.attach_test_client_fd(fds2[0], nxsync::g_fake_now_ns);
        std::string rx2;
        authenticate_client(fds2[1], rx2, srv2, cfg);

        std::string big(48 * 1024, 'Z');
        nxsync::g_next_pull_payload = big;
        nxsync::g_next_pull_hash = "cccccccccccccccccccccccccccccccc";
        send_frame_client(fds2[1], nxsync::kMsgPullSave, 0, 7,
                          "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true}", srv2);
        // Advance one slice only: client has not drained chunks yet so DONE is unsent and last_sync_result must remain empty
        srv2.drive_test_client_once(nxsync::g_fake_now_ns);
        assert(srv2.last_sync_result().empty());

        WireFrame m = pump_until_frame(fds2[1], rx2, srv2);
        assert(m.type == nxsync::kMsgPullSaveMeta && m.seq == 7);
        std::string got;
        for (;;) {
            WireFrame c = pump_until_frame(fds2[1], rx2, srv2);
            assert(c.type == nxsync::kMsgDataChunk && c.seq == 7);
            got += c.payload;
            if (c.flags & nxsync::kFlagEndOfStream) break;
        }
        assert(got == big);
        WireFrame d = pump_until_frame(fds2[1], rx2, srv2);
        assert(d.type == nxsync::kMsgPullSaveDone && d.seq == 7);
        assert(srv2.last_sync_result() == "ok");
        close(fds2[1]);
    }

    // 4. CR-12: QUERY_SAVES with 100 title_ids rejects immediately with ERR_QUOTA_EXCEEDED
    {
        std::string q = "{\"title_ids\":[";
        for (int i = 0; i < 100; ++i) {
            if (i > 0) q += ",";
            char buf[32];
            std::snprintf(buf, sizeof(buf), "\"010000000000%04X\"", i);
            q += buf;
        }
        q += "]}";
        send_frame_client(fds[1], nxsync::kMsgQuerySaves, 0, 12, q, srv);
        WireFrame err = pump_until_frame(fds[1], rx_buf, srv);
        assert(err.type == nxsync::kMsgError);
        assert(err.seq == 12);
        std::string code;
        assert(nxsync::json_get_string(err.payload, "code", code));
        assert(code == "ERR_QUOTA_EXCEEDED");
    }

    // 5. CR-14: 16s PUSH_SAVE_COMMIT (>15s idle) must still deliver PUSH_SAVE_OK
    {
        nxsync::g_next_pull_hash = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
        std::string body(128, 'P');
        send_frame_client(fds[1], nxsync::kMsgPushSaveBegin, 0, 20,
                          "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true,\"expected_hash\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"archive_hash\":\"dddddddddddddddddddddddddddddddd\",\"archive_bytes\":128}",
                          srv);
        WireFrame ready = pump_until_frame(fds[1], rx_buf, srv);
        assert(ready.type == nxsync::kMsgPushSaveReady && ready.seq == 20);
        send_frame_client(fds[1], nxsync::kMsgDataChunk, nxsync::kFlagEndOfStream, 21, body, srv);
        srv.clear_test_beacon_timestamps();
        nxsync::g_push_delay_ns = 16000000000ULL;
        send_frame_client(fds[1], nxsync::kMsgPushSaveCommit, 0, 22,
                          "{\"archive_bytes\":128,\"archive_hash\":\"dddddddddddddddddddddddddddddddd\"}",
                          srv);
        // Run one slice to trigger 16s commit, then advance 100ms for next poll_once; must receive PUSH_SAVE_OK
        srv.drive_test_client_once(nxsync::g_fake_now_ns);
        nxsync::g_fake_now_ns += 100000000ULL;
        WireFrame ok = pump_until_frame(fds[1], rx_buf, srv);
        assert(ok.type == nxsync::kMsgPushSaveOk && ok.seq == 22);
        assert(nxsync::g_push_commit_calls == 1);
        nxsync::g_push_delay_ns = 0;
        // CR-14: Beacons keep firing <=3.5s apart during 16s commit
        const auto &push_ts = srv.test_beacon_timestamps_ns();
        assert(push_ts.size() >= 5);
        for (size_t i = 1; i < push_ts.size(); ++i) {
            assert(push_ts[i] - push_ts[i - 1] <= 3500000000ULL);
        }
    }

    // 6. CR-14: External overlay pause mid-commit is detected within ~100ms and aborts with ERR_PAUSED
    {
        std::string body(64, 'Q');
        send_frame_client(fds[1], nxsync::kMsgPushSaveBegin, 0, 30,
                          "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true,\"expected_hash\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"archive_hash\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\",\"archive_bytes\":64}",
                          srv);
        WireFrame ready = pump_until_frame(fds[1], rx_buf, srv);
        assert(ready.type == nxsync::kMsgPushSaveReady && ready.seq == 30);
        send_frame_client(fds[1], nxsync::kMsgDataChunk, nxsync::kFlagEndOfStream, 31, body, srv);
        srv.drive_test_client_once(nxsync::g_fake_now_ns);
        nxsync::g_push_delay_ns = 4000000000ULL;
        nxsync::g_trigger_pause_mid_disk = true;
        nxsync::g_external_pause_flag = false;
        send_frame_client(fds[1], nxsync::kMsgPushSaveCommit, 0, 32,
                          "{\"archive_bytes\":64,\"archive_hash\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\"}",
                          srv);
        WireFrame paused_err = pump_until_frame(fds[1], rx_buf, srv);
        assert(paused_err.type == nxsync::kMsgError && paused_err.seq == 32);
        std::string code;
        assert(nxsync::json_get_string(paused_err.payload, "code", code));
        assert(code == "ERR_PAUSED");
        assert(srv.is_paused());
        assert(nxsync::g_push_commit_calls == 1); // Commit count must not increase
        nxsync::g_push_delay_ns = 0;
        nxsync::g_trigger_pause_mid_disk = false;
        nxsync::g_external_pause_flag = false;
    }

    // 7. CR-14 (P2): Overlay pause toggled during QUERY_SAVES scan returns latest "paused":true
    {
        srv.set_paused(false);
        nxsync::g_external_pause_flag = true; // Simulate overlay setting pause during scan
        send_frame_client(fds[1], nxsync::kMsgQuerySaves, 0, 40,
                          "{\"title_ids\":[\"01008CF01BAAC000\"],\"include_device\":true}",
                          srv);
        WireFrame qresp = pump_until_frame(fds[1], rx_buf, srv);
        assert(qresp.type == nxsync::kMsgQuerySavesResp && qresp.seq == 40);
        bool resp_paused = false;
        assert(nxsync::json_get_bool(qresp.payload, "paused", resp_paused));
        assert(resp_paused == true);
        nxsync::g_external_pause_flag = false;
        srv.set_paused(false);
    }

    // 8. CR-14 (P2): Verify sync -> pause and pause -> sync decoupling:
    //    config reload after sync -> pause never undoes pause; pause -> sync resumes and reloads.
    {
        nxsync::OverlayRequestState st1{};
        nxsync::apply_overlay_request_state(nxsync::OverlayRequest::Sync, st1);
        assert(st1.pending_sync_reload == true);
        assert(st1.paused == false);
        nxsync::apply_overlay_request_state(nxsync::OverlayRequest::Pause, st1);
        assert(st1.pending_sync_reload == true);
        assert(st1.paused == true);
        assert(st1.pending_resume_beacon == false);

        nxsync::OverlayRequestState st2{};
        nxsync::apply_overlay_request_state(nxsync::OverlayRequest::Pause, st2);
        assert(st2.paused == true);
        nxsync::apply_overlay_request_state(nxsync::OverlayRequest::Sync, st2);
        assert(st2.pending_sync_reload == true);
        assert(st2.paused == false);
        assert(st2.pending_resume_beacon == true);
    }

    // 9. WarpPoint v2 encrypted pairing security boundary tests (Monocypher 4.0.3 X25519 + HKDF-SHA256 + ChaCha20-Poly1305 IETF):
    //    - No plaintext fallback: missing/zero client_pubkey_hex returns ERR_PROTOCOL
    //    - Response omits pin_code and plaintext link_key_hex
    //    - sanitize_label strips quotes and backslashes (B-2)
    //    - Pending / Approved / Rejected unexpired stages protect current request_id returning busy (H-5)
    //    - AEAD delivery verifies client-derived SAS matches exactly (H-4 + M-5)
    {
        auto send_pair_once = [&](nxsync::NetServer &pair_srv, uint16_t type, uint32_t seq, const std::string &body) -> WireFrame {
            int pfds[2] = {-1, -1};
            assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pfds) == 0);
            int fl = fcntl(pfds[1], F_GETFL, 0);
            assert(fl >= 0 && fcntl(pfds[1], F_SETFL, fl | O_NONBLOCK) == 0);
            pair_srv.attach_test_client_fd(pfds[0], nxsync::g_fake_now_ns);
            std::string prx;
            send_frame_client(pfds[1], type, 0, seq, body, pair_srv);
            WireFrame resp = pump_until_frame(pfds[1], prx, pair_srv);
            close(pfds[1]);
            return resp;
        };

        auto make_client_kp = [](uint8_t seed, uint8_t sk[32], uint8_t pk[32]) {
            for (int i = 0; i < 32; ++i) sk[i] = static_cast<uint8_t>(seed + i * 3);
            crypto_x25519_public_key(pk, sk);
        };

        auto compute_th_and_keys = [](const std::string &req_id, const std::string &dev_id,
                                      const uint8_t cpk[32], const uint8_t spk[32],
                                      const uint8_t csk[32],
                                      const std::string &cname, const std::string &cplat,
                                      uint8_t out_th[32], uint8_t out_enc[32], std::string &out_pin) {
            uint8_t shared[32] = {};
            crypto_x25519(shared, csk, spk);
            static constexpr char kDom[] = "NXSYNC1-PAIR-V2";
            const uint8_t sep = 0;
            nxsync::Sha256Context ctx;
            nxsync::sha256_init(ctx);
            nxsync::sha256_update(ctx, kDom, sizeof(kDom) - 1);
            nxsync::sha256_update(ctx, &sep, 1);
            nxsync::sha256_update(ctx, req_id.data(), req_id.size());
            nxsync::sha256_update(ctx, &sep, 1);
            nxsync::sha256_update(ctx, dev_id.data(), dev_id.size());
            nxsync::sha256_update(ctx, &sep, 1);
            nxsync::sha256_update(ctx, cpk, 32);
            nxsync::sha256_update(ctx, spk, 32);
            nxsync::sha256_update(ctx, cname.data(), cname.size());
            nxsync::sha256_update(ctx, &sep, 1);
            nxsync::sha256_update(ctx, cplat.data(), cplat.size());
            nxsync::sha256_final(ctx, out_th);

            static constexpr char kEncInfo[] = "NXSYNC1-PAIR-ENC-V2";
            static constexpr char kSasInfo[] = "NXSYNC1-PAIR-SAS-V2";
            assert(nxsync::hkdf_sha256_one_block(out_th, 32, shared, 32,
                                                 reinterpret_cast<const uint8_t *>(kEncInfo), sizeof(kEncInfo) - 1, out_enc, 32));
            uint8_t sas[4] = {};
            assert(nxsync::hkdf_sha256_one_block(out_th, 32, shared, 32,
                                                 reinterpret_cast<const uint8_t *>(kSasInfo), sizeof(kSasInfo) - 1, sas, 4));
            uint32_t v = (uint32_t(sas[0]) << 24) | (uint32_t(sas[1]) << 16) | (uint32_t(sas[2]) << 8) | uint32_t(sas[3]);
            char buf[8];
            std::snprintf(buf, sizeof(buf), "%06u", unsigned(v % 1000000U));
            out_pin = buf;
        };

        nxsync::RuntimeConfig fresh_cfg;
        fresh_cfg.device_id = "0123456789abcdef";
        fresh_cfg.has_link_key = false;
        nxsync::NetServer pair_srv;
        pair_srv.configure_for_host_test(fresh_cfg, "TestOLED", "Switch OLED");
        nxsync::g_write_link_key_calls = 0;

        const std::string req_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaa1111";
        const std::string req_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbb2222";
        uint8_t csk_a[32], cpk_a[32], csk_b[32], cpk_b[32];
        make_client_kp(7, csk_a, cpk_a);
        make_client_kp(29, csk_b, cpk_b);

        // Missing client_pubkey_hex must be rejected (no plaintext fallback)
        WireFrame r_nopk = send_pair_once(pair_srv, nxsync::kMsgPairRequest, 1,
                                          "{\"client_name\":\"Mac\",\"client_platform\":\"macOS\",\"request_id\":\"" + req_a + "\"}");
        assert(r_nopk.type == nxsync::kMsgError);

        // Start v2 pairing request with quote-injecting client_name to verify B-2 sanitization
        WireFrame r1 = send_pair_once(
            pair_srv, nxsync::kMsgPairRequest, 2,
            "{\"client_name\":\"Klaus\\\"pin_code\\\":1\",\"client_platform\":\"macOS\",\"request_id\":\"" + req_a +
                "\",\"client_pubkey_hex\":\"" + nxsync::bytes_to_lower_hex(cpk_a, 32) + "\"}");
        assert(r1.type == nxsync::kMsgPairRequestResp);
        std::string st, spk_hex;
        assert(nxsync::json_get_string(r1.payload, "status", st) && st == "pending");
        assert(nxsync::json_get_string(r1.payload, "server_pubkey_hex", spk_hex) && spk_hex.size() == 64);
        assert(r1.payload.find("pin_code") == std::string::npos);
        assert(r1.payload.find("link_key_hex") == std::string::npos);
        assert(pair_srv.has_pending_pairing());

        uint8_t spk_a[32], th_a[32], enc_a[32];
        assert(nxsync::hex_to_bytes(spk_hex, spk_a, 32));
        std::string client_pin_a;
        compute_th_and_keys(req_a, fresh_cfg.device_id, cpk_a, spk_a, csk_a, "Klauspin_code:1", "macOS", th_a, enc_a, client_pin_a);
        assert(client_pin_a == nxsync::g_last_pair_pin);

        // Different request_id in Pending stage returns busy
        WireFrame r_busy = send_pair_once(
            pair_srv, nxsync::kMsgPairRequest, 3,
            "{\"client_name\":\"Other\",\"client_platform\":\"iOS\",\"request_id\":\"" + req_b +
                "\",\"client_pubkey_hex\":\"" + nxsync::bytes_to_lower_hex(cpk_b, 32) + "\"}");
        assert(r_busy.type == nxsync::kMsgPairRequestResp);
        assert(nxsync::json_get_string(r_busy.payload, "status", st) && st == "busy");

        // PAIR_STATUS omits ciphertext and key while unconfirmed
        WireFrame r_pend = send_pair_once(pair_srv, nxsync::kMsgPairStatus, 4, "{\"request_id\":\"" + req_a + "\"}");
        assert(nxsync::json_get_string(r_pend.payload, "status", st) && st == "pending");
        assert(r_pend.payload.find("ciphertext_hex") == std::string::npos);
        assert(r_pend.payload.find("link_key_hex") == std::string::npos);

        // Wrong request_id cannot approve; right request_id approves, generates key, and AEAD-encrypts
        assert(!pair_srv.approve_pairing(req_b, nxsync::g_fake_now_ns));
        assert(pair_srv.approve_pairing(req_a, nxsync::g_fake_now_ns));
        assert(nxsync::g_write_link_key_calls == 1);
        assert(!pair_srv.has_pending_pairing());

        // H-5: New request during Approved grace window returns busy without overwriting the original client
        WireFrame r_busy_after_app = send_pair_once(
            pair_srv, nxsync::kMsgPairRequest, 5,
            "{\"client_name\":\"Intruder\",\"client_platform\":\"iOS\",\"request_id\":\"" + req_b +
                "\",\"client_pubkey_hex\":\"" + nxsync::bytes_to_lower_hex(cpk_b, 32) + "\"}");
        assert(nxsync::json_get_string(r_busy_after_app.payload, "status", st) && st == "busy");

        // Claim AEAD ciphertext with matching request_id and decrypt with client-derived K_enc
        WireFrame r_ok = send_pair_once(pair_srv, nxsync::kMsgPairStatus, 6, "{\"request_id\":\"" + req_a + "\"}");
        assert(r_ok.type == nxsync::kMsgPairStatusResp);
        std::string nonce_hex, ct_hex;
        assert(nxsync::json_get_string(r_ok.payload, "status", st) && st == "approved");
        assert(r_ok.payload.find("link_key_hex") == std::string::npos);
        assert(nxsync::json_get_string(r_ok.payload, "nonce_hex", nonce_hex) && nonce_hex.size() == 24);
        assert(nxsync::json_get_string(r_ok.payload, "ciphertext_hex", ct_hex) && ct_hex.size() > 32);

        uint8_t nonce[12];
        assert(nxsync::hex_to_bytes(nonce_hex, nonce, 12));
        std::vector<uint8_t> ct_all(ct_hex.size() / 2);
        assert(nxsync::hex_to_bytes(ct_hex, ct_all.data(), ct_all.size()));
        size_t pt_len = ct_all.size() - 16;
        std::string pt(pt_len, '\0');
        crypto_aead_ctx dctx{};
        crypto_aead_init_ietf(&dctx, enc_a, nonce);
        int dec_rc = crypto_aead_read(&dctx, reinterpret_cast<uint8_t *>(pt.data()),
                                      ct_all.data() + pt_len, th_a, 32, ct_all.data(), pt_len);
        assert(dec_rc == 0);
        std::string dec_key, dec_id, dec_model;
        assert(nxsync::json_get_string(pt, "device_id", dec_id) && dec_id == fresh_cfg.device_id);
        assert(nxsync::json_get_string(pt, "model", dec_model) && dec_model == "Switch OLED");
        assert(nxsync::json_get_string(pt, "link_key_hex", dec_key) && dec_key.size() == 64);

        // Second claim returns expired (one-time delivery)
        WireFrame r_replay = send_pair_once(pair_srv, nxsync::kMsgPairStatus, 7, "{\"request_id\":\"" + req_a + "\"}");
        assert(nxsync::json_get_string(r_replay.payload, "status", st) && st == "expired");

        // Rejected grace window protection (H-5)
        WireFrame r2 = send_pair_once(
            pair_srv, nxsync::kMsgPairRequest, 8,
            "{\"client_name\":\"iPhone\",\"client_platform\":\"iOS\",\"request_id\":\"" + req_b +
                "\",\"client_pubkey_hex\":\"" + nxsync::bytes_to_lower_hex(cpk_b, 32) + "\"}");
        assert(nxsync::json_get_string(r2.payload, "status", st) && st == "pending");
        assert(pair_srv.reject_pairing(req_b, nxsync::g_fake_now_ns));
        WireFrame r_busy_rej = send_pair_once(
            pair_srv, nxsync::kMsgPairRequest, 9,
            "{\"client_name\":\"Other\",\"client_platform\":\"macOS\",\"request_id\":\"" + req_a +
                "\",\"client_pubkey_hex\":\"" + nxsync::bytes_to_lower_hex(cpk_a, 32) + "\"}");
        assert(nxsync::json_get_string(r_busy_rej.payload, "status", st) && st == "busy");
        WireFrame r_rej = send_pair_once(pair_srv, nxsync::kMsgPairStatus, 10, "{\"request_id\":\"" + req_b + "\"}");
        assert(nxsync::json_get_string(r_rej.payload, "status", st) && st == "rejected");

        // Cancel flow
        WireFrame r3 = send_pair_once(
            pair_srv, nxsync::kMsgPairRequest, 11,
            "{\"client_name\":\"iPad\",\"client_platform\":\"iOS\",\"request_id\":\"" + req_a +
                "\",\"client_pubkey_hex\":\"" + nxsync::bytes_to_lower_hex(cpk_a, 32) + "\"}");
        assert(nxsync::json_get_string(r3.payload, "status", st) && st == "pending");
        WireFrame r_can = send_pair_once(pair_srv, nxsync::kMsgPairCancel, 12, "{\"request_id\":\"" + req_a + "\"}");
        assert(r_can.type == nxsync::kMsgPairCancelResp);
        assert(!pair_srv.has_pending_pairing());
    }

    // B19: Distinguish pre-push backup pull (purpose="backup") from final sync result without flashing push-success or masking failures.
    {
        int bfds[2] = {-1, -1};
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, bfds) == 0);
        int bfl = fcntl(bfds[1], F_GETFL, 0);
        assert(bfl >= 0 && fcntl(bfds[1], F_SETFL, bfl | O_NONBLOCK) == 0);

        nxsync::NetServer b19_srv;
        b19_srv.configure_for_host_test(cfg, "Switch Lite", "Switch Lite");
        b19_srv.attach_test_client_fd(bfds[0], nxsync::g_fake_now_ns);
        std::string brx;
        authenticate_client(bfds[1], brx, b19_srv, cfg);

        // 1) Force a push failure and confirm last_sync_result="ERR_IO"
        const std::string bad_payload = "bad-save";
        nxsync::g_next_push_error_code = "ERR_IO";
        send_frame_client(bfds[1], nxsync::kMsgPushSaveBegin, 0, 20,
                          "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true,\"expected_hash\":\"" +
                              nxsync::g_next_pull_hash + "\",\"archive_hash\":\"" + nxsync::g_next_pull_hash +
                              "\",\"archive_bytes\":" + std::to_string(bad_payload.size()) + "}",
                          b19_srv);
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgPushSaveReady);
        send_frame_client(bfds[1], nxsync::kMsgDataChunk, nxsync::kFlagEndOfStream, 20, bad_payload, b19_srv);
        send_frame_client(bfds[1], nxsync::kMsgPushSaveCommit, 0, 20,
                          "{\"archive_hash\":\"" + nxsync::g_next_pull_hash +
                              "\",\"archive_bytes\":" + std::to_string(bad_payload.size()) + "}",
                          b19_srv);
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgError);
        assert(b19_srv.last_sync_action() == "push");
        assert(b19_srv.last_sync_result() == "ERR_IO");
        assert(b19_srv.sync_phase().empty());

        // 2) purpose="backup" PULL_SAVE sets sync_phase="backup" without overwriting the prior push ERR_IO
        nxsync::g_next_pull_error_code.clear();
        nxsync::g_next_pull_payload = "backup-bytes";
        send_frame_client(bfds[1], nxsync::kMsgPullSave, 0, 21,
                          "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true,\"purpose\":\"backup\"}",
                          b19_srv);
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgPullSaveMeta);
        assert(b19_srv.sync_phase() == "backup");
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgDataChunk);
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgPullSaveDone);
        assert(b19_srv.sync_phase() == "backup");
        assert(b19_srv.last_sync_action() == "push");
        assert(b19_srv.last_sync_result() == "ERR_IO");

        // 3) Subsequent PUSH_SAVE_COMMIT succeeds: clears sync_phase and records push ok
        nxsync::g_next_push_error_code.clear();
        const std::string ok_payload = "good-save";
        send_frame_client(bfds[1], nxsync::kMsgPushSaveBegin, 0, 22,
                          "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true,\"expected_hash\":\"" +
                              nxsync::g_next_pull_hash + "\",\"archive_hash\":\"" + nxsync::g_next_pull_hash +
                              "\",\"archive_bytes\":" + std::to_string(ok_payload.size()) + "}",
                          b19_srv);
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgPushSaveReady);
        send_frame_client(bfds[1], nxsync::kMsgDataChunk, nxsync::kFlagEndOfStream, 22, ok_payload, b19_srv);
        send_frame_client(bfds[1], nxsync::kMsgPushSaveCommit, 0, 22,
                          "{\"archive_hash\":\"" + nxsync::g_next_pull_hash +
                              "\",\"archive_bytes\":" + std::to_string(ok_payload.size()) + "}",
                          b19_srv);
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgPushSaveOk);
        assert(b19_srv.sync_phase().empty());
        assert(b19_srv.last_sync_action() == "push");
        assert(b19_srv.last_sync_result() == "ok");

        // 4) backup PULL failure clears sync_phase and records last_sync_action="backup" with error code
        nxsync::g_next_pull_error_code = "ERR_NOT_FOUND";
        send_frame_client(bfds[1], nxsync::kMsgPullSave, 0, 23,
                          "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true,\"purpose\":\"backup\"}",
                          b19_srv);
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgError);
        assert(b19_srv.sync_phase().empty());
        assert(b19_srv.last_sync_action() == "backup");
        assert(b19_srv.last_sync_result() == "ERR_NOT_FOUND");
        nxsync::g_next_pull_error_code.clear();

        // 5) Non-backup PULL failure records last_sync_action="pull" with error code
        nxsync::g_next_pull_error_code = "ERR_IO";
        send_frame_client(bfds[1], nxsync::kMsgPullSave, 0, 24,
                          "{\"title_id\":\"01008CF01BAAC000\",\"include_device\":true}",
                          b19_srv);
        assert(pump_until_frame(bfds[1], brx, b19_srv).type == nxsync::kMsgError);
        assert(b19_srv.last_sync_action() == "pull");
        assert(b19_srv.last_sync_result() == "ERR_IO");
        nxsync::g_next_pull_error_code.clear();
        close(bfds[1]);
    }

    close(fds[1]);
    assert(std::system(("rm -rf " + nxsync::g_tmp_dir).c_str()) == 0);
    std::printf("host_net_server_test: ALL PASSED\n");
    return 0;
}
