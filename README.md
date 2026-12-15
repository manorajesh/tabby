<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="tabby icon">
</p>

<h1 align="center">tabby</h1>

<p align="center">Arc-style recent-tab switching for Safari.</p>

<p align="center">
  <a href="https://github.com/manorajesh/tabby/actions/workflows/build.yml"><img src="https://img.shields.io/github/actions/workflow/status/manorajesh/tabby/build.yml?branch=main&label=build" alt="Build"></a>
  <a href="https://github.com/manorajesh/tabby/releases/latest"><img src="https://img.shields.io/github/v/release/manorajesh/tabby" alt="Latest release"></a>
  <a href="https://github.com/manorajesh/tabby/releases"><img src="https://img.shields.io/github/downloads/manorajesh/tabby/total" alt="Downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/manorajesh/tabby" alt="MIT license"></a>
  <br>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Safari-26%2B-0FB5EE?logo=safari&logoColor=white" alt="Safari 26+">
  <img src="https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white" alt="Swift">
  <img src="https://img.shields.io/github/last-commit/manorajesh/tabby" alt="Last commit">
</p>

<p align="center">
  <img src="docs/screenshot-light.png" alt="tabby's switcher over a light page">
  <img src="docs/screenshot-dark.png" alt="tabby's switcher over a dark page">
</p>

## What it does

- **Tap Control-Tab** to jump back to your last tab. Tap again to flip between the two.
- **Hold Control and press Tab** to open the switcher showing your recent tabs. Press Tab or
  Shift-Tab to move through them, or hold the key to keep cycling. Let go of Control to switch, or press
  Esc to cancel. You can also point at a tab, or click it.
- Each window keeps its own list, built from the tabs you actually visit. Until you've visited two,
  Control-Tab works as it normally does in Safari. Other apps keep their own Control-Tab.
- **Settings**, in the menu bar under the cat: how many recent tabs to show (2 to 16, default 5) and the
  switcher's size. The switcher fits itself to your Safari window, wrapping into rows when needed.

tabby is a native menu bar app that uses about 20 MB of memory. It needs no Accessibility or Input
Monitoring permission.

## Install

1. Download `tabby-x.y.z.zip` from the [latest release](https://github.com/manorajesh/tabby/releases/latest),
   unzip it and move **tabby** to Applications.
2. Open tabby. It isn't notarized yet, so the first time macOS will block it: go to **System Settings →
   Privacy & Security** and click **Open Anyway**.
3. Follow the setup guide. It walks you through:
   - turning on the Safari extension and allowing it on every website, which it needs for tab previews;
   - letting tabby control Safari, which makes switching faster (optional).

The guide is also in the menu bar, under the cat.

**Don't see tabby in Safari's extension list?** In Safari Settings → Advanced, turn on "Show features
for web developers", then turn on Developer → "Allow unsigned extensions".

## Build from source

You need Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
./scripts/install.sh   # builds Release, installs to /Applications and opens it
```

The project is signed with my team ID. To build with your own, replace `48Y89F7LDM` (in `project.yml`,
`Shared/TabbyShared.swift` and the two `.entitlements` files) with your team ID.

## How it works

A Safari Web Extension records each window's recent tabs, captures thumbnails and finds favicons. It
passes them to the app through a shared App Group container. The app registers Control-Tab as a hot
key only while Safari is frontmost, draws the switcher with Liquid Glass, and switches tabs with Apple
Events (falling back to the extension).

| File | Job |
|---|---|
| `TabbyExtension/Resources/background.js` | Recent tabs per window, thumbnails, favicons |
| `TabbyExtension/SafariWebExtensionHandler.swift` | Writes state and thumbnails to the App Group |
| `Tabby/KeyTap.swift` | Control-Tab hot keys, Control release |
| `Tabby/SwitchController.swift` | Quick switch vs. switcher |
| `Tabby/OverlayPanel.swift` | The switcher |
| `Tabby/SafariBridge.swift` | Switching tabs, Safari window frame |
| `Tabby/OnboardingWindow.swift` | Setup guide |

The switcher's glass matches the macOS app switcher by using two private AppKit details: a glass
variant and an always-active window appearance. If a future macOS removes them, tabby falls back to
standard clear glass.

To tune the timing, in milliseconds:

```sh
defaults write dev.mano.tabby releaseGraceMs 90   # Tab released, Control held: show the switcher after this
defaults write dev.mano.tabby holdDelayMs 220     # Tab held down: show the switcher after this
```

Logs: `log stream --predicate 'subsystem BEGINSWITH "dev.mano.tabby"'`

Icons come from one vector drawing: `swift scripts/make-icons.swift` regenerates them all.

## License

[MIT](LICENSE)
