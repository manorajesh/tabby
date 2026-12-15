# Tabby

Arc-style most-recently-used tab switching for Safari (macOS 26+, built and tested on macOS 27.3 / Safari 27.3).

- **Control-Tab, released quickly:** go back to the previous tab. Repeat to toggle between two tabs.
- **Control-Tab, keep holding Control:** a Liquid Glass switcher shows your 5 most recent tabs in the
  current window. Press Tab / Shift-Tab to move (or hold them to keep cycling), release Control to
  switch, press Esc to cancel. Moving the pointer over a tab selects it; clicking one switches to it
  right away.
- Each window has its own recent-tab list.

## Install

```sh
./scripts/install.sh   # needs Xcode and xcodegen (brew install xcodegen)
```

This builds a Release copy, installs it to `/Applications/Tabby.app`, launches it and registers it as a
login item. Then:

1. Safari → Settings → Extensions → turn on **Tabby** and choose **Always Allow on Every Website**
   (needed for tab thumbnails).
2. Press Control-Tab in Safari once and allow **"Tabby wants to control Safari"**. This lets Tabby
   switch tabs about 30 ms faster than messaging the extension. If you deny it, Tabby still works
   through the extension.

Tabby needs no Accessibility or Input Monitoring permission.

## How it works

| Piece | Job |
|---|---|
| `TabbyExtension/Resources/background.js` | Tracks the most recently used tabs per window, captures thumbnails with `tabs.captureVisibleTab`, reads each page's declared favicon (Safari doesn't expose `favIconUrl`), and sends it all to the native handler. |
| `TabbyExtension/SafariWebExtensionHandler.swift` | Writes `state/<profile>.json` and downscaled `thumbs/*.jpg` into the App Group container, then posts a Darwin notification. |
| `Tabby/KeyTap.swift` | Registers Control-Tab and Control-Shift-Tab as system hot keys only while Safari is frontmost, so other apps keep their own Control-Tab. Polls the Control key only while a switch is in progress. |
| `Tabby/SwitchController.swift` | The quick-switch vs. overlay state machine. |
| `Tabby/OverlayPanel.swift` | A non-activating panel styled after the macOS app switcher: its Liquid Glass (a private `NSGlassEffectView` variant, in a window forced to active appearance so the glass keeps its specular rim and refraction; falls back to public clear glass) with a tint that adapts to the page behind, a frosted-tint highlight (no glass edges) hugging the selected thumbnail, and a drop shadow drawn from one cached stretchable image. `Metrics.scale` sizes the whole overlay. |
| `Tabby/SafariBridge.swift` | Switches tabs with raw Apple Events (no AppleScript compiler, which would load XProtect's ~12 MB rule cache), falling back to `SFSafariApplication.dispatchMessage`. Also provides the focused window frame. |

Timing knobs, in milliseconds:

```sh
defaults write dev.mano.tabby releaseGraceMs 90   # Tab released, Control held → overlay after this
defaults write dev.mano.tabby holdDelayMs 220     # Tab still held → overlay after this
```

Logs: `log stream --predicate 'subsystem BEGINSWITH "dev.mano.tabby"'`

## Icons

`swift scripts/make-icons.swift` regenerates every icon from a vector redraw of the cat sketch
(`Art/tabby-cat-source.png` is only the tracing reference): the Icon Composer document
`Tabby/AppIcon.icon` (SVG layer), the menu bar template image, and the Safari extension icons.
