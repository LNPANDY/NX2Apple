# NXSaveSync Tesla / Ultrahand Overlay (`nxsync.ovl`)

Minimal overlay for inspecting `nxsync-sys` (`0x4200000000535359`) runtime and LAN listener status, with hot start/stop without reboot, sync now, pause/resume, and a `boot2.flag` toggle.

## Dependencies and License

- This directory bundles `libs/libtesla/` (GPLv2, see [LICENSE](libs/libtesla/LICENSE)), using header-only `stb_truetype.h` for glyph rendering without needing `switch-freetype`.
- Only base devkitPro `switch-dev` (`DEVKITPRO=/opt/devkitpro`) is required to build locally.

## Build Command

```sh
export DEVKITPRO=/opt/devkitpro
export PATH="$DEVKITPRO/tools/bin:$DEVKITPRO/devkitA64/bin:$PATH"
make -C switch-sync/overlay
```

Output artifact: `switch-sync/overlay/nxsync.ovl`.
