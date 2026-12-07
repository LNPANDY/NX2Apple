<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**Dina Switch-spel på Mac och iPhone, tillsammans med vänner.**

[English](README.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · [Italiano](README.it.md) · [Português (Brasil)](README.pt-BR.md) · **Svenska**

</div>

NX2Apple Online bygger Switch-spelen du äger till appar för Mac, iPhone och iPad, och låter er spela tillsammans över internet. Spel som är gjorda för lokalt trådlöst spel hittar varandra som om ni satt i samma rum. Du behöver inget konto, och ingen server av våra sitter emellan.

Det är [NX2Apple](https://github.com/LNPANDY/NX2Apple) med onlinespel. Den installeras bredvid NX2Apple och har sina egna inställningar.

<img src="fork/readme/play-together-sv.png" width="384" alt="Spela tillsammans">

## Ladda ner

Hämta appen från [versionerna](https://github.com/Lumysia/nx2apple-online/releases) och packa upp den. Appen är inte notariserad, så första gången blockerar macOS den: öppna Systeminställningar > Integritet och säkerhet och klicka på Öppna ändå (på äldre macOS högerklickar du på appen och väljer Öppna). Konfigurationen guidar dig genom resten, och appen håller sig själv uppdaterad.

Du behöver en Mac med Apple-chip eller en Windows-dator, och dina egna speldumpar och nycklar. En Mac kör spelen själv och bygger appen för iPhone och iPad. En Windows-dator bygger appen för iPhone och iPad, och där spelar du, även med vänner.

## Spela tillsammans

1. Öppna ett rum på spelets sida och skicka länken till dina vänner.
2. Dina vänner öppnar länken och går med.
3. Välj lokalt trådlöst spel eller LAN-spel i spelet.

Alla behöver samma spel i samma version. Rummet visar vilka som är med, och en bruten anslutning kopplas upp igen av sig själv.

## Vänner

Vänner har en egen flik. Skapa din spelare där med ett klick och lägg sedan till en vän med inbjudningslänken som hen skickar dig. Du ser vilka som spelar och kan gå med i deras rum direkt från listan. Din spelare är en nyckel som skapas på din enhet, så det finns inget att registrera sig för. Koppla ihop dina andra enheter med en kort kod och spara återställningsnyckeln på 24 ord som visas en enda gång, ifall alla enheter försvinner.

## Spel med onlineservrar

Vissa spel kräver en riktig onlinetjänst i stället för lokalt spel. För dem kan du logga in på [Nextendo Network](https://nextendo.network), en communitytjänst med egna konton. Det är frivilligt och avstängt tills du slår på det för ett spel.

## Vad som går via andras datorer

Vi har ingen egen server. Enheterna hittar varandra på det lokala nätverket och via publika tjänster som andra driver, och varje anslutning är krypterad hela vägen.

- **Hitta varandra**: dina enheter publicerar krypterade adressposter, som bara dina vänner eller den som har din inbjudningslänk kan läsa, i Mainline-DHT (det publika nätverk som BitTorrent använder) och på fyra publika Nostr-reläer. Dessa ser din IP-adress men inte vem du är eller vilka dina vänner är. På samma Wi-Fi hittar enheterna också varandra direkt, under namn som byts varje dag.
- **Reläer**: när två enheter inte kan ansluta direkt går anslutningen via ett relä. Som standard är det n0:s kostnadsfria publika relä. Ett relä ser din IP-adress och hur mycket du skickar, men aldrig vad du spelar eller säger. Du kan ange ett eget relä, eller inget alls, i `online-server.json` ([hur](fork/README.md#another-server)).
- **Proxy**: appen skickar inget av detta via en proxy. Ett VPN omfattar det på samma sätt som all annan trafik.
- Nextendo Network används bara för de spel du loggar in på det med.

## Tack

- [NX2Apple](https://github.com/LNPANDY/NX2Apple) av LNPANDY och bidragsgivarna: appen som den här bygger på. Vilka spel som fungerar bra står i [NX2Apples kompatibilitetslista](https://lnpandy.github.io/NX2Apple/).
- [nxnative](https://github.com/seedds/nxnative) av seedds, som kör spelen nativt, och allt det bygger på.
- [Burrow](https://github.com/Lumysia/burrow): spelarna, vännerna, rummen och anslutningarna mellan dem, på [iroh](https://github.com/n0-computer/iroh) av n0.
- Onlinearbetet som det här bygger på: [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online) av MJC626, seedds/nxnative#3257 av cyril94440 och [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio) av RobiiAragon.

Hur det här repositoriet följer NX2Apple står i [fork/README.md](fork/README.md), och hur onlinespelet fungerar i [fork/p2p.md](fork/p2p.md) (båda på engelska).

## Licens och juridik

MIT, se [LICENSE](LICENSE) och [NOTICE](NOTICE).

Det här är ett verktyg för spel du redan äger. Det innehåller inga spel, nycklar eller Nintendo-kod och skaffar dem inte åt dig. Inte knutet till Nintendo eller Nextendo Network. Lagar om privata säkerhetskopior skiljer sig mellan länder: följ dina, och dela aldrig spelfiler eller nycklar.
