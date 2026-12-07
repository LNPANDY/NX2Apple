<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**Vos jeux Switch sur Mac et iPhone, entre amis.**

[English](README.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · **Français** · [Español](README.es.md) · [Italiano](README.it.md) · [Português (Brasil)](README.pt-BR.md) · [Svenska](README.sv.md)

</div>

NX2Apple Online transforme les jeux Switch que vous possédez en apps pour Mac, iPhone et iPad, et vous permet d’y jouer ensemble par Internet. Les jeux prévus pour le jeu en local sans fil se trouvent comme si vous étiez dans la même pièce. Aucun compte à créer, et aucun serveur à nous entre vous.

C’est [NX2Apple](https://github.com/LNPANDY/NX2Apple) avec le jeu en ligne en plus. Il s’installe à côté de NX2Apple et garde ses propres réglages.

<img src="fork/readme/play-together-fr.png" width="384" alt="Jouer ensemble">

## Téléchargement

Téléchargez l’app depuis les [versions publiées](https://github.com/Lumysia/nx2apple-online/releases) et décompressez-la. L’app n’est pas notarisée, donc la première fois macOS la bloque : ouvrez Réglages Système > Confidentialité et sécurité et cliquez sur Ouvrir quand même (sur un macOS plus ancien, clic droit sur l’app puis Ouvrir). La configuration vous guide pour le reste, et l’app se met à jour toute seule.

Il vous faut un Mac avec puce Apple ou un PC Windows, ainsi que vos propres dumps de jeux et vos clés. Un Mac fait tourner les jeux lui-même et construit l’app iPhone et iPad. Un PC Windows construit l’app iPhone et iPad, et c’est là que vous jouez, entre amis aussi.

## Jouer ensemble

1. Ouvrez un salon depuis la page du jeu et envoyez le lien à vos amis.
2. Vos amis ouvrent le lien et rejoignent le salon.
3. Dans le jeu, choisissez le jeu en local sans fil ou en LAN.

Tout le monde doit avoir le même jeu, dans la même version. Le salon montre qui est là, et une connexion coupée se rétablit d’elle-même.

## Amis

Les amis ont leur propre onglet. Créez-y votre joueur en un clic, puis ajoutez un ami avec le lien d’invitation qu’il vous envoie. Vous voyez qui joue et pouvez rejoindre leur salon directement depuis la liste. Votre joueur est une clé créée sur votre appareil, donc il n’y a rien à quoi s’inscrire. Associez vos autres appareils avec un code court, et gardez la clé de récupération de 24 mots qui ne s’affiche qu’une fois, au cas où vous perdriez tous vos appareils.

## Jeux avec serveurs en ligne

Certains jeux demandent un vrai service en ligne plutôt que le jeu en local. Pour ceux-là, vous pouvez vous connecter à [Nextendo Network](https://nextendo.network), un service communautaire avec ses propres comptes. C’est facultatif, et désactivé tant que vous ne l’activez pas pour un jeu.

## Ce qui passe par les ordinateurs d’autres personnes

Nous n’avons aucun serveur. Les appareils se trouvent sur le réseau local et grâce à des services publics gérés par d’autres, et chaque connexion est chiffrée de bout en bout.

- **Se trouver** : vos appareils publient des enregistrements d’adresse chiffrés, lisibles seulement par vos amis ou par quelqu’un qui a votre lien d’invitation, sur la DHT Mainline (le réseau public qu’utilise BitTorrent) et sur quatre relais Nostr publics. Ceux-ci voient votre adresse IP, mais pas qui vous êtes ni qui sont vos amis. Sur le même Wi-Fi, les appareils se trouvent aussi directement, sous des noms qui changent chaque jour.
- **Relais** : quand deux appareils ne peuvent pas se connecter directement, la connexion passe par un relais. Par défaut, c’est le relais public gratuit de n0. Un relais voit votre adresse IP et la quantité de données que vous envoyez, mais jamais à quoi vous jouez ni ce que vous dites. Vous pouvez indiquer votre propre relais, ou aucun, dans `online-server.json` ([comment](fork/README.md#another-server)).
- **Proxys** : l’app n’envoie rien de tout cela par un proxy. Un VPN les couvre comme n’importe quel autre trafic.
- Nextendo Network ne sert qu’aux jeux pour lesquels vous vous y connectez.

## Remerciements

- [NX2Apple](https://github.com/LNPANDY/NX2Apple) de LNPANDY et ses contributeurs : l’app sur laquelle celle-ci est construite. Les jeux qui tournent bien sont sur [la liste de compatibilité de NX2Apple](https://lnpandy.github.io/NX2Apple/).
- [nxnative](https://github.com/seedds/nxnative) de seedds, qui fait tourner les jeux nativement, et tout ce sur quoi il repose.
- [Burrow](https://github.com/Lumysia/burrow) : les joueurs, les amis, les salons et les connexions entre eux, sur [iroh](https://github.com/n0-computer/iroh) de n0.
- Les travaux en ligne sur lesquels ce projet s’appuie : [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online) de MJC626, seedds/nxnative#3257 de cyril94440 et [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio) de RobiiAragon.

La façon dont ce dépôt suit NX2Apple est décrite dans [fork/README.md](fork/README.md), et le fonctionnement du jeu en ligne dans [fork/p2p.md](fork/p2p.md) (tous deux en anglais).

## Licence et mentions légales

MIT, voir [LICENSE](LICENSE) et [NOTICE](NOTICE).

C’est un outil pour les jeux que vous possédez déjà. Il ne contient aucun jeu, aucune clé ni aucun code de Nintendo, et ne vous les procure pas. Sans lien avec Nintendo ni Nextendo Network. Les lois sur les copies de sauvegarde personnelles varient selon les pays : respectez celles du vôtre, et ne partagez jamais de fichiers de jeu ni de clés.
