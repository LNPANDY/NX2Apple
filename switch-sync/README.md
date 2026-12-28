# Switch LAN Save Sync (`switch-sync`)

This directory contains the protocol spec, Switch sysmodule, and Tesla/Ultrahand overlay sources for NX2Apple LAN and Personal Hotspot save sync:

- [PROTOCOL.md](PROTOCOL.md): Finalized `NXSYNC1` protocol, byte-level `DMSYNC1` specification, security, and deployment rules.
- `sysmodule/`: Minimal background sysmodule (TitleID `0x4200000000535359`, builds `exefs.nsp`).
- `overlay/`: Minimal Tesla / Ultrahand overlay (`nxsync.ovl`) supporting hot start/stop without reboot, sync now, and toggling `boot2.flag`.

## Building the sysmodule (`exefs.nsp`)

Requires devkitPro `switch-dev` (`DEVKITPRO=/opt/devkitpro`):

```sh
export DEVKITPRO=/opt/devkitpro
export PATH="$DEVKITPRO/tools/bin:$DEVKITPRO/devkitA64/bin:$PATH"
make -C switch-sync/sysmodule
```

The output is `switch-sync/sysmodule/exefs.nsp`. Deploy it together with `toolbox.json` and `flags/boot2.flag` to:

```text
sdmc:/atmosphere/contents/4200000000535359/
```

## Building the overlay (`nxsync.ovl`)

In addition to `switch-dev`, the overlay requires `libtesla` and `switch-freetype` (plus `switch-libpng` and `switch-zlib`). Once ready:

```sh
export DEVKITPRO=/opt/devkitpro
export PATH="$DEVKITPRO/tools/bin:$DEVKITPRO/devkitA64/bin:$PATH"
make -C switch-sync/overlay
```

The output is `switch-sync/overlay/nxsync.ovl`. Deploy it to `sdmc:/switch/.overlays/nxsync.ovl`.

## DBI MTP Deployment and Dependency Checks

1. Check `sdmc:/atmosphere/contents/420000000007E51A/exefs.nsp` (`nx-ovlloader`) and `sdmc:/switch/.overlays/ovlmenu.ovl` (`Ultrahand`) first.
2. Install only missing dependencies. Existing files are always skipped and never overwritten.
3. Copy `4200000000535359/`, `switch/.overlays/nxsync.ovl`, and the generated `config/nxsync/link.key` (64-char hex key matching the Mac / iOS clients).
