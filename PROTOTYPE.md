# Prototype: switch Safari profiles with Control-1…9

Arc switches spaces inside one window. Safari can't do that: every window belongs to one profile
for its whole life. No AppleScript command, extension API or menu item moves a window or tab to
another profile. Safari's tab database has a per-window "active profile" column, but nothing in
macOS Safari uses it.

So this branch fakes it, and in practice it looks like Arc:

- Each profile keeps its own window.
- **Control-<n>** gives profile *n*'s window the current window's exact frame and brings it
  forward. It then hides the current window with AppleScript's `visible` property, which is not the
  same as minimizing.
- Hidden windows stay alive, so tabs, scroll positions and playing media are kept. They don't show
  up in Mission Control or Command-`.
- A profile with no window gets one from its own copy of the extension, using `windows.create`
  with the same frame. Each profile runs its own background page; the app messages all of them and
  only the matching one acts.
- Quitting tabby shows every hidden window again, with the one you were using still in front.

Numbering: the default profile starts as ⌃1, and the others follow in the order tabby first saw
them. Settings → Profiles in the menu opens a list where you drag a name up or down (by its ≡ grip, as in iOS) to change which profile gets
which number. The menu stays open while you reorder, and the order is saved. Safari's own profile order lives
in `SafariTabs.db`, which tabby can only read with Full Disk Access, so it learns names from window
titles ("me — Page title") instead.

## How it went in testing (macOS 27.3, Safari 27.3, three profiles)

- Switching between existing windows takes 115–140 ms. About 40 ms of that is listing Safari's
  windows (six Apple Events); the rest is Safari showing and hiding windows.
- The first switch to a profile with no window takes about 0.5 s while Safari opens one.
- Frames match exactly, and nothing flashes because the target is shown before the current window is
  hidden.

## Known gaps

- The illusion breaks if Safari quits: on relaunch it restores every window as visible, stacked.
- Window ids aren't kept across tabby restarts. A window showing only the Start Page (which the
  extension can't see) is then recognised by its profile name in the title.
- Safari's own profile picker in the toolbar still opens separate windows.
- Ctrl-1…9 is taken over only while Safari is frontmost. If you've turned on Mission Control's
  "Switch to Desktop n" shortcuts, those win.
- No slide animation like Arc's yet; the switch is instant.
