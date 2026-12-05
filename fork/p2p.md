# Playing together without an account

The fork's own online layer: internet play for local-wireless games, and friends, without anyone's server or account. Nextendo Network stays, but only for the games that need an official-style game server.

## Who you are

A key pair made on the device the first time online features are used, kept in the Keychain on iOS and in a file only you can read in the app's folder on the Mac (as the Nextendo token is). Nothing is registered anywhere. The public key is your identity. You share it as a link or a QR code, and that is what makes adding someone safe: the link carries the whole key. The launcher also shows a short friend code made from a hash of the key, for recognising someone at a glance. It is short on purpose, so it is not proof: with enough computing someone could make a key with the same code. A name travels with your requests. You choose it the first time the friends screen opens, starting from a made-up one the app suggests, never your device's account name.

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

So the engine gets a virtual LAN (patch 9001, `DM_NETWORK=vlan`): the game's local-wireless sockets talk to addresses in a private subnet that exists only in the engine, and everything to or from that subnet goes through a port on 127.0.0.1 where the app listens. Datagrams carry a small header with the other end's address. A connection out is announced over UDP and then made to the app. A connection in is named first: the app sends who it is from to the engine's inbox (a UDP socket the engine tells the app about), then connects, so the engine never waits on a connection to say who it is. The app (the launcher on the Mac, the shell on iPhone) carries those packets over iroh to the other players in the room and back. The engine knows nothing about iroh, keys or rooms, and the patch is about plain sockets, so it could go upstream as a general way to bridge local play.

A room is a game and a passphrase. The DHT key is derived from both (Argon2id, salted with the game), so only players who know the passphrase find the room. The host publishes its key under it, dated and signed by its own key, and the others dial it to join. The host is the middle of the room: it forwards between the guests and copies broadcasts to everyone, and each player's address on the LAN comes from their key. Anyone who knows the passphrase can still publish a record naming themselves, so a passphrase is as private as the people you gave it to. A player who joined keeps the host they joined. Everyone in the room sees who else is in it, with their names, which the host passes round whenever someone comes or goes.

Outages: a room connection sends a keep-alive every second and counts as gone after 15 quiet seconds. Below that, QUIC carries on through lost packets and changed paths, so the game notices nothing. When a guest's connection does end, the guest dials the host again by itself with a growing wait, under the same address on the virtual LAN, and the host keeps their place for a minute, shown as reconnecting. Datagrams to a player who is away are lost, as on real wireless, which games expect. A game's TCP connection rides the QUIC connection, so it lives through what QUIC lives through and is closed when it ends: the game then sees that player drop, as when a console walks out of range, and the player is back in the room for the next session. What happens in the room goes into the game's log as `[dm] room:` lines: the room opened or joined, each player who comes, drops, comes back or leaves, whether the path to them is direct or through a relay, and why a link or the room ended. Names and addresses on the virtual LAN only, never keys. Rooms of friends skip the passphrase: you see a friend's open room in their presence.

## Friends

Friends talk to each other directly over iroh, never through a server.

- **Requests**: a signed message to the other key, sent directly when they are online. When they aren't, it also goes into their mailbox on the DHT: a few slots whose keys anyone can derive from the recipient's public key, each holding requests encrypted to the recipient, expiring after a few days. The app reads its slots when it opens. A slot can be overwritten by another sender, so the sender keeps retrying directly until the other side answers. Each letter is signed with the time it was written, and the reader drops letters older than 30 days and any not newer than the last one from the same sender, so a copy someone saved and publishes again does nothing. Anyone can also fill a mailbox's slots, or write one with a sequence number far ahead so the DHT refuses later writes until it expires. Readers skip such records, but a mailbox can still be jammed that way, which is why direct delivery comes first.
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
