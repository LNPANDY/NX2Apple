<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**Seus jogos de Switch no Mac e no iPhone, com os amigos.**

[English](README.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · [Italiano](README.it.md) · **Português (Brasil)** · [Svenska](README.sv.md)

</div>

O NX2Apple Online transforma os jogos de Switch que você tem em apps para Mac, iPhone e iPad, e deixa você jogar junto com os amigos pela internet. Jogos feitos para o modo sem fio local se encontram como se todo mundo estivesse na mesma sala. Não precisa de conta, e não há nenhum servidor nosso no meio.

É o [NX2Apple](https://github.com/LNPANDY/NX2Apple) com jogo online. Ele é instalado ao lado do NX2Apple e mantém as próprias configurações.

<img src="fork/readme/play-together-pt-br.png" width="384" alt="Jogar junto">

## Download

Baixe o app nas [versões publicadas](https://github.com/Lumysia/nx2apple-online/releases) e descompacte. O app não é notarizado, então na primeira vez o macOS bloqueia: abra Ajustes do Sistema > Privacidade e Segurança e clique em Abrir Mesmo Assim (em macOS mais antigos, clique com o botão direito no app e escolha Abrir). A configuração guia você no resto, e o app se mantém atualizado sozinho.

Você precisa de um Mac com chip Apple ou de um PC com Windows, e dos seus próprios dumps de jogos e chaves. Um Mac roda os jogos e também gera o app para iPhone e iPad. Um PC com Windows gera o app para iPhone e iPad, e você joga lá, com os amigos também.

## Jogar junto

1. Abra uma sala na página do jogo e mande o link para os seus amigos.
2. Seus amigos abrem o link e entram.
3. No jogo, escolha o modo sem fio local ou LAN.

Todos precisam do mesmo jogo, na mesma versão. A sala mostra quem está nela, e uma conexão que cai volta sozinha.

## Amigos

Os amigos têm uma aba própria. Crie seu jogador ali com um clique e depois adicione um amigo com o link de convite que ele mandar. Você vê quem está jogando e pode entrar na sala deles direto da lista. Seu jogador é uma chave criada no seu aparelho, então não há cadastro nenhum. Vincule seus outros aparelhos com um código curto e guarde a chave de recuperação de 24 palavras que aparece só uma vez, para o caso de perder todos os aparelhos.

## Jogos com servidores online

Alguns jogos pedem um serviço online de verdade em vez do jogo local. Para eles, você pode entrar no [Nextendo Network](https://nextendo.network), um serviço da comunidade com contas próprias. É opcional e fica desligado até você ativar para um jogo.

## O que passa pelos computadores de outras pessoas

Não há nenhum servidor nosso. Os aparelhos se encontram na rede local e por meio de serviços públicos mantidos por outras pessoas, e toda conexão tem criptografia de ponta a ponta.

- **Encontrar uns aos outros**: seus aparelhos publicam registros de endereço criptografados, que só seus amigos ou quem tem o seu link de convite conseguem ler, na DHT Mainline (a rede pública que o BitTorrent usa) e em quatro relays Nostr públicos. Esses veem o seu endereço IP, mas não quem você é nem quem são seus amigos. No mesmo Wi-Fi, os aparelhos também se encontram diretamente, com nomes que mudam todo dia.
- **Relays**: quando dois aparelhos não conseguem se conectar diretamente, a conexão passa por um relay. Por padrão é o relay público e gratuito da n0. Um relay vê o seu endereço IP e quanto você envia, mas nunca o que você joga nem o que diz. Você pode indicar o seu próprio relay, ou nenhum, no `online-server.json` ([como](fork/README.md#another-server)).
- **Proxies**: o app não envia nada disso por um proxy. Uma VPN cobre isso como qualquer outro tráfego.
- O Nextendo Network só é usado nos jogos em que você entra com ele.

## Créditos

- [NX2Apple](https://github.com/LNPANDY/NX2Apple), de LNPANDY e colaboradores: o app em que este se baseia. Quais jogos rodam bem está na [lista de compatibilidade do NX2Apple](https://lnpandy.github.io/NX2Apple/).
- [nxnative](https://github.com/seedds/nxnative), de seedds, que roda os jogos de forma nativa, e tudo em que ele se apoia.
- [Burrow](https://github.com/Lumysia/burrow): jogadores, amigos, salas e as conexões entre eles, sobre o [iroh](https://github.com/n0-computer/iroh), da n0.
- O trabalho online em que este se apoia: [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online) de MJC626, seedds/nxnative#3257 de cyril94440 e [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio) de RobiiAragon.

Como este repositório acompanha o NX2Apple está em [fork/README.md](fork/README.md), e como o jogo online funciona está em [fork/p2p.md](fork/p2p.md) (ambos em inglês).

## Licença e aviso legal

MIT, veja [LICENSE](LICENSE) e [NOTICE](NOTICE).

É uma ferramenta para jogos que você já tem. Não traz jogos, chaves nem código da Nintendo, e não consegue nada disso para você. Sem vínculo com a Nintendo nem com o Nextendo Network. As leis sobre cópias de segurança pessoais mudam de país para país: siga as suas e nunca compartilhe arquivos de jogos ou chaves.
