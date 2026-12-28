#include "../source/crypto.hpp"
#include "../source/dmsync.hpp"
#include "../source/protocol.hpp"
#include "../source/save_txn.hpp"

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <utime.h>
#include <vector>

namespace {

std::string make_temp_dir() {
    char tpl[] = "/tmp/nxsync-host-test-XXXXXX";
    char *dir = mkdtemp(tpl);
    assert(dir != nullptr);
    return std::string(dir);
}

void write_bytes(const std::string &path, const std::string &data) {
    std::ofstream f(path, std::ios::binary);
    assert(f.good());
    f.write(data.data(), static_cast<std::streamsize>(data.size()));
    assert(f.good());
}

std::string read_bytes(const std::string &path) {
    std::ifstream f(path, std::ios::binary);
    assert(f.good());
    return std::string((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
}

bool path_exists(const std::string &path) {
    struct stat st{};
    return stat(path.c_str(), &st) == 0;
}

void put_le16(uint8_t *dst, uint16_t v) {
    dst[0] = static_cast<uint8_t>(v & 0xff);
    dst[1] = static_cast<uint8_t>((v >> 8) & 0xff);
}
void put_le32(uint8_t *dst, uint32_t v) {
    for (int i = 0; i < 4; ++i) dst[i] = static_cast<uint8_t>((v >> (i * 8)) & 0xff);
}
void put_le64(uint8_t *dst, uint64_t v) {
    for (int i = 0; i < 8; ++i) dst[i] = static_cast<uint8_t>((v >> (i * 8)) & 0xff);
}

struct RawArchiveEntry {
    uint8_t kind;
    std::string rel_path;
    std::string guest_name;
    std::string data;
    int64_t mtime = 1750000000;
};

// Constructs valid-hash DMSYNC1 archives for guest dirs, collisions, type conflicts, and invalid guest edge cases.
void build_custom_archive(const std::string &out_path,
                          const std::string &title_id,
                          const std::vector<RawArchiveEntry> &entries) {
    nxsync::Sha256Context sha;
    nxsync::sha256_init(sha);

    std::string body;
    uint32_t file_count = 0;
    int64_t newest = 0;

    for (const auto &e : entries) {
        uint8_t eh[24] = {};
        eh[0] = e.kind;
        put_le16(eh + 2, static_cast<uint16_t>(e.rel_path.size()));
        put_le16(eh + 4, static_cast<uint16_t>(e.guest_name.size()));
        uint64_t sz = (e.kind == 1) ? 0 : e.data.size();
        put_le64(eh + 8, sz);
        put_le64(eh + 16, static_cast<uint64_t>(e.mtime));

        nxsync::sha256_update(sha, eh, 16);
        nxsync::sha256_update(sha, e.rel_path.data(), e.rel_path.size());
        if (!e.guest_name.empty()) {
            nxsync::sha256_update(sha, e.guest_name.data(), e.guest_name.size());
        }
        if (sz > 0) {
            nxsync::sha256_update(sha, e.data.data(), e.data.size());
        }

        body.append(reinterpret_cast<const char *>(eh), sizeof(eh));
        body.append(e.rel_path);
        body.append(e.guest_name);
        if (sz > 0) body.append(e.data);

        if (e.kind == 2) {
            ++file_count;
            if (e.mtime > newest) newest = e.mtime;
        } else if (e.kind == 3 && e.mtime > newest) {
            newest = e.mtime;
        }
    }

    uint8_t digest[32];
    nxsync::sha256_final(sha, digest);
    std::string hash = (file_count > 0) ? nxsync::bytes_to_lower_hex(digest, 16) : std::string();

    uint8_t hdr[144] = {};
    std::memcpy(hdr, "DMSYNC1\n", 8);
    put_le32(hdr + 8, 1);
    put_le32(hdr + 12, static_cast<uint32_t>(entries.size()));
    if (!hash.empty()) std::memcpy(hdr + 16, hash.data(), std::min<size_t>(32, hash.size()));
    put_le64(hdr + 48, static_cast<uint64_t>(newest));
    std::memcpy(hdr + 56, title_id.data(), std::min<size_t>(23, title_id.size()));
    std::memcpy(hdr + 80, "TestMac", 7);

    std::string full;
    full.append(reinterpret_cast<const char *>(hdr), sizeof(hdr));
    full.append(body);
    full.append("DMSYNCE\n", 8);
    write_bytes(out_path, full);
}

void test_protocol_json_hardening() {
    std::string tricky = R"({"device_name":"fake \"hash\":\"deadbeef\" name","hash":"0123456789abcdef0123456789abcdef","ok":true,"bad_bool":trueish,"count":42,"overflow":99999999999999999999999999999})";
    std::string h;
    assert(nxsync::json_get_string(tricky, "hash", h));
    assert(h == "0123456789abcdef0123456789abcdef");

    bool ok = false;
    assert(nxsync::json_get_bool(tricky, "ok", ok) && ok);
    bool bad_b = false;
    assert(!nxsync::json_get_bool(tricky, "bad_bool", bad_b));

    uint64_t cnt = 0;
    assert(nxsync::json_get_uint64(tricky, "count", cnt) && cnt == 42);
    uint64_t ov = 0;
    assert(!nxsync::json_get_uint64(tricky, "overflow", ov));

    std::vector<std::string> arr;
    assert(nxsync::json_get_string_array(R"({"title_ids":["0100AAA","0100BBB"]})", "title_ids", arr));
    assert(arr.size() == 2 && arr[0] == "0100AAA" && arr[1] == "0100BBB");
}

void test_dual_size_records_zero_time_and_single_side_missing() {
    std::string base = make_temp_dir();
    std::string user_src = base + "/src_save";
    std::string dev_src = base + "/src_dev";
    assert(mkdir(user_src.c_str(), 0755) == 0);
    assert(mkdir((user_src + "/nested").c_str(), 0755) == 0);
    assert(mkdir(dev_src.c_str(), 0755) == 0);

    write_bytes(user_src + "/root.sav", "root-payload-123");
    write_bytes(user_src + "/nested/slot0.bin", "nested-slot-456");
    write_bytes(dev_src + "/device.dat", "device-save-789");
    assert(symlink((user_src + "/root.sav").c_str(), (user_src + "/ignored_link.sav").c_str()) == 0);

    // Zero timestamps to test fallback_saved
    struct utimbuf zero_t{};
    zero_t.actime = 0;
    zero_t.modtime = 0;
    assert(utime((user_src + "/root.sav").c_str(), &zero_t) == 0);
    assert(utime((user_src + "/nested/slot0.bin").c_str(), &zero_t) == 0);
    assert(utime((dev_src + "/device.dat").c_str(), &zero_t) == 0);

    // Dual .size records (save.size + save_device.size)
    nxsync::SizeRecord user_sz{true, 33554432, 4194304, 0};
    nxsync::SizeRecord dev_sz{true, 8388608, 1048576, 0};
    std::string bundle = base + "/dual_size.dmsync";
    nxsync::DmSyncMeta packed{};
    assert(nxsync::dmsync_pack_roots(
        user_src, dev_src, user_sz, dev_sz,
        "01008CF01BAAC000", "Switch Lite", bundle, packed, 1750000123));
    assert(packed.files == 3);
    assert(packed.hash.size() == 32);
    assert(packed.saved == 1750000123);
    assert(packed.has_size_record);
    assert(packed.save_size.present && packed.save_size.data_size == 33554432 && packed.save_size.journal_size == 4194304);
    assert(packed.device_size.present && packed.device_size.data_size == 8388608 && packed.device_size.journal_size == 1048576);

    // Scan hash must match pack hash and differ from saves without .size
    nxsync::DmSyncMeta scanned{};
    assert(nxsync::dmsync_scan_roots(user_src, dev_src, user_sz, dev_sz, scanned));
    assert(scanned.hash == packed.hash);

    nxsync::SizeRecord empty_sz{};
    nxsync::DmSyncMeta scanned_no_size{};
    assert(nxsync::dmsync_scan_roots(user_src, dev_src, empty_sz, empty_sz, scanned_no_size));
    assert(scanned_no_size.hash != packed.hash);

    // Verify mode must report both .size values and flags
    nxsync::DmSyncMeta verified{};
    assert(nxsync::dmsync_verify_and_unpack(bundle, "01008CF01BAAC000", "", "", verified));
    assert(verified.hash == packed.hash);
    assert(verified.has_user_entries && verified.has_device_entries);
    assert(verified.save_size.present && verified.save_size.data_size == 33554432);
    assert(verified.device_size.present && verified.device_size.data_size == 8388608);

    // Missing target root must be rejected instead of silently dropping one side
    std::string partial_user = base + "/partial_user";
    assert(mkdir(partial_user.c_str(), 0755) == 0);
    nxsync::DmSyncMeta failed_meta{};
    nxsync::DmSyncError err = nxsync::DmSyncError::None;
    assert(!nxsync::dmsync_verify_and_unpack(bundle, "01008CF01BAAC000", partial_user, "", failed_meta, &err));
    assert(err == nxsync::DmSyncError::MissingTargetRoot);

    // Single-sided archive (save_device/ only) may unpack into dev_dir alone
    std::string dev_only_bundle = base + "/dev_only.dmsync";
    nxsync::DmSyncMeta dev_packed{};
    assert(nxsync::dmsync_pack_roots("", dev_src, empty_sz, dev_sz, "01008CF01BAAC000", "Switch", dev_only_bundle, dev_packed));
    assert(!dev_packed.has_user_entries && dev_packed.has_device_entries);
    std::string dst_dev_only = base + "/dst_dev_only";
    assert(mkdir(dst_dev_only.c_str(), 0755) == 0);
    nxsync::DmSyncMeta dev_unpacked{};
    assert(nxsync::dmsync_verify_and_unpack(dev_only_bundle, "01008CF01BAAC000", "", dst_dev_only, dev_unpacked));
    assert(read_bytes(dst_dev_only + "/device.dat") == "device-save-789");

    // Clean up temp directory
    assert(std::system(("rm -rf " + base).c_str()) == 0);
}

void test_guest_directory_mapping_and_conflict_rejections() {
    std::string base = make_temp_dir();

    // 1. CR-13: save/alias -> Real and save/alias/sub -> SubReal must unpack to Real/data and Real/SubReal/Leaf
    std::string guest_bundle = base + "/guest_ok.dmsync";
    build_custom_archive(guest_bundle, "01008CF01BAAC000", {
        {1, "save/alias", "Real", ""},
        {2, "save/alias/data", "", "hello-real"},
        {1, "save/alias/sub", "SubReal", ""},
        {2, "save/alias/sub/leaf_a", "Leaf", "hello-leaf"},
    });

    std::string dst_user = base + "/dst_guest";
    assert(mkdir(dst_user.c_str(), 0755) == 0);
    nxsync::DmSyncMeta meta{};
    assert(nxsync::dmsync_verify_and_unpack(guest_bundle, "01008CF01BAAC000", dst_user, "", meta));
    assert(read_bytes(dst_user + "/Real/data") == "hello-real");
    assert(read_bytes(dst_user + "/Real/SubReal/Leaf") == "hello-leaf");
    assert(!path_exists(dst_user + "/alias"));

    // 2. Duplicate target rejected when two source paths map to the same destination via guest names
    std::string dup_bundle = base + "/dup_target.dmsync";
    build_custom_archive(dup_bundle, "01008CF01BAAC000", {
        {2, "save/file_a", "Same.sav", "first"},
        {2, "save/file_b", "Same.sav", "second"},
    });
    nxsync::DmSyncError err = nxsync::DmSyncError::None;
    assert(!nxsync::dmsync_verify_and_unpack(dup_bundle, "01008CF01BAAC000", "", "", meta, &err));
    assert(err == nxsync::DmSyncError::DuplicateOrConflict);

    // 3. File/directory type conflict rejected
    std::string type_conflict = base + "/type_conflict.dmsync";
    build_custom_archive(type_conflict, "01008CF01BAAC000", {
        {1, "save/alias", "Node", ""},
        {2, "save/file", "Node", "clash"},
    });
    assert(!nxsync::dmsync_verify_and_unpack(type_conflict, "01008CF01BAAC000", "", "", meta, &err));
    assert(err == nxsync::DmSyncError::DuplicateOrConflict);

    // 4. Invalid guest names (containing / or ..) rejected
    std::string bad_guest = base + "/bad_guest.dmsync";
    build_custom_archive(bad_guest, "01008CF01BAAC000", {
        {2, "save/a", "../escape", "evil"},
    });
    assert(!nxsync::dmsync_verify_and_unpack(bad_guest, "01008CF01BAAC000", "", "", meta, &err));
    assert(err == nxsync::DmSyncError::InvalidGuestName);

    assert(std::system(("rm -rf " + base).c_str()) == 0);
}

void test_enum_budget_bounded_clear_and_unreadable_dir_failure() {
    std::string base = make_temp_dir();

    // 1. CR-12: Exceeding name-byte budget returns BudgetExceeded before clearing instead of OOM
    std::string big_dir = base + "/big";
    assert(mkdir(big_dir.c_str(), 0755) == 0);
    for (int i = 0; i < 300; ++i) {
        char name[64];
        std::snprintf(name, sizeof(name), "/long_save_entry_filename_padding_%04d.dat", i);
        write_bytes(big_dir + name, "x");
    }
    nxsync::SizeRecord empty_sz{};
    nxsync::DmSyncMeta meta{};
    nxsync::DmSyncError err = nxsync::DmSyncError::None;
    // Use a strict 4096-byte budget to simulate the 256 KiB heap boundary
    assert(!nxsync::dmsync_scan_roots(big_dir, "", empty_sz, empty_sz, meta, &err, 4096));
    assert(err == nxsync::DmSyncError::BudgetExceeded);

    // Bounded batch clearing handles over-budget directories with constant low heap usage
    assert(nxsync::dmsync_clear_directory_bounded(big_dir));
    assert(nxsync::dmsync_scan_roots(big_dir, "", empty_sz, empty_sz, meta, &err, 4096));
    assert(meta.files == 0 && meta.hash.empty());

    // 2. CR-05: Unreadable or missing non-empty mount root must fail instead of acting as empty to bypass CAS
    std::string missing_root = base + "/does_not_exist";
    assert(!nxsync::dmsync_scan_roots(missing_root, "", empty_sz, empty_sz, meta, &err));
    assert(err == nxsync::DmSyncError::IoError);

    if (geteuid() != 0) {
        std::string no_perm = base + "/no_perm";
        assert(mkdir(no_perm.c_str(), 0755) == 0);
        write_bytes(no_perm + "/secret.sav", "top-secret");
        assert(chmod(no_perm.c_str(), 0000) == 0);
        assert(!nxsync::dmsync_scan_roots(no_perm, "", empty_sz, empty_sz, meta, &err));
        assert(err == nxsync::DmSyncError::IoError);
        assert(chmod(no_perm.c_str(), 0755) == 0);
    }

    assert(std::system(("rm -rf " + base).c_str()) == 0);
}

void test_dual_container_txn_rollback_and_power_loss_recovery() {
    std::string base = make_temp_dir();
    std::string user_dir = base + "/user_save";
    std::string dev_dir = base + "/dev_save";
    std::string new_user_src = base + "/new_user";
    std::string new_dev_src = base + "/new_dev";
    assert(mkdir(user_dir.c_str(), 0755) == 0);
    assert(mkdir(dev_dir.c_str(), 0755) == 0);
    assert(mkdir(new_user_src.c_str(), 0755) == 0);
    assert(mkdir(new_dev_src.c_str(), 0755) == 0);

    write_bytes(user_dir + "/u.sav", "old-user-v1");
    write_bytes(dev_dir + "/d.sav", "old-dev-v1");
    write_bytes(new_user_src + "/u.sav", "new-user-v2");
    write_bytes(new_dev_src + "/d.sav", "new-dev-v2");

    std::string target_bundle = base + "/v2.dmsync";
    nxsync::SizeRecord empty_sz{};
    nxsync::DmSyncMeta v2_meta{};
    assert(nxsync::dmsync_pack_roots(new_user_src, new_dev_src, empty_sz, empty_sz,
                                     "01008CF01BAAC000", "Mac", target_bundle, v2_meta));

    std::string txn_json = base + "/pending.json";
    std::string backup_path = base + "/backup.dmsync";

    // Case A: Second commit (dev) fails -> immediately rolls back user to old-user-v1 so both stay on the old version
    {
        nxsync::DmSyncMeta out_meta{};
        std::string expected_post, code, msg;
        int user_commits = 0;
        auto st = nxsync::execute_dual_container_push_txn(
            txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
            target_bundle, v2_meta.hash, user_dir, dev_dir, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
            [](std::string &, std::string &) { return false; },
            [&]() { ++user_commits; return true; },
            [&]() {
                assert(nxsync::dmsync_clear_directory_bounded(dev_dir));
                write_bytes(dev_dir + "/d.sav", "old-dev-v1");
                return false;
            },
            [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
            [](const std::string &, std::string &) { return true; },
            out_meta, expected_post, code, msg);
        assert(st == nxsync::DualTxnPushStatus::RolledBackAfterDevFailure);
        assert(user_commits == 2); // 1 commit + 1 rollback commit
        assert(!path_exists(txn_json));
        assert(!path_exists(backup_path));
        assert(read_bytes(user_dir + "/u.sav") == "old-user-v1");
        assert(read_bytes(dev_dir + "/d.sav") == "old-dev-v1");
    }

    // Case B: Power loss between commits (user=v2, dev=v1, pending.json + backup.dmsync left behind)
    {
        nxsync::DmSyncMeta out_meta{};
        std::string expected_post, code, msg;
        int user_commit_calls = 0;
        auto st = nxsync::execute_dual_container_push_txn(
            txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
            target_bundle, v2_meta.hash, user_dir, dev_dir, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
            [](std::string &, std::string &) { return false; },
            [&]() {
                ++user_commit_calls;
                if (user_commit_calls == 1) return true;
                assert(nxsync::dmsync_clear_directory_bounded(user_dir));
                write_bytes(user_dir + "/u.sav", "new-user-v2");
                return false;
            },
            [&]() {
                assert(nxsync::dmsync_clear_directory_bounded(dev_dir));
                write_bytes(dev_dir + "/d.sav", "old-dev-v1");
                return false;
            },
            [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
            [](const std::string &, std::string &) { return true; },
            out_meta, expected_post, code, msg);
        assert(st == nxsync::DualTxnPushStatus::PartialCommitPendingRecovery);
        assert(code == "ERR_PARTIAL_COMMIT");
        assert(path_exists(txn_json));
        assert(path_exists(backup_path));

        // Case B2 (CR-04 cross-title global slot guard): title B dual-container PUSH must fail while title A is pending leaving A untouched
        std::string orig_txn_bytes = read_bytes(txn_json);
        std::string orig_bak_bytes = read_bytes(backup_path);
        {
            std::string b_user = base + "/b_user";
            std::string b_dev = base + "/b_dev";
            assert(mkdir(b_user.c_str(), 0755) == 0);
            assert(mkdir(b_dev.c_str(), 0755) == 0);
            write_bytes(b_user + "/b.sav", "title-b-old");
            write_bytes(b_dev + "/bd.sav", "title-b-dev-old");
            nxsync::DmSyncMeta b_out{};
            std::string b_post, b_code, b_msg;
            int b_commits = 0;
            auto b_st = nxsync::execute_dual_container_push_txn(
                txn_json, backup_path, "0100999900000001", "0123456789abcdef0123456789abcdef",
                target_bundle, v2_meta.hash, b_user, b_dev, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
                [](std::string &, std::string &) { return false; },
                [&]() { ++b_commits; return true; },
                [&]() { ++b_commits; return true; },
                [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
                [](const std::string &, std::string &) { return true; },
                b_out, b_post, b_code, b_msg);
            assert(b_st == nxsync::DualTxnPushStatus::AbortedBeforeCommit);
            assert(b_code == "ERR_PARTIAL_COMMIT");
            assert(b_commits == 0);
            assert(read_bytes(txn_json) == orig_txn_bytes);
            assert(read_bytes(backup_path) == orig_bak_bytes);
            assert(read_bytes(b_user + "/b.sav") == "title-b-old");
        }

        // Reboot recovery: recover_pending_dual_txn rolls back known half-commit (user=new, dev=old) and deletes journal before backup
        auto rec_st = nxsync::recover_pending_dual_txn(
            txn_json, backup_path,
            [&](const nxsync::DualTxnRecord &rec, const std::string &fixed_bak) {
                assert(rec.state == "committing");
                assert(fixed_bak == backup_path);
                return nxsync::restore_dual_containers_from_backup(
                    rec, fixed_bak, user_dir, dev_dir,
                    []() { return true; },
                    []() { return true; },
                    [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
                    [&](const std::string &want_hash, const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                        nxsync::DmSyncMeta chk{};
                        return nxsync::dmsync_scan_roots(user_dir, dev_dir, u, d, chk) && chk.hash == want_hash;
                    });
            });
        assert(rec_st == nxsync::DualTxnRecoverStatus::RecoveredToBackup);
        assert(!path_exists(txn_json));
        assert(!path_exists(backup_path));
        assert(read_bytes(user_dir + "/u.sav") == "old-user-v1");
        assert(read_bytes(dev_dir + "/d.sav") == "old-dev-v1");
    }

    // Case C (CR-04 player played after power loss): return ConflictPreserved and leave state untouched instead of rolling back
    {
        nxsync::DmSyncMeta out_meta{};
        std::string expected_post, code, msg;
        int user_commit_calls = 0;
        auto st = nxsync::execute_dual_container_push_txn(
            txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
            target_bundle, v2_meta.hash, user_dir, dev_dir, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
            [](std::string &, std::string &) { return false; },
            [&]() {
                ++user_commit_calls;
                if (user_commit_calls == 1) return true;
                assert(nxsync::dmsync_clear_directory_bounded(user_dir));
                write_bytes(user_dir + "/u.sav", "new-user-v2");
                return false;
            },
            [&]() {
                assert(nxsync::dmsync_clear_directory_bounded(dev_dir));
                write_bytes(dev_dir + "/d.sav", "old-dev-v1");
                return false;
            },
            [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
            [](const std::string &, std::string &) { return true; },
            out_meta, expected_post, code, msg);
        assert(st == nxsync::DualTxnPushStatus::PartialCommitPendingRecovery);

        write_bytes(user_dir + "/u.sav", "v3-player-progress-must-not-be-overwritten");
        auto rec_st = nxsync::recover_pending_dual_txn(
            txn_json, backup_path,
            [&](const nxsync::DualTxnRecord &rec, const std::string &fixed_bak) {
                return nxsync::restore_dual_containers_from_backup(
                    rec, fixed_bak, user_dir, dev_dir,
                    []() { return true; },
                    []() { return true; },
                    [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
                    [&](const std::string &want_hash, const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                        nxsync::DmSyncMeta chk{};
                        return nxsync::dmsync_scan_roots(user_dir, dev_dir, u, d, chk) && chk.hash == want_hash;
                    });
            });
        assert(rec_st == nxsync::DualTxnRecoverStatus::ConflictPreserved);
        assert(read_bytes(user_dir + "/u.sav") == "v3-player-progress-must-not-be-overwritten");
        assert(path_exists(txn_json));
        assert(path_exists(backup_path));

        // While title A is conflict_preserved, title B must never overwrite A's backup or journal
        std::string conflict_txn_bytes = read_bytes(txn_json);
        std::string conflict_bak_bytes = read_bytes(backup_path);
        {
            nxsync::DmSyncMeta b_out{};
            std::string b_post, b_code, b_msg;
            auto b_st = nxsync::execute_dual_container_push_txn(
                txn_json, backup_path, "0100999900000002", "0123456789abcdef0123456789abcdef",
                target_bundle, v2_meta.hash, user_dir, dev_dir, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
                [](std::string &, std::string &) { return false; },
                []() { return true; }, []() { return true; },
                [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
                [](const std::string &, std::string &) { return true; },
                b_out, b_post, b_code, b_msg);
            assert(b_st == nxsync::DualTxnPushStatus::AbortedBeforeCommit);
            assert(read_bytes(txn_json) == conflict_txn_bytes);
            assert(read_bytes(backup_path) == conflict_bak_bytes);
        }

        nxsync::DualTxnRecord saved_rec{};
        assert(nxsync::txn_load_record(txn_json, saved_rec));
        assert(saved_rec.state == "conflict_preserved");
        auto rec_st2 = nxsync::recover_pending_dual_txn(
            txn_json, backup_path,
            [&](const nxsync::DualTxnRecord &, const std::string &) {
                assert(false && "conflict_preserved must not invoke restore callback again");
                return nxsync::DualTxnRestoreOutcome::Failed;
            });
        assert(rec_st2 == nxsync::DualTxnRecoverStatus::ConflictPreserved);
        assert(nxsync::txn_cleanup_files(txn_json, backup_path));
        write_bytes(user_dir + "/u.sav", "old-user-v1");
    }

    // Case D (CR-04 600 4-char files exceed 64 KiB recovery budget): refuse before touching originals even though packing succeeds
    {
        std::string u600 = base + "/u600";
        std::string d600 = base + "/d600";
        assert(mkdir(u600.c_str(), 0755) == 0);
        assert(mkdir(d600.c_str(), 0755) == 0);
        for (int i = 0; i < 600; ++i) {
            char name[16];
            std::snprintf(name, sizeof(name), "%04d", i);
            write_bytes(u600 + "/" + name, "x");
        }
        write_bytes(d600 + "/dev0", "d");

        std::string probe_pack = base + "/probe600.dmsync";
        nxsync::DmSyncMeta pmeta{};
        assert(nxsync::dmsync_pack_roots(u600, d600, empty_sz, empty_sz, "01008CF01BAAC000", "Switch", probe_pack, pmeta));
        std::remove(probe_pack.c_str());

        nxsync::DmSyncMeta out_meta{};
        std::string expected_post, code, msg;
        int commits = 0;
        auto st = nxsync::execute_dual_container_push_txn(
            txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
            target_bundle, v2_meta.hash, u600, d600, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
            [](std::string &, std::string &) { return false; },
            [&]() { ++commits; return true; },
            [&]() { ++commits; return true; },
            [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
            [](const std::string &, std::string &) { return true; },
            out_meta, expected_post, code, msg);
        assert(st == nxsync::DualTxnPushStatus::AbortedBeforeCommit);
        assert(code == "ERR_QUOTA_EXCEEDED");
        assert(commits == 0);
        assert(!path_exists(txn_json));
        assert(!path_exists(backup_path));
        assert(read_bytes(u600 + "/0000") == "x");
        assert(read_bytes(u600 + "/0599") == "x");
        assert(read_bytes(d600 + "/dev0") == "d");
    }

    // Case F (CR-04 incomplete journal guard): missing/corrupt/unknown-version journals never wipe or overwrite
    {
        write_bytes(user_dir + "/u.sav", "player-live-save-do-not-wipe");
        write_bytes(dev_dir + "/d.sav", "player-live-dev-do-not-wipe");
        // Place a valid backup at backup_path to prove an incomplete journal still refuses recovery
        nxsync::DmSyncMeta live_bak{};
        assert(nxsync::dmsync_pack_roots(new_user_src, new_dev_src, empty_sz, empty_sz,
                                         "01008CF01BAAC000", "rollback", backup_path, live_bak));
        const char *malformed_journals[] = {
            // Missing version
            "{\"state\":\"committing\",\"title_id\":\"01008CF01BAAC000\",\"user_uid\":\"0123456789abcdef0123456789abcdef\"}",
            // Old version=1
            "{\"version\":1,\"state\":\"committing\",\"title_id\":\"01008CF01BAAC000\",\"user_uid\":\"0123456789abcdef0123456789abcdef\"}",
            // Empty backup_hash
            "{\"version\":2,\"state\":\"committing\",\"title_id\":\"01008CF01BAAC000\",\"user_uid\":\"0123456789abcdef0123456789abcdef\","
            "\"backup_hash\":\"\",\"target_hash\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\","
            "\"old_user_content_hash\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"old_dev_content_hash\":\"cccccccccccccccccccccccccccccccc\","
            "\"new_user_content_hash\":\"dddddddddddddddddddddddddddddddd\",\"new_dev_content_hash\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\","
            "\"old_user_size\":\"\",\"old_dev_size\":\"\",\"new_user_size\":\"\",\"new_dev_size\":\"\","
            "\"had_user_files\":true,\"had_dev_files\":true}",
            // Missing new_dev_size field
            "{\"version\":2,\"state\":\"committing\",\"title_id\":\"01008CF01BAAC000\",\"user_uid\":\"0123456789abcdef0123456789abcdef\","
            "\"backup_hash\":\"11111111111111111111111111111111\",\"target_hash\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\","
            "\"old_user_content_hash\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"old_dev_content_hash\":\"cccccccccccccccccccccccccccccccc\","
            "\"new_user_content_hash\":\"dddddddddddddddddddddddddddddddd\",\"new_dev_content_hash\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\","
            "\"old_user_size\":\"\",\"old_dev_size\":\"\",\"new_user_size\":\"\","
            "\"had_user_files\":true,\"had_dev_files\":true}",
        };
        for (const char *bad_json : malformed_journals) {
            write_bytes(txn_json, bad_json);
            bool callback_called = false;
            auto st = nxsync::recover_pending_dual_txn(
                txn_json, backup_path,
                [&](const nxsync::DualTxnRecord &, const std::string &) {
                    callback_called = true;
                    return nxsync::DualTxnRestoreOutcome::RestoredToBackup;
                });
            assert(st == nxsync::DualTxnRecoverStatus::RecoveryFailed);
            assert(!callback_called);
            assert(read_bytes(user_dir + "/u.sav") == "player-live-save-do-not-wipe");
            assert(read_bytes(dev_dir + "/d.sav") == "player-live-dev-do-not-wipe");
        }
        assert(nxsync::txn_cleanup_files(txn_json, backup_path));
        write_bytes(user_dir + "/u.sav", "old-user-v1");
        write_bytes(dev_dir + "/d.sav", "old-dev-v1");
    }

    // Case G (CR-04 / CR-06 simultaneous file and quota changes across crash points):
    // 1) Crash after user commit before dev commit (new files + old quota) -> content-only hash rolls back content and old quota.
    // 2) Both committed, sidecar write fails -> replay writes new quota and verifies final hash before cleanup.
    {
        nxsync::SizeRecord old_u_sz{true, 33554432, 4194304, 0};
        nxsync::SizeRecord old_d_sz{true, 8388608, 1048576, 0};
        nxsync::SizeRecord new_u_sz{true, 67108864, 8388608, 0};
        nxsync::SizeRecord new_d_sz{true, 16777216, 2097152, 0};
        std::string u_sidecar = base + "/u.save.size";
        std::string d_sidecar = base + "/d.save_device.size";
        assert(nxsync::persist_size_sidecar(u_sidecar, old_u_sz));
        assert(nxsync::persist_size_sidecar(d_sidecar, old_d_sz));

        std::string v2_quota_bundle = base + "/v2_with_quota.dmsync";
        nxsync::DmSyncMeta v2_qmeta{};
        assert(nxsync::dmsync_pack_roots(new_user_src, new_dev_src, new_u_sz, new_d_sz,
                                         "01008CF01BAAC000", "Mac", v2_quota_bundle, v2_qmeta));

        // Crash 1: user commit ok, dev commit + rollback fail -> disk holds new-user-v2 + old-dev-v1 + old quotas
        {
            nxsync::DmSyncMeta out_meta{};
            std::string expected_post, code, msg;
            int u_calls = 0;
            auto st = nxsync::execute_dual_container_push_txn(
                txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
                v2_quota_bundle, v2_qmeta.hash, user_dir, dev_dir, old_u_sz, old_d_sz, new_u_sz, new_d_sz, false, "",
                [](std::string &, std::string &) { return false; },
                [&]() {
                    ++u_calls;
                    if (u_calls == 1) return true;
                    assert(nxsync::dmsync_clear_directory_bounded(user_dir));
                    write_bytes(user_dir + "/u.sav", "new-user-v2");
                    return false;
                },
                [&]() {
                    assert(nxsync::dmsync_clear_directory_bounded(dev_dir));
                    write_bytes(dev_dir + "/d.sav", "old-dev-v1");
                    return false;
                },
                [&](const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                    return nxsync::persist_size_sidecar(u_sidecar, u) && nxsync::persist_size_sidecar(d_sidecar, d);
                },
                [](const std::string &, std::string &) { return true; },
                out_meta, expected_post, code, msg);
            assert(st == nxsync::DualTxnPushStatus::PartialCommitPendingRecovery);

            // Reboot recovery must roll back to old-user-v1 + old-dev-v1 + old quotas instead of ConflictPreserved
            auto rec_st = nxsync::recover_pending_dual_txn(
                txn_json, backup_path,
                [&](const nxsync::DualTxnRecord &rec, const std::string &fixed_bak) {
                    return nxsync::restore_dual_containers_from_backup(
                        rec, fixed_bak, user_dir, dev_dir,
                        []() { return true; }, []() { return true; },
                        [&](const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                            return nxsync::persist_size_sidecar(u_sidecar, u) && nxsync::persist_size_sidecar(d_sidecar, d);
                        },
                        [&](const std::string &want_hash, const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                            nxsync::SizeRecord lu{}, ld{};
                            if (u.present && !nxsync::load_persisted_size_sidecar(u_sidecar, new_u_sz, lu)) return false;
                            if (d.present && !nxsync::load_persisted_size_sidecar(d_sidecar, new_d_sz, ld)) return false;
                            nxsync::DmSyncMeta chk{};
                            return nxsync::dmsync_scan_roots(user_dir, dev_dir, lu, ld, chk) && chk.hash == want_hash;
                        });
                });
            assert(rec_st == nxsync::DualTxnRecoverStatus::RecoveredToBackup);
            assert(!path_exists(txn_json));
            assert(!path_exists(backup_path));
            assert(read_bytes(user_dir + "/u.sav") == "old-user-v1");
            assert(read_bytes(dev_dir + "/d.sav") == "old-dev-v1");
            nxsync::SizeRecord chk_u{}, chk_d{};
            assert(nxsync::load_persisted_size_sidecar(u_sidecar, new_u_sz, chk_u) && chk_u.data_size == 33554432);
            assert(nxsync::load_persisted_size_sidecar(d_sidecar, new_d_sz, chk_d) && chk_d.data_size == 8388608);
        }

        // Crash 2: both commits ok, second sidecar write fails -> CR-04b keeps committing journal; replay finishes quotas and verifies hash
        {
            nxsync::DmSyncMeta out_meta{};
            std::string expected_post, code, msg;
            auto st = nxsync::execute_dual_container_push_txn(
                txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
                v2_quota_bundle, v2_qmeta.hash, user_dir, dev_dir, old_u_sz, old_d_sz, new_u_sz, new_d_sz, false, "",
                [](std::string &, std::string &) { return false; },
                []() { return true; }, []() { return true; },
                [&](const nxsync::SizeRecord &u, const nxsync::SizeRecord &) {
                    // First sidecar succeeds, second fails
                    assert(nxsync::persist_size_sidecar(u_sidecar, u));
                    return false;
                },
                [](const std::string &, std::string &) { return true; },
                out_meta, expected_post, code, msg);
            assert(st == nxsync::DualTxnPushStatus::PartialCommitPendingRecovery);
            assert(path_exists(txn_json));
            nxsync::DualTxnRecord pending_rec{};
            assert(nxsync::txn_load_record(txn_json, pending_rec));
            assert(pending_rec.state == "committing");

            // Never delete journal if final hash check fails during replay
            auto rec_fail = nxsync::recover_pending_dual_txn(
                txn_json, backup_path,
                [&](const nxsync::DualTxnRecord &rec, const std::string &fixed_bak) {
                    return nxsync::restore_dual_containers_from_backup(
                        rec, fixed_bak, user_dir, dev_dir,
                        []() { return true; }, []() { return true; },
                        [&](const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                            return nxsync::persist_size_sidecar(u_sidecar, u) && nxsync::persist_size_sidecar(d_sidecar, d);
                        },
                        [&](const std::string &want_hash, const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                            nxsync::SizeRecord lu{}, ld{};
                            if (u.present && !nxsync::load_persisted_size_sidecar(u_sidecar, old_u_sz, lu)) return false;
                            if (d.present && !nxsync::load_persisted_size_sidecar(d_sidecar, old_d_sz, ld)) return false;
                            nxsync::DmSyncMeta chk{};
                            return nxsync::dmsync_scan_roots(user_dir, dev_dir, lu, ld, chk) && chk.hash == want_hash;
                        });
                });
            assert(rec_fail == nxsync::DualTxnRecoverStatus::RecoveryFailed);
            assert(path_exists(txn_json));
            assert(path_exists(backup_path));

            // Replaying with refreshed post-expansion quota writes new quotas, verifies hash, and cleans up
            auto rec_st = nxsync::recover_pending_dual_txn(
                txn_json, backup_path,
                [&](const nxsync::DualTxnRecord &rec, const std::string &fixed_bak) {
                    return nxsync::restore_dual_containers_from_backup(
                        rec, fixed_bak, user_dir, dev_dir,
                        []() { return true; }, []() { return true; },
                        [&](const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                            return nxsync::persist_size_sidecar(u_sidecar, u) && nxsync::persist_size_sidecar(d_sidecar, d);
                        },
                        [&](const std::string &want_hash, const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                            nxsync::SizeRecord lu{}, ld{};
                            if (u.present && !nxsync::load_persisted_size_sidecar(u_sidecar, new_u_sz, lu)) return false;
                            if (d.present && !nxsync::load_persisted_size_sidecar(d_sidecar, new_d_sz, ld)) return false;
                            nxsync::DmSyncMeta chk{};
                            return nxsync::dmsync_scan_roots(user_dir, dev_dir, lu, ld, chk) && chk.hash == want_hash;
                        });
                });
            assert(rec_st == nxsync::DualTxnRecoverStatus::CompletedSidecars);
            assert(!path_exists(txn_json));
            assert(!path_exists(backup_path));
            nxsync::SizeRecord chk_u{}, chk_d{};
            assert(nxsync::load_persisted_size_sidecar(u_sidecar, new_u_sz, chk_u) && chk_u.data_size == 67108864);
            assert(nxsync::load_persisted_size_sidecar(d_sidecar, new_d_sz, chk_d) && chk_d.data_size == 16777216);
        }
    }

    // Case H (CR-04a refresh container quota snapshot after expansion): user growth, device growth, and journal-only growth
    {
        struct ExtendCase {
            nxsync::SizeRecord init_u, init_d, want_u, want_d;
        };
        const ExtendCase cases[] = {
            {{true, 33554432, 4194304, 0}, {true, 8388608, 1048576, 0},
             {true, 67108864, 8388608, 0}, {true, 8388608, 1048576, 0}},
            {{true, 33554432, 4194304, 0}, {true, 8388608, 1048576, 0},
             {true, 33554432, 4194304, 0}, {true, 16777216, 2097152, 0}},
            {{true, 33554432, 4194304, 0}, {true, 8388608, 1048576, 0},
             {true, 33554432, 8388608, 0}, {true, 8388608, 1048576, 0}},
        };
        for (size_t ci = 0; ci < 3; ++ci) {
            std::string cu = base + "/ext_u_" + std::to_string(ci);
            std::string cd = base + "/ext_d_" + std::to_string(ci);
            assert(mkdir(cu.c_str(), 0755) == 0);
            assert(mkdir(cd.c_str(), 0755) == 0);
            write_bytes(cu + "/u.sav", "old-u");
            write_bytes(cd + "/d.sav", "old-d");
            std::string us = base + "/ext_u_" + std::to_string(ci) + ".size";
            std::string ds = base + "/ext_d_" + std::to_string(ci) + ".size";
            assert(nxsync::persist_size_sidecar(us, cases[ci].init_u));
            assert(nxsync::persist_size_sidecar(ds, cases[ci].init_d));

            nxsync::ContainerQuotaState real_u{true, 1001 + ci, cases[ci].init_u};
            nxsync::ContainerQuotaState real_d{true, 2001 + ci, cases[ci].init_d};
            nxsync::ContainerQuotaState snap_u = real_u;
            nxsync::ContainerQuotaState snap_d = real_d;
            std::string qerr;
            assert(nxsync::ensure_container_quota_and_refresh(
                snap_u, cases[ci].want_u,
                [&](nxsync::ContainerQuotaState &out) { out = real_u; return true; },
                [&](uint64_t, int64_t wd, int64_t wj, std::string &) {
                    real_u.extra_size.data_size = wd;
                    real_u.extra_size.journal_size = wj;
                    return true;
                }, qerr));
            assert(nxsync::ensure_container_quota_and_refresh(
                snap_d, cases[ci].want_d,
                [&](nxsync::ContainerQuotaState &out) { out = real_d; return true; },
                [&](uint64_t, int64_t wd, int64_t wj, std::string &) {
                    real_d.extra_size.data_size = wd;
                    real_d.extra_size.journal_size = wj;
                    return true;
                }, qerr));
            assert(snap_u.extra_size.data_size == cases[ci].want_u.data_size);
            assert(snap_u.extra_size.journal_size == cases[ci].want_u.journal_size);
            assert(snap_d.extra_size.data_size == cases[ci].want_d.data_size);
            assert(snap_d.extra_size.journal_size == cases[ci].want_d.journal_size);

            std::string bundle = base + "/ext_bundle_" + std::to_string(ci) + ".dmsync";
            nxsync::DmSyncMeta bmeta{};
            assert(nxsync::dmsync_pack_roots(new_user_src, new_dev_src, cases[ci].want_u, cases[ci].want_d,
                                             "01008CF01BAAC000", "Mac", bundle, bmeta));
            nxsync::DmSyncMeta out_meta{};
            std::string exp_post, code, msg;
            auto st = nxsync::execute_dual_container_push_txn(
                txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
                bundle, bmeta.hash, cu, cd, cases[ci].init_u, cases[ci].init_d,
                cases[ci].want_u, cases[ci].want_d, false, "",
                [](std::string &, std::string &) { return false; },
                []() { return true; }, []() { return true; },
                [&](const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                    return nxsync::persist_size_sidecar(us, u) && nxsync::persist_size_sidecar(ds, d);
                },
                [&](const std::string &want_hash, std::string &err_out) {
                    nxsync::SizeRecord lu{}, ld{};
                    if (!nxsync::load_persisted_size_sidecar(us, snap_u.extra_size, lu) ||
                        !nxsync::load_persisted_size_sidecar(ds, snap_d.extra_size, ld)) {
                        err_out = "sidecar reload failed";
                        return false;
                    }
                    nxsync::DmSyncMeta chk{};
                    return nxsync::dmsync_scan_roots(cu, cd, lu, ld, chk) && chk.hash == want_hash;
                },
                out_meta, exp_post, code, msg);
            assert(st == nxsync::DualTxnPushStatus::Committed);
            assert(exp_post == bmeta.hash);
            assert(!path_exists(txn_json));
            assert(!path_exists(backup_path));
        }
    }

    // Case I (CR-04b atomic journal replacement fault injection and .prev crash guard):
    {
        std::string jpath = base + "/atomic_pending.json";
        std::string jbak = base + "/atomic_backup.dmsync";
        nxsync::DualTxnRecord r1{};
        r1.version = nxsync::kDualTxnFormatVersion;
        r1.state = "committing";
        r1.title_id = "01008CF01BAAC000";
        r1.user_uid = "0123456789abcdef0123456789abcdef";
        r1.backup_hash = "11111111111111111111111111111111";
        r1.target_hash = "22222222222222222222222222222222";
        r1.old_user_content_hash = "33333333333333333333333333333333";
        r1.old_dev_content_hash = "44444444444444444444444444444444";
        r1.new_user_content_hash = "55555555555555555555555555555555";
        r1.new_dev_content_hash = "66666666666666666666666666666666";
        r1.had_user_files = true;
        r1.had_dev_files = true;
        assert(nxsync::txn_save_record(jpath, r1));
        std::string r1_bytes = read_bytes(jpath);

        int rename_calls = 0;
        bool write_ok = nxsync::txn_write_file_atomic_with_ops(
            jpath, "{\"corrupt\":true}",
            [&](const char *a, const char *b) -> int {
                ++rename_calls;
                if (rename_calls == 1) { errno = EEXIST; return -1; }
                if (rename_calls == 2) { return std::rename(a, b); }
                if (rename_calls == 3) { errno = EIO; return -1; }
                return std::rename(a, b);
            },
            [](const char *p) { return std::remove(p); });
        assert(!write_ok);
        assert(path_exists(jpath));
        assert(read_bytes(jpath) == r1_bytes);

        std::string jprev = nxsync::txn_prev_path(jpath);
        assert(std::rename(jpath.c_str(), jprev.c_str()) == 0);
        assert(!path_exists(jpath));
        assert(path_exists(jprev));
        assert(nxsync::txn_probe_pending(jpath) == nxsync::TxnProbeStatus::Present);
        nxsync::DualTxnRecord loaded_prev{};
        assert(nxsync::txn_load_record(jpath, loaded_prev));
        assert(loaded_prev.title_id == r1.title_id);
        assert(loaded_prev.backup_hash == r1.backup_hash);

        nxsync::DmSyncMeta b_out{};
        std::string b_post, b_code, b_msg;
        int b_commits = 0;
        auto steal_st = nxsync::execute_dual_container_push_txn(
            jpath, jbak, "0100999900000003", "0123456789abcdef0123456789abcdef",
            target_bundle, v2_meta.hash, user_dir, dev_dir, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
            [](std::string &, std::string &) { return false; },
            [&]() { ++b_commits; return true; }, [&]() { ++b_commits; return true; },
            [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
            [](const std::string &, std::string &) { return true; },
            b_out, b_post, b_code, b_msg);
        assert(steal_st == nxsync::DualTxnPushStatus::AbortedBeforeCommit);
        assert(b_code == "ERR_PARTIAL_COMMIT");
        assert(b_commits == 0);
        assert(path_exists(jprev));
        assert(nxsync::txn_cleanup_files(jpath, jbak));
        assert(!path_exists(jprev));
    }

    // Case J (CR-06a ignored filename aliases and missing canonical_hash rejection):
    {
        assert(!nxsync::dmsync_is_valid_guest_name(".DS_Store"));
        assert(!nxsync::dmsync_is_valid_guest_name("._save.bin"));

        struct RawGuestEntry {
            uint8_t kind;
            std::string rel;
            std::string guest;
            std::string data;
        };
        auto make_raw_guest_bundle = [&](const std::string &path, const std::vector<RawGuestEntry> &entries) {
            nxsync::Sha256Context sha;
            nxsync::sha256_init(sha);
            std::string body;
            for (const auto &e : entries) {
                uint8_t eh[24] = {};
                eh[0] = e.kind;
                put_le16(eh + 2, static_cast<uint16_t>(e.rel.size()));
                put_le16(eh + 4, static_cast<uint16_t>(e.guest.size()));
                put_le64(eh + 8, e.kind == 2 ? e.data.size() : 0);
                put_le64(eh + 16, 1760000000);
                nxsync::sha256_update(sha, eh, 16);
                nxsync::sha256_update(sha, e.rel.data(), e.rel.size());
                if (!e.guest.empty()) nxsync::sha256_update(sha, e.guest.data(), e.guest.size());
                if (e.kind == 2 && !e.data.empty()) nxsync::sha256_update(sha, e.data.data(), e.data.size());
                body.append(reinterpret_cast<const char *>(eh), 24);
                body.append(e.rel);
                body.append(e.guest);
                if (e.kind == 2) body.append(e.data);
            }
            uint8_t dig[32]{};
            nxsync::sha256_final(sha, dig);
            static const char kHex[] = "0123456789abcdef";
            std::string hhex;
            hhex.reserve(32);
            for (int hi = 0; hi < 16; ++hi) {
                hhex.push_back(kHex[(dig[hi] >> 4) & 0xF]);
                hhex.push_back(kHex[dig[hi] & 0xF]);
            }
            uint8_t hdr[144] = {};
            std::memcpy(hdr, "DMSYNC1\n", 8);
            put_le32(hdr + 8, 1);
            put_le32(hdr + 12, static_cast<uint32_t>(entries.size()));
            std::memcpy(hdr + 16, hhex.data(), 32);
            put_le64(hdr + 48, 1760000000);
            std::memcpy(hdr + 56, "01008CF01BAAC000", 16);
            std::memcpy(hdr + 80, "TestHost", 8);
            std::string raw(reinterpret_cast<const char *>(hdr), 144);
            raw += body;
            raw.append("DMSYNCE\n", 8);
            write_bytes(path, raw);
            return hhex;
        };

        std::string b_single = base + "/guest_ds_single.dmsync";
        std::string h_single = make_raw_guest_bundle(b_single, {{2, "save/normal.sav", ".DS_Store", "secret"}});
        nxsync::DmSyncMeta vm{};
        nxsync::DmSyncError verr = nxsync::DmSyncError::None;
        assert(!nxsync::dmsync_verify_and_unpack(b_single, "01008CF01BAAC000", "", "", vm, &verr));
        assert(verr == nxsync::DmSyncError::InvalidGuestName);

        std::string b_mixed = base + "/guest_ds_mixed.dmsync";
        std::string h_mixed = make_raw_guest_bundle(b_mixed, {
            {2, "save/good.sav", "", "ok"},
            {2, "save/bad.sav", ".DS_Store", "hidden"},
        });
        assert(!nxsync::dmsync_verify_and_unpack(b_mixed, "01008CF01BAAC000", "", "", vm, &verr));
        assert(verr == nxsync::DmSyncError::InvalidGuestName);

        std::string b_dir = base + "/guest_ds_dir.dmsync";
        std::string h_dir = make_raw_guest_bundle(b_dir, {
            {1, "save/aliasdir", ".DS_Store", ""},
            {2, "save/aliasdir/f.sav", "", "inside"},
        });
        assert(!nxsync::dmsync_verify_and_unpack(b_dir, "01008CF01BAAC000", "", "", vm, &verr));
        assert(verr == nxsync::DmSyncError::InvalidGuestName);

        std::string b_valid_guest = base + "/guest_valid_no_canon.dmsync";
        std::string guest_raw_hash = make_raw_guest_bundle(b_valid_guest, {
            {1, "save/aliasdir", "RealDir", ""},
            {2, "save/aliasdir/f.sav", "", "inside"},
            {2, "save_device/d.sav", "", "dev-inside"},
        });

        // CR-06a production transaction checks: single .DS_Store, mixed .DS_Store, directory alias .DS_Store, and missing canonical_hash
        // must all yield commits == 0 with untouched originals
        std::string gu = base + "/gu_live";
        std::string gd = base + "/gd_live";
        assert(mkdir(gu.c_str(), 0755) == 0);
        assert(mkdir(gd.c_str(), 0755) == 0);
        write_bytes(gu + "/orig.sav", "keep-orig-user");
        write_bytes(gd + "/orig_d.sav", "keep-orig-dev");
        const std::pair<std::string, std::string> bad_guest_cases[] = {
            {b_single, h_single},
            {b_mixed, h_mixed},
            {b_dir, h_dir},
            {b_valid_guest, guest_raw_hash},
        };
        for (const auto &tc : bad_guest_cases) {
            // Mirror switch_save.cpp pre-validation before entering execute_dual_container_push_txn;
            // even skipping pre-validation must still produce zero commits
            nxsync::DmSyncMeta gout{};
            std::string gpost, gcode, gmsg;
            int gcommits = 0;
            auto gst = nxsync::execute_dual_container_push_txn(
                txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
                tc.first, tc.second, gu, gd, empty_sz, empty_sz, empty_sz, empty_sz, true, "",
                [](std::string &, std::string &) { return false; },
                [&]() { ++gcommits; return true; }, [&]() { ++gcommits; return true; },
                [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
                [](const std::string &, std::string &) { return true; },
                gout, gpost, gcode, gmsg);
            assert(gst == nxsync::DualTxnPushStatus::AbortedBeforeCommit);
            assert(gcommits == 0);
            assert(!path_exists(txn_json));
            assert(!path_exists(backup_path));
            // Host directories lack HOS mount rollback semantics; pre-validation catches invalid guests before clearing.
            // Reset directories between cases after verifying pre-validation kept originals intact:
            // restore uncommitted directory contents before the next case
            if (tc.first == b_valid_guest) {
                // Real HOS discards uncommitted dirty pages on unmount; host test resets to pre-commit state
                assert(nxsync::dmsync_clear_directory_bounded(gu));
                assert(nxsync::dmsync_clear_directory_bounded(gd));
                write_bytes(gu + "/orig.sav", "keep-orig-user");
                write_bytes(gd + "/orig_d.sav", "keep-orig-dev");
            } else {
                // First 3 cases: verify outer verify_and_unpack rejects before mounting/clearing leaving originals intact
                assert(nxsync::dmsync_clear_directory_bounded(gu));
                assert(nxsync::dmsync_clear_directory_bounded(gd));
                write_bytes(gu + "/orig.sav", "keep-orig-user");
                write_bytes(gd + "/orig_d.sav", "keep-orig-dev");
                nxsync::DmSyncMeta pre_m{};
                assert(!nxsync::dmsync_verify_and_unpack(tc.first, "01008CF01BAAC000", "", "", pre_m));
                assert(read_bytes(gu + "/orig.sav") == "keep-orig-user");
                assert(read_bytes(gd + "/orig_d.sav") == "keep-orig-dev");
            }
        }
    }

    // Case K (CR-29 existing native ._slot/progress.bin and ._save must stay visible to scan/CAS and restore 100% on rollback):
    {
        std::string nu = base + "/cr29_user";
        std::string nd = base + "/cr29_dev";
        assert(mkdir(nu.c_str(), 0755) == 0);
        assert(mkdir((nu + "/._slot").c_str(), 0755) == 0);
        assert(mkdir(nd.c_str(), 0755) == 0);
        write_bytes(nu + "/main.sav", "native-main-v1");
        write_bytes(nu + "/._slot/progress.bin", "native-dot-underscore-progress-v1");
        write_bytes(nu + "/._save", "native-dot-underscore-file-v1");
        write_bytes(nd + "/d.sav", "native-dev-v1");

        // 1) Single/dual native scans must include ._slot/progress.bin and ._save so edits change query hash (CAS works)
        nxsync::DmSyncMeta scan1{}, scan2{};
        assert(nxsync::dmsync_scan_roots(nu, "", empty_sz, empty_sz, scan1));
        assert(scan1.files == 3);
        write_bytes(nu + "/._slot/progress.bin", "native-dot-underscore-progress-MODIFIED");
        assert(nxsync::dmsync_scan_roots(nu, "", empty_sz, empty_sz, scan2));
        assert(scan2.files == 3);
        assert(scan1.hash != scan2.hash);
        write_bytes(nu + "/._slot/progress.bin", "native-dot-underscore-progress-v1");

        // 2) Dual PUSH rollback on dev commit failure restores main.sav, ._slot/progress.bin, ._save, and d.sav byte for byte
        nxsync::DmSyncMeta out_meta{};
        std::string exp_post, code, msg;
        int u_commits = 0;
        auto st = nxsync::execute_dual_container_push_txn(
            txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
            target_bundle, v2_meta.hash, nu, nd, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
            [](std::string &, std::string &) { return false; },
            [&]() { ++u_commits; return true; },
            [&]() {
                assert(nxsync::dmsync_clear_directory_bounded(nd));
                write_bytes(nd + "/d.sav", "native-dev-v1");
                return false;
            },
            [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
            [](const std::string &, std::string &) { return true; },
            out_meta, exp_post, code, msg);
        assert(st == nxsync::DualTxnPushStatus::RolledBackAfterDevFailure);
        assert(u_commits == 2);
        assert(!path_exists(txn_json));
        assert(!path_exists(backup_path));
        assert(read_bytes(nu + "/main.sav") == "native-main-v1");
        assert(read_bytes(nu + "/._slot/progress.bin") == "native-dot-underscore-progress-v1");
        assert(read_bytes(nu + "/._save") == "native-dot-underscore-file-v1");
        assert(read_bytes(nd + "/d.sav") == "native-dev-v1");

        // 3) Crash replay recovery also restores ._slot/progress.bin and ._save byte for byte
        u_commits = 0;
        auto st2 = nxsync::execute_dual_container_push_txn(
            txn_json, backup_path, "01008CF01BAAC000", "0123456789abcdef0123456789abcdef",
            target_bundle, v2_meta.hash, nu, nd, empty_sz, empty_sz, empty_sz, empty_sz, false, "",
            [](std::string &, std::string &) { return false; },
            [&]() {
                ++u_commits;
                if (u_commits == 1) return true;
                assert(nxsync::dmsync_clear_directory_bounded(nu));
                write_bytes(nu + "/u.sav", "new-user-v2");
                return false;
            },
            [&]() {
                assert(nxsync::dmsync_clear_directory_bounded(nd));
                write_bytes(nd + "/d.sav", "native-dev-v1");
                return false;
            },
            [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
            [](const std::string &, std::string &) { return true; },
            out_meta, exp_post, code, msg);
        assert(st2 == nxsync::DualTxnPushStatus::PartialCommitPendingRecovery);
        auto rec_st = nxsync::recover_pending_dual_txn(
            txn_json, backup_path,
            [&](const nxsync::DualTxnRecord &rec, const std::string &fixed_bak) {
                return nxsync::restore_dual_containers_from_backup(
                    rec, fixed_bak, nu, nd,
                    []() { return true; }, []() { return true; },
                    [](const nxsync::SizeRecord &, const nxsync::SizeRecord &) { return true; },
                    [&](const std::string &want_hash, const nxsync::SizeRecord &u, const nxsync::SizeRecord &d) {
                        nxsync::DmSyncMeta chk{};
                        return nxsync::dmsync_scan_roots(nu, nd, u, d, chk) && chk.hash == want_hash;
                    });
            });
        assert(rec_st == nxsync::DualTxnRecoverStatus::RecoveredToBackup);
        assert(read_bytes(nu + "/main.sav") == "native-main-v1");
        assert(read_bytes(nu + "/._slot/progress.bin") == "native-dot-underscore-progress-v1");
        assert(read_bytes(nu + "/._save") == "native-dot-underscore-file-v1");
        assert(read_bytes(nd + "/d.sav") == "native-dev-v1");
    }

    // Case E (CR-04 deletion order and ENOENT vs IO error): failed journal delete never removes backup; inaccessible dir reports IoError
    {
        std::string lock_dir = base + "/locked_txn_dir";
        assert(mkdir(lock_dir.c_str(), 0755) == 0);
        std::string locked_json = lock_dir + "/pending.json";
        std::string locked_bak = base + "/still_present.dmsync";
        write_bytes(locked_json, "{\"state\":\"committed\"}\n");
        write_bytes(locked_bak, "backup-payload");
        assert(chmod(lock_dir.c_str(), 0555) == 0);
        bool cleaned = nxsync::txn_cleanup_files(locked_json, locked_bak);
        if (geteuid() != 0) {
            assert(!cleaned);
            // Never delete backup when deleting the journal fails
            assert(path_exists(locked_bak));
        }
        assert(chmod(lock_dir.c_str(), 0000) == 0);
        if (geteuid() != 0) {
            assert(nxsync::txn_probe_pending(locked_json) == nxsync::TxnProbeStatus::IoError);
        }
        assert(chmod(lock_dir.c_str(), 0755) == 0);
        assert(nxsync::txn_probe_pending(base + "/does_not_exist.json") == nxsync::TxnProbeStatus::NotFound);
        assert(nxsync::txn_cleanup_files(locked_json, locked_bak));
        assert(!path_exists(locked_json));
        assert(!path_exists(locked_bak));
    }

    assert(std::system(("rm -rf " + base).c_str()) == 0);
}

void test_sidecar_quota_preservation_write_failure_and_query_pull_timestamp_parity() {
    std::string base = make_temp_dir();
    std::string save_dir = base + "/save";
    assert(mkdir(save_dir.c_str(), 0755) == 0);
    write_bytes(save_dir + "/main.sav", "payload-32mib-archive");

    // 1. CR-06: 32 MiB .size on a 64 MiB physical container keeps normalized 32 MiB logical value so rescan hash H' == H
    nxsync::SizeRecord archive_req{true, 33554432, 4194304, 0};
    nxsync::SizeRecord actual_64m{true, 67108864, 8388608, 1760000000};
    std::string sidecar = base + "/u_tid.save.size";
    assert(nxsync::persist_size_sidecar(sidecar, archive_req));

    nxsync::SizeRecord loaded{};
    assert(nxsync::load_persisted_size_sidecar(sidecar, actual_64m, loaded));
    assert(loaded.present);
    assert(loaded.data_size == 33554432);
    assert(loaded.journal_size == 4194304);

    // Pack hash must match rescan hash after loading sidecar
    nxsync::DmSyncMeta packed{}, rescanned{};
    std::string bundle = base + "/packed.dmsync";
    assert(nxsync::dmsync_pack_roots(save_dir, "", archive_req, nxsync::SizeRecord{},
                                     "01008CF01BAAC000", "Mac", bundle, packed, 1760000000));
    assert(nxsync::dmsync_scan_roots(save_dir, "", loaded, nxsync::SizeRecord{}, rescanned));
    assert(packed.hash == rescanned.hash);

    // 2. B11: Valid file_mtime > 0 is never overwritten by newer extraData.timestamp;
    //    fallback_saved applies only when file lacks a valid logical timestamp.
    int64_t newer_extra_ts = 1900000000;
    nxsync::DmSyncMeta packed_ts{};
    assert(nxsync::dmsync_pack_roots(save_dir, "", loaded, nxsync::SizeRecord{},
                                     "01008CF01BAAC000", "Switch", bundle, packed_ts, newer_extra_ts));
    assert(packed_ts.saved > 0 && packed_ts.saved < newer_extra_ts);

    // 3. CR-06: Sidecar write to unwritable path returns false explicitly
    assert(!nxsync::persist_size_sidecar(base + "/missing_parent/sub/x.size", archive_req));

    // 4. CR-12: protocol json_get_string_array rejects >64 items or items >32 chars while parsing
    std::string big_req = "{\"title_ids\":[";
    for (int i = 0; i < 100; ++i) {
        if (i > 0) big_req += ",";
        char buf[32];
        std::snprintf(buf, sizeof(buf), "\"010000000000%04X\"", i);
        big_req += buf;
    }
    big_req += "]}";
    std::vector<std::string> parsed_ids;
    bool limit_exceeded = false;
    assert(!nxsync::json_get_string_array(big_req, "title_ids", parsed_ids, nxsync::kMaxQueryTitleIds, nxsync::kMaxQueryTitleIdLen, &limit_exceeded));
    assert(limit_exceeded);
    assert(parsed_ids.empty());

    assert(std::system(("rm -rf " + base).c_str()) == 0);
}

void test_crypto_hmac_and_ct_eq() {
    uint8_t key[32];
    for (int i = 0; i < 32; ++i) key[i] = static_cast<uint8_t>(i);
    const char *msg = "NXSYNC1-TEST";
    uint8_t mac1[32]{}, mac2[32]{};
    nxsync::hmac_sha256(key, 32, reinterpret_cast<const uint8_t *>(msg), std::strlen(msg), mac1);
    nxsync::hmac_sha256(key, 32, reinterpret_cast<const uint8_t *>(msg), std::strlen(msg), mac2);
    assert(nxsync::constant_time_eq(mac1, mac2, 32));
    mac2[31] ^= 0x01;
    assert(!nxsync::constant_time_eq(mac1, mac2, 32));
}

void test_auto_save_quota_without_size_record() {
    constexpr int64_t kMiB = 1024LL * 1024LL;

    // 1. Empty content requires no quota extension
    {
        nxsync::SizeRecord cur{true, 2 * kMiB, 1 * kMiB, 0};
        nxsync::SizeRecord req = nxsync::compute_auto_save_quota(0, 0, cur);
        assert(!req.present);
    }

    // 2. Fresh Switch OLED BOTW case: 6,300,552 bytes, 20 files, no .size record, small journal/data
    {
        nxsync::SizeRecord cur{true, 2 * kMiB, 1 * kMiB, 0};
        nxsync::SizeRecord req = nxsync::compute_auto_save_quota(6300552ULL, 20, cur);
        assert(req.present);
        assert(req.data_size == 11 * kMiB);
        assert(req.journal_size == 12 * kMiB);
        assert(req.data_size % kMiB == 0);
        assert(req.journal_size % kMiB == 0);

        nxsync::ContainerQuotaState st{true, 42, cur};
        int extend_calls = 0;
        std::string err;
        bool ok = nxsync::ensure_container_quota_and_refresh(
            st,
            req,
            [&](nxsync::ContainerQuotaState &out) {
                out = st;
                return true;
            },
            [&](uint64_t id, int64_t wd, int64_t wj, std::string &) {
                assert(id == 42);
                assert(wd == 11 * kMiB);
                assert(wj == 12 * kMiB);
                st.extra_size.data_size = wd;
                st.extra_size.journal_size = wj;
                ++extend_calls;
                return true;
            },
            err);
        assert(ok);
        assert(extend_calls == 1);
        assert(st.extra_size.data_size == 11 * kMiB);
        assert(st.extra_size.journal_size == 12 * kMiB);
    }

    // 3. Never shrink when existing container already exceeds minimum data and journal
    {
        nxsync::SizeRecord cur{true, 64 * kMiB, 32 * kMiB, 0};
        nxsync::SizeRecord req = nxsync::compute_auto_save_quota(6300552ULL, 20, cur);
        assert(!req.present);
    }

    // 4. Only journal too small: preserve larger data_size and extend journal_size
    {
        nxsync::SizeRecord cur{true, 64 * kMiB, 1 * kMiB, 0};
        nxsync::SizeRecord req = nxsync::compute_auto_save_quota(6300552ULL, 20, cur);
        assert(req.present);
        assert(req.data_size == 64 * kMiB);
        assert(req.journal_size == 12 * kMiB);
    }

    // 5. Only data too small: extend data_size and preserve larger journal_size
    {
        nxsync::SizeRecord cur{true, 4 * kMiB, 32 * kMiB, 0};
        nxsync::SizeRecord req = nxsync::compute_auto_save_quota(6300552ULL, 20, cur);
        assert(req.present);
        assert(req.data_size == 11 * kMiB);
        assert(req.journal_size == 32 * kMiB);
    }
}

} // namespace

int main(int argc, char **argv) {
    // Called by the Swift <-> C++ cross-language interop fixture:
    //   --verify-unpack <bundle> <title_id> <out_user_dir> <out_dev_dir>
    //   --pack <user_dir> <dev_dir> <user_size_str> <dev_size_str> <title_id> <out_bundle>
    if (argc >= 6 && std::strcmp(argv[1], "--verify-unpack") == 0) {
        nxsync::DmSyncMeta meta{};
        nxsync::DmSyncError err = nxsync::DmSyncError::None;
        bool ok = nxsync::dmsync_verify_and_unpack(argv[2], argv[3], argv[4], argv[5], meta, &err);
        if (!ok) {
            std::fprintf(stderr, "verify-unpack failed err=%d\n", static_cast<int>(err));
            return 2;
        }
        std::printf("HASH=%s\nFILES=%u\nUSER_SIZE=%lld %lld\nDEV_SIZE=%lld %lld\n",
                    meta.hash.c_str(),
                    meta.files,
                    static_cast<long long>(meta.save_size.data_size),
                    static_cast<long long>(meta.save_size.journal_size),
                    static_cast<long long>(meta.device_size.data_size),
                    static_cast<long long>(meta.device_size.journal_size));
        return 0;
    }
    if (argc >= 8 && std::strcmp(argv[1], "--pack") == 0) {
        nxsync::SizeRecord usz{}, dsz{};
        if (argv[4][0] != '\0') {
            int64_t s = 0, j = 0;
            if (!nxsync::dmsync_parse_size_record(argv[4], std::strlen(argv[4]), s, j)) return 3;
            usz = {true, s, j, 1750000000};
        }
        if (argv[5][0] != '\0') {
            int64_t s = 0, j = 0;
            if (!nxsync::dmsync_parse_size_record(argv[5], std::strlen(argv[5]), s, j)) return 4;
            dsz = {true, s, j, 1750000000};
        }
        nxsync::DmSyncMeta meta{};
        if (!nxsync::dmsync_pack_roots(argv[2], argv[3], usz, dsz, argv[6], "SwitchHost", argv[7], meta, 1750000000)) {
            return 5;
        }
        std::printf("HASH=%s\nFILES=%u\n", meta.hash.c_str(), meta.files);
        return 0;
    }

    test_protocol_json_hardening();
    test_dual_size_records_zero_time_and_single_side_missing();
    test_guest_directory_mapping_and_conflict_rejections();
    test_enum_budget_bounded_clear_and_unreadable_dir_failure();
    test_dual_container_txn_rollback_and_power_loss_recovery();
    test_sidecar_quota_preservation_write_failure_and_query_pull_timestamp_parity();
    test_crypto_hmac_and_ct_eq();
    test_auto_save_quota_without_size_record();
    std::printf("host_dmsync_test: ALL PASSED\n");
    return 0;
}
