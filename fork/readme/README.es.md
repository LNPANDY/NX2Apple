<div align="center">

<img src="fork/icon/AppIcon.png" width="128" alt="NX2Apple Online">

# NX2Apple Online

**Tus juegos de Switch en Mac y iPhone, con amigos.**

[English](README.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · **Español** · [Italiano](README.it.md) · [Português (Brasil)](README.pt-BR.md) · [Svenska](README.sv.md)

</div>

NX2Apple Online convierte los juegos de Switch que tienes en apps para Mac, iPhone y iPad, y te deja jugarlos juntos por internet. Los juegos pensados para el modo inalámbrico local se encuentran como si estuvierais en la misma habitación. No hace falta cuenta y no hay ningún servidor nuestro de por medio.

Es [NX2Apple](https://github.com/LNPANDY/NX2Apple) con juego en línea. Se instala junto a NX2Apple y guarda sus propios ajustes.

<img src="fork/readme/play-together-es.png" width="384" alt="Jugar juntos">

## Descarga

Descarga la app de las [versiones publicadas](https://github.com/Lumysia/nx2apple-online/releases) y descomprímela. La app no está notarizada, así que la primera vez macOS la bloquea: abre Ajustes del Sistema > Privacidad y seguridad y pulsa Abrir igualmente (en macOS más antiguos, clic derecho en la app y Abrir). La configuración te guía en lo demás, y la app se mantiene actualizada sola.

Necesitas un Mac con chip de Apple o un PC con Windows, y tus propios volcados de juegos y claves. Un Mac ejecuta los juegos y además crea la app para iPhone y iPad. Un PC con Windows crea la app para iPhone y iPad, y juegas allí, también con amigos.

## Jugar juntos

1. Abre una sala desde la página del juego y envía el enlace a tus amigos.
2. Tus amigos abren el enlace y se unen.
3. En el juego, elige el modo inalámbrico local o LAN.

Todos necesitan el mismo juego en la misma versión. La sala muestra quién está dentro, y si la conexión se corta, vuelve sola.

## Amigos

Los amigos tienen su propia pestaña. Crea ahí tu jugador con un clic y luego añade a un amigo con el enlace de invitación que te mande. Ves quién está jugando y puedes unirte a su sala directamente desde la lista. Tu jugador es una clave creada en tu dispositivo, así que no hay nada en lo que registrarse. Vincula tus otros dispositivos con un código corto y guarda la clave de recuperación de 24 palabras que se te muestra una sola vez, por si pierdes todos los dispositivos.

## Juegos con servidores en línea

Algunos juegos necesitan un servicio en línea de verdad en vez del juego local. Para ellos puedes iniciar sesión en [Nextendo Network](https://nextendo.network), un servicio de la comunidad con sus propias cuentas. Es opcional y está desactivado hasta que lo actives para un juego.

## Qué pasa por ordenadores de otras personas

No hay ningún servidor nuestro. Los dispositivos se encuentran en la red local y mediante servicios públicos que gestionan otros, y todas las conexiones están cifradas de extremo a extremo.

- **Encontrarse**: tus dispositivos publican registros de dirección cifrados, que solo pueden leer tus amigos o quien tenga tu enlace de invitación, en la DHT Mainline (la red pública que usa BitTorrent) y en cuatro relés Nostr públicos. Estos ven tu dirección IP, pero no quién eres ni quiénes son tus amigos. En la misma red Wi-Fi, los dispositivos también se encuentran directamente, con nombres que cambian cada día.
- **Relés**: cuando dos dispositivos no pueden conectarse directamente, la conexión pasa por un relé. Por defecto es el relé público y gratuito de n0. Un relé ve tu dirección IP y cuánto envías, pero nunca a qué juegas ni lo que dices. Puedes indicar tu propio relé, o ninguno, en `online-server.json` ([cómo](fork/README.md#another-server)).
- **Proxies**: la app no envía nada de esto por un proxy. Una VPN lo cubre igual que cualquier otro tráfico.
- Nextendo Network solo se usa en los juegos en los que inicias sesión con él.

## Créditos

- [NX2Apple](https://github.com/LNPANDY/NX2Apple), de LNPANDY y sus colaboradores: la app sobre la que se construye esta. Qué juegos funcionan bien está en [la lista de compatibilidad de NX2Apple](https://lnpandy.github.io/NX2Apple/).
- [nxnative](https://github.com/seedds/nxnative), de seedds, que ejecuta los juegos de forma nativa, y todo aquello en lo que se apoya.
- [Burrow](https://github.com/Lumysia/burrow): los jugadores, los amigos, las salas y las conexiones entre ellos, sobre [iroh](https://github.com/n0-computer/iroh), de n0.
- El trabajo en línea en el que se apoya: [nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online) de MJC626, seedds/nxnative#3257 de cyril94440 y [NX Port Studio](https://github.com/RobiiAragon/NX-Port-Studio) de RobiiAragon.

Cómo sigue este repositorio a NX2Apple está en [fork/README.md](fork/README.md), y cómo funciona el juego en línea, en [fork/p2p.md](fork/p2p.md) (ambos en inglés).

## Licencia y aviso legal

MIT, consulta [LICENSE](LICENSE) y [NOTICE](NOTICE).

Es una herramienta para juegos que ya tienes. No incluye juegos, claves ni código de Nintendo, y tampoco te los consigue. Sin relación con Nintendo ni con Nextendo Network. Las leyes sobre copias de seguridad personales cambian según el país: cumple las tuyas y no compartas nunca archivos de juegos ni claves.
