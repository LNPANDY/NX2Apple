<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**I tuoi giochi Switch su Mac e iPhone, con gli amici.**

[English](README.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · **Italiano** · [Português (Brasil)](README.pt-BR.md) · [Svenska](README.sv.md)

</div>

NX2Apple Online trasforma i giochi Switch che possiedi in app per Mac, iPhone e iPad, e ti fa giocare insieme via internet. I giochi pensati per il gioco in locale wireless si trovano come se foste nella stessa stanza. Non serve un account e non c’è nessun nostro server in mezzo.

È [NX2Apple](https://github.com/LNPANDY/NX2Apple) con il gioco online in più. Si installa accanto a NX2Apple e tiene le proprie impostazioni.

<img src="fork/readme/play-together-it.png" width="384" alt="Gioca insieme">

## Download

Scarica l’app dalle [release](https://github.com/Lumysia/nx2apple-online/releases) ed estraila. L’app non è autenticata da Apple, quindi la prima volta macOS la blocca: apri Impostazioni di Sistema > Privacy e sicurezza e fai clic su Apri comunque (sui macOS meno recenti, clic destro sull’app e poi Apri). Per il resto ti guida la configurazione, e l’app si tiene aggiornata da sola.

Ti servono un Mac con chip Apple o un PC Windows, e i tuoi dump dei giochi e le tue chiavi. Un Mac fa girare i giochi da sé e crea l’app per iPhone e iPad. Un PC Windows crea l’app per iPhone e iPad, e giochi lì, anche con gli amici.

## Gioca insieme

1. Apri una stanza dalla pagina del gioco e manda il link ai tuoi amici.
2. I tuoi amici aprono il link ed entrano.
3. Nel gioco, scegli il gioco in locale wireless o in LAN.

Serve a tutti lo stesso gioco, nella stessa versione. La stanza mostra chi c’è, e una connessione caduta si riprende da sola.

## Amici

Gli amici hanno una scheda tutta loro. Crea lì il tuo giocatore con un clic, poi aggiungi un amico con il link d’invito che ti manda. Vedi chi sta giocando e puoi entrare nella loro stanza direttamente dall’elenco. Il tuo giocatore è una chiave creata sul tuo dispositivo, quindi non c’è niente a cui iscriversi. Collega gli altri tuoi dispositivi con un codice breve e conserva la chiave di recupero di 24 parole che ti viene mostrata una sola volta, nel caso perdessi tutti i dispositivi.

## Giochi con server online

Alcuni giochi chiedono un vero servizio online invece del gioco in locale. Per quelli puoi accedere a [Nextendo Network](https://nextendo.network), un servizio della community con i propri account. È facoltativo e resta spento finché non lo attivi per un gioco.

## Cosa passa per i computer di altri

Non c’è nessun nostro server. I dispositivi si trovano sulla rete locale e tramite servizi pubblici gestiti da altri, e ogni connessione è cifrata end-to-end.

- **Trovarsi**: i tuoi dispositivi pubblicano record di indirizzo cifrati, che possono leggere solo i tuoi amici o chi ha il tuo link d’invito, sulla DHT Mainline (la rete pubblica che usa BitTorrent) e su quattro relay Nostr pubblici. Questi vedono il tuo indirizzo IP, ma non chi sei né chi sono i tuoi amici. Sulla stessa rete Wi-Fi i dispositivi si trovano anche direttamente, con nomi che cambiano ogni giorno.
- **Relay**: quando due dispositivi non riescono a collegarsi direttamente, la connessione passa da un relay. Di base è il relay pubblico gratuito di n0. Un relay vede il tuo indirizzo IP e quanto invii, ma mai a cosa giochi né cosa dici. Puoi indicare un relay tuo, o nessuno, in `online-server.json` ([come](fork/README.md#another-server)).
- **Proxy**: l’app non fa passare nulla di tutto questo da un proxy. Una VPN lo copre come qualsiasi altro traffico.
- Nextendo Network si usa solo per i giochi con cui vi accedi.

## Riconoscimenti

- [NX2Apple](https://github.com/LNPANDY/NX2Apple) di LNPANDY e dei suoi collaboratori: l’app su cui si basa questa. Quali giochi funzionano bene è nell’[elenco di compatibilità di NX2Apple](https://lnpandy.github.io/NX2Apple/).
- [nxnative](https://github.com/seedds/nxnative) di seedds, che esegue i giochi in modo nativo, e tutto ciò su cui poggia.
- [Burrow](https://github.com/Lumysia/burrow): i giocatori, gli amici, le stanze e le connessioni tra loro, su [iroh](https://github.com/n0-computer/iroh) di n0.
- Il lavoro online su cui si basa: [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online) di MJC626, seedds/nxnative#3257 di cyril94440 e [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio) di RobiiAragon.

Come questo repository segue NX2Apple è spiegato in [fork/README.md](fork/README.md), e come funziona il gioco online in [fork/p2p.md](fork/p2p.md) (entrambi in inglese).

## Licenza e note legali

MIT, vedi [LICENSE](LICENSE) e [NOTICE](NOTICE).

È uno strumento per i giochi che possiedi già. Non contiene giochi, chiavi né codice Nintendo, e non te li procura. Non affiliato con Nintendo né con Nextendo Network. Le leggi sulle copie di backup personali cambiano da paese a paese: rispetta le tue, e non condividere mai file di gioco o chiavi.
