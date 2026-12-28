#include "dmsync.hpp"

#include "crypto.hpp"
#include "protocol.hpp"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#ifdef __SWITCH__
#include <switch.h>
#endif

namespace nxsync {

namespace {

constexpr size_t kHeaderBytes = 8 + 4 + 4 + 32 + 8 + 24 + 64; // 144
constexpr size_t kEntryHeaderBytes = 24;
constexpr char kMagic[8] = {'D', 'M', 'S', 'Y', 'N', 'C', '1', '\n'};
constexpr char kEndMarker[8] = {'D', 'M', 'S', 'Y', 'N', 'C', 'E', '\n'};
constexpr size_t kClearBatchMaxEntries = 32;
constexpr size_t kClearBatchMaxBytes = 4096;

inline void set_err(DmSyncError *out_err, DmSyncError code) {
    if (out_err) *out_err = code;
}

std::string format_unpack_diag(const char *step, const std::string &path, DmSyncError err, int saved_errno) {
    char buf[256];
#ifdef __SWITCH__
    Result fs_rc = fsdevGetLastResult();
    std::snprintf(buf, sizeof(buf), "step=%s path=%s err=%d errno=%d fs=0x%x",
                  step, path.c_str(), static_cast<int>(err), saved_errno, static_cast<unsigned int>(fs_rc));
#else
    std::snprintf(buf, sizeof(buf), "step=%s path=%s err=%d errno=%d",
                  step, path.c_str(), static_cast<int>(err), saved_errno);
#endif
    return std::string(buf);
}

inline void put_le16(uint8_t *dst, uint16_t v) {
    dst[0] = static_cast<uint8_t>(v & 0xff);
    dst[1] = static_cast<uint8_t>((v >> 8) & 0xff);
}
inline void put_le32(uint8_t *dst, uint32_t v) {
    for (int i = 0; i < 4; ++i) dst[i] = static_cast<uint8_t>((v >> (i * 8)) & 0xff);
}
inline void put_le64(uint8_t *dst, uint64_t v) {
    for (int i = 0; i < 8; ++i) dst[i] = static_cast<uint8_t>((v >> (i * 8)) & 0xff);
}
inline uint16_t get_le16(const uint8_t *src) {
    return static_cast<uint16_t>(src[0]) | (static_cast<uint16_t>(src[1]) << 8);
}
inline uint32_t get_le32(const uint8_t *src) {
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) v |= static_cast<uint32_t>(src[i]) << (i * 8);
    return v;
}
inline uint64_t get_le64(const uint8_t *src) {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) v |= static_cast<uint64_t>(src[i]) << (i * 8);
    return v;
}

std::string upper_ascii(const std::string &s) {
    std::string out = s;
    for (char &c : out) c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
    return out;
}

bool is_lower_hex32(const std::string &s) {
    if (s.size() != 32) return false;
    for (char c : s) {
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return true;
}

bool is_ignored_save_name(const char *name, size_t len) {
    if (len == 9 && std::memcmp(name, ".DS_Store", 9) == 0) return true;
    if (len >= 2 && name[0] == '.' && name[1] == '_') return true;
    return false;
}

bool is_safe_archive_path(const std::string &p, bool allow_internal_backup_names = false) {
    if (p.rfind("save/", 0) != 0 && p.rfind("save_device/", 0) != 0) return false;
    if (p.find('\\') != std::string::npos || p.find(':') != std::string::npos) return false;
    if (p.back() == '/') return false;
    size_t start = 0;
    size_t parts = 0;
    while (start <= p.size()) {
        size_t slash = p.find('/', start);
        size_t len = (slash == std::string::npos) ? (p.size() - start) : (slash - start);
        if (len == 0) return false;
        if (len == 1 && p[start] == '.') return false;
        if (len == 2 && p[start] == '.' && p[start + 1] == '.') return false;
        if (!allow_internal_backup_names && is_ignored_save_name(p.data() + start, len)) return false;
        ++parts;
        if (slash == std::string::npos) break;
        start = slash + 1;
    }
    return parts >= 2;
}

bool mkdirs(const std::string &path) {
    if (path.empty()) return false;
    // libnx fsdev device roots (e.g. "nxsave:" or "nxsave:/") always exist; never call mkdir() on them
    if (path.back() == ':') return true;
    std::string cur;
    size_t pos = 0;
    size_t colon = path.find(":/");
    if (colon != std::string::npos) {
        cur = path.substr(0, colon + 2);
        pos = colon + 2;
        if (pos >= path.size()) return true;
    } else if (path[0] == '/') {
        cur = "/";
        pos = 1;
        if (pos >= path.size()) return true;
    }
    while (pos < path.size()) {
        size_t next = path.find('/', pos);
        std::string part = (next == std::string::npos) ? path.substr(pos) : path.substr(pos, next - pos);
        if (!part.empty()) {
            if (!cur.empty() && cur.back() != '/') cur.push_back('/');
            cur += part;
            if (mkdir(cur.c_str(), 0755) != 0 && errno != EEXIST) {
                struct stat st{};
                if (stat(cur.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) return false;
            }
        }
        if (next == std::string::npos) break;
        pos = next + 1;
    }
    return true;
}

bool write_all_fd(int fd, const void *buf, size_t len) {
    const auto *p = static_cast<const uint8_t *>(buf);
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += n;
        len -= static_cast<size_t>(n);
    }
    return true;
}

// Strictly distinguish enumeration errors, empty directories, and heap budget exhaustion; never ignore readdir errors.
bool list_sorted_names_bounded(const std::string &dir,
                               std::vector<std::string> &out,
                               size_t &used_name_bytes,
                               size_t name_budget,
                               uint32_t remaining_entries,
                               DmSyncError *out_err) {
    DIR *d = opendir(dir.c_str());
    if (!d) {
        set_err(out_err, DmSyncError::IoError);
        return false;
    }
    out.clear();
    struct dirent *e = nullptr;
    for (;;) {
        errno = 0;
        e = readdir(d);
        if (e == nullptr) {
            if (errno != 0) {
                closedir(d);
                out.clear();
                set_err(out_err, DmSyncError::IoError);
                return false;
            }
            break;
        }
        // CR-29: Native Switch enumeration skips only "." and "..", preserving existing native entries (including ._slot)
        // so query, CAS, rollback backups, and cleanup stay 100% symmetric.
        if (std::strcmp(e->d_name, ".") == 0 || std::strcmp(e->d_name, "..") == 0) continue;
        size_t nlen = std::strlen(e->d_name);
        if (out.size() >= remaining_entries) {
            closedir(d);
            out.clear();
            set_err(out_err, DmSyncError::BudgetExceeded);
            return false;
        }
        size_t entry_cost = nlen + sizeof(std::string) + 16;
        if (entry_cost > name_budget || used_name_bytes > name_budget - entry_cost) {
            closedir(d);
            out.clear();
            set_err(out_err, DmSyncError::BudgetExceeded);
            return false;
        }
        used_name_bytes += entry_cost;
        out.emplace_back(e->d_name, nlen);
    }
    if (closedir(d) != 0) {
        out.clear();
        set_err(out_err, DmSyncError::IoError);
        return false;
    }
    std::sort(out.begin(), out.end());
    return true;
}

// Reuse a fixed static 16 KiB streaming I/O buffer in the single-threaded sysmodule to avoid 64 KiB heap fragmentation.
uint8_t g_dmsync_io_buf[kChunkSize];

struct PackState {
    Sha256Context sha;
    FILE *out = nullptr;
    DmSyncMeta *meta = nullptr;
    uint32_t entries = 0;
    size_t used_name_bytes = 0;
    size_t name_budget = kMaxDirEnumNameBytes;
    DmSyncError err = DmSyncError::None;
    DmSyncPumpCallback pump_cb = nullptr;
    void *pump_ctx = nullptr;
};

bool pack_entry(PackState &st, const std::string &abs_path, const std::string &rel_path, const struct stat &sb) {
    if (st.pump_cb && !st.pump_cb(st.pump_ctx)) {
        st.err = DmSyncError::Aborted;
        return false;
    }
    if (st.entries >= kMaxArchiveEntries) {
        st.err = DmSyncError::BudgetExceeded;
        return false;
    }
    bool is_file = S_ISREG(sb.st_mode);
    if (rel_path.size() > 0xffff) {
        st.err = DmSyncError::IoError;
        return false;
    }

    uint64_t size = is_file ? static_cast<uint64_t>(sb.st_size > 0 ? sb.st_size : 0) : 0;
    if (size > kMaxArchiveBytes - st.meta->bytes) {
        st.err = DmSyncError::BudgetExceeded;
        return false;
    }
    int64_t mt = static_cast<int64_t>(sb.st_mtime);

    uint8_t h[kEntryHeaderBytes] = {};
    h[0] = is_file ? 2 : 1;
    put_le16(h + 2, static_cast<uint16_t>(rel_path.size()));
    put_le16(h + 4, 0); // Switch saves are natively case-sensitive with no macOS guest-name xattr
    put_le64(h + 8, size);
    put_le64(h + 16, static_cast<uint64_t>(mt));

    sha256_update(st.sha, h, 16);
    sha256_update(st.sha, rel_path.data(), rel_path.size());

    if (st.out) {
        if (std::fwrite(h, 1, kEntryHeaderBytes, st.out) != kEntryHeaderBytes ||
            std::fwrite(rel_path.data(), 1, rel_path.size(), st.out) != rel_path.size()) {
            st.err = DmSyncError::IoError;
            return false;
        }
    }
    st.entries++;

    if (!is_file) return true;

    FILE *in = std::fopen(abs_path.c_str(), "rb");
    if (!in) {
        st.err = DmSyncError::IoError;
        return false;
    }
    uint64_t remaining = size;
    size_t pumped_bytes = 0;
    while (remaining > 0) {
        size_t step = remaining < sizeof(g_dmsync_io_buf) ? static_cast<size_t>(remaining) : sizeof(g_dmsync_io_buf);
        size_t got = std::fread(g_dmsync_io_buf, 1, step, in);
        if (got == 0) {
            std::fclose(in);
            st.err = DmSyncError::IoError;
            return false;
        }
        sha256_update(st.sha, g_dmsync_io_buf, got);
        if (st.out && std::fwrite(g_dmsync_io_buf, 1, got, st.out) != got) {
            std::fclose(in);
            st.err = DmSyncError::IoError;
            return false;
        }
        remaining -= got;
        pumped_bytes += got;
        if (st.pump_cb && pumped_bytes >= 64 * 1024) {
            pumped_bytes = 0;
            if (!st.pump_cb(st.pump_ctx)) {
                std::fclose(in);
                st.err = DmSyncError::Aborted;
                return false;
            }
        }
    }
    if (std::fclose(in) != 0) {
        st.err = DmSyncError::IoError;
        return false;
    }

    st.meta->files++;
    st.meta->bytes += size;
    if (mt > st.meta->saved) st.meta->saved = mt;
    return true;
}

bool walk_dir(PackState &st, const std::string &abs_dir, const std::string &rel_dir, int depth) {
    if (depth > 64) {
        st.err = DmSyncError::BudgetExceeded;
        return false;
    }
    size_t prev_bytes = st.used_name_bytes;
    std::vector<std::string> names;
    uint32_t remaining = (st.entries < kMaxArchiveEntries) ? (kMaxArchiveEntries - st.entries) : 0;
    if (!list_sorted_names_bounded(abs_dir, names, st.used_name_bytes, st.name_budget, remaining, &st.err)) {
        st.used_name_bytes = prev_bytes;
        return false;
    }
    bool ok = true;
    for (const auto &name : names) {
        std::string abs_child = (abs_dir.back() == '/') ? (abs_dir + name) : (abs_dir + "/" + name);
        std::string rel_child = rel_dir + "/" + name;
        struct stat sb{};
        if (lstat(abs_child.c_str(), &sb) != 0) {
            st.err = DmSyncError::IoError;
            ok = false;
            break;
        }
        if (S_ISDIR(sb.st_mode)) {
            if (!pack_entry(st, abs_child, rel_child, sb)) {
                ok = false;
                break;
            }
            if (!walk_dir(st, abs_child, rel_child, depth + 1)) {
                ok = false;
                break;
            }
        } else if (S_ISREG(sb.st_mode)) {
            if (!pack_entry(st, abs_child, rel_child, sb)) {
                ok = false;
                break;
            }
        }
    }
    // Release this directory level's name-byte budget on exit so only active recursion stack frames count.
    st.used_name_bytes = prev_bytes;
    return ok;
}

bool pack_size_entry(PackState &st, const char *rel_path, const SizeRecord &rec) {
    if (!rec.present || rec.data_size <= 0 || rec.journal_size < 0) return true;
    if (st.entries >= kMaxArchiveEntries) {
        st.err = DmSyncError::BudgetExceeded;
        return false;
    }

    char canon[64];
    int len = std::snprintf(canon, sizeof(canon), "%lld %lld\n",
                            static_cast<long long>(rec.data_size),
                            static_cast<long long>(rec.journal_size));
    if (len <= 0 || static_cast<size_t>(len) >= sizeof(canon)) {
        st.err = DmSyncError::IoError;
        return false;
    }

    size_t pl = std::strlen(rel_path);
    uint8_t h[kEntryHeaderBytes] = {};
    h[0] = 3;
    put_le16(h + 2, static_cast<uint16_t>(pl));
    put_le16(h + 4, 0);
    put_le64(h + 8, static_cast<uint64_t>(len));
    put_le64(h + 16, static_cast<uint64_t>(rec.mtime));

    sha256_update(st.sha, h, 16);
    sha256_update(st.sha, rel_path, pl);
    sha256_update(st.sha, canon, static_cast<size_t>(len));

    if (st.out) {
        if (std::fwrite(h, 1, kEntryHeaderBytes, st.out) != kEntryHeaderBytes ||
            std::fwrite(rel_path, 1, pl, st.out) != pl ||
            std::fwrite(canon, 1, static_cast<size_t>(len), st.out) != static_cast<size_t>(len)) {
            st.err = DmSyncError::IoError;
            return false;
        }
    }

    st.entries++;
    st.meta->has_size_record = true;
    if (std::strcmp(rel_path, "save.size") == 0) {
        st.meta->save_size = rec;
    } else if (std::strcmp(rel_path, "save_device.size") == 0) {
        st.meta->device_size = rec;
    }
    if (rec.mtime > st.meta->saved) st.meta->saved = rec.mtime;
    return true;
}

bool run_pack(const std::string &save_dir,
              const std::string &device_dir,
              const SizeRecord &save_size,
              const SizeRecord &device_size,
              FILE *out,
              DmSyncMeta &meta,
              uint32_t &entries_out,
              DmSyncError *out_err,
              size_t enum_name_budget,
              DmSyncPumpCallback pump_cb,
              void *pump_ctx) {
    PackState st;
    sha256_init(st.sha);
    st.out = out;
    st.meta = &meta;
    st.name_budget = enum_name_budget;
    st.pump_cb = pump_cb;
    st.pump_ctx = pump_ctx;

    // Remove redundant has_entries pre-scan: walk each mounted root directly and abort on any opendir/readdir/budget error.
    if (!save_dir.empty()) {
        uint32_t before_entries = st.entries;
        if (!walk_dir(st, save_dir, "save", 0)) {
            set_err(out_err, st.err == DmSyncError::None ? DmSyncError::IoError : st.err);
            return false;
        }
        if (st.entries > before_entries) meta.has_user_entries = true;
    }
    if (!device_dir.empty()) {
        uint32_t before_entries = st.entries;
        if (!walk_dir(st, device_dir, "save_device", 0)) {
            set_err(out_err, st.err == DmSyncError::None ? DmSyncError::IoError : st.err);
            return false;
        }
        if (st.entries > before_entries) meta.has_device_entries = true;
    }

    // Match engine/dm/host/save_sync.c: include .size quota records only when regular files exist
    if (meta.files > 0) {
        if (!save_dir.empty() && !pack_size_entry(st, "save.size", save_size)) {
            set_err(out_err, st.err == DmSyncError::None ? DmSyncError::IoError : st.err);
            return false;
        }
        if (!device_dir.empty() && !pack_size_entry(st, "save_device.size", device_size)) {
            set_err(out_err, st.err == DmSyncError::None ? DmSyncError::IoError : st.err);
            return false;
        }
    }

    uint8_t digest[32];
    sha256_final(st.sha, digest);
    if (meta.files > 0) {
        meta.hash = bytes_to_lower_hex(digest, 16);
    } else {
        meta.hash.clear();
    }
    entries_out = st.entries;
    set_err(out_err, DmSyncError::None);
    return true;
}

// Apply per-level directory guest-name mappings while validating duplicate targets, type conflicts, and memory budget.
struct PathMapper {
    std::unordered_map<std::string, std::string> dir_map;
    std::unordered_set<std::string> dir_targets;
    std::unordered_set<std::string> file_targets;
    std::unordered_set<std::string> seen_source_paths;
    size_t used_bytes = 0;
    size_t budget = kMaxUnpackMetaBytes;

    bool charge(size_t bytes) {
        if (bytes > budget || used_bytes > budget - bytes) return false;
        used_bytes += bytes;
        return true;
    }

    // Resolve archive rel_path (e.g. "save/alias/sub/file") using recorded parent mappings and optional guest_name.
    bool resolve_and_register(const std::string &rel_path,
                              uint8_t kind,
                              const std::string &guest_name,
                              std::string &out_final_rel,
                              DmSyncError &out_err) {
        out_final_rel.clear();
        if (!seen_source_paths.insert(rel_path).second) {
            out_err = DmSyncError::DuplicateOrConflict;
            return false;
        }
        if (!charge(rel_path.size() + 48)) {
            out_err = DmSyncError::BudgetExceeded;
            return false;
        }

        // Split root prefix ("save" or "save_device") and path segments
        size_t first_slash = rel_path.find('/');
        if (first_slash == std::string::npos) {
            out_err = DmSyncError::CorruptArchive;
            return false;
        }
        std::string root = rel_path.substr(0, first_slash);
        std::string src_prefix = root;
        std::string dst_prefix = root;

        size_t pos = first_slash + 1;
        while (pos < rel_path.size()) {
            size_t next = rel_path.find('/', pos);
            bool is_last = (next == std::string::npos);
            std::string seg = is_last ? rel_path.substr(pos) : rel_path.substr(pos, next - pos);
            src_prefix.push_back('/');
            src_prefix += seg;

            if (!is_last) {
                auto it = dir_map.find(src_prefix);
                if (it != dir_map.end()) {
                    dst_prefix = it->second;
                } else {
                    dst_prefix.push_back('/');
                    dst_prefix += seg;
                }
                // Parent path must never collide with an existing file
                if (file_targets.find(dst_prefix) != file_targets.end()) {
                    out_err = DmSyncError::DuplicateOrConflict;
                    return false;
                }
                if (dir_targets.insert(dst_prefix).second) {
                    if (!charge(dst_prefix.size() + 48)) {
                        out_err = DmSyncError::BudgetExceeded;
                        return false;
                    }
                }
            } else {
                const std::string &final_seg = guest_name.empty() ? seg : guest_name;
                dst_prefix.push_back('/');
                dst_prefix += final_seg;

                if (kind == 1) {
                    // Directories cannot collide with files, fold distinct source paths into an existing dir, or be declared twice
                    if (file_targets.find(dst_prefix) != file_targets.end() ||
                        dir_targets.find(dst_prefix) != dir_targets.end()) {
                        out_err = DmSyncError::DuplicateOrConflict;
                        return false;
                    }
                    if (!charge(src_prefix.size() + dst_prefix.size() * 2 + 128)) {
                        out_err = DmSyncError::BudgetExceeded;
                        return false;
                    }
                    dir_targets.insert(dst_prefix);
                    dir_map[src_prefix] = dst_prefix;
                } else {
                    // Files cannot collide with existing files or directories
                    if (file_targets.find(dst_prefix) != file_targets.end() ||
                        dir_targets.find(dst_prefix) != dir_targets.end()) {
                        out_err = DmSyncError::DuplicateOrConflict;
                        return false;
                    }
                    if (!charge(dst_prefix.size() + 48)) {
                        out_err = DmSyncError::BudgetExceeded;
                        return false;
                    }
                    file_targets.insert(dst_prefix);
                }
            }

            if (is_last) break;
            pos = next + 1;
        }

        out_final_rel = dst_prefix;
        return true;
    }
};

bool clear_directory_bounded_impl(const std::string &dir,
                                  int depth,
                                  DmSyncPumpCallback pump_cb,
                                  void *pump_ctx,
                                  DmSyncError *out_err) {
    if (depth > 64) {
        set_err(out_err, DmSyncError::BudgetExceeded);
        return false;
    }
    for (;;) {
        if (pump_cb && !pump_cb(pump_ctx)) {
            set_err(out_err, DmSyncError::Aborted);
            return false;
        }
        DIR *d = opendir(dir.c_str());
        if (!d) {
            set_err(out_err, DmSyncError::IoError);
            return false;
        }

        std::vector<std::string> batch;
        batch.reserve(kClearBatchMaxEntries);
        size_t batch_bytes = 0;
        bool has_more = false;
        struct dirent *e = nullptr;

        for (;;) {
            errno = 0;
            e = readdir(d);
            if (e == nullptr) {
                if (errno != 0) {
                    closedir(d);
                    set_err(out_err, DmSyncError::IoError);
                    return false;
                }
                break;
            }
            if (std::strcmp(e->d_name, ".") == 0 || std::strcmp(e->d_name, "..") == 0) continue;
            size_t nlen = std::strlen(e->d_name);
            if (!batch.empty() && (batch.size() >= kClearBatchMaxEntries || batch_bytes + nlen > kClearBatchMaxBytes)) {
                has_more = true;
                break;
            }
            batch.emplace_back(e->d_name, nlen);
            batch_bytes += nlen;
        }
        if (closedir(d) != 0) {
            set_err(out_err, DmSyncError::IoError);
            return false;
        }

        if (batch.empty()) {
            set_err(out_err, DmSyncError::None);
            return true;
        }

        size_t removed = 0;
        for (const auto &name : batch) {
            std::string child = (dir.back() == '/') ? (dir + name) : (dir + "/" + name);
            struct stat sb{};
            if (lstat(child.c_str(), &sb) != 0) {
                set_err(out_err, DmSyncError::IoError);
                return false;
            }
            if (S_ISDIR(sb.st_mode)) {
                if (!clear_directory_bounded_impl(child, depth + 1, pump_cb, pump_ctx, out_err)) return false;
                if (rmdir(child.c_str()) != 0) {
                    set_err(out_err, DmSyncError::IoError);
                    return false;
                }
            } else {
                if (unlink(child.c_str()) != 0) {
                    set_err(out_err, DmSyncError::IoError);
                    return false;
                }
            }
            ++removed;
        }
        if (removed == 0) {
            set_err(out_err, DmSyncError::IoError);
            return false;
        }
        if (!has_more) {
            continue;
        }
    }
}

} // namespace

bool dmsync_is_valid_guest_name(const std::string &name) {
    if (name.empty() || name.size() > 1024) return false;
    if (name == "." || name == "..") return false;
    if (is_ignored_save_name(name.data(), name.size())) return false;
    for (char c : name) {
        if (c == '\0' || c == '/' || c == '\\' || c == ':') return false;
    }
    return true;
}

bool dmsync_clear_directory_bounded(const std::string &dir,
                                    DmSyncPumpCallback pump_cb,
                                    void *pump_ctx,
                                    DmSyncError *out_err) {
    if (dir.empty()) {
        set_err(out_err, DmSyncError::IoError);
        return false;
    }
    return clear_directory_bounded_impl(dir, 0, pump_cb, pump_ctx, out_err);
}

bool dmsync_parse_size_record(const char *buf, size_t len, int64_t &size_out, int64_t &journal_out) {
    if (len == 0 || len >= 128 || std::memchr(buf, 0, len) != nullptr) return false;
    char tmp[128];
    std::memcpy(tmp, buf, len);
    tmp[len] = '\0';

    char *p = tmp;
    char *end = nullptr;
    errno = 0;
    long long s = std::strtoll(p, &end, 10);
    if (errno == ERANGE || end == p || s <= 0 || !std::isspace(static_cast<unsigned char>(*end))) return false;
    p = end;
    errno = 0;
    long long j = std::strtoll(p, &end, 10);
    if (errno == ERANGE || end == p || j < 0) return false;
    while (std::isspace(static_cast<unsigned char>(*end))) ++end;
    if (*end != '\0') return false;

    size_out = static_cast<int64_t>(s);
    journal_out = static_cast<int64_t>(j);
    return true;
}

bool dmsync_scan_roots(const std::string &save_dir,
                       const std::string &device_dir,
                       const SizeRecord &save_size,
                       const SizeRecord &device_size,
                       DmSyncMeta &out_meta,
                       DmSyncError *out_err,
                       size_t enum_name_budget,
                       DmSyncPumpCallback pump_cb,
                       void *pump_ctx) {
    out_meta = DmSyncMeta{};
    uint32_t entries = 0;
    return run_pack(save_dir, device_dir, save_size, device_size, nullptr, out_meta, entries, out_err,
                    enum_name_budget, pump_cb, pump_ctx);
}

bool dmsync_pack_roots(const std::string &save_dir,
                       const std::string &device_dir,
                       const SizeRecord &save_size,
                       const SizeRecord &device_size,
                       const std::string &title_id,
                       const std::string &device_name,
                       const std::string &out_bundle_path,
                       DmSyncMeta &out_meta,
                       int64_t fallback_saved,
                       DmSyncError *out_err,
                       size_t enum_name_budget,
                       DmSyncPumpCallback pump_cb,
                       void *pump_ctx) {
    out_meta = DmSyncMeta{};
    out_meta.title_id = upper_ascii(title_id);
    out_meta.device = device_name;

    FILE *f = std::fopen(out_bundle_path.c_str(), "wb");
    if (!f) {
        set_err(out_err, DmSyncError::IoError);
        return false;
    }

    uint8_t hdr[kHeaderBytes] = {};
    if (std::fwrite(hdr, 1, kHeaderBytes, f) != kHeaderBytes) {
        std::fclose(f);
        std::remove(out_bundle_path.c_str());
        set_err(out_err, DmSyncError::IoError);
        return false;
    }

    uint32_t entries = 0;
    if (!run_pack(save_dir, device_dir, save_size, device_size, f, out_meta, entries, out_err,
                  enum_name_budget, pump_cb, pump_ctx)) {
        std::fclose(f);
        std::remove(out_bundle_path.c_str());
        return false;
    }
    if (std::fwrite(kEndMarker, 1, sizeof(kEndMarker), f) != sizeof(kEndMarker)) {
        std::fclose(f);
        std::remove(out_bundle_path.c_str());
        set_err(out_err, DmSyncError::IoError);
        return false;
    }

    // EXT-01: Use max(extraData.timestamp, fileMtime) consistently with query_title_save so QUERY and PULL agree.
    // B11: Fall back to container fallback_saved only when the archive lacks a valid logical save time (out_meta.saved <= 0),
    // avoiding overwriting original logical timestamps with Switch container write times.
    if (out_meta.files > 0 && out_meta.saved <= 0 && fallback_saved > 0) {
        out_meta.saved = fallback_saved;
    }

    std::memcpy(hdr, kMagic, 8);
    put_le32(hdr + 8, 1);
    put_le32(hdr + 12, entries);
    if (!out_meta.hash.empty()) {
        std::memcpy(hdr + 16, out_meta.hash.data(), std::min<size_t>(32, out_meta.hash.size()));
    }
    put_le64(hdr + 48, static_cast<uint64_t>(out_meta.saved));
    std::memcpy(hdr + 56, out_meta.title_id.data(), std::min<size_t>(23, out_meta.title_id.size()));
    std::memcpy(hdr + 80, out_meta.device.data(), std::min<size_t>(63, out_meta.device.size()));

    bool seek_write_ok = (std::fseek(f, 0, SEEK_SET) == 0 &&
                          std::fwrite(hdr, 1, kHeaderBytes, f) == kHeaderBytes);
    bool flush_ok = (std::fflush(f) == 0);
    bool close_ok = (std::fclose(f) == 0);
    if (!seek_write_ok || !flush_ok || !close_ok) {
        std::remove(out_bundle_path.c_str());
        set_err(out_err, DmSyncError::IoError);
        return false;
    }
    set_err(out_err, DmSyncError::None);
    return true;
}

bool dmsync_verify_and_unpack(const std::string &bundle_path,
                              const std::string &expected_title_id,
                              const std::string &save_dir,
                              const std::string &device_dir,
                              DmSyncMeta &out_meta,
                              DmSyncError *out_err,
                              bool allow_partial_unpack,
                              size_t unpack_meta_budget,
                              DmSyncPumpCallback pump_cb,
                              void *pump_ctx,
                              bool allow_internal_backup_names,
                              std::string *out_diag) {
    out_meta = DmSyncMeta{};
    set_err(out_err, DmSyncError::None);
    if (out_diag) out_diag->clear();
    FILE *f = std::fopen(bundle_path.c_str(), "rb");
    if (!f) {
        set_err(out_err, DmSyncError::IoError);
        return false;
    }

    uint8_t hdr[kHeaderBytes];
    if (std::fread(hdr, 1, kHeaderBytes, f) != kHeaderBytes || std::memcmp(hdr, kMagic, 8) != 0) {
        std::fclose(f);
        set_err(out_err, DmSyncError::CorruptArchive);
        return false;
    }

    uint32_t version = get_le32(hdr + 8);
    uint32_t entry_count = get_le32(hdr + 12);
    if (version != 1 || entry_count > kMaxArchiveEntries) {
        std::fclose(f);
        set_err(out_err, DmSyncError::CorruptArchive);
        return false;
    }

    char want_hash_c[33] = {};
    std::memcpy(want_hash_c, hdr + 16, 32);
    std::string want_hash(want_hash_c);
    if (!want_hash.empty() && !is_lower_hex32(want_hash)) {
        std::fclose(f);
        set_err(out_err, DmSyncError::CorruptArchive);
        return false;
    }

    out_meta.saved = static_cast<int64_t>(get_le64(hdr + 48));
    char title_c[24] = {};
    std::memcpy(title_c, hdr + 56, 23);
    out_meta.title_id = upper_ascii(title_c);
    char device_c[64] = {};
    std::memcpy(device_c, hdr + 80, 63);
    out_meta.device = device_c;

    if (!expected_title_id.empty() && !out_meta.title_id.empty() &&
        upper_ascii(expected_title_id) != out_meta.title_id) {
        std::fclose(f);
        set_err(out_err, DmSyncError::TitleMismatch);
        return false;
    }

    Sha256Context sha;
    sha256_init(sha);
    uint64_t used_bytes = 0;
    unsigned seen_size = 0;
    PathMapper mapper;
    mapper.budget = unpack_meta_budget;
    const bool is_unpacking = !save_dir.empty() || !device_dir.empty();

    for (uint32_t i = 0; i < entry_count; ++i) {
        uint8_t eh[kEntryHeaderBytes];
        if (std::fread(eh, 1, kEntryHeaderBytes, f) != kEntryHeaderBytes) {
            std::fclose(f);
            set_err(out_err, DmSyncError::CorruptArchive);
            return false;
        }
        uint8_t kind = eh[0];
        uint16_t pl = get_le16(eh + 2);
        uint16_t gl = get_le16(eh + 4);
        uint64_t size = get_le64(eh + 8);
        int64_t mtime = static_cast<int64_t>(get_le64(eh + 16));

        if ((kind != 1 && kind != 2 && kind != 3) || pl == 0 || pl >= 1024 || gl > 1024) {
            std::fclose(f);
            set_err(out_err, DmSyncError::CorruptArchive);
            return false;
        }
        if (kind == 1 && size != 0) {
            std::fclose(f);
            set_err(out_err, DmSyncError::CorruptArchive);
            return false;
        }
        if (kind == 3 && (gl != 0 || size == 0 || size >= 128)) {
            std::fclose(f);
            set_err(out_err, DmSyncError::CorruptArchive);
            return false;
        }
        if (kind == 2 && size > kMaxArchiveBytes - used_bytes) {
            std::fclose(f);
            set_err(out_err, DmSyncError::BudgetExceeded);
            return false;
        }

        std::string rel_path(pl, '\0');
        if (std::fread(&rel_path[0], 1, pl, f) != pl || rel_path.find('\0') != std::string::npos) {
            std::fclose(f);
            set_err(out_err, DmSyncError::CorruptArchive);
            return false;
        }
        uint8_t guest[1024];
        if (gl > 0 && std::fread(guest, 1, gl, f) != gl) {
            std::fclose(f);
            set_err(out_err, DmSyncError::CorruptArchive);
            return false;
        }

        if (kind == 3) {
            int si = (rel_path == "save.size") ? 0 : (rel_path == "save_device.size" ? 1 : -1);
            if (si < 0 || (seen_size & (1u << si)) != 0) {
                std::fclose(f);
                set_err(out_err, DmSyncError::CorruptArchive);
                return false;
            }
            char sbuf[128];
            if (std::fread(sbuf, 1, static_cast<size_t>(size), f) != static_cast<size_t>(size)) {
                std::fclose(f);
                set_err(out_err, DmSyncError::CorruptArchive);
                return false;
            }
            int64_t ps = 0, pj = 0;
            if (!dmsync_parse_size_record(sbuf, static_cast<size_t>(size), ps, pj)) {
                std::fclose(f);
                set_err(out_err, DmSyncError::CorruptArchive);
                return false;
            }
            seen_size |= (1u << si);
            out_meta.has_size_record = true;
            SizeRecord rec{};
            rec.present = true;
            rec.data_size = ps;
            rec.journal_size = pj;
            rec.mtime = mtime;
            if (si == 0) out_meta.save_size = rec;
            else out_meta.device_size = rec;

            sha256_update(sha, eh, 16);
            sha256_update(sha, rel_path.data(), pl);
            sha256_update(sha, sbuf, static_cast<size_t>(size));
            continue;
        }

        if (!is_safe_archive_path(rel_path, allow_internal_backup_names)) {
            std::fclose(f);
            set_err(out_err, DmSyncError::CorruptArchive);
            return false;
        }

        std::string guest_name;
        if (gl > 0) {
            out_meta.has_guest_names = true;
            guest_name.assign(reinterpret_cast<const char *>(guest), gl);
            if (!dmsync_is_valid_guest_name(guest_name)) {
                std::fclose(f);
                set_err(out_err, DmSyncError::InvalidGuestName);
                return false;
            }
        }
        if (pump_cb && !pump_cb(pump_ctx)) {
            std::fclose(f);
            set_err(out_err, DmSyncError::Aborted);
            return false;
        }

        // Build per-level path mappings and check duplicate/type conflicts during verification even when not unpacking.
        std::string final_rel;
        DmSyncError map_err = DmSyncError::None;
        if (!mapper.resolve_and_register(rel_path, kind, guest_name, final_rel, map_err)) {
            std::fclose(f);
            set_err(out_err, map_err);
            return false;
        }

        sha256_update(sha, eh, 16);
        sha256_update(sha, rel_path.data(), pl);
        if (gl > 0) sha256_update(sha, guest, gl);

        int out_fd = -1;
        std::string target_root;
        std::string final_sub;
        bool is_user_entry = false;
        bool is_device_entry = false;
        if (final_rel.rfind("save/", 0) == 0) {
            out_meta.has_user_entries = true;
            is_user_entry = true;
            target_root = save_dir;
            final_sub = final_rel.substr(5);
        } else if (final_rel.rfind("save_device/", 0) == 0) {
            out_meta.has_device_entries = true;
            is_device_entry = true;
            target_root = device_dir;
            final_sub = final_rel.substr(12);
        }

        // In unpack mode, refuse to silently drop data if a container root is missing (unless partial rollback unpack is requested).
        if (is_unpacking && target_root.empty() && !allow_partial_unpack) {
            std::fclose(f);
            set_err(out_err, DmSyncError::MissingTargetRoot);
            return false;
        }

        std::string dest;
        if (!target_root.empty()) {
            dest = (target_root.back() == '/') ? (target_root + final_sub) : (target_root + "/" + final_sub);
            if (kind == 1) {
                errno = 0;
                if (!mkdirs(dest)) {
                    int saved_errno = errno;
                    if (out_diag) *out_diag = format_unpack_diag("mkdir", dest, DmSyncError::IoError, saved_errno);
                    std::fclose(f);
                    set_err(out_err, DmSyncError::IoError);
                    return false;
                }
            } else {
                size_t slash = dest.rfind('/');
                if (slash != std::string::npos) {
                    std::string parent = (slash > 0 && dest[slash - 1] == ':')
                        ? dest.substr(0, slash + 1)
                        : dest.substr(0, slash);
                    errno = 0;
                    if (!mkdirs(parent)) {
                        int saved_errno = errno;
                        if (out_diag) *out_diag = format_unpack_diag("mkdir_parent", parent, DmSyncError::IoError, saved_errno);
                        std::fclose(f);
                        set_err(out_err, DmSyncError::IoError);
                        return false;
                    }
                }
                // Create files exclusively (O_CREAT | O_EXCL) so duplicate targets can never be silently truncated.
                // On Switch fsdev, pre-allocate non-empty files with fsdevCreateFile to avoid repeated fsFileSetSize
                // calls per 16 KiB chunk, which can exhaust the save journal mapping table (2002-6706).
#ifdef __SWITCH__
                if (size > 0 && dest.find(":/") != std::string::npos) {
                    Result create_rc = fsdevCreateFile(dest.c_str(), static_cast<size_t>(size), 0);
                    if (R_FAILED(create_rc)) {
                        DmSyncError create_err = (R_MODULE(create_rc) == 2 && R_DESCRIPTION(create_rc) == 2)
                            ? DmSyncError::DuplicateOrConflict
                            : DmSyncError::IoError;
                        if (out_diag) {
                            char buf[256];
                            std::snprintf(buf, sizeof(buf), "step=create_file path=%s err=%d fs=0x%x",
                                          dest.c_str(), static_cast<int>(create_err), static_cast<unsigned int>(create_rc));
                            *out_diag = buf;
                        }
                        std::fclose(f);
                        set_err(out_err, create_err);
                        return false;
                    }
                    errno = 0;
                    out_fd = open(dest.c_str(), O_WRONLY, 0644);
                } else {
                    errno = 0;
                    out_fd = open(dest.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0644);
                }
#else
                errno = 0;
                out_fd = open(dest.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0644);
#endif
                if (out_fd < 0) {
                    int saved_errno = errno;
                    DmSyncError open_err = (saved_errno == EEXIST) ? DmSyncError::DuplicateOrConflict : DmSyncError::IoError;
                    if (out_diag) *out_diag = format_unpack_diag("open", dest, open_err, saved_errno);
                    std::fclose(f);
                    set_err(out_err, open_err);
                    return false;
                }
            }
        }

        uint64_t remaining = size;
        size_t pumped_bytes = 0;
        while (remaining > 0) {
            size_t step = remaining < sizeof(g_dmsync_io_buf) ? static_cast<size_t>(remaining) : sizeof(g_dmsync_io_buf);
            errno = 0;
            if (std::fread(g_dmsync_io_buf, 1, step, f) != step) {
                int saved_errno = errno;
                if (out_diag) {
                    *out_diag = format_unpack_diag("fread", dest.empty() ? rel_path : dest, DmSyncError::CorruptArchive, saved_errno);
                }
                if (out_fd >= 0) close(out_fd);
                std::fclose(f);
                set_err(out_err, DmSyncError::CorruptArchive);
                return false;
            }
            sha256_update(sha, g_dmsync_io_buf, step);
            if (out_fd >= 0) {
                errno = 0;
                if (!write_all_fd(out_fd, g_dmsync_io_buf, step)) {
                    int saved_errno = errno;
                    if (out_diag) *out_diag = format_unpack_diag("write", dest, DmSyncError::IoError, saved_errno);
                    close(out_fd);
                    std::fclose(f);
                    set_err(out_err, DmSyncError::IoError);
                    return false;
                }
            }
            remaining -= step;
            pumped_bytes += step;
            if (pump_cb && pumped_bytes >= 64 * 1024) {
                pumped_bytes = 0;
                if (!pump_cb(pump_ctx)) {
                    if (out_fd >= 0) close(out_fd);
                    std::fclose(f);
                    set_err(out_err, DmSyncError::Aborted);
                    return false;
                }
            }
        }
        if (out_fd >= 0) {
            errno = 0;
            if (close(out_fd) != 0) {
                int saved_errno = errno;
                if (out_diag) *out_diag = format_unpack_diag("close", dest, DmSyncError::IoError, saved_errno);
                std::fclose(f);
                set_err(out_err, DmSyncError::IoError);
                return false;
            }
        }
        if (kind == 2) {
            out_meta.files++;
            used_bytes += size;
            if (is_user_entry) {
                out_meta.user_files++;
                out_meta.user_bytes += size;
            } else if (is_device_entry) {
                out_meta.device_files++;
                out_meta.device_bytes += size;
            }
        }
    }

    if (seen_size != 0 && out_meta.files == 0) {
        std::fclose(f);
        set_err(out_err, DmSyncError::CorruptArchive);
        return false;
    }

    uint8_t end_buf[sizeof(kEndMarker)];
    if (std::fread(end_buf, 1, sizeof(end_buf), f) != sizeof(end_buf) ||
        std::memcmp(end_buf, kEndMarker, sizeof(end_buf)) != 0) {
        std::fclose(f);
        set_err(out_err, DmSyncError::CorruptArchive);
        return false;
    }
    if (std::fgetc(f) != EOF) {
        std::fclose(f);
        set_err(out_err, DmSyncError::CorruptArchive);
        return false;
    }
    std::fclose(f);

    uint8_t digest[32];
    sha256_final(sha, digest);
    std::string computed = (out_meta.files > 0) ? bytes_to_lower_hex(digest, 16) : std::string();
    if (computed != want_hash) {
        set_err(out_err, DmSyncError::CorruptArchive);
        return false;
    }

    out_meta.hash = computed;
    out_meta.bytes = used_bytes;
    set_err(out_err, DmSyncError::None);
    return true;
}

} // namespace nxsync
