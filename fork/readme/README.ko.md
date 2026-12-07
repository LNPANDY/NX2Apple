<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**내 Switch 게임을 Mac과 iPhone에서 친구와 함께.**

[English](README.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · **한국어** · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · [Italiano](README.it.md) · [Português (Brasil)](README.pt-BR.md) · [Svenska](README.sv.md)

</div>

NX2Apple Online은 내가 가진 Switch 게임을 Mac, iPhone, iPad용 앱으로 빌드하고, 인터넷을 통해 함께 플레이할 수 있게 해 줍니다. 로컬 무선 플레이용 게임들이 마치 같은 방에 있는 것처럼 서로를 찾습니다. 계정이 필요 없고, 중간에 저희 서버도 없습니다.

온라인 플레이를 더한 [NX2Apple](https://github.com/LNPANDY/NX2Apple)입니다. NX2Apple 옆에 따로 설치되며 설정도 각자 따로 둡니다.

<img src="fork/readme/play-together-ko.png" width="384" alt="함께 플레이">

## 다운로드

[릴리스](https://github.com/Lumysia/nx2apple-online/releases)에서 앱을 받아 압축을 풉니다. 앱이 공증을 받지 않았기 때문에 처음에는 macOS가 실행을 막습니다. '시스템 설정' > '개인정보 보호 및 보안'을 열고 '그래도 열기'를 누르세요(이전 macOS에서는 앱을 마우스 오른쪽 버튼으로 눌러 '열기'). 나머지는 설정 안내를 따라가면 되고, 앱은 알아서 최신 상태를 유지합니다.

Apple 실리콘 Mac이나 Windows PC, 그리고 직접 만든 게임 덤프와 키가 필요합니다. Mac에서는 바로 플레이할 수 있고 iPhone·iPad 버전도 빌드합니다. Windows PC는 iPhone·iPad 버전을 빌드하고, 플레이는 그쪽에서 합니다. 친구와 함께하는 것도 됩니다.

## 함께 플레이

1. 게임 페이지에서 방을 열고 친구에게 링크를 보냅니다.
2. 친구가 링크를 열어 참가합니다.
3. 게임 안에서 로컬 무선 또는 LAN 플레이를 고릅니다.

모두 같은 게임의 같은 버전이 있어야 합니다. 방에 누가 있는지 보이고, 연결이 끊겨도 저절로 다시 이어집니다.

## 친구

친구에게는 전용 탭이 있습니다. 거기서 한 번의 클릭으로 내 플레이어를 만듭니다. 그다음 친구가 보낸 초대 링크로 친구를 추가합니다. 누가 플레이 중인지 보이고, 목록에서 바로 그 사람의 방에 들어갈 수 있습니다. 내 플레이어는 기기에서 만든 키이므로 가입할 것이 없습니다. 다른 기기는 짧은 코드로 연결하고, 한 번만 보여 주는 24단어 복구 키는 모든 기기를 잃어버릴 때를 대비해 보관하세요.

## 온라인 서버가 필요한 게임

로컬 플레이가 아니라 실제 온라인 서비스를 요구하는 게임도 있습니다. 그런 게임은 자체 계정을 쓰는 커뮤니티 서비스 [Nextendo Network](https://nextendo.network)에 로그인해서 즐길 수 있습니다. 선택 사항이며, 게임별로 켜기 전까지는 꺼져 있습니다.

## 다른 사람의 컴퓨터를 거치는 것

저희 서버는 없습니다. 기기들은 로컬 네트워크와 다른 사람들이 운영하는 공개 서비스를 통해 서로를 찾고, 모든 연결은 종단 간 암호화됩니다.

- **서로 찾기**: 내 기기는 친구나 내 초대 링크를 가진 사람만 읽을 수 있는 암호화된 주소 레코드를 Mainline DHT(BitTorrent가 쓰는 공개 네트워크)와 공개 Nostr 릴레이 네 곳에 게시합니다. 이들은 내 IP 주소는 볼 수 있지만 내가 누구인지, 내 친구가 누구인지는 알 수 없습니다. 같은 Wi-Fi에서는 기기끼리 매일 바뀌는 이름으로 서로를 직접 찾기도 합니다.
- **릴레이**: 두 기기가 직접 연결되지 못하면 연결이 릴레이를 거칩니다. 기본값은 n0의 무료 공개 릴레이입니다. 릴레이는 내 IP 주소와 보내는 데이터의 양은 볼 수 있지만, 무엇을 플레이하고 무슨 말을 하는지는 볼 수 없습니다. `online-server.json`에서 직접 운영하는 릴레이를 지정하거나 릴레이를 아예 쓰지 않도록 할 수 있습니다([방법](fork/README.md#another-server)).
- **프록시**: 앱은 이 중 어떤 것도 프록시로 보내지 않습니다. VPN을 쓰면 다른 트래픽과 마찬가지로 이것도 VPN을 거칩니다.
- Nextendo Network는 로그인한 게임에서만 쓰입니다.

## 크레딧

- LNPANDY와 기여자들의 [NX2Apple](https://github.com/LNPANDY/NX2Apple): 이 앱의 바탕입니다. 어떤 게임이 잘 돌아가는지는 [NX2Apple 호환성 목록](https://lnpandy.github.io/NX2Apple/)에서 볼 수 있습니다.
- seedds의 [nxnative](https://github.com/seedds/nxnative): 게임을 네이티브로 실행하는 부분과 그 바탕이 된 모든 것.
- [Burrow](https://github.com/Lumysia/burrow): 플레이어, 친구, 방, 그리고 그 사이의 연결. n0의 [iroh](https://github.com/n0-computer/iroh) 위에서 동작합니다.
- 온라인 기능의 바탕이 된 작업: MJC626의 [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online), cyril94440의 seedds/nxnative#3257, RobiiAragon의 [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio).

이 저장소가 NX2Apple을 어떻게 따라가는지는 [fork/README.md](fork/README.md)에, 온라인 플레이가 어떻게 동작하는지는 [fork/p2p.md](fork/p2p.md)에 있습니다(둘 다 영어).

## 라이선스와 법적 고지

MIT 라이선스입니다. [LICENSE](LICENSE)와 [NOTICE](NOTICE)를 보세요.

이미 가진 게임을 위한 도구입니다. 게임, 키, Nintendo 코드를 전혀 포함하지 않으며, 그것들을 구해 주지도 않습니다. Nintendo 및 Nextendo Network와 관련이 없습니다. 개인 백업에 관한 법은 나라마다 다릅니다. 사는 곳의 법을 따르고, 게임 파일이나 키는 절대 공유하지 마세요.
