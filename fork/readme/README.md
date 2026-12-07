<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**Your Switch games on your Mac and iPhone, with friends.**

**English** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · [Italiano](README.it.md) · [Português (Brasil)](README.pt-BR.md) · [Svenska](README.sv.md)

</div>

NX2Apple Online builds the Switch games you own into apps for your Mac, iPhone and iPad, and lets you play them together over the internet. Games made for local wireless play find each other as if you were in the same room. You need no account, and no server of ours sits in between.

It is [NX2Apple](https://github.com/LNPANDY/NX2Apple) with online play added. It installs next to NX2Apple and keeps its own settings.

<img src="fork/readme/play-together-en.png" width="384" alt="Play together">

## Download

Get the app from the [releases](https://github.com/Lumysia/nx2apple-online/releases) and unzip it. The app is not notarized, so the first time macOS blocks it: open System Settings > Privacy & Security and click Open Anyway (on older macOS, right-click the app and choose Open). The setup takes you through the rest, and the app keeps itself up to date.

You need an Apple silicon Mac or a Windows PC, and your own game dumps and keys. A Mac plays the games itself and builds the iPhone and iPad app. A Windows PC builds the iPhone and iPad app, and you play there, with friends too.

## Play together

1. Open a room on the game's page and send your friends the link.
2. Your friends open the link and join.
3. In the game, choose its local wireless or LAN play.

Everyone needs the same game, at the same version. The room shows who is in it, and a dropped connection picks up again on its own.

## Friends

Friends have their own tab. Create your player there in one click, add a friend with the invite link they send you, and see who is playing and join their room from the list. Your player is a key made on your device, so there is nothing to sign up for. Link your other devices with a short code, and keep the 24-word recovery key you are shown once in case every device is lost.

## Games with online servers

Some games want a real online service rather than local play. For those you can sign in to [Nextendo Network](https://nextendo.network), a community service with its own accounts. It is optional and off until you turn it on for a game.

## What goes through other people's computers

There is no server of ours. Devices find each other on the local network and through public services run by others, and every connection is end to end encrypted.

- **Finding each other**: your devices publish sealed address records, readable only by your friends or someone holding your invite, on the Mainline DHT (the public network BitTorrent uses) and on four public Nostr relays. Those see your IP address but not who you are or who your friends are. On the same Wi-Fi, devices also find each other directly, under names that change every day.
- **Relays**: when two devices cannot connect directly, the connection goes through a relay, by default n0's free public one. A relay sees your IP address and how much you send, never what you play or say. You can name your own relay, or none at all, in `online-server.json` ([how](fork/README.md#another-server)).
- **Proxies**: the app sends none of this through a proxy. A VPN covers it like any other traffic.
- Nextendo Network is only used for the games you sign in to it with.

## Credits

- [NX2Apple](https://github.com/LNPANDY/NX2Apple) by LNPANDY and its contributors: the app this one is built on. Which games run well is on [NX2Apple's compatibility list](https://lnpandy.github.io/NX2Apple/).
- [nxnative](https://github.com/seedds/nxnative) by seedds, which runs the games natively, and everything it builds on.
- [Burrow](https://github.com/Lumysia/burrow): players, friends, rooms and the connections between them, on [iroh](https://github.com/n0-computer/iroh) by n0.
- The online work this builds on: [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online) by MJC626, seedds/nxnative#3257 by cyril94440, and [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio) by RobiiAragon.

How this repository follows NX2Apple is in [fork/README.md](fork/README.md), and how online play works in [fork/p2p.md](fork/p2p.md).

## Licence and legal

MIT, see [LICENSE](LICENSE) and [NOTICE](NOTICE).

This is a tool for games you already own. It ships no games, keys or Nintendo code, and it does not get them for you. Not affiliated with Nintendo or Nextendo Network. Laws on personal backups differ by country: follow yours, and never share game files or keys.
