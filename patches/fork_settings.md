## NX2Apple Fork Settings

The following settings and behaviours are added by the NX2Apple fork on top of upstream `docs/settings.md`.

### Frame rate (display-interval games)

Games that reach 60 fps by showing a new frame at every refresh, where the Switch showed each frame for two (such as Monster Train 2), offer the same **30 fps** or **60 fps** choice.

### Picture shape (portrait and Match screen)

Supported profiles include Breath of the Wild, Animal Crossing: New Horizons, and Ocarina of Time. On iPhone and iPad, **Match screen** (`auto`) uses the 4:3 picture slot below the Dynamic Island in portrait and the window's taller shape on iPad or an unfolded iPhone Duo, and otherwise uses 16:9. **Portrait full screen** (`portrait-full`) extends the portrait picture from the top edge of the screen past the Dynamic Island down to the touch controls and follows **Match screen** in landscape. **iPhone Duo screen (1.43:1)** (`1.43`) renders a taller picture of the Duo's own shape: the sides of 16:9 with more above and below, and the HUD at the screen's edges. **16:9 (Switch)** (`0`) keeps the Switch's picture. Taller shapes render more pixels, so they can increase GPU time and heat.

### Mix with other audio

iPhone and iPad only (available on the start screen and in the in-game menu, not in the Mac settings window). Off by default: the game pauses audio from other apps such as music or podcasts. Turn it on to keep other apps playing alongside the game. Either way, game audio still plays when the silent switch is on.

### Touch controls size and left stick

**Size** (small, medium or large) sets the size of the on-screen controls, and **Left stick** (corner, higher or inward) sets where the left stick sits. They are the same two choices as in the shell's settings, for a game's own app. A size that does not fit the screen moves toward medium, and the player's arrangement of single controls in the shell (`DM_TOUCH_LAYOUT`) is not edited here. The controller layout (2D, 3D, Tap) stays in the in-game menu.

### Shader prefetch

When the game makes a program, the app loads its shader libraries in the background instead of waiting for the first draw that needs them, so a new scene's first frames do not stall while each library is opened (in Donkey Kong Bananza a level's first frames loaded three to seven libraries on the submitting thread, 20-90 ms each with the drive idle). It is on by default.

- **Cost:** every library of the program is opened whether a draw uses it or not. A game whose shader tree is very large fills the phone's limit on open mappings this way, and iOS ends the app after a few minutes (Persona 5 Royal: 24,826 pipelines, about ten minutes, the crash report says `vnode-limit`).
- **When to change it:** off for a game that iOS ends after a few minutes of play. Each library is then loaded at its first draw, which costs a short stall there instead.
- **Tests:** off, Persona 5 Royal held 30 fps for 34 minutes on an iPhone 17 Pro (61,200 frames, no crash, 1,773 MiB), against 5 minutes 33 seconds with it on.

### Downsample HDR textures

On an iPhone or iPad whose GPU does not read block-compressed (BC) textures itself (before the A17 Pro and the M1), a game whose profile decodes BC textures on the CPU (`tex_bc_cpu`) expands each BC6H HDR texture into 16-bit floats, 8 bytes a pixel. A scene with many of them can pass the memory the system allows and end the app. This setting decodes them into the shared-exponent format RGB9E5 instead, 4 bytes a pixel, half the memory. It is off by default and the row is only shown for such games on such devices.

- **Cost:** negative values (signed BC6H) become 0 and each colour keeps 9 bits of mantissa, so HDR gradients can show slight banding.
- **When to change it:** turn it on only for a game that the system ends for lack of memory in scenes with many HDR textures.

### In-game menu and TV play

On iPhone and iPad, with a TV connected and a physical controller paired, both the touch controls and the settings gear hide. Disconnect the controller to use touch again, or disconnect the TV to bring the picture and gear back to the device in its earlier mode. The in-game menu also includes **Mix with other audio** on iPhone and iPad.

### Fork settings in a file

| Setting | Variable | Values |
|---|---|---|
| Frame rate (a game shown at every refresh) | `DM_PRESENT_INTERVAL` | `game` 30 fps, `display` 60 fps |
| Picture shape | `DM_SCREEN_ASPECT` | On builds with screen-shape stubs, `auto` matches the 4:3 portrait slot or a taller iPad / iPhone Duo window and otherwise uses 16:9 (iOS only), `portrait-full` extends the portrait picture past the Dynamic Island to the top of the controls and matches `auto` in landscape (iOS only), `1.6` MacBook 16:10 (Mac only), `1.43` the iPhone Duo's shape, `0` 16:9 |
| Mix with other audio | `DM_AUDIO_MIX` | `1`, `0` |
| Touch controls size | `DM_TOUCH_SIZE` | `small`, `medium`, `large` |
| Left stick of the touch controls | `DM_TOUCH_STICK` | `corner`, `higher`, `inward` |
