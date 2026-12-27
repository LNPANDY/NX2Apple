#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace nxsync {

constexpr uint64_t kSysmoduleTitleId = 0x4200000000535359ULL;
constexpr uint32_t kProtocolVersion = 1;
constexpr uint16_t kDefaultUdpPort = 45871;
constexpr uint16_t kDefaultTcpPort = 45872;
constexpr uint32_t kMaxFramePayload = 32 * 1024;        // Max frame payload 32 KiB (fits 256 KiB sysmodule heap)
constexpr uint32_t kChunkSize = 16384;                  // Streaming save chunk size 16 KiB
constexpr uint64_t kMaxArchiveBytes = 512ULL * 1024ULL * 1024ULL;
constexpr uint32_t kMaxArchiveEntries = 10000;
constexpr size_t kMaxQueryTitleIds = 64;                // CR-12: Cap QUERY_SAVES at 64 TitleIDs to prevent heap OOM
constexpr size_t kMaxQueryTitleIdLen = 32;              // CR-12: Cap single TitleID string length

constexpr char kFrameMagic[4] = {'N', 'X', 'S', '1'};
constexpr char kAuthPrefixC2S[] = "NXSYNC1-AUTH-C2S";
constexpr char kAuthPrefixS2C[] = "NXSYNC1-AUTH-S2C";

enum FrameFlags : uint16_t {
    kFlagNone = 0,
    kFlagEndOfStream = 1 << 0,
};

enum MsgType : uint16_t {
    kMsgHello = 0x0001,
    kMsgChallenge = 0x0002,
    kMsgAuth = 0x0003,
    kMsgAuthOk = 0x0004,

    kMsgPairRequest = 0x0005,
    kMsgPairRequestResp = 0x0006,
    kMsgPairStatus = 0x0007,
    kMsgPairStatusResp = 0x0008,
    kMsgPairCancel = 0x0009,
    kMsgPairCancelResp = 0x000A,

    kMsgGetInfo = 0x0010,
    kMsgInfoResp = 0x0011,
    kMsgQuerySaves = 0x0012,
    kMsgQuerySavesResp = 0x0013,

    kMsgPullSave = 0x0020,
    kMsgPullSaveMeta = 0x0021,
    kMsgDataChunk = 0x0022,
    kMsgPullSaveDone = 0x0023,

    kMsgPushSaveBegin = 0x0030,
    kMsgPushSaveReady = 0x0031,
    kMsgPushSaveCommit = 0x0032,
    kMsgPushSaveOk = 0x0033,

    kMsgError = 0x00FF,
};

struct FrameHeader {
    char magic[4];
    uint16_t type;
    uint16_t flags;
    uint32_t seq;
    uint32_t payload_len;
};
static_assert(sizeof(FrameHeader) == 16, "FrameHeader must be 16 bytes");

// Lightweight JSON helper for flat protocol fields and string arrays (avoids large third-party libraries).
std::string json_escape(const std::string &in);
bool json_get_string(const std::string &json, const std::string &key, std::string &out);
bool json_get_uint64(const std::string &json, const std::string &key, uint64_t &out);
bool json_get_bool(const std::string &json, const std::string &key, bool &out);
bool json_get_string_array(const std::string &json,
                           const std::string &key,
                           std::vector<std::string> &out,
                           size_t max_items = kMaxQueryTitleIds,
                           size_t max_item_len = kMaxQueryTitleIdLen,
                           bool *out_limit_exceeded = nullptr);

} // namespace nxsync
