## NX2Apple Fork Settings

The following settings and behaviours are added by the NX2Apple fork on top of upstream `docs/settings.md`.

### Mix with other audio

iPhone and iPad only (available on the start screen and in the in-game menu, not in the Mac settings window). Off by default: the game pauses audio from other apps such as music or podcasts. Turn it on to keep other apps playing alongside the game. Either way, game audio still plays when the silent switch is on.

### Touch controls size and left stick

**Size** (small, medium or large) sets the size of the on-screen controls, and **Left stick** (corner, higher or inward) sets where the left stick sits. They are the same two choices as in the shell's settings, for a game's own app. A size that does not fit the screen moves toward medium, and the player's arrangement of single controls in the shell (`DM_TOUCH_LAYOUT`) is not edited here. The controller layout (2D, 3D, Tap) stays in the in-game menu.

### In-game menu and TV play

On iPhone and iPad, with a TV connected and a physical controller paired, both the touch controls and the settings gear hide. Disconnect the controller to use touch again, or disconnect the TV to bring the picture and gear back to the device in its earlier mode. The in-game menu also includes **Mix with other audio** on iPhone and iPad.

### Fork settings in a file

| Setting | Variable | Values |
|---|---|---|
| Mix with other audio | `DM_AUDIO_MIX` | `1`, `0` |
| Touch controls size | `DM_TOUCH_SIZE` | `small`, `medium`, `large` |
| Left stick of the touch controls | `DM_TOUCH_STICK` | `corner`, `higher`, `inward` |
