<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**你的 Switch 游戏，在 Mac 和 iPhone 上和朋友一起玩。**

[English](README.md) · **简体中文** · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · [Italiano](README.it.md) · [Português (Brasil)](README.pt-BR.md) · [Svenska](README.sv.md)

</div>

NX2Apple Online 把你拥有的 Switch 游戏构建成 Mac、iPhone 和 iPad 上的 App，还能让你和朋友通过互联网一起玩。为本地无线联机设计的游戏，会像大家在同一个房间里一样找到彼此。不用注册账号，中间也没有我们的服务器。

它就是加上了联机功能的 [NX2Apple](https://github.com/LNPANDY/NX2Apple)。它和 NX2Apple 并排安装，设置各自独立。

<img src="fork/readme/play-together-zh.png" width="384" alt="一起玩">

## 下载

从 [Releases](https://github.com/Lumysia/nx2apple-online/releases) 下载 App 并解压。App 没有经过 Apple 公证，所以第一次打开时 macOS 会拦下它：打开「系统设置」>「隐私与安全性」，点「仍要打开」（较旧的 macOS 上，右键点 App 再选「打开」）。之后跟着设置向导走就行，App 会自己保持最新。

你需要一台 Apple 芯片的 Mac 或一台 Windows 电脑，以及你自己的游戏备份和密钥。Mac 自己就能玩，也能构建 iPhone 和 iPad 版。Windows 电脑负责构建 iPhone 和 iPad 版，在手机或平板上玩，也能和朋友一起玩。

## 一起玩

1. 在游戏页面开一个房间，把链接发给朋友。
2. 朋友打开链接，加入房间。
3. 在游戏里选择本地无线或局域网联机。

大家需要同一款游戏、同一个版本。房间里能看到都有谁，连接断了也会自己接上。

## 好友

好友有自己的标签页。在那里一键创建你的玩家，然后用朋友发给你的邀请链接加好友。你能看到谁在玩，也可以直接从列表加入他们的房间。你的玩家是在你设备上生成的一把密钥，所以什么都不用注册。用一个短代码关联你的其他设备，并保存好只显示一次的恢复密钥（24 个单词），以防所有设备都丢了。

## 需要联机服务器的游戏

有些游戏需要真正的在线服务，而不是本地联机。这类游戏可以登录 [Nextendo Network](https://nextendo.network)，一个有自己账号体系的社区服务。它是可选的，在你为某款游戏打开之前一直是关闭的。

## 哪些东西会经过别人的电脑

我们没有自己的服务器。设备通过本地网络和由别人运营的公共服务互相找到对方，所有连接都是端到端加密的。

- **互相找到**：你的设备会把加密的地址记录发布到 Mainline DHT（BitTorrent 使用的公共网络）和四个公共 Nostr 中继上，只有你的好友，或拿到你邀请链接的人才能读取。这些服务能看到你的 IP 地址，但看不出你是谁，也看不出你的好友是谁。在同一个 Wi-Fi 下，设备之间还会直接互相发现，用的名字每天都会变。
- **中继**：两台设备无法直连时，连接会经过中继。默认是 n0 免费的公共中继。中继会看到你的 IP 地址和你发送的数据量，但看不到你在玩什么、说什么。你可以在 `online-server.json` 里换成自己的中继，或者完全不用中继（[方法](fork/README.md#another-server)）。
- **代理**：App 不会让这些流量经过任何代理。如果你开着 VPN，这些流量和其他流量一样会走 VPN。
- Nextendo Network 只用于你登录了它的那些游戏。

## 致谢

- LNPANDY 和贡献者们的 [NX2Apple](https://github.com/LNPANDY/NX2Apple)：本 App 的基础。哪些游戏运行得好，请看 [NX2Apple 的兼容列表](https://lnpandy.github.io/NX2Apple/zh/)。
- seedds 的 [nxnative](https://github.com/seedds/nxnative)，让游戏原生运行，以及它所依赖的一切。
- [Burrow](https://github.com/Lumysia/burrow)：玩家、好友、房间，以及它们之间的连接，建立在 n0 的 [iroh](https://github.com/n0-computer/iroh) 之上。
- 本项目联机部分参考的前人工作：MJC626 的 [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online)、cyril94440 的 seedds/nxnative#3257，以及 RobiiAragon 的 [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio)。

本仓库如何跟进 NX2Apple，见 [fork/README.md](fork/README.md)，联机如何运作，见 [fork/p2p.md](fork/p2p.md)（均为英文）。

## 许可与法律

MIT 许可，见 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。

这是一个给你已拥有的游戏用的工具。它不附带任何游戏、密钥或任天堂的代码，也不会替你获取它们。本项目与任天堂及 Nextendo Network 无关。各国关于个人备份的法律不同：请遵守你所在地的法律，也绝不要分享游戏文件或密钥。
