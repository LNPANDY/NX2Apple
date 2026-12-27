# NX2Apple Switch LAN Save Sync Protocol (NXSYNC1)

This document defines the LAN and Personal Hotspot save sync protocol between NX2Apple (macOS / iOS) and the Nintendo Switch sysmodule `nxsync-sys`.

Design principles:

- **LAN and Personal Hotspot only**: No public servers, relay servers, or cloud accounts are required.
- **Least privilege and auditable**: The Switch side declares only `pm:dmnt`, `pm:info`, `fsp-srv`, `acc:u1`, `set`, `set:sys`, `nifm:u`, and `bsd:u`. It never requests `dmnt:cht` and exposes no Album, Mod, Shader, or generic SD card file transfer features.
- **Pass-through `DMSYNC1`**: Network payloads use the `DMSYNC1` archive format that is byte-compatible with `engine/dm/host/save_sync.c` (including `entry type == 1/2/3`). Mac, iOS, and Switch share the exact same hashing algorithm and data model.
- **Corruption prevention first**: Reads and writes are strictly rejected while a game is running. Writes require `expected_hash` (CAS) and are committed atomically on the Switch save layer via `fsdevCommitDevice` only after full verification passes.

---

## 1. Network Ports and Transport

| Purpose | Transport | Default Port | Notes |
| --- | --- | --- | --- |
| LAN discovery / hotspot probe | UDP | `45871` | Switch broadcasts beacons periodically and responds to unicast `PROBE` |
| Auth and save RPC | TCP | `45872` | Length-prefixed binary frames with sequential request/response per connection |

Ports on the Switch can be overridden in `sdmc:/config/nxsync/config.json`. Discovery beacons report the active `tcp_port`.

---

## 2. Device Identity Model

On first launch, each Switch generates a unique, persistent 8-byte random identifier and stores it as a 16-character lowercase hex string in `sdmc:/config/nxsync/device_id`. Reinstalling games, switching between Wi-Fi and Personal Hotspot, or rebooting the console never changes `device_id`.

| Field | Type | Description |
| --- | --- | --- |
| `device_id` | `string` (16 lower hex) | Persistent console identifier used by clients to isolate keys, baselines, and local relay directories across multiple Switches |
| `device_name` | `string` | System nickname (`setsysGetDeviceNickname`, overridable via `config.json`) |
| `model` | `string` | Console model (`Switch` / `Switch Mariko` / `Switch Lite` / `Switch OLED` / `Unknown`) |
| `running_title` | `string` (16 upper hex or `""`) | Foreground game TitleID, or empty string `""` when no game is running |
| `generation` | `uint64` | Monotonically increasing state generation (bumped on reboot, wake network reset, successful save write, or state change) |

---

## 3. Pre-Shared Key Authentication (Method B)

Authentication uses a **pre-shared 32-byte `link_key`** without requiring QR codes or an online pairing service:

- The Switch stores the key in `sdmc:/config/nxsync/link.key` (either 64-char ASCII hex or 32 raw bytes. If missing, all TCP sessions are rejected and `status.json` reports `missing_link_key`).
- Clients store each console's `link_key` independently in the device registry keyed by `device_id`.
- The mandatory v1 algorithm is **HMAC-SHA256** (`auth_alg = "hmac-sha256"`. The protocol reserves `blake2b-256` as a future enum value, but v1 requires both sides to implement `hmac-sha256`).

### 3.1 Mutual Challenge-Response Flow

After opening a TCP connection and before running any RPC command, the peers must complete this 4-step handshake:

1. **Client -> Switch (`HELLO`, type `0x0001`)**:
   ```json
   {
     "protocol": 1,
     "auth_alg": "hmac-sha256",
     "client_name": "MacBook Pro",
     "client_nonce": "<64 lower hex (32 bytes)>"
   }
   ```
2. **Switch -> Client (`CHALLENGE`, type `0x0002`)**:
   ```json
   {
     "protocol": 1,
     "auth_alg": "hmac-sha256",
     "server_nonce": "<64 lower hex (32 bytes)>",
     "device_id": "0123456789abcdef",
     "device_name": "Klaus Switch OLED",
     "model": "Switch OLED",
     "running_title": "",
     "generation": 12
   }
   ```
3. **Client -> Switch (`AUTH`, type `0x0003`)**:
   Compute the client proof (domain-separation prefix + raw nonces + device ID):
   ```text
   client_mac = HMAC-SHA256(
       key = link_key (32 bytes),
       msg = "NXSYNC1-AUTH-C2S" || client_nonce_raw (32B) || server_nonce_raw (32B) || UTF8(device_id)
   )
   ```
   Send:
   ```json
   {
     "client_mac": "<64 lower hex>"
   }
   ```
4. **Switch Verification and Reply (`AUTH_OK`, type `0x0004`)**:
   - The Switch verifies `client_mac` in constant time.
   - **On failure**: Send `ERROR` (`code = "ERR_UNAUTHORIZED"`) and close the TCP connection immediately.
   - **On success**: Mark the connection `authenticated = true`, compute the server proof, and reply:
     ```text
     server_mac = HMAC-SHA256(
         key = link_key (32 bytes),
         msg = "NXSYNC1-AUTH-S2C" || server_nonce_raw (32B) || client_nonce_raw (32B) || UTF8(device_id)
     )
     ```
     ```json
     {
       "server_mac": "<64 lower hex>",
       "device_id": "0123456789abcdef",
       "generation": 12
     }
     ```
   - The client also verifies `server_mac` in constant time to prevent spoofing by a rogue server on the same network.

### 3.2 Unauthorized Rejection Rule

Before `authenticated == true`, the Switch replies `ERROR` (`code = "ERR_UNAUTHORIZED"`) to any frame other than `HELLO` or `AUTH` and disconnects immediately without leaking user lists, save status, or file data.

---

## 4. LAN and iOS Personal Hotspot Discovery (UDP 45871)

### 4.1 Passive Beacon Broadcast (Switch -> LAN)

When the Switch is online, unpaused, and past the **4-second stabilization delay** after wake or reconnect, it sends a UTF-8 JSON UDP datagram (at most 512 bytes) every 3 seconds to `255.255.255.255:45871` (and the subnet broadcast address):

```json
{
  "magic": "NXSYNCB1",
  "proto": 1,
  "tcp_port": 45872,
  "device_id": "0123456789abcdef",
  "device_name": "Klaus Switch OLED",
  "model": "Switch OLED",
  "running_title": "",
  "generation": 12,
  "paused": false
}
```

### 4.2 Active Unicast Probe (Client -> Switch, designed for iOS Personal Hotspot)

iOS Personal Hotspot uses `172.20.10.0/28` by default (the iPhone is `172.20.10.1` and connected devices are normally assigned `172.20.10.2` through `172.20.10.14`). Some iOS versions forward limited broadcasts inconsistently over hotspot.

During fast discovery, clients listen for UDP `45871` broadcasts and also send unicast probe packets to target addresses (`172.20.10.2` to `172.20.10.14` in hotspot mode, plus the last known IP of paired devices):

```json
{
  "magic": "NXSYNCP1",
  "proto": 1,
  "probe_nonce": "<16 lower hex>"
}
```

Upon receiving a valid `NXSYNCP1` on UDP `45871`, the Switch immediately unicasts an `NXSYNCB1` beacon back to the sender and echoes `"probe_nonce": "<echo>"` so the client can correlate the reply.

---

## 5. TCP Binary Frame Format

All TCP messages use a fixed 16-byte little-endian header followed by a variable-length payload:

```text
Offset  Size  Type      Field
0       4     char[4]   magic        Fixed "NXS1"
4       2     uint16    type         Message type
6       2     uint16    flags        Flags (bit 0: END_OF_STREAM)
8       4     uint32    seq          Request sequence number echoed in responses
12      4     uint32    payload_len  Payload byte length (max 1 MiB per frame)
16      N     bytes     payload      UTF-8 JSON or raw binary chunk
```

### Message Type Table

| Type | Name | Direction | Payload Format |
| --- | --- | --- | --- |
| `0x0001` | `HELLO` | C -> S | JSON |
| `0x0002` | `CHALLENGE` | S -> C | JSON |
| `0x0003` | `AUTH` | C -> S | JSON |
| `0x0004` | `AUTH_OK` | S -> C | JSON |
| `0x0010` | `GET_INFO` | C -> S | JSON (may be `{}`) |
| `0x0011` | `INFO_RESP` | S -> C | JSON |
| `0x0012` | `QUERY_SAVES` | C -> S | JSON |
| `0x0013` | `QUERY_SAVES_RESP` | S -> C | JSON |
| `0x0020` | `PULL_SAVE` | C -> S | JSON |
| `0x0021` | `PULL_SAVE_META` | S -> C | JSON |
| `0x0022` | `DATA_CHUNK` | Bidirectional | Raw binary chunk (recommended <= 64 KiB each) |
| `0x0023` | `PULL_SAVE_DONE` | S -> C | JSON |
| `0x0030` | `PUSH_SAVE_BEGIN` | C -> S | JSON |
| `0x0031` | `PUSH_SAVE_READY` | S -> C | JSON |
| `0x0032` | `PUSH_SAVE_COMMIT` | C -> S | JSON |
| `0x0033` | `PUSH_SAVE_OK` | S -> C | JSON |
| `0x00FF` | `ERROR` | S -> C | JSON (`{"code":"...","message":"..."}`) |

---

## 6. RPC Command Definitions

### 6.1 `GET_INFO` (`0x0010`) -> `INFO_RESP` (`0x0011`)

Queries console identity, runtime state, and system users:

```json
{
  "device_id": "0123456789abcdef",
  "device_name": "Klaus Switch OLED",
  "model": "Switch OLED",
  "running_title": "",
  "generation": 12,
  "paused": false,
  "protocol": 1,
  "max_archive_bytes": 536870912,
  "users": [
    {
      "index": 0,
      "uid": "0123456789abcdef0123456789abcdef",
      "name": "Klaus"
    }
  ]
}
```

`uid` is the 32-character lowercase hex concatenation of `AccountUid.uid[0]` followed by `AccountUid.uid[1]` (`%016llx%016llx`).

### 6.2 `QUERY_SAVES` (`0x0012`) -> `QUERY_SAVES_RESP` (`0x0013`)

Batch-queries save status for a list of TitleIDs.

Request:

```json
{
  "user_uid": "0123456789abcdef0123456789abcdef",
  "include_device": true,
  "title_ids": ["0100ABCDEF000000", "0100F2C0115B6000"]
}
```

When `user_uid` is empty, the Switch defaults to the first valid system user (`index == 0`).

Response:

```json
{
  "running_title": "",
  "generation": 12,
  "items": [
    {
      "title_id": "0100ABCDEF000000",
      "exists": true,
      "busy": false,
      "hash": "13ccb164be7f3e628ab478bd309e41d8",
      "saved": 1700000000,
      "size": 1048576,
      "files": 12,
      "has_device_save": true,
      "has_size_record": true,
      "error": ""
    }
  ]
}
```

When the target game is running (or the console is under global busy protection), `busy = true` and the save is not mounted.

### 6.3 `PULL_SAVE` (`0x0020`): Atomic `DMSYNC1` Pull

Request:

```json
{
  "title_id": "0100ABCDEF000000",
  "user_uid": "0123456789abcdef0123456789abcdef",
  "include_device": true
}
```

Rules:

1. Check whether the game is running. If so, return `ERROR` (`ERR_GAME_BUSY`).
2. Check whether the service is paused. If so, return `ERROR` (`ERR_PAUSED`).
3. Mount the target user save (and optional device save) read-only, stream-pack it into `DMSYNC1`, and send:
   - First `PULL_SAVE_META` (`0x0021`): `{"title_id","hash","saved","files","archive_bytes"}`
   - Then zero or more `DATA_CHUNK` (`0x0022`) frames (the final chunk may set `END_OF_STREAM`)
   - Finally `PULL_SAVE_DONE` (`0x0023`): `{"hash","archive_bytes","generation"}`
4. After receiving the full stream, the client must run full `DMSYNC1` parsing and SHA-256 verification before committing atomically to the local relay directory and iCloud `save.dmsync`.

### 6.4 `PUSH_SAVE` (`0x0030` -> `0x0031` -> `DATA_CHUNK`* -> `0x0032` -> `0x0033`)

Atomic write guarded by `expected_hash` CAS and game-not-running double checks:

1. **Client -> Switch (`PUSH_SAVE_BEGIN`, `0x0030`)**:
   ```json
   {
     "title_id": "0100ABCDEF000000",
     "user_uid": "0123456789abcdef0123456789abcdef",
     "include_device": true,
     "expected_hash": "13ccb164be7f3e628ab478bd309e41d8",
     "archive_hash": "99887766554433221100ffeeddccbbaa",
     "archive_bytes": 65536
   }
   ```
   - `expected_hash == ""` expects no save files currently on the Switch. A non-empty value requires the current Switch save hash to match that exact 32-hex string.
   - Switch checks:
     - Service is not paused (otherwise `ERR_PAUSED`)
     - No running-game conflict (otherwise `ERR_GAME_BUSY`)
     - `archive_bytes <= 512 MiB` (otherwise `ERR_QUOTA_EXCEEDED`)
     - Scan current Switch save hash `current_hash`. If `current_hash != expected_hash`, return `ERROR` (`code = "ERR_HASH_MISMATCH"`, `current_hash`).
   - Once all checks pass, reply `PUSH_SAVE_READY` (`0x0031`): `{"chunk_size": 65536}`.
2. **Client -> Switch (`DATA_CHUNK`, `0x0022`)**:
   - Stream the raw `DMSYNC1` bytes sequentially. The Switch writes them to `sdmc:/config/nxsync/tmp/push.dmsync.part`.
3. **Client -> Switch (`PUSH_SAVE_COMMIT`, `0x0032`)**:
   ```json
   {
     "archive_hash": "99887766554433221100ffeeddccbbaa",
     "archive_bytes": 65536
   }
   ```
   - Switch re-verifies:
     1. Received byte count matches `archive_bytes`.
     2. Full validation of `push.dmsync.part`: `DMSYNC1` format, path safety, entry and byte limits, matching `title_id`, exact `DMSYNCE\n` trailer with no trailing bytes, and SHA-256 matching `archive_hash`.
     3. Re-check that the game is still not running (`busy == false`) and the current save hash still equals `expected_hash`.
     4. Mount the target save read-write, clear old contents, unpack the new files, and call `fsdevCommitDevice` to commit atomically. If any step fails, skip `fsdevCommitDevice` and unmount directly to roll back the uncommitted transaction.
     5. Bump `generation`, remove the temp file, and return `PUSH_SAVE_OK` (`0x0033`): `{"hash","generation"}`.

### Error Codes

| `code` | Meaning |
| --- | --- |
| `ERR_UNAUTHORIZED` | Unauthenticated or HMAC verification failed |
| `ERR_PROTOCOL` | Invalid frame format, JSON, or state transition |
| `ERR_GAME_BUSY` | Game is running and save access is forbidden |
| `ERR_PAUSED` | Sync manually paused on the Switch |
| `ERR_NOT_FOUND` | Specified user or game save does not exist |
| `ERR_HASH_MISMATCH` | `expected_hash` disagrees with the current Switch save (CAS rejected) |
| `ERR_CORRUPT_ARCHIVE` | `DMSYNC1` validation failed or TitleID mismatch |
| `ERR_QUOTA_EXCEEDED` | Entry limit (10,000) or byte limit (512 MiB) exceeded |
| `ERR_IO` | Switch filesystem or commit failure |

---

## 7. `DMSYNC1` Byte Specification (aligned with `engine/dm/host/save_sync.c`)

Little-endian binary format:

1. **Header (144 bytes)**:
   - `0..8`: `"DMSYNC1\n"` (8 bytes)
   - `8..12`: `uint32 version = 1`
   - `12..16`: `uint32 entries` (limit `10000`)
   - `16..48`: 32-char lowercase hex SHA-256 prefix (all zeros for an empty save)
   - `48..56`: `int64 saved` (Unix seconds timestamp of the newest file or `.size` entry)
   - `56..80`: `char title[24]` (uppercase 16-hex TitleID, NUL-padded)
   - `80..144`: `char device[64]` (source device name, NUL-padded)
2. **Entry (repeated `entries` times)**:
   - 24-byte header:
     - `0`: `uint8 type`: `1` = directory, `2` = regular file, `3` = `.size` quota record
     - `1`: `uint8 0`
     - `2..4`: `uint16 path_len`
     - `4..6`: `uint16 guest_len` (must be `0` when `type == 3`)
     - `6..8`: `uint16 0`
     - `8..16`: `uint64 size` (must be `0` when `type == 1`, and `1 <= size < 128` when `type == 3`)
     - `16..24`: `int64 mtime`
   - `path_len` bytes of UTF-8 relative path:
     - `type 1/2`: must start with `save/` or `save_device/`, with no NUL, `.`, `..`, empty segment, `\\`, or `:`.
     - `type 3`: only `"save.size"` or `"save_device.size"`, each appearing at most once.
   - `guest_len` bytes of `org.d2rmobile.guest-name` xattr (APFS case-collision mapping name, typically 0 bytes on the Switch case-sensitive filesystem).
   - `size` bytes of payload:
     - `type 2`: raw file bytes.
     - `type 3`: normalized quota text `"<data_size> <journal_size>\n"` with `data_size > 0` and `journal_size >= 0`.
3. **End Marker (8 bytes)**:
   - Fixed `"DMSYNCE\n"` followed immediately by EOF (any trailing bytes are rejected).
4. **Ordering and Hashing Rules**:
   - Depth-first walk of `save` first, then `save_device` (sorted by UTF-8 byte order of entry names, ignoring `.DS_Store` and symlinks, with directories before children).
   - Only when regular file count `files > 0`, append present `save.size` and `save_device.size` entries (`type == 3`). Archives with `type == 3` and `files == 0` must be rejected.
   - SHA-256 feeds each entry's **first 16 header bytes (excluding `mtime`) + `path` + `guest` + `payload`**. Encode the first 16 bytes of the final digest as 32 lowercase hex chars. When `files == 0`, the hash is `""`.

---

## 8. Switch Runtime and Stability Rules

- **4-second delay after wake and network reconnect**:
  - The sysmodule monitors `nifmGetInternetConnectionStatus` changes and loop wall-time jumps (elapsed time > 2s across a single sleep interval flags `woke`).
  - On wake or reconnect, it immediately closes old UDP/TCP sockets and enters a **4-second cooldown** (`4000 ms`). Only after the cooldown elapses and the network is still `Connected` with a valid IPv4 address does it rebind listeners, avoiding `t=0s` wake socket errors.
- **Status and control files**:
  - `sdmc:/config/nxsync/status.json`: atomically updated every 2 seconds (write `.tmp` then `rename`). The overlay reads it to display service state, online status, IP, paused state, running title, and last sync time/result.
  - `sdmc:/config/nxsync/request`: the overlay can atomically write `sync`, `pause`, or `resume`. The sysmodule polls, executes, and deletes the file.

---

## 9. Multi-Device Isolation and Single-File iCloud Rule (Mac / iOS Clients)

- Each Switch is isolated per `device_id` on the client:
  - Pre-shared key `link_key`
  - Sync baseline and offline cache metadata
  - Local relay directory: `switch-saves/<device_id>/<TitleID>/`
- **iCloud Drive keeps only the final single archive**: `<CloudSaves>/<TitleID>/save.dmsync` (and multi-slot `save_user<N>.dmsync`), written atomically via a `.nosync` temp file and `rename()`. Per-device relay folders and cache metadata are never written to iCloud.

---

## 10. DBI MTP Deployment Manifest and On-Demand Dependency Rules

Use DBI MTP Responder to copy these files to the Switch SD card root:

### 10.1 Required Deployment Files

```text
sdmc:/
├── atmosphere/
│   └── contents/
│       └── 4200000000535359/
│           ├── exefs.nsp
│           ├── toolbox.json
│           └── flags/
│               └── boot2.flag
├── switch/
│   └── .overlays/
│       └── nxsync.ovl
└── config/
    └── nxsync/
        ├── link.key          # 32-byte pre-shared key (64 hex, matching client and Switch)
        └── config.json       # Optional custom port or device name
```

### 10.2 On-Demand Overlay Dependency Rules (Never Overwrite Existing Installs)

Before pushing via DBI MTP, the deployer must check these two paths on the SD card:

1. `sdmc:/atmosphere/contents/420000000007E51A/exefs.nsp` (`nx-ovlloader`)
2. `sdmc:/switch/.overlays/ovlmenu.ovl` (`Ultrahand` / Tesla Menu)

Rules:

- **Both exist**: Skip both and **never overwrite** the user's installed `nx-ovlloader`, `Ultrahand`, or overlay configs.
- **Only one is missing**: Install only the missing component (`420000000007E51A/exefs.nsp` + `flags/boot2.flag` for `nx-ovlloader`, or `switch/.overlays/ovlmenu.ovl` for `Ultrahand`). Leave the existing one untouched.
- **Both are missing**: Install both `nx-ovlloader` and `Ultrahand`, then write `nxsync.ovl`.
