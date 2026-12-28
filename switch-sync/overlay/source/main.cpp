#define TESLA_INIT_IMPL
#include <tesla.hpp>

#include <switch.h>

#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

extern "C" void __libnx_init_time(void);

namespace {

constexpr u64 kSysmoduleTitleId = 0x4200000000535359ULL;
constexpr int64_t kMinValidUnixEpoch = 1500000000LL;
constexpr u32 kTimeRefreshIntervalFrames = 300; // Refresh system time/TZ every ~5s to follow runtime TZ changes
constexpr char kStatusJsonPath[] = "sdmc:/config/nxsync/status.json";
constexpr char kPairRequestPath[] = "sdmc:/config/nxsync/pair_request.json";
constexpr char kPairResponsePath[] = "sdmc:/config/nxsync/pair_response";
constexpr char kRequestPath[] = "sdmc:/config/nxsync/request";
constexpr char kBoot2Dir[] = "sdmc:/atmosphere/contents/4200000000535359/flags";
constexpr char kBoot2FlagPath[] = "sdmc:/atmosphere/contents/4200000000535359/flags/boot2.flag";

bool g_is_chinese = false;

inline const char *tr(const char *zh, const char *en) {
    return g_is_chinese ? zh : en;
}

// B18: Follow system language (Chinese for Simplified/Traditional, English otherwise).
bool detect_system_is_chinese() {
    u64 lang_code = 0;
    SetLanguage lang = SetLanguage_ENUS;
    if (R_FAILED(setInitialize())) return false;
    if (R_SUCCEEDED(setGetSystemLanguage(&lang_code))) {
        (void)setMakeLanguage(lang_code, &lang);
    }
    setExit();
    return lang == SetLanguage_ZHCN ||
           lang == SetLanguage_ZHTW ||
           lang == SetLanguage_ZHHANS ||
           lang == SetLanguage_ZHHANT;
}

// B18: Initialize and refresh system time and POSIX TZ (clear old TZ before __libnx_init_time for libtesla and runtime TZ changes).
void refresh_system_time_and_tz() {
    if (R_SUCCEEDED(timeInitialize())) {
        unsetenv("TZ");
        __libnx_init_time();
        tzset();
        timeExit();
    }
}

struct OverlayStatus {
    bool process_running = false;
    bool status_loaded = false;
    bool online = false;
    bool listening = false;
    bool waking_delay = false;
    bool paused = false;
    bool has_link_key = false;
    bool pair_pending = false;
    std::string device_id = "-";
    std::string device_name;
    std::string ip = "-";
    std::string running_title;
    std::string last_action = "-";
    std::string last_title = "-";
    std::string last_result = "-";
    std::string sync_phase;
    int64_t last_sync_time = 0;
};

struct PendingPairRequest {
    bool valid = false;
    std::string request_id;
    std::string client_name;
    std::string client_platform;
    std::string pin_code;
    int64_t expires_at = 0;
    int64_t ttl_sec = 90;
};

bool file_exists(const char *path) {
    struct stat st{};
    return stat(path, &st) == 0;
}

bool read_file_text(const char *path, std::string &out) {
    FILE *f = std::fopen(path, "rb");
    if (!f) return false;
    out.clear();
    char buf[256];
    size_t n = 0;
    while ((n = std::fread(buf, 1, sizeof(buf), f)) > 0 && out.size() < 4096) {
        out.append(buf, n);
    }
    std::fclose(f);
    return true;
}

bool write_file_atomic(const char *path, const std::string &cmd) {
    mkdir("sdmc:/config", 0755);
    mkdir("sdmc:/config/nxsync", 0755);
    std::string tmp = std::string(path) + ".tmp";
    FILE *f = std::fopen(tmp.c_str(), "wb");
    if (!f) return false;
    bool write_ok = (std::fwrite(cmd.data(), 1, cmd.size(), f) == cmd.size() && std::fputc('\n', f) != EOF);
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

bool write_request_command(const std::string &cmd) {
    return write_file_atomic(kRequestPath, cmd);
}

// M-6: Write pairing confirm/reject to a dedicated mailbox so it never races sync/pause/resume.
bool write_pair_response(const std::string &cmd) {
    return write_file_atomic(kPairResponsePath, cmd);
}

// B-2: Key-position-aware top-level JSON parser (skips strings and escapes so client_name cannot spoof "pin_code":).
bool parse_json_string_at(const std::string &json, size_t start, std::string &out, size_t &next_pos) {
    if (start >= json.size() || json[start] != '"') return false;
    std::string res;
    size_t i = start + 1;
    while (i < json.size()) {
        char c = json[i++];
        if (c == '"') {
            out = std::move(res);
            next_pos = i;
            return true;
        }
        if (c == '\\') {
            if (i >= json.size()) return false;
            char esc = json[i++];
            switch (esc) {
                case '"': res.push_back('"'); break;
                case '\\': res.push_back('\\'); break;
                case '/': res.push_back('/'); break;
                case 'b': res.push_back('\b'); break;
                case 'f': res.push_back('\f'); break;
                case 'n': res.push_back('\n'); break;
                case 'r': res.push_back('\r'); break;
                case 't': res.push_back('\t'); break;
                default: res.push_back(esc); break;
            }
        } else {
            res.push_back(c);
        }
    }
    return false;
}

bool is_value_boundary(const std::string &json, size_t pos) {
    if (pos >= json.size()) return true;
    unsigned char c = static_cast<unsigned char>(json[pos]);
    return std::isspace(c) || c == ',' || c == '}' || c == ']';
}

size_t find_top_level_key_value(const std::string &json, const char *key) {
    size_t i = 0;
    int brace_depth = 0;
    int bracket_depth = 0;
    while (i < json.size()) {
        char c = json[i];
        if (c == '{') { ++brace_depth; ++i; continue; }
        if (c == '}') { if (brace_depth > 0) --brace_depth; ++i; continue; }
        if (c == '[') { ++bracket_depth; ++i; continue; }
        if (c == ']') { if (bracket_depth > 0) --bracket_depth; ++i; continue; }
        if (c == '"') {
            std::string parsed;
            size_t next = 0;
            if (!parse_json_string_at(json, i, parsed, next)) return std::string::npos;
            size_t p = next;
            while (p < json.size() && std::isspace(static_cast<unsigned char>(json[p]))) ++p;
            if (p < json.size() && json[p] == ':') {
                ++p;
                while (p < json.size() && std::isspace(static_cast<unsigned char>(json[p]))) ++p;
                if (brace_depth == 1 && bracket_depth == 0 && parsed == key) {
                    return p;
                }
                i = p;
            } else {
                i = next;
            }
            continue;
        }
        ++i;
    }
    return std::string::npos;
}

bool extract_json_bool(const std::string &json, const char *key, bool fallback = false) {
    size_t p = find_top_level_key_value(json, key);
    if (p == std::string::npos) return fallback;
    if (json.compare(p, 4, "true") == 0 && is_value_boundary(json, p + 4)) return true;
    if (json.compare(p, 5, "false") == 0 && is_value_boundary(json, p + 5)) return false;
    return fallback;
}

int64_t extract_json_int64(const std::string &json, const char *key, int64_t fallback = 0) {
    size_t p = find_top_level_key_value(json, key);
    if (p == std::string::npos || p >= json.size()) return fallback;
    if (!std::isdigit(static_cast<unsigned char>(json[p]))) return fallback;
    char *end = nullptr;
    long long v = std::strtoll(json.c_str() + p, &end, 10);
    if (end == json.c_str() + p) return fallback;
    size_t end_pos = static_cast<size_t>(end - json.c_str());
    if (!is_value_boundary(json, end_pos)) return fallback;
    return static_cast<int64_t>(v);
}

std::string extract_json_string(const std::string &json, const char *key, const char *fallback = "") {
    size_t p = find_top_level_key_value(json, key);
    if (p == std::string::npos) return fallback;
    std::string out;
    size_t next = 0;
    if (!parse_json_string_at(json, p, out, next)) return fallback;
    return out;
}

// Truncate display text on UTF-8 character boundaries to avoid garbled clipping in the narrow Tesla overlay.
std::string truncate_utf8_display(const std::string &in, size_t max_chars) {
    std::string out;
    size_t count = 0;
    size_t i = 0;
    while (i < in.size() && count < max_chars) {
        unsigned char c = static_cast<unsigned char>(in[i]);
        size_t len = 1;
        if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        if (i + len > in.size()) break;
        out.append(in, i, len);
        i += len;
        ++count;
    }
    if (i < in.size()) out += "...";
    return out;
}

bool is_all_digits(const std::string &s) {
    if (s.empty()) return false;
    for (unsigned char c : s) {
        if (c < '0' || c > '9') return false;
    }
    return true;
}

PendingPairRequest load_pending_pair_request() {
    PendingPairRequest req{};
    std::string json;
    if (!read_file_text(kPairRequestPath, json)) return req;
    req.request_id = extract_json_string(json, "request_id", "");
    req.client_name = extract_json_string(json, "client_name", "NX2Apple Device");
    req.client_platform = extract_json_string(json, "client_platform", "Apple");
    req.pin_code = extract_json_string(json, "pin_code", "");
    req.expires_at = extract_json_int64(json, "expires_at", 0);
    req.ttl_sec = extract_json_int64(json, "ttl_sec", 90);
    if (req.request_id.size() < 16 || req.pin_code.size() != 6 || !is_all_digits(req.pin_code)) {
        return PendingPairRequest{};
    }
    // B18: Run wall-clock expiration guard only when the clock holds a valid Unix epoch (not boot uptime).
    int64_t now = static_cast<int64_t>(std::time(nullptr));
    if (req.expires_at >= kMinValidUnixEpoch && now >= kMinValidUnixEpoch && now > req.expires_at + 10) {
        return PendingPairRequest{};
    }
    req.valid = true;
    return req;
}

std::string format_pin_spaced(const std::string &pin) {
    if (pin.size() == 6) {
        return pin.substr(0, 3) + "  " + pin.substr(3, 3);
    }
    return pin;
}

bool is_sysmodule_running() {
    u64 pid = 0;
    return R_SUCCEEDED(pmdmntGetProcessId(&pid, kSysmoduleTitleId)) && pid != 0;
}

bool start_sysmodule() {
    if (is_sysmodule_running()) return true;
    NcmProgramLocation loc{};
    loc.program_id = kSysmoduleTitleId;
    loc.storageID = NcmStorageId_None;
    u64 pid = 0;
    return R_SUCCEEDED(pmshellLaunchProgram(0, &loc, &pid));
}

bool stop_sysmodule() {
    if (!is_sysmodule_running()) return true;
    return R_SUCCEEDED(pmshellTerminateProgram(kSysmoduleTitleId));
}

bool toggle_boot2_flag(bool enable) {
    if (enable) {
        mkdir("sdmc:/atmosphere", 0755);
        mkdir("sdmc:/atmosphere/contents", 0755);
        mkdir("sdmc:/atmosphere/contents/4200000000535359", 0755);
        mkdir(kBoot2Dir, 0755);
        FILE *f = std::fopen(kBoot2FlagPath, "wb");
        if (!f) return false;
        std::fclose(f);
        return true;
    }
    return std::remove(kBoot2FlagPath) == 0 || !file_exists(kBoot2FlagPath);
}

OverlayStatus load_status() {
    OverlayStatus st{};
    st.process_running = is_sysmodule_running();
    std::string json;
    if (read_file_text(kStatusJsonPath, json)) {
        st.status_loaded = true;
        st.online = extract_json_bool(json, "online", false);
        st.listening = extract_json_bool(json, "listening", false);
        st.waking_delay = extract_json_bool(json, "waking_delay", false);
        st.paused = extract_json_bool(json, "paused", false);
        st.has_link_key = extract_json_bool(json, "has_link_key", false);
        st.pair_pending = extract_json_bool(json, "pair_pending", false);
        st.device_id = extract_json_string(json, "device_id", "-");
        st.device_name = extract_json_string(json, "device_name", "");
        st.ip = extract_json_string(json, "ip", "");
        st.running_title = extract_json_string(json, "running_title", "");
        st.last_action = extract_json_string(json, "last_sync_action", "-");
        st.last_title = extract_json_string(json, "last_sync_title", "-");
        st.last_result = extract_json_string(json, "last_sync_result", "-");
        st.sync_phase = extract_json_string(json, "sync_phase", "");
        st.last_sync_time = extract_json_int64(json, "last_sync_time", 0);
    }
    return st;
}

std::string format_error_short(const std::string &code) {
    if (code == "ERR_GAME_BUSY") return tr("游戏中", "Busy");
    if (code == "ERR_PAUSED") return tr("已暂停", "Paused");
    if (code == "ERR_HASH_MISMATCH") return tr("冲突", "Conflict");
    if (code == "ERR_NOT_FOUND") return tr("无存档", "Missing");
    if (code == "ERR_QUOTA_EXCEEDED") return tr("超限", "Too Large");
    if (code == "ERR_CORRUPT_ARCHIVE") return tr("损坏", "Corrupt");
    if (code == "ERR_PARTIAL_COMMIT") return tr("待恢复", "Rollback");
    if (code == "ERR_IO") return tr("读写错误", "IO Err");
    if (code == "ERR_PROTOCOL") return tr("协议错误", "Protocol");
    return truncate_utf8_display(code, 10);
}

// B18/B19: Format status lines from the Switch perspective (wire push=receive=pull, wire pull=send=push) and show backup phase.
std::string format_last_sync_status(const OverlayStatus &st) {
    if (st.sync_phase == "backup") {
        return tr("备份中...", "Backing up...");
    }
    if (st.last_action.empty() || st.last_action == "-") {
        return tr("暂无记录", "None");
    }
    const bool is_ok = (st.last_result == "ok");
    const bool has_err = (!st.last_result.empty() && st.last_result != "-" && !is_ok);
    std::string dir;
    if (st.last_action == "push") {
        // Wire push: iPhone/Mac writes to Switch (Pull from Switch view)
        dir = is_ok ? tr("拉取成功", "Pull OK")
                    : (has_err ? tr("拉取失败", "Pull Failed") : tr("拉取", "Pull"));
    } else if (st.last_action == "pull") {
        // Wire pull: Switch sends to iPhone/Mac (Push from Switch view)
        dir = is_ok ? tr("推送成功", "Push OK")
                    : (has_err ? tr("推送失败", "Push Failed") : tr("推送", "Push"));
    } else if (st.last_action == "backup") {
        dir = is_ok ? tr("备份完成", "Backup OK")
                    : (has_err ? tr("备份失败", "Backup Failed") : tr("备份", "Backup"));
    } else {
        dir = truncate_utf8_display(st.last_action, 10);
        if (is_ok) dir += tr(" 成功", " OK");
    }
    if (has_err) {
        dir += " (" + format_error_short(st.last_result) + ")";
    }
    return dir;
}

// B18/B19: Show sync time on its own line formatted in the active system TZ.
std::string format_last_sync_time(const OverlayStatus &st) {
    if (st.last_sync_time <= 0) return "-";
    std::time_t t = static_cast<std::time_t>(st.last_sync_time);
    struct tm tm_buf{};
    if (localtime_r(&t, &tm_buf) == nullptr) return "-";
    char tb[32];
    std::snprintf(tb, sizeof(tb), "%02d-%02d %02d:%02d",
                  tm_buf.tm_mon + 1, tm_buf.tm_mday, tm_buf.tm_hour, tm_buf.tm_min);
    return std::string(tb);
}

class PairCodeBannerElement : public tsl::elm::Element {
public:
    PairCodeBannerElement(std::string client_name, std::string client_platform, std::string pin_spaced)
        : client_name_(std::move(client_name)),
          client_platform_(std::move(client_platform)),
          pin_spaced_(std::move(pin_spaced)) {}

    void draw(tsl::gfx::Renderer *renderer) override {
        const s32 x = getX();
        const s32 y = getY();
        const s32 w = getWidth();
        const s32 h = getHeight();
        renderer->drawRect(x, y, w, h, a({0x2, 0x3, 0x4, 0xD}));
        std::string from_line = std::string(tr("来自：", "From: ")) + truncate_utf8_display(client_name_, 24);
        renderer->drawString(from_line.c_str(), false, x + 20, y + 28, 17, a(tsl::style::color::ColorText));
        if (!client_platform_.empty()) {
            std::string plat_line = std::string(tr("设备类型：", "Device: ")) + truncate_utf8_display(client_platform_, 24);
            renderer->drawString(plat_line.c_str(), false, x + 20, y + 50, 14, a(tsl::style::color::ColorDescription));
        }
        renderer->drawString(pin_spaced_.c_str(), false, x + 20, y + 100, 42, a(tsl::style::color::ColorHighlight));
        renderer->drawString(tr("请核对另一台设备的 6 位配对码", "Match this 6-digit code on your device"),
                             false, x + 20, y + 130, 14, a(tsl::style::color::ColorDescription));
    }

    void layout(u16 parentX, u16 parentY, u16 parentWidth, u16 parentHeight) override {
        (void)parentX;
        (void)parentY;
        (void)parentHeight;
        setBoundaries(getX(), getY(), parentWidth, 146);
    }

private:
    std::string client_name_;
    std::string client_platform_;
    std::string pin_spaced_;
};

class NXSyncPairGui : public tsl::Gui {
public:
    explicit NXSyncPairGui(PendingPairRequest req) : req_(std::move(req)) {}

    tsl::elm::Element *createUI() override {
        auto *frame = new tsl::elm::OverlayFrame(tr("配对请求", "Pair Request"), req_.client_name);
        auto *list = new tsl::elm::List();

        list->addItem(new PairCodeBannerElement(req_.client_name, req_.client_platform, format_pin_spaced(req_.pin_code)), 146);

        auto *confirm = new tsl::elm::ListItem(tr("确认配对", "Confirm Pair"));
        confirm->setClickListener([this](u64 keys) {
            if (keys & HidNpadButton_A) {
                if (!handled_) {
                    handled_ = true;
                    write_pair_response("pair_approve:" + req_.request_id);
                    tsl::goBack();
                }
                return true;
            }
            return false;
        });
        list->addItem(confirm);

        auto *reject = new tsl::elm::ListItem(tr("拒绝", "Reject"));
        reject->setClickListener([this](u64 keys) {
            if (keys & HidNpadButton_A) {
                if (!handled_) {
                    handled_ = true;
                    write_pair_response("pair_reject:" + req_.request_id);
                    tsl::goBack();
                }
                return true;
            }
            return false;
        });
        list->addItem(reject);

        frame->setContent(list);
        return frame;
    }

    void update() override {
        if (handled_) return;
        if (++tz_refresh_counter_ >= kTimeRefreshIntervalFrames) {
            tz_refresh_counter_ = 0;
            refresh_system_time_and_tz();
        }
        if (++frame_counter_ >= 20) {
            frame_counter_ = 0;
            PendingPairRequest cur = load_pending_pair_request();
            if (!cur.valid || cur.request_id != req_.request_id) {
                handled_ = true;
                tsl::goBack();
            }
        }
    }

    bool handleInput(u64 keysDown, u64 keysHeld, const HidTouchState &touchPos,
                     HidAnalogStickState leftJoyStick, HidAnalogStickState rightJoyStick) override {
        (void)keysHeld;
        (void)touchPos;
        (void)leftJoyStick;
        (void)rightJoyStick;
        if (keysDown & HidNpadButton_B) {
            if (!handled_) {
                handled_ = true;
                write_pair_response("pair_reject:" + req_.request_id);
                tsl::goBack();
            }
            return true;
        }
        return false;
    }

private:
    PendingPairRequest req_;
    bool handled_ = false;
    u32 frame_counter_ = 0;
    u32 tz_refresh_counter_ = 0;
};

class NXSyncGui : public tsl::Gui {
public:
    NXSyncGui() = default;

    tsl::elm::Element *createUI() override {
        auto *frame = new tsl::elm::OverlayFrame("NXSaveSync", tr("局域网存档同步", "LAN Save Sync"));
        auto *list = new tsl::elm::List();

        list->addItem(new tsl::elm::CategoryHeader(tr("配对", "Pairing")));
        pair_item_ = new tsl::elm::ListItem(tr("待确认请求", "Pair Request"), tr("无", "None"));
        pair_item_->setClickListener([this](u64 keys) {
            if (keys & HidNpadButton_A) {
                refresh_system_time_and_tz();
                PendingPairRequest req = load_pending_pair_request();
                if (req.valid) {
                    tsl::changeTo<NXSyncPairGui>(req);
                    return true;
                }
            }
            return false;
        });
        list->addItem(pair_item_);

        list->addItem(new tsl::elm::CategoryHeader(tr("服务状态", "Service Status")));

        status_item_ = new tsl::elm::ListItem(tr("运行状态", "Status"), tr("检测中...", "Checking..."));
        list->addItem(status_item_);

        net_item_ = new tsl::elm::ListItem(tr("网络地址", "IP Address"), tr("检测中...", "Checking..."));
        list->addItem(net_item_);

        id_item_ = new tsl::elm::ListItem(tr("设备 ID", "Device ID"), "-");
        list->addItem(id_item_);

        last_sync_item_ = new tsl::elm::ListItem(tr("最近同步", "Last Sync"), tr("暂无记录", "None"));
        list->addItem(last_sync_item_);

        last_time_item_ = new tsl::elm::ListItem(tr("同步时间", "Sync Time"), "-");
        list->addItem(last_time_item_);

        list->addItem(new tsl::elm::CategoryHeader(tr("操作", "Actions")));

        service_toggle_ = new tsl::elm::ToggleListItem(tr("后台服务", "Service"), is_sysmodule_running());
        service_toggle_->setStateChangedListener([this](bool enabled) {
            if (enabled) start_sysmodule();
            else stop_sysmodule();
            refresh_ui();
        });
        list->addItem(service_toggle_);

        auto *sync_now = new tsl::elm::ListItem(tr("立即同步", "Sync Now"));
        sync_now->setClickListener([this](u64 keys) {
            if (keys & HidNpadButton_A) {
                write_request_command("sync");
                refresh_ui();
                return true;
            }
            return false;
        });
        list->addItem(sync_now);

        pause_toggle_ = new tsl::elm::ToggleListItem(tr("暂停同步", "Pause Sync"), false);
        pause_toggle_->setStateChangedListener([this](bool paused) {
            write_request_command(paused ? "pause" : "resume");
            refresh_ui();
        });
        list->addItem(pause_toggle_);

        boot_toggle_ = new tsl::elm::ToggleListItem(tr("开机自启 (boot2)", "Auto Start (boot2)"), file_exists(kBoot2FlagPath));
        boot_toggle_->setStateChangedListener([](bool enabled) {
            toggle_boot2_flag(enabled);
        });
        list->addItem(boot_toggle_);

        frame->setContent(list);
        refresh_ui();
        return frame;
    }

    void update() override {
        if (++tz_refresh_counter_ >= kTimeRefreshIntervalFrames) {
            tz_refresh_counter_ = 0;
            refresh_system_time_and_tz();
        }
        if (++frame_counter_ >= 30) {
            frame_counter_ = 0;
            PendingPairRequest req = load_pending_pair_request();
            if (req.valid && req.request_id != last_auto_opened_pair_id_) {
                last_auto_opened_pair_id_ = req.request_id;
                tsl::changeTo<NXSyncPairGui>(req);
                return;
            }
            if (!req.valid) {
                last_auto_opened_pair_id_.clear();
            }
            refresh_ui();
        }
    }

private:
    void refresh_ui() {
        OverlayStatus st = load_status();
        PendingPairRequest req = load_pending_pair_request();
        if (req.valid) {
            pair_item_->setValue(format_pin_spaced(req.pin_code));
        } else {
            pair_item_->setValue(tr("无", "None"));
        }

        std::string net_text = (st.online && !st.ip.empty()) ? st.ip : tr("离线", "Offline");
        if (!st.process_running) {
            status_item_->setValue(tr("已停止", "Stopped"));
            net_item_->setValue(tr("离线", "Offline"));
        } else if (!st.status_loaded) {
            status_item_->setValue(tr("启动中...", "Starting..."));
            net_item_->setValue(tr("离线", "Offline"));
        } else if (req.valid || st.pair_pending) {
            status_item_->setValue(tr("待确认配对", "Confirm Pair"));
            net_item_->setValue(net_text);
        } else if (!st.has_link_key) {
            status_item_->setValue(tr("待配对", "Unpaired"));
            net_item_->setValue(net_text);
        } else if (st.paused) {
            status_item_->setValue(tr("已暂停", "Paused"));
            net_item_->setValue(net_text);
        } else if (!st.running_title.empty()) {
            status_item_->setValue(tr("游戏中（已挂起）", "In Game (Idle)"));
            net_item_->setValue(net_text);
        } else if (st.waking_delay) {
            status_item_->setValue(tr("唤醒等待中", "Waking..."));
            net_item_->setValue(st.online ? (st.ip.empty() ? tr("连接中", "Connecting") : st.ip) : tr("离线", "Offline"));
        } else if (st.online && st.listening) {
            status_item_->setValue(tr("就绪", "Ready"));
            net_item_->setValue(net_text);
        } else {
            status_item_->setValue(st.online ? tr("空闲", "Idle") : tr("离线", "Offline"));
            net_item_->setValue(net_text);
        }

        std::string display_id = st.device_name.empty() ? st.device_id : st.device_name;
        id_item_->setValue(truncate_utf8_display(display_id, 18));
        last_sync_item_->setValue(format_last_sync_status(st));
        last_time_item_->setValue(format_last_sync_time(st));

        service_toggle_->setState(st.process_running);
        pause_toggle_->setState(st.paused);
        boot_toggle_->setState(file_exists(kBoot2FlagPath));
    }

    tsl::elm::ListItem *pair_item_ = nullptr;
    tsl::elm::ListItem *status_item_ = nullptr;
    tsl::elm::ListItem *net_item_ = nullptr;
    tsl::elm::ListItem *id_item_ = nullptr;
    tsl::elm::ListItem *last_sync_item_ = nullptr;
    tsl::elm::ListItem *last_time_item_ = nullptr;
    tsl::elm::ToggleListItem *service_toggle_ = nullptr;
    tsl::elm::ToggleListItem *pause_toggle_ = nullptr;
    tsl::elm::ToggleListItem *boot_toggle_ = nullptr;
    std::string last_auto_opened_pair_id_;
    u32 frame_counter_ = 0;
    u32 tz_refresh_counter_ = 0;
};

class NXSyncOverlay : public tsl::Overlay {
public:
    void initServices() override {
        sdmc_mounted_ = (fsdevMountSdmc() == 0);
        have_pmdmnt_ = R_SUCCEEDED(pmdmntInitialize());
        have_pmshell_ = R_SUCCEEDED(pmshellInitialize());
        g_is_chinese = detect_system_is_chinese();
        refresh_system_time_and_tz();
    }

    void exitServices() override {
        if (have_pmshell_) pmshellExit();
        if (have_pmdmnt_) pmdmntExit();
        if (sdmc_mounted_) fsdevUnmountDevice("sdmc");
    }

    std::unique_ptr<tsl::Gui> loadInitialGui() override {
        return initially<NXSyncGui>();
    }

private:
    bool sdmc_mounted_ = false;
    bool have_pmdmnt_ = false;
    bool have_pmshell_ = false;
};

} // namespace

int main(int argc, char **argv) {
    return tsl::loop<NXSyncOverlay>(argc, argv);
}
