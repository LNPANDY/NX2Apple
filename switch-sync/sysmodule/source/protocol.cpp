#include "protocol.hpp"

#include <cctype>
#include <cerrno>
#include <cstdio>
#include <cstdlib>

namespace nxsync {

namespace {

bool parse_json_string_at(const std::string &json,
                          size_t start,
                          std::string &out,
                          size_t &next_pos,
                          size_t max_len = SIZE_MAX,
                          bool *out_too_long = nullptr) {
    if (out_too_long) *out_too_long = false;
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
        if (res.size() >= max_len) {
            if (out_too_long) *out_too_long = true;
            return false;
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

// Match only real JSON key positions (never text inside string values) to prevent field spoofing.
size_t find_key_value_start(const std::string &json, const std::string &key) {
    size_t i = 0;
    int brace_depth = 0;
    int bracket_depth = 0;
    while (i < json.size()) {
        char c = json[i];
        if (c == '{') {
            ++brace_depth;
            ++i;
            continue;
        }
        if (c == '}') {
            if (brace_depth > 0) --brace_depth;
            ++i;
            continue;
        }
        if (c == '[') {
            ++bracket_depth;
            ++i;
            continue;
        }
        if (c == ']') {
            if (bracket_depth > 0) --bracket_depth;
            ++i;
            continue;
        }
        if (c == '"') {
            std::string parsed;
            size_t next = 0;
            if (!parse_json_string_at(json, i, parsed, next)) return std::string::npos;
            size_t p = next;
            while (p < json.size() && std::isspace(static_cast<unsigned char>(json[p]))) ++p;
            if (p < json.size() && json[p] == ':') {
                ++p;
                while (p < json.size() && std::isspace(static_cast<unsigned char>(json[p]))) ++p;
                if (brace_depth <= 1 && bracket_depth == 0 && parsed == key) {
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

} // namespace

std::string json_escape(const std::string &in) {
    std::string out;
    out.reserve(in.size() + 8);
    for (unsigned char c : in) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

bool json_get_string(const std::string &json, const std::string &key, std::string &out) {
    size_t p = find_key_value_start(json, key);
    if (p == std::string::npos) return false;
    size_t next = 0;
    return parse_json_string_at(json, p, out, next);
}

bool json_get_uint64(const std::string &json, const std::string &key, uint64_t &out) {
    size_t p = find_key_value_start(json, key);
    if (p == std::string::npos || p >= json.size()) return false;
    if (!std::isdigit(static_cast<unsigned char>(json[p]))) return false;
    const char *begin = json.c_str() + p;
    char *end = nullptr;
    errno = 0;
    unsigned long long v = std::strtoull(begin, &end, 10);
    if (errno == ERANGE || end == begin) return false;
    size_t end_pos = static_cast<size_t>(end - json.c_str());
    if (!is_value_boundary(json, end_pos)) return false;
    out = static_cast<uint64_t>(v);
    return true;
}

bool json_get_bool(const std::string &json, const std::string &key, bool &out) {
    size_t p = find_key_value_start(json, key);
    if (p == std::string::npos) return false;
    if (json.compare(p, 4, "true") == 0 && is_value_boundary(json, p + 4)) {
        out = true;
        return true;
    }
    if (json.compare(p, 5, "false") == 0 && is_value_boundary(json, p + 5)) {
        out = false;
        return true;
    }
    return false;
}

bool json_get_string_array(const std::string &json,
                           const std::string &key,
                           std::vector<std::string> &out,
                           size_t max_items,
                           size_t max_item_len,
                           bool *out_limit_exceeded) {
    if (out_limit_exceeded) *out_limit_exceeded = false;
    out.clear();
    size_t p = find_key_value_start(json, key);
    if (p == std::string::npos || p >= json.size() || json[p] != '[') return false;
    ++p;
    std::vector<std::string> items;
    while (p < json.size()) {
        while (p < json.size() && std::isspace(static_cast<unsigned char>(json[p]))) ++p;
        if (p >= json.size()) return false;
        if (json[p] == ']') {
            out = std::move(items);
            return true;
        }
        if (items.size() >= max_items) {
            if (out_limit_exceeded) *out_limit_exceeded = true;
            return false;
        }
        std::string item;
        size_t next = 0;
        bool too_long = false;
        if (!parse_json_string_at(json, p, item, next, max_item_len, &too_long)) {
            if (too_long && out_limit_exceeded) *out_limit_exceeded = true;
            return false;
        }
        items.push_back(std::move(item));
        p = next;
        while (p < json.size() && std::isspace(static_cast<unsigned char>(json[p]))) ++p;
        if (p < json.size() && json[p] == ',') {
            ++p;
            continue;
        }
        if (p < json.size() && json[p] == ']') {
            out = std::move(items);
            return true;
        }
        return false;
    }
    return false;
}

} // namespace nxsync
