# Playing together without an account

The fork's own online layer: internet play for local-wireless games, and friends, without anyone's server or account. Nextendo Network stays, but only for the games that need an official-style game server.

## Who you are

A key pair made on the device the first time online features are used, kept in the Keychain (Mac and iOS). Nothing is registered anywhere. The public key is your identity. You share it as a link or a QR code. The launcher shows a short friend code next to it, made from a hash of the key, for reading out loud and checking that the right person was added (it is a fingerprint, not a lookup key, so nobody can claim someone else's code). A name and a colour travel with your records, signed by your key.

Leaving: "Forget this identity" deletes the key and the friend list. What was published expires from the DHT within hours, as nothing republishes it.

## Transport: iroh

[iroh](https://github.com/n0-computer/iroh) 1.0 (MIT/Apache-2.0): QUIC connections dialled by public key, with hole punching, and a relay when punching fails. Datagrams for game traffic, streams for everything else. Its own Swift package leaves out discovery on the Mainline DHT, so the fork builds a small Rust library of its own over iroh and [mainline](https://github.com/pubky/mainline), with Swift bindings made by uniffi, into an xcframework for macOS, iOS and the Simulator in CI.

Compared with the others:

- **libp2p**: public IPFS nodes relay only to set up hole punching, not traffic, and about a third of punches fail. The Swift implementation is young.
- **Tailscale and Headscale**: need an account and a control server, the thing we are leaving.
- **WebRTC**: free STUN, but no free TURN for the punches that fail.

**Discovery.** Signed records on the Mainline DHT (BitTorrent's, run by millions of peers), via pkarr. No DNS server of ours or n0's.

**Relays.** The relay is the one piece someone has to run. n0's public relays are free but meant for development and testing, and rate-limited. The app uses them by default, says so, and takes the player's own relay instead from `online-server.json` (or none, for direct connections only). The relay never sees game data, as connections are end-to-end encrypted.

## Internet play for local-wireless games

The engine already plays local wireless over ldn_mitm's LAN protocol (UDP/TCP 11452) between real addresses on one Wi-Fi network, and it keeps that traffic on the link on purpose (a TTL of one, interface pinning, only on-link peers). It cannot be pointed at players across the internet as it is, and an app on iPhone cannot make a network interface for them.

So the engine gets a virtual LAN: a patch in the queue adds a mode where the game's local-wireless sockets talk to addresses in a private subnet that exists only in the engine, and every packet to or from that subnet goes through one UDP socket on 127.0.0.1 to the app. The app (the launcher on the Mac, the shell on iPhone) carries those packets over iroh to the other players in the room and back. The engine knows nothing about iroh, keys or rooms, and the patch is about plain sockets, so it could go upstream as a general way to bridge local play.

A room is a game and a passphrase. The DHT key is derived from both (Argon2id, salted with the game), so only players who know the passphrase find the room. The host publishes its key under it, and the others dial it to join. Rooms of friends skip the passphrase: you see a friend's open room in their presence.

## Friends

Friends talk to each other directly over iroh, never through a server.

- **Requests**: a signed message to the other key, sent directly when they are online. When they aren't, it also goes into their mailbox on the DHT: a few slots whose keys anyone can derive from the recipient's public key, each holding requests encrypted to the recipient, expiring after a few days. The app reads its slots when it opens. A slot can be overwritten by another sender, so the sender keeps retrying directly until the other side answers.
- **Presence**: sent to online friends while you play, honouring "My game / Online only / Appear offline" as today.
- **Blocks**: local. A blocked key's connections are refused.

The friends sheet keeps its look and moves onto a backend seam with two sources. P2P friends are always there. Nextendo's appear alongside, marked, only when signed in.

## What stays on Nextendo

Games that expect a central game server and Nextendo's friend list in-game (Mario Kart World and the like). Signing in stays optional and per game, as now.

## Order

1. Identity and transport in a `p2p` package beside NextendoKit, with tests on two in-process endpoints.
2. The LDN tunnel, and rooms by passphrase.
3. Friends on the seam: requests, presence, blocks.
4. The Nextendo source made optional in the UI.
