Follows [README.md](README.md) as of v1.5.4

<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="frontend/screenshots/logo-dark.png">
  <img src="frontend/screenshots/logo-light.png" width="360" alt="NX2Apple, by nxnative">
</picture>

**I tuoi giochi Switch, in esecuzione sul tuo iPhone.**

**Non è un emulatore. Nessun terminale. Un'app per macOS o Windows esegue l'intera build in pochi clic.**

[![Stars](https://img.shields.io/github/stars/LNPANDY/NX2Apple?style=social)](https://github.com/LNPANDY/NX2Apple/stargazers)
[![Forks](https://img.shields.io/github/forks/LNPANDY/NX2Apple?style=social)](https://github.com/LNPANDY/NX2Apple/network/members)
[![Issues](https://img.shields.io/github/issues/LNPANDY/NX2Apple)](https://github.com/LNPANDY/NX2Apple/issues)
[![License](https://img.shields.io/github/license/LNPANDY/NX2Apple)](LICENSE)
[![Giochi](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2FLNPANDY%2FNX2Apple%2Fmain%2F.github%2Fbadges%2Fgames.json)](https://lnpandy.github.io/NX2Apple/)

[![中文](https://img.shields.io/badge/🇨🇳_中文-available-green)](README.zh-CN.md)
[![English](https://img.shields.io/badge/🇺🇸_English-available-green)](README.md)
[![Svenska](https://img.shields.io/badge/🇸🇪_Svenska-available-green)](README.sv.md)
[![Deutsch](https://img.shields.io/badge/🇩🇪_Deutsch-available-green)](README.de.md)
[![Français](https://img.shields.io/badge/🇫🇷_Français-available-green)](README.fr.md)
[![Italiano](https://img.shields.io/badge/🇮🇹_Italiano-current-blue)](README.it.md)

<img src="frontend/screenshots/hero-features-en.png" width="100%" alt="NX2Apple — Giochi Switch su iPhone e Mac">

#### 🆕 Ultime novità in evidenza

- **Spazio di lavoro multi-engine e interfaccia Dark Glass**: passa con un clic nella parte superiore della pagina Compilazioni o nelle Impostazioni tra `nxnative`, `nxkit (Beta)` (con aggiornamento automatico verificato con Ed25519 e supporto overlay in modalità console tramite `NXKIT_OVERLAY`) e `MacNativeGames` (dedicato a 5 titoli first-party curati su Mac), tutto racchiuso nell'interfaccia unificata Dark Glass e nella modalità console a due colonne riprogettata per il controller.
- **Framework iOS caricati a caldo, firma `.p12` su dispositivo e IPA condiviso leggero**: tutti i tuoi giochi condividono un'app contenitore compatta di poche decine di megabyte (gli shader `DMMSLTR1` vengono spostati in archivi `.img` esterni con unione automatica in primo piano dei file `.nxpart`). Aggiungi o aggiorna i giochi inviando o esportando `DmGame.framework` in `Documents/Frameworks` senza reinstallare l'IPA contenitore (chi usa il sideloading può importare un certificato `.p12` nell'app iOS per la firma automatica direttamente sul dispositivo), in **10 lingue**.
- **Seed di compilazione persistenti e aggiornamento rapido in blocco**: le compilazioni eseguite con `1.5` conservano i `build-seeds`, così la maggior parte dei successivi aggiornamenti dell'engine si completa in pochi minuti tramite l'aggiornamento in blocco senza dover mantenere i pacchetti originali del gioco né le cartelle `_build`, insieme ai badge di versione dell'aggiornamento per ciascun gioco (come `1.5`) e al recupero a tre vie dei file `.img` mancanti. Il launcher per Windows (`NX2Apple-windows-x64.zip`) aggiunge inoltre una coda multi-gioco generale `BuildQueue`, un heap emulato che cresce fino a 2 GiB su richiesta e l'aggiornamento automatico integrato (`NX2Apple.exe`).
- **Comandi rapidi con guida Picture-in-Picture, mixaggio audio e controller**: iPhone e iPad aggiungono una procedura guidata integrata in 6 passaggi Aggiungi alla schermata Home con una scheda opzionale Picture-in-Picture e avvio automatico al collegamento di un controller, mixaggio audio in background (`DM_AUDIO_MIX`), ritaglio interattivo delle copertine `16:9`, editor visivo del layout touch, divisione dei Joy-Con Bluetooth in orizzontale su Mac e supporto per Steam Controller (2026).
- **261 profili di gioco, inclusi 22 titoli Switch 2**: seleziona una cartella di gioco Switch 2 o un file `.nup` nel launcher per Mac o Windows senza bisogno di `prod.keys`, con fallback automatico sui banner Nintendo eShop su Mac, iOS e Windows.

Ogni versione è elencata nel [changelog](CHANGELOG.it.md).

</div>

---

## Cos'è NX2Apple

NX2Apple esegue i giochi Nintendo Switch sul tuo Mac e sul tuo iPhone a partire dai dump dei tuoi giochi. Non è un
emulatore: il codice stesso del gioco gira nativamente su Apple Silicon ed è renderizzato con Metal. Un'app per Mac, il
launcher, esegue la compilazione in pochi clic (estrazione, riscrittura del codice, traduzione degli shader, creazione del pacchetto) e
raccoglie i tuoi giochi in una libreria da cui avviarli con **Gioca**, proprio come su una Switch.

<img src="frontend/screenshots/launcher-library.webp" width="100%" alt="Il launcher: una libreria di giochi compilati e una compilazione in corso">

È un fork della community di **[nxnative](https://github.com/seedds/nxnative)**, che svolge il lavoro vero e proprio
(il rewriter del codice, l'host Horizon, NVN su Metal e il profilo di ogni singolo gioco). Questo fork aggiunge il
launcher e una breve serie di patch, seguendo gli aggiornamenti di nxnative ogni giorno.

## Requisiti

- **Un Mac con Apple Silicon.** Il launcher si apre su **macOS 13 o successivo**. La compilazione richiede Xcode con
  l'SDK di iOS, mentre i giochi NVN richiedono [Xcode](https://developer.apple.com/download/all/?q=Xcode%2027.2) 27.2 (macOS 26.6
  o successivo), a meno che non vengano compilati con `--allow-other-metal`. Scarica la versione 27.2 dalla pagina di download di Apple, non la versione più recente di
  Xcode presente sull'App Store. Se sono installate entrambe le versioni, assegna alla 27.2 un nome distinto come `Xcode-27.2.app`. In **Impostazioni → Strumenti → Scegli Xcode…**, seleziona la copia da usare con NX2Apple, anche su un'unità esterna. Durante la configurazione iniziale fai clic su **Configura più tardi** per accedere alle Impostazioni, poi su **Esegui di nuovo la configurazione** dopo aver scelto Xcode. **Usa Xcode di sistema** segue la selezione da riga di comando del Mac (ad esempio `sudo xcode-select -s /Applications/Xcode-27.2.app`).
- **I dump dei tuoi giochi** (NSP o XCI) e **il tuo file `prod.keys`** estratto dalla tua console. Nulla è
  incluso, scaricato o cercato automaticamente per te. Lo stesso file `prod.keys` apre tutti i tuoi giochi
  Switch. Un dump recente copre tutti i titoli commerciali. I giochi Switch 2 (una cartella di gioco o un file
  `.nup`) non hanno bisogno di `prod.keys`.
- Per iPhone o iPad: iOS o iPadOS 26 o successivo e un dispositivo recente. I dispositivi più datati non sono stati testati.

L'app include al suo interno gli strumenti di compilazione e Python, per cui non serve installare né Homebrew né Python.
Né l'engine predefinito `nxnative` né l'engine nativo `nxkit` richiedono .NET, solo l'engine S2Arm ne ha bisogno e l'app installa per esso il .NET SDK con un clic. La pagina delle dipendenze del launcher verifica ogni requisito e
installa tutto ciò che può con un solo clic.

## Installazione

1. **Scarica l'app**: scarica `NX2Apple-macOS-arm64.zip` dall'[ultima versione](https://github.com/LNPANDY/NX2Apple/releases/latest) ed estrailo.
2. **Aprila la prima volta facendo clic con il tasto destro e scegliendo Apri.** L'app non è firmata con un certificato
   sviluppatore Apple a pagamento, quindi macOS chiede conferma prima del primo avvio, dopodiché si aprirà normalmente.
3. **Segui la configurazione iniziale.** Il launcher scarica il progetto con cui compila (tramite il pulsante **Scarica il repository**
   nella pagina di configurazione, che effettua un clone leggero in `~/NX2Apple`, o mostrando la procedura manuale tramite file ZIP se GitHub è lento),
   controlla gli strumenti indicati sopra e si aggiorna da solo in seguito. Non avrai mai bisogno di usare git manualmente.
4. **Compila un gioco.** Scegli la cartella del gioco (oppure seleziona singolarmente il gioco base, l'aggiornamento, i DLC e `prod.keys`),
   scegli **Questo Mac** o **iPhone / iPad** e premi il pulsante di compilazione. La pagina mostra le fasi reali e
   il tempo rimanente, mentre una compilazione interrotta riprende da dove si era fermata. La destinazione **iPhone / iPad** crea un'unica
   app sul dispositivo per tutti i tuoi giochi. Il launcher la firma tramite Xcode, la installa e vi copia dentro
   il gioco. Richiede un dispositivo associato al Mac.

La compilazione manuale da terminale è descritta in [BUILDING.it.md](BUILDING.it.md).

**Aggiornare un gioco già compilato.** I giochi compilati con `1.5` conservano in locale i seed di compilazione, perciò
quando sincronizzi i miglioramenti dell'engine puoi usare **Aggiorna** o **Aggiornamento in blocco** per aggiornare in pochi minuti
senza dover tenere i file NSP/XCI originali né le cartelle `_build`. Quando installi un file NSP di aggiornamento più recente per il
gioco stesso, seleziona il gioco nella libreria e scegli **Ricompila**, mantenendo selezionato il gioco base
e indicando il nuovo NSP in **Aggiornamenti e contenuti aggiuntivi** nella stessa cartella di destinazione. L'aggiornamento può
modificare sia il codice sia i dati del gioco, quindi il launcher compila la nuova versione riutilizzando il lavoro in cache dove
possibile. I salvataggi restano nella loro cartella esistente fuori dal file `.app`, organizzati per Title ID del gioco.
Ricompilare o aggiornare nella stessa libreria mantiene intatti tutti i progressi.

## L'app per iPhone e iPad

La destinazione **iPhone / iPad** compila un'unica app contenitore che raccoglie tutti i tuoi giochi, proprio come fa il launcher su Mac.
La sua libreria mostra ogni gioco con la propria copertina. In verticale è disposta su una singola colonna con il gioco selezionato
in alto. In orizzontale diventa un Cover Flow. Su iPad mostra una griglia.

<img src="frontend/screenshots/ios-library-en.webp" width="100%" alt="L'app per iPhone in verticale: la libreria con un'immagine principale e due copertine di gioco, le impostazioni di un gioco e un gioco che richiede i propri dati">

<img src="frontend/screenshots/ios-cover-flow-en.webp" width="100%" alt="L'app per iPhone in orizzontale: Cover Flow con le copertine di Hades II, Hades e Balatro">

- **Aggiungi i giochi dal Mac.** Compila un gioco con la destinazione **iPhone / iPad** e il launcher lo copierà
  all'interno dell'app. Puoi anche esportare un `DmGame.framework` autonomo e posizionarlo in
  `File > Su iPhone > NX2Apple > Frameworks` senza reinstallare l'app contenitore condivisa (chi usa il sideloading
  può importare il proprio certificato `.p12` nelle Impostazioni dell'app iOS così i framework non firmati vengono
  firmati automaticamente sul dispositivo). La nuova firma e la reinstallazione dell'app mantengono intatti i dati di gioco e i salvataggi.
- **Gioca.** Scegli un gioco e tocca **Gioca**. Se a un gioco mancano i dati o serve una versione più recente dell'app,
  la sua scheda lo segnala e propone direttamente la soluzione.
- **Impostazioni per ogni gioco.** Il pulsante delle impostazioni (o il tasto X sul controller) apre le opzioni di avvio
  di quel gioco. **Ripristina** riporta ogni scelta ai valori predefiniti.
- **Comandi rapidi sulla schermata Home.** Usa la procedura guidata integrata in 6 passaggi **Aggiungi alla schermata Home** (con una
  scheda guida opzionale in Picture-in-Picture) per creare icone `nx2apple://launch` sulla schermata Home o avviare
  automaticamente il gioco quando colleghi un controller.
- **Riproduci con altro audio.** Attiva **Riproduci con altro audio** (`DM_AUDIO_MIX`) affinché musica o podcast
  continuino a essere riprodotti senza interruzioni insieme ai tuoi giochi.
- **Cambia copertina.** Usa **Cambia copertina…** per scegliere un'immagine personalizzata e regolarla con lo strumento interattivo
  di ritaglio `16:9` con zoom e spostamento.
- **Controller o tastiera.** L'intera app si può usare con il controller: la croce direzionale e la levetta spostano la selezione, A
  conferma, B torna indietro, X apre le impostazioni e Y elenca i controller connessi. Una tastiera fisica funziona allo
  stesso modo.
- **Cartella dei dati di gioco.** Ogni gioco può leggere i propri dati da una cartella scelta nell'app File, ad
  esempio su un'unità esterna, oppure dalla cartella interna dell'app stessa.
- **Salvataggi in cloud.** Scegli una cartella su iCloud Drive per i salvataggi di un gioco in modo da mantenerli sincronizzati con il Mac.
- **Lingua.** L'app segue la lingua di sistema in tutte le **10 lingue** supportate (inglese, cinese semplificato,
  svedese, tedesco, francese, italiano, spagnolo, giapponese, coreano e portoghese brasiliano).

L'app richiede iOS o iPadOS 26 o successivo. Le copertine sono i banner dell'eShop che il launcher su Mac salva in cache
per i tuoi giochi.

## Come giocare

**Sul Mac**, un gioco completato compare nella libreria con la sua copertina. **Gioca** lo avvia.
Le **Opzioni di avvio** (specifiche per ogni gioco e mantenute anche dopo nuove compilazioni) regolano il frame rate, la modalità console (TV o
portatile), la scala di rendering e l'upscaling, la lingua del gioco, i controlli e altro ancora. La spiegazione dettagliata di ogni opzione si trova in
[docs/settings.md](https://github.com/seedds/nxnative/blob/100a5f2fe9e5ec6425ac80c54e3ea555ca089baf/docs/settings.md). Un controller può comandare sia il launcher sia i giochi.

**Sull'iPhone**, l'app mostra le stesse impostazioni prima dell'avvio del gioco: tocca **Gioca**. I controlli touch
sono disponibili in un layout 2D e uno 3D (tocca il pulsante in alto al centro per cambiare) e vengono sostituiti automaticamente quando colleghi un controller
(Xbox, PlayStation, Switch Pro, MFi). [docs/playing.md](https://github.com/seedds/nxnative/blob/100a5f2fe9e5ec6425ac80c54e3ea555ca089baf/docs/playing.md) illustra i controlli touch,
la vibrazione e i sensori di movimento. Brevi incertezze la prima volta che compare una nuova scena sono normali: l'app compila
la grafica per quella scena una sola volta e poi la memorizza. I dati del gioco (`romfs.img`) possono risiedere anche su un'unità esterna
selezionata tramite l'app File.

**Lingua del gioco.** Sul Mac, un gioco che include la lingua del tuo Mac si avvia direttamente in quella lingua: la riga **Lingua del gioco**
delle Opzioni di avvio la preseleziona finché non ne scegli un'altra (la versione 1.5 aggiunge anche il polacco e il tailandese)
e **Ripristina valori testati** torna a quell'impostazione. Un gioco privo della lingua del tuo Mac, un gioco compilato in un'altra lingua (`LANGUAGE`)
e ogni compilazione per iPhone partono invece nella lingua della compilazione, inglese per impostazione predefinita. Per qualsiasi impostazione non presente nel pannello,
puoi scrivere un file `env.txt` con righe nel formato `KEY=VALUE` (ad esempio `DM_LANG=zh-Hans`) in una di queste due posizioni:
`~/Library/Application Support/nxnative/<title ID>/env.txt` ha la precedenza e sopravvive alle ricompilazioni, mentre
`<App>.app/Contents/Resources/dm/env.txt` è quello interno all'app. Un'app per Mac
compilata prima che esistesse la riga della lingua richiede una nuova compilazione per mostrarla. Sull'iPhone, le stesse righe vanno inserite
in `Documents/env.txt` (`DM_FPS_TARGET=30` limita il frame rate per risparmiare batteria, `DM_OPMODE=0` seleziona la
modalità portatile). Quel file si applica a tutti i giochi dell'app condivisa. Per una riga dedicata a un singolo gioco
(ad esempio `DM_ROMFS_OVERLAY` per una mod), scrivila in `Documents/games/<title ID>/env.txt`. Se entrambi i
file impostano la stessa chiave, prevale il file del singolo gioco.
Per le mod c'è un metodo ancora più semplice: metti la cartella della mod in `Documents/games/<title ID>/mods/<nome mod>/` (con i file RomFS in una
sottocartella `romfs/` al suo interno, oppure direttamente nella cartella stessa). L'app contenitore imposterà `DM_ROMFS_OVERLAY` solo per quel gioco. Se ci
sono più mod, quella che viene prima in ordine alfabetico prevale in caso di file in conflitto. Quando la stessa chiave è impostata più volte,
l'ordine di precedenza è: le impostazioni dell'app contenitore, il file `env.txt` del gioco, la cartella `mods/` del gioco e infine il file condiviso
`Documents/env.txt`.

**Salvataggi e log.** Un gioco per Mac situato in una cartella della libreria conserva i propri salvataggi e il file di log accanto all'app
(`log/<title ID>.log`), altrimenti si trovano in `~/Library/Application Support/nxnative/<title ID>/` e
`~/Library/Logs/nxnative/<title ID>.log`. Sull'iPhone si trovano nell'app File sotto il nome dell'app:
`save/` e `log.txt` (l'esecuzione precedente è salvata come `log.prev.txt`).

**Segnalare un bug.** Un problema del launcher o di compilazione va negli appositi [moduli per le segnalazioni](https://github.com/LNPANDY/NX2Apple/issues/new/choose)
(problema di compilazione, problema del launcher). Ciascun modulo richiede le versioni in uso
e il computer, l'output di **Impostazioni > Copia diagnostica** e, per una compilazione, il log di compilazione. Il file [CONTRIBUTING.it.md](CONTRIBUTING.it.md)
spiega il motivo di queste richieste. Un gioco che va in crash, si blocca, rallenta o appare in modo errato va segnalato su
[seedds/nxnative](https://github.com/seedds/nxnative/issues). Non allegare mai chiavi, file di gioco o
qualsiasi elemento estratto da un gioco.

## Giochi

261 giochi dispongono di un profilo. Diversi sono segnalati come giocabili su iPhone nel progetto upstream e la maggior
parte ha un profilo che non è ancora stato provato su un telefono. Eccone alcuni:

| Gioco | Dove gira | Stato |
|---|---|---|
| The Legend of Zelda: Tears of the Kingdom | Mac e iPhone | **Verificato qui**: 304.243 file controllati byte per byte, circa 17 GB |
| Hades II | Mac e iPhone | **Verificato qui** |
| Animal Crossing: New Horizons | iPhone | **Verificato qui**: gira in modo fluido |
| Super Mario Odyssey | iPhone | Segnalato come giocabile upstream |
| The Legend of Zelda: Breath of the Wild | iPhone | Segnalato come giocabile upstream, 60 fps con la versione 1.9.0 |
| Mario Kart 8 Deluxe | iPhone | Segnalato come giocabile upstream |

**[GAMES.it.md](GAMES.it.md)** contiene la galleria di screenshot con le dimensioni di installazione
di ciascun gioco e la tabella completa con la versione dell'aggiornamento richiesta da ogni titolo: la versione visualizzata dell'NSP di aggiornamento
deve corrispondere a quella prevista dal profilo, altrimenti il processo di compilazione lo segnalerà. Indice ricercabile: [lnpandy.github.io/NX2Apple](https://lnpandy.github.io/NX2Apple/).

**I giochi Switch 2** sono supportati nell'engine. 22 titoli hanno già un profilo: Donkey Kong Bananza,
Splatoon Raiders, Fire Emblem Fortune's Weave, Pokémon Pokopia, Hyrule Warriors: Age of Imprisonment,
Mario Kart World, Mario Tennis Fever, Star Fox, Yoshi and the Mysterious Book,
The Legend of Zelda: Ocarina of Time, Kirby Air Riders,
Super Mario Bros. Wonder – Nintendo Switch 2 Edition + Meetup in Bellabel Park, Orbitals, Fast Fusion,
Resident Evil 4, Nintendo Switch 2 Welcome Tour, Nintendo Switch Sports Resort,
Sonic Frontiers Definitive Edition, PRAGMATA, Xenoblade Chronicles: Definitive Edition – Nintendo Switch 2 Edition,
Xenoblade Chronicles 2 – Nintendo Switch 2 Edition e Xenoblade Chronicles X: Definitive Edition – Nintendo Switch 2 Edition. Seleziona la cartella del gioco (`base/`, `updates/`, `dlc/`)
o il relativo file `.nup` nella pagina Compilazioni, senza bisogno di `prod.keys`. La libreria li contrassegna
come **Switch 2**. Oltre a Donkey Kong Bananza in esecuzione su Mac, iPhone e iPad, The Legend of Zelda: Ocarina of
Time (edizione Switch 2) è stato giocato fino ai titoli di coda su Mac e Fire Emblem Fortune's
Weave è stato verificato a 60 fps su iPhone. I dettagli sono in [GAMES.it.md](GAMES.it.md#giochi-switch-2).

## Limitazioni

- **Solo i giochi dotati di un profilo.** Un titolo non presente nell'elenco richiede un lavoro di adattamento dedicato, e il
  punto di partenza è [docs/agents](https://github.com/seedds/nxnative/blob/100a5f2fe9e5ec6425ac80c54e3ea555ca089baf/docs/agents/README.md), la guida upstream per aggiungere il supporto a un altro titolo Switch.
- **I giochi di grandi dimensioni su iPhone incontrano un limite di memoria.** Senza l'entitlement Increased Memory Limit, iOS
  mette a disposizione dell'app circa 3,4 GB, che non bastano per Tears of the Kingdom. L'app lo richiede automaticamente e
  AltStore Classic 2.2+, Impactor e Xcode con un Personal Team lo mantengono. SideStore con un ID Apple gratuito
  richiede invece una correzione una tantum sull'App ID, mentre Sideloadly lo rimuove ([le istruzioni](ENTITLEMENTS.it.md)). Le
  misurazioni complete si trovano in [GAMES.it.md](GAMES.it.md#verificati-su).
- **Launcher non firmato.** Il launcher non è pre-firmato per te, quindi va aperto consentendone l'esecuzione su macOS. L'app per iPhone viene invece firmata
  da Xcode con il tuo team personale quando il launcher la installa.
- **I tuoi file personali.** Nessun dato di gioco, firmware o chiave è incluso o scaricato dal progetto.
- **I vecchi archivi frammentati non vengono più letti.** Le prime build per iPhone impacchettavano Tears of the Kingdom
  in un archivio RomFS diviso in frammenti (`romfs.idx`), mentre ora la compilazione scrive un singolo file `romfs.img`. Un iPhone
  che conserva ancora un vecchio archivio richiede che i dati di gioco vengano inviati nuovamente una volta sola come `romfs.img` tramite il launcher.

## Per gli sviluppatori

- **Compilare dal codice sorgente:** [BUILDING.it.md](BUILDING.it.md). **Segnalare o correggere un problema:** [CONTRIBUTING.it.md](CONTRIBUTING.it.md).
- **Dove serve aiuto:** le [milestone](https://github.com/LNPANDY/NX2Apple/milestones) rappresentano la tabella di marcia e [CONTRIBUTING.it.md](CONTRIBUTING.it.md#dove-ci-farebbe-piacere-ricevere-aiuto) spiega come prendere in carico una issue.
- **Cerchiamo uno o due sviluppatori in più.** C'è molto da fare. Se vuoi unirti a noi, prendi in carico una issue aperta da una milestone e invia una pull request ben curata. Chi contribuisce con continuità e qualità viene invitato ad aiutare anche con le revisioni e lo smistamento delle issue.
- **Cosa modifica questo fork rispetto a upstream:** l'engine (`dm/`, `scripts/`, `docs/`, `ref/`) non è
  salvato direttamente in questo repository. È costituito da nxnative a un commit fissato (`.upstream-ref`) più una coda di patch, ciascuna
  accompagnata dal motivo per cui il fork la mantiene, e `python3 tools/engine.py sync` assembla il tutto nella cartella `engine/`.
  [patches/README.md](patches/README.md) ne spiega il funzionamento e `python3 tools/engine.py status` elenca le patch attualmente
  applicate. Un'operazione automatica giornaliera aggiorna il commit di riferimento e apre una pull request, oppure apre una issue indicando la patch che non
  si applica più correttamente. I collegamenti ai documenti dell'engine presenti in questo README puntano a nxnative al commit fissato.
- **Aggiungere un altro gioco Switch:** [docs/agents](https://github.com/seedds/nxnative/blob/100a5f2fe9e5ec6425ac80c54e3ea555ca089baf/docs/agents/README.md) (estrazione, analisi dei binari, bring-up).
- **Cronologia delle versioni:** [CHANGELOG.it.md](CHANGELOG.it.md).

## Riconoscimenti

**Collaboratori della community** — il codice di questo progetto non è il frutto di un singolo manutentore:

- **[v0lumehi](https://github.com/v0lumehi)** — **il launcher del front-end per Mac** (PR [#27](https://github.com/LNPANDY/NX2Apple/pull/27), 40 file): una libreria di giochi con copertine, opzioni di avvio per singolo gioco, un flusso di avanzamento reale e un pulsante Stop che termina l'intero gruppo di processi della compilazione. L'app per Mac è passata da "un modulo di compilazione" alla prima versione di un vero launcher che si apre come una Switch.
- **[m1guelpf](https://github.com/m1guelpf)** (Miguel Piedrafita) — due correzioni HLE (PR [#24](https://github.com/LNPANDY/NX2Apple/pull/24) e [#26](https://github.com/LNPANDY/NX2Apple/pull/26)): le voci mancanti `EnableAlbumImageTakenNotification` e `CreateWithAdjustableSystemClock` più il relativo byte del tipo di snapshot — ciascuna avrebbe causato la lettura di un puntatore nullo nei giochi che le richiamano, ed entrambe sono state accompagnate da un test.

Vuoi entrare in questa lista? La guida [Contribuire](CONTRIBUTING.it.md#aiutare-con-i-giochi) spiega come iniziare — le segnalazioni con un log completo e le correzioni accompagnate da un test procedono più rapidamente.

**Progetti della community** — mantenuti dai rispettivi autori, all'esterno di questo repository:

- **[widmonstertony/nxnative](https://github.com/widmonstertony/nxnative)** (branch `ios16-pokemon-za-port`) — compatibilità con iOS/iPadOS 16.1–17 e tvOS, con un percorso di rendering Metal legacy, testato su iPad con chip A10X e iPad con chip M2. Pensato per i dispositivi non supportati dalle release di questo fork.

Tutto il lavoro sull'engine sottostante è opera di altri sviluppatori. Questo repository vi aggiunge sopra il launcher e la coda di patch:

- **[nxnative](https://github.com/seedds/nxnative)** (MIT) — la toolchain di esecuzione nativa su cui
  si basa questo repository: il rewriter NSO, il livello host Horizon, NVN su Metal, i profili per singolo gioco
  e l'app contenitore per iOS.
- **[d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile)** (MIT) — l'approccio originale di esecuzione
  nativa da cui è nato nxnative.
- **Ryujinx** (MIT) — il traduttore di shader che converte gli shader Maxwell in SPIR-V.
- **[Atmosphère](https://github.com/Atmosphere-NX/Atmosphere)** — il riferimento per la semantica di
  sincronizzazione di Horizon.
- **[LibHac](https://github.com/Thealexbarney/LibHac)** — legge i file NSP e applica i livelli di aggiornamento in
  `nx_extract`.
- **[SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross)** — converte SPIR-V in Metal Shading Language.
- **yuzu**, **deko3d**, **libvpx**, **stb_vorbis**, **libdeflate** — consulta l'elenco dei ringraziamenti upstream
  per scoprire il contributo di ciascun progetto.

La cartella `dm/third_party` include altri progetti con le rispettive licenze ([elenco](https://github.com/seedds/nxnative/blob/100a5f2fe9e5ec6425ac80c54e3ea555ca089baf/dm/third_party/README.md)).

## Note legali

**Cos'è questo progetto.** Uno strumento di compilazione per i giochi che possiedi già. Legge i dump che hai effettuato dalle tue
cartucce e dai tuoi acquisti personali, sul tuo computer, e produce un pacchetto destinato al tuo dispositivo personale.
Nulla in questo repository, nell'app o in alcuna release contiene o distribuisce codice,
grafica, testi, dati, shader, firmware, chiavi o qualsiasi altro materiale protetto da copyright appartenente a Nintendo.

**Cosa non può fare.** La pipeline non dispone di alcuna fonte di giochi o di chiavi: richiede il file
`prod.keys` e i dump NSP/XCI personali dell'utente, e non comunica con alcun server per ottenerli. Non aggira, non rimuove e non
ridistribuisce alcuna protezione — LibHac apre i dump personali dell'utente utilizzando le chiavi personali dell'utente stesso, eseguendo la medesima
operazione che una console compie su una cartuccia.

**Marchi registrati.** Questo progetto non è affiliato, sponsorizzato o approvato da Nintendo. "Nintendo Switch" e
i titoli dei giochi sono marchi registrati di Nintendo Co., Ltd., mentre tutti gli altri marchi appartengono ai rispettivi
proprietari.

**La tua responsabilità.** Le leggi relative alla creazione di una copia di backup personale variano da paese a paese e alcune giurisdizioni non
la consentono affatto. Sei responsabile di conoscere e rispettare le leggi vigenti nel paese in cui vivi e di
non distribuire mai file di gioco, chiavi o i pacchetti compilati a partire da essi — i risultati prodotti dal progetto sono destinati
esclusivamente all'uso personale sul tuo hardware. Se un gioco ti piace, acquistalo.

**Rimozioni (Takedown).** Se ritieni che qualsiasi contenuto presente in questo repository violi i tuoi diritti, apri una issue o
contatta direttamente il manutentore. Le richieste valide verranno gestite tempestivamente, fino alla rimozione del contenuto o
dell'intero repository.

**Nessuna garanzia.** Il software viene fornito "così com'è" ("as is") secondo i termini delle licenze presenti in [LICENSE](LICENSE) (questo
fork aggiunge il proprio codice a quello upstream, vedi i riconoscimenti) — senza garanzie di alcun tipo, esplicite o implicite. L'utilizzo
avviene a tuo esclusivo rischio.
