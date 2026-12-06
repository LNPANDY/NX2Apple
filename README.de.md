<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**Deine Switch-Spiele auf Mac und iPhone, zusammen mit Freunden.**

[English](README.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · **Deutsch** · [Français](README.fr.md) · [Español](README.es.md) · [Italiano](README.it.md) · [Português (Brasil)](README.pt-BR.md) · [Svenska](README.sv.md)

</div>

NX2Apple Online macht aus den Switch-Spielen, die du besitzt, Apps für Mac, iPhone und iPad, und lässt dich übers Internet gemeinsam spielen. Spiele für den lokalen Drahtlosmodus finden sich, als säßet ihr im selben Raum. Du brauchst kein Konto, und kein Server von uns sitzt dazwischen.

Es ist [NX2Apple](https://github.com/LNPANDY/NX2Apple) mit Onlinespiel. Es wird neben NX2Apple installiert und behält seine eigenen Einstellungen.

<img src="fork/readme/play-together-de.png" width="384" alt="Zusammen spielen">

## Download

Lade die App aus den [Releases](https://github.com/Lumysia/nx2apple-online/releases) und entpacke sie. Die App ist nicht notarisiert, deshalb blockiert macOS sie beim ersten Mal: Öffne Systemeinstellungen > Datenschutz & Sicherheit und klicke auf „Dennoch öffnen“ (auf älterem macOS: Rechtsklick auf die App und „Öffnen“). Den Rest erledigt die Einrichtung, und die App hält sich selbst aktuell.

Du brauchst einen Mac mit Apple-Chip oder einen Windows-PC sowie eigene Spiel-Dumps und Schlüssel. Ein Mac spielt die Spiele selbst und baut die App für iPhone und iPad. Ein Windows-PC baut die App für iPhone und iPad, und dort spielst du, auch mit Freunden.

## Zusammen spielen

1. Öffne auf der Seite des Spiels einen Raum und schick deinen Freunden den Link.
2. Deine Freunde öffnen den Link und treten bei.
3. Wähle im Spiel den lokalen Drahtlos- oder LAN-Modus.

Alle brauchen dasselbe Spiel in derselben Version. Der Raum zeigt, wer dabei ist, und eine abgebrochene Verbindung baut sich von selbst wieder auf.

## Freunde

Freunde haben einen eigenen Tab. Lege dort mit einem Klick deinen Spieler an, mit einem ausgedachten Namen und einem Tier, das du gegen ein Foto tauschen kannst. Füge dann Freunde über den Einladungslink hinzu, den sie dir schicken. Du siehst, wann Freunde spielen, und kannst ihrem Raum direkt aus der Liste beitreten. Dein Spieler ist ein Schlüssel, der auf deinem Gerät erzeugt wird. Du musst dich also nirgends registrieren. Verknüpfe deine anderen Geräte mit einem kurzen Code und bewahre den Wiederherstellungsschlüssel auf, den du nur einmal siehst, falls alle Geräte verloren gehen.

## Spiele mit Onlineservern

Manche Spiele brauchen einen echten Onlinedienst statt lokalem Spiel. Für sie kannst du dich bei [Nextendo Network](https://nextendo.network) anmelden, einem Community-Dienst mit eigenen Konten. Das ist freiwillig und bleibt aus, bis du es für ein Spiel einschaltest.

## Was über die Rechner anderer läuft

- **Sich finden**: Räume und Freunde werden als signierte Einträge im Mainline-DHT veröffentlicht, dem öffentlichen Netz, das BitTorrent nutzt.
- **Relays**: Wenn zwei Geräte keine direkte Verbindung bekommen, läuft sie über ein Relay. Standardmäßig ist das das kostenlose öffentliche Relay von n0. In `online-server.json` kannst du ein eigenes Relay angeben oder gar keins ([wie](fork/README.md#another-server)).
- Die Verbindungen sind Ende-zu-Ende verschlüsselt: Ein Relay sieht nie, was du spielst oder sagst.
- Nextendo Network wird nur für die Spiele genutzt, bei denen du dich dort anmeldest.

## Dank

- [NX2Apple](https://github.com/LNPANDY/NX2Apple) von LNPANDY und den Mitwirkenden: die App, auf der diese aufbaut. Welche Spiele gut laufen, steht in [NX2Apples Kompatibilitätsliste](https://lnpandy.github.io/NX2Apple/).
- [nxnative](https://github.com/seedds/nxnative) von seedds, das die Spiele nativ ausführt, und alles, worauf es aufbaut.
- [iroh](https://github.com/n0-computer/iroh) von n0: die Verbindungen zwischen den Spielern.
- Die Onlinearbeit, auf der dies aufbaut: [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online) von MJC626, seedds/nxnative#3257 von cyril94440 und [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio) von RobiiAragon.

Wie dieses Repository NX2Apple folgt, steht in [fork/README.md](fork/README.md) (Englisch).

## Lizenz und Rechtliches

MIT, siehe [LICENSE](LICENSE) und [NOTICE](NOTICE).

Dies ist ein Werkzeug für Spiele, die du bereits besitzt. Es enthält keine Spiele, Schlüssel oder Nintendo-Code und beschafft sie dir auch nicht. Nicht mit Nintendo oder Nextendo Network verbunden. Die Gesetze zu privaten Sicherungskopien sind von Land zu Land verschieden: Halte dich an deine, und gib niemals Spieldateien oder Schlüssel weiter.
