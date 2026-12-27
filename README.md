<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="tabby icon">
</p>

<h1 align="center">tabby</h1>

<p align="center">Arc-ify Safari with recent tabs and profile shortcuts.</p>

<p align="center">
  <a href="https://github.com/manorajesh/tabby/actions/workflows/build.yml"><img src="https://img.shields.io/github/actions/workflow/status/manorajesh/tabby/build.yml?branch=main&label=build" alt="Build"></a>
  <a href="https://github.com/manorajesh/tabby/releases/latest"><img src="https://img.shields.io/github/v/release/manorajesh/tabby" alt="Latest release"></a>
  <a href="https://github.com/manorajesh/tabby/releases"><img src="https://img.shields.io/github/downloads/manorajesh/tabby/total" alt="Downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/manorajesh/tabby" alt="MIT license"></a>
  <br>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Safari-26%2B-0FB5EE?logo=safari&logoColor=white" alt="Safari 26+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift">
  <img src="https://img.shields.io/github/last-commit/manorajesh/tabby" alt="Last commit">
</p>

<p align="center">
  <img src="docs/screenshot-light.png" alt="tabby's switcher over a light page">
  <img src="docs/screenshot-dark.png" alt="tabby's switcher over a dark page">
</p>

## What it does

- **Tap Control-Tab** to jump back to your last tab. Tap again to flip between the two.
- **Hold Control and press Tab** to open the switcher showing your recent tabs. Press Tab or
  Shift-Tab, or the arrow keys, to move through them; hold one to keep cycling. Let go of
  Control or press Return to switch, or press Esc to cancel. Press W to close the selected tab, as Q quits
  an app in the macOS app switcher; pinned tabs stay. You can also point at a tab, or click it. While the switcher is up,
  tabby briefly turns off Mission Control's Control-arrow shortcuts so the arrows reach it.
  A tab playing sound shows a speaker after its title; press M to mute or unmute the selected tab.
  Stay on a tab for a moment, or search, and its full title and site appear under the cards.
  With VoiceOver on, tabby reads each tab as you move to it.
- **Press /** with the switcher up to search every open tab, not only the recent ones, by title and
  address: those of the window first, then those of the profile's other windows, which come to the front
  when you switch to one. Private windows are searched only from within, and other profiles never. Let go of Control and type: the order of words, capitals and accents don't matter,
  and initials will do (`hn` for Hacker News). If nothing matches well as typed, tabby guesses: beginnings
  of words (`swfor` for Swift Forums), typos (`gihtub`) and left-out letters (`ytb` for YouTube).
  Arrows or Tab move, Return or a click switches, Esc or a click elsewhere leaves. The best
  matches come first, then your recent tabs, then the others in Safari's order, then other windows'. Without Safari control it finds recent tabs only.
- **Picture in Picture on tab switch**, like Arc: switch away from a tab playing a video (with tabby,
  a click or a new tab) and the video follows you in Picture in Picture; switch back and it returns
  to the page. A minimised or hidden window keeps its video, as does a profile you switch away
  from. Turn it off in Settings → **Picture in Picture on Tab Switch**.
- **Control-1 through Control-9** switches Safari profiles in place, like Arc spaces.
  **Control-0** goes back to the profile you were in before; press it again to return.
  [Set up your profiles](#profiles) and choose their order.
- **Shift-Command-C** copies the current page's URL, like Arc, and a small glass "Copied current URL"
  appears at the top right, lined up under Safari's toolbar buttons. Add Option (**⌥⇧⌘C**) to copy it as a
  Markdown link, `[page title](url)`. Turn both off in Settings → **Copy Link with ⇧⌘C**.
  Tracking codes such as `utm_source`, `fbclid` and `gclid` are left out of the copy, and the rest of
  the address stays as it is; to copy it whole, turn off Settings → **Copy Links Without Tracking**.
- **Shortcuts and Spotlight** have two actions: Switch to Safari Profile, and Copy Current Safari
  Link (as Markdown too). They need tabby and Safari to be open, and Safari control; switching
  profiles also needs **Profile Shortcuts** on. If tabby isn't running, the first try may only open
  it: run the action again.
- **Command-S** collapses Safari's vertical tabs (Safari 27.3 and later) to icons and opens them again at
  the width they had, like Arc. It's off at first: turn it on in Settings → **Collapse Vertical Tabs with ⌘S**
  and allow tabby in **Privacy & Security → Accessibility** when macOS asks. A website that uses ⌘S itself
  keeps it: the tabs go back, and a small message says so. In windows with vertical tabs it takes the place of Safari's
  Save As, which stays in the File menu; other windows keep theirs.
- Each window starts with its active tab. New foreground tabs go first. Background tabs go just
  behind the current tab, newest first. After Safari reopens, the tabs you used
  last follow the ones you have visited since; other tabs already open join when selected.
  The shortcuts apply only while Safari is in front.
- **Closing a tab** takes you back to the tab you were on before it, not the one next to it.
- Under the cat in the menu bar, open **Settings** to choose how many tabs to show (2 to 16,
  default 5) and how big the switcher is. While you drag either slider, a live preview with sample
  tabs shows the result. The switcher wraps into rows to fit your window. The whole menu works from
  the keyboard: arrows move, Return or Space flips a switch, Left and Right move a slider, and
  Option with Up or Down reorders profiles (Option with Left or Right when VoiceOver is on).
- The switcher scales and fades in, its cards coming into focus as the glass forms, and fades out
  the same way. To have it appear and disappear instantly, turn off Settings → **Animate Switcher**.
  It's always instant when Reduce Motion is on. With Increase Contrast or Reduce Transparency on, the
  switcher has a solid background instead of glass.

tabby is a native menu bar app that uses about 25 to 40 MB of memory and no CPU while idle (see
[Performance](#performance)). It needs no Input Monitoring permission, and Accessibility
only for Command-S.

## Install

1. Download `tabby-x.y.z.zip` from the [latest release](https://github.com/manorajesh/tabby/releases/latest),
   unzip it and move **tabby** to Applications.
2. Open tabby. It isn't notarized yet, so the first time macOS will block it: go to **System Settings →
   Privacy & Security** and click **Open Anyway**.
3. Follow the setup guide. Enable the Safari extension and allow website access for previews.
   Allow Safari control for profile shortcuts and faster tab switching. You can still switch tabs
   through the extension if you skip that permission.

The guide is also in the menu bar, under the cat. With **Launch at Login** on, macOS starts tabby at
login and brings it straight back if it ever crashes; quitting from the menu keeps it quit. Turned
off, it takes full effect when tabby next quits; until then tabby keeps running.

**Don't see tabby in Safari's extension list?** In Safari Settings → Advanced, turn on "Show features
for web developers", then turn on Developer → "Allow unsigned extensions".

### Updates and bug reports

tabby checks GitHub for a new release about once a day. When there is one, the menu shows **Update to
tabby x.y.z**: click it and tabby downloads the release, checks that it's signed by the same
developer, replaces itself and reopens. **Check for Updates…** checks right away, and the daily
check can be turned off in Settings → **Check for Updates Daily**.

**Report a Bug…** opens a new GitHub issue with a short template and the details that help:
the versions of tabby, macOS and Safari, your Mac model and tabby's settings. It includes nothing
personal, and you see everything before you submit.

### Uninstall

1. Turn off **Launch at Login** in tabby's Settings and quit tabby. Windows it hid come back.
2. Move tabby from Applications to the Trash. Its Safari extension goes with it.
3. To remove what it kept as well, delete `~/Library/Group Containers/48Y89F7LDM.dev.mano.tabby`, run
   `defaults delete dev.mano.tabby`, and delete the items named "tabby container key" in Keychain Access.

## Profiles

1. In **Safari → Settings → Profiles**, enable tabby for each profile you want to switch to.
   Visit a website in each profile so tabby can match names to windows.
2. In **tabby → Settings → Profiles**, drag names by their grips to assign **⌃1** through **⌃9**.
   The default profile starts first. Your order is saved.
3. Press a shortcut in Safari. tabby brings that profile’s last window forward at the same
   size and position, opening one if needed. The outgoing window stays hidden with its tabs,
   scroll positions and media intact. Audio can keep playing. With no Safari window open, the
   shortcut brings back that profile's hidden one, or opens a new one.

If you press several profile shortcuts while Safari is busy, tabby keeps only the last
pending shortcut. When Safari reopens, tabby tries to restore the last profile you selected
and hide the other profiles’ windows again.

Opening a window requires tabby’s extension in that profile. If an existing window switches
but a new one won’t open, check **Safari → Settings → Profiles** for that profile and
**Safari → Settings → Extensions** for tabby. After an update, quit and reopen Safari if needed.

Safari starts a profile’s extensions with that profile’s first window after it opens. Until
then tabby opens the window from Safari’s **File → New Window** menu, which needs permission to
control Safari's menus: **System Settings → Privacy & Security → System & App Protection Override** on
macOS 27.3 or later, **Privacy & Security → Accessibility** before that. Without it, open a
window of that profile from the File menu once; the shortcut works from then on.

Profile Shortcuts are on by default. Turn them off or quit tabby to show hidden windows.
If a shortcut switches desktops, check Mission
Control shortcuts in System Settings → Keyboard → Keyboard Shortcuts.

**Coming from Arc?** Control-Tab, Control-1 through Control-9, Shift-Command-C and Picture in Picture
work much as you know them, with Safari profiles in place of spaces. tabby doesn't import
anything: open your sites in the profile you want them in.

## Which tabs join history?

- New tabs reported by Safari include Command-T, the plus button, links, script-opened tabs,
  duplicates, reopened tabs, bookmarks, external links and extension-created tabs. A new window
  has its own history. Start Pages can appear without a screenshot.
- Tabs dragged between windows join the destination list. Reordering within one window keeps
  history intact. When Safari replaces a tab ID, the replacement inherits its place.
- Navigation in the same tab doesn’t add another entry. A blocked popup creates no tab.
  Safari must expose a tab to the extension for tabby to track it, including in Private Browsing.
  In a window it can't see, Control-Tab follows Safari's own tab order (this takes Safari control).

## Build from source

You need Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
./scripts/install.sh   # builds a dev build, installs to /Applications and opens it
```

Builds from `install.sh`, Xcode or CI are dev builds:
- The menu bar cat has a small dot beside it.
- The menu shows the branch and commit, with `-dirty` for uncommitted changes.
- They don't check for updates by themselves.

Only `scripts/package.sh` makes release builds, and `scripts/release.sh` publishes one.
To go back to a published release, run `./scripts/install-release.sh`, or pass a version such as `1.12.0`.
Releases before 1.11.0 can't be downloaded any more: other programs could attach a debugger to them.

The project is signed with my team ID. To build with your own, replace `48Y89F7LDM` (in `project.yml`,
`Shared/TabbyShared.swift` and the two `.entitlements` files) with your team ID.

### Run the tests

Use Xcode for the Swift Testing suite and Node.js 22 for the extension tests.

```sh
xcodegen generate
xcodebuild -scheme Tabby -configuration Debug -destination 'platform=macOS' -derivedDataPath build test
node --test tests/*.test.js
```

The tests build a copy of tabby of their own, which Safari may then use. Run `./scripts/install.sh` or
`./scripts/install-release.sh` afterwards.

## How it works

A Safari Web Extension records each window's recent tabs, captures thumbnails and finds favicons. It
passes them to the app through a shared App Group container. The app registers Control-Tab as a hot
key only while Safari is frontmost, draws the switcher in SwiftUI with Liquid Glass, and switches tabs
with Apple Events (falling back to the extension). A dedicated Swift actor sends Apple Events
one at a time so the interface stays responsive while Safari replies.

Favicons are fetched by the extension inside Safari, without cookies, and the app never loads them
itself. Icons of private windows' tabs are kept apart and deleted when the last private window closes,
and private tabs never get a thumbnail: their cards show the site's icon.

| File | Job |
|---|---|
| `TabbyExtension/Resources/background.js` | Recent tabs per window, thumbnails, favicons |
| `TabbyExtension/Resources/pip.js` | Picture in Picture when a page with a playing video is hidden |
| `TabbyExtension/SafariWebExtensionHandler.swift` | Writes state, thumbnails and icons to the App Group |
| `Tabby/TabStore.swift` | What the extension wrote: recent tabs, thumbnails, icons |
| `TabbyExtension/TextHiding.swift` | Paints over the text in a thumbnail |
| `Shared/Sealed.swift`, `Tabby/Vault.swift` | Encryption of the shared container and its keychain key |
| `Tabby/KeyTap.swift` | Tab and profile shortcuts, Control release |
| `Tabby/ProfileSwitcher.swift` | Profile order and Safari window switching |
| `Tabby/SwitchController.swift` | Quick switch vs. switcher |
| `Tabby/OverlayPanel.swift` | The switcher |
| `Tabby/TabSearch.swift`, `Tabby/SearchText.swift`, `Tabby/SearchField.swift` | Searching open tabs: matches and their order, the text field |
| `Tabby/SafariBridge.swift` | Safari permissions, extension messages and window frame |
| `Tabby/SafariEvents.swift` | Apple Events for tabs and windows on a dedicated serial executor |
| `Tabby/OnboardingWindow.swift` | Setup guide |
| `Tabby/LinkCleaner.swift` | Removes tracking codes from copied links |
| `Tabby/Intents.swift` | Actions for the Shortcuts app and Spotlight |
| `Tabby/Updater.swift` | Checks GitHub for releases, verifies and installs them |

The switcher's glass matches the macOS app switcher by using two private AppKit details: a glass
variant and an always-active window appearance. If a future macOS removes them, tabby falls back to
standard clear glass, and puts an exclamation mark next to the cat in the menu bar. The switcher's
animation also builds up the glass's refraction through its private filter values; without them it
simply scales and fades.

To tune the timing, in milliseconds:

```sh
defaults write dev.mano.tabby releaseGraceMs 90   # Tab released, Control held: show the switcher after this
defaults write dev.mano.tabby holdDelayMs 220     # Tab held down: show the switcher after this
```

Logs: `log stream --predicate 'subsystem BEGINSWITH "dev.mano.tabby"'`

Icons come from one vector drawing: `swift scripts/make-icons.swift` regenerates them all.

## Privacy and security

Nothing tabby learns about your tabs leaves your Mac. What it has access to, and what it keeps:

- **The extension** can read every page (Safari asks you to allow this, and the switcher works
  without it, showing titles only). It uses that for four things: a picture of the current page
  for the switcher, the page's icon, Picture in Picture, and, if you turn on ⌘S for vertical tabs,
  whether the page used that key press. With Picture in Picture off, no tabby
  script is loaded into newly opened pages.
- **Thumbnails** show a page's layout, pictures and colours with every word painted over: the
  extension's helper finds the text (with Apple's Vision, on your Mac) and draws a bar in its
  place before anything is saved, so nothing written on a page is kept. They are stored at the
  size the cards need, only while the tab is open and Safari is running. Private windows get
  none, and neither do sites you list (in every profile, subdomains included). tabby also skips
  a page where it finds a field for a password or a one-time code; it can't look inside a frame of
  a site you haven't allowed, or a closed web component. All of this is in Settings
  → **Thumbnails**: turn them off altogether (cards then show the site's icon), keep the text, or
  add the site in front to the list. Text inside a photo or a video frame can be missed.
- **What tabby records about your tabs is encrypted on disk**: titles and addresses, thumbnails,
  icons. Its settings are not: they are ordinary macOS preferences, and include your profiles'
  names and the sites you listed. The extension's
  helper can only write: it seals each file, under that file's name, to tabby's public key, which
  tabby hands it through Safari and which is never on disk. The private key is in your login
  keychain, where macOS gives it to tabby alone. Other apps, backups and tools with Full Disk
  Access see only ciphertext, icon files are named by a keyed hash, so the names don't say which
  sites they are, and tabby ignores and deletes a file there that it didn't seal. Encrypting costs
  about a quarter of a millisecond per file.
- **When Safari quits**, tabby deletes the thumbnails and the list of tabs (if tabby isn't running
  then, the next time it opens). What stays is a small file per profile, without tabs, the site
  icons, which go after 30 days without use, and, so that Control-Tab still knows the tabs you used
  last when Safari reopens, up to 16 of them per profile as salted hashes of their addresses: never
  the addresses, never a private window's, encrypted like the rest, deleted once the profile's
  windows are back and not used after 7 days.
- **Site icons** are fetched inside Safari, without cookies, from the web only: tabby
  refuses an icon address that names your Mac or your local network, unless the page is there too.
  It can't tell when a public address leads to a local one. The helper, which is sandboxed, draws
  each one again as a small PNG, and the app reads only those.
- **The app** isn't sandboxed: it updates itself, and it uses Accessibility when you've granted
  it. With Safari control it reads tab titles and addresses and moves Safari's windows. That macOS
  permission would also allow running scripts in pages, which tabby's app never does. Releases are
  signed with a development certificate, not notarized, and don't
  allow a debugger to attach.
- **Searching** with / asks Safari for the titles and addresses of the open tabs, in all windows if the
  profile has more than one. They are kept in
  memory while the search is open, and never written down.
- **The network**: about once a day tabby asks GitHub whether there's a new release (Settings → **Check
  for Updates Daily**). Updates come only from this project's releases on GitHub, signed by the
  same developer as the copy you have.

## Performance

Measured on an M-series MacBook (macOS 27.3): memory with tabby 1.13, except the script's, which
like CPU is from 1.2.0, before Picture in Picture, profile shortcuts and hidden text:

| | Memory | CPU at idle | CPU per tab switch |
|---|---|---|---|
| tabby (menu bar app) | about 20 MB just started, 25 to 40 MB in use | 0%, a wakeup every few seconds | about 8 ms |
| extension helper (writes thumbnails) | about 12 MB | 0% | about 27 ms |
| extension script in Safari, per profile | about 12 MB | 0% | about 4 ms |

- **Memory.** An empty menu bar app already takes about 11 MB. The rest is mostly the switcher,
  built once so it opens instantly, and thumbnails decoded at the size they're drawn: about 0.35 MB
  per tab at 100%, more with a larger switcher, for the last window you used in each profile. It
  grows in steps as you first use each part, then levels off: the menu and its Settings and the text
  input of the search, all of which macOS keeps in memory, take the most. After a while of using
  everything it was at 39 MB, and at most 42. Showing any part again adds nothing.
- **CPU.** The Control key is only
  watched while the switcher is open. Each tab switch costs about 40 ms of CPU across tabby's processes,
  mostly the helper shrinking Safari's screenshot into a thumbnail. Safari also spends roughly 20 ms
  taking that screenshot.
- **Hiding text (1.12.0).** Finding and painting over a page's text is the helper's largest
  job now: a thumbnail takes it about 19 ms on a Retina display, and about 50 ms on a plain or a
  5K one (measured on made-up pages). While it works the helper peaks at roughly 90 to 175 MB,
  and it settles at about 12 MB. With **Hide Text in Thumbnails** off, a thumbnail takes 4 to 8 ms.
  A picture that hasn't changed since the tab's last one isn't sent to the helper again (20 switches
  between two unchanged tabs: 0.06 s of its CPU time instead of 0.41 s), and a tab that is still
  loading isn't captured until it has loaded.
- **Picture in Picture.** While it is on, its script is in every page and frame, where it takes about
  0.2 MB, and waits for a video to play. Turned off, new pages don't get it.
- **Page loads (1.12.0).** On an idle Mac, a local test page took 116 ms to load with tabby and
  115 ms with a blank extension in its place; one with twelve embedded frames took 228 and 221 ms.
  Both differences are inside the spread between runs, as is the longest hitch in the two seconds
  after loading (12 and 11 ms, 93 and 86 ms with the frames).
- **Battery.** Energy impact rounds to zero. Even at a few hundred tab switches a day, the total is
  about 20 seconds of CPU time. Hidden profile windows cost less than open ones: Safari pauses their
  pages. A test page busy on a timer used 17% CPU in a window behind another one, and 0.2% once
  hidden.

## License

[MIT](LICENSE)
