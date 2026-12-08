# Lumen

A tiny macOS menu bar app that unlocks the extra brightness of the XDR display on Apple Silicon MacBook Pros, right on the brightness keys.

- Press **brightness up** past 100% and it keeps going (up to 200%) in 8 extra steps; **brightness down** walks it back.
- A HUD styled after macOS's own volume HUD springs out of the notch: 16 white notches, plus gold boost notches past 100%.
- ⌥⇧ + brightness keys = quarter steps. ⌃⌥B toggles the boost. Slider and Open at Login in the menu.
- At 100% the boost is fully off (no HDR window, original gamma), so normal use costs nothing.

## How it works

1. A 1×1 pt window behind the notch shows a bit of EDR (HDR) content, so macOS raises the panel's backlight and leaves headroom above SDR white.
2. The display's gamma table is scaled by the boost factor, so everyday content uses that headroom.
3. Quitting or returning to 100% restores the ColorSync gamma.

Brightness keys are caught with a `CGEventTap` (needs Accessibility). Built-in brightness is read and set with the private DisplayServices framework.

## Build

```sh
./build.sh   # → ~/Applications/Lumen.app
```

Single file, `swiftc` only, no Xcode project. Needs a Mac with an XDR display. Uses private APIs: personal use only.
