# Prototype: Arc-style command bar on Command-T

In Safari, Command-T opens a glass bar in the middle of the window, over a frosted copy of the
page, in the switcher's material. **Safari does the searching**: the bar mirrors Safari's own
address bar, so the results are exactly Safari's. That includes Top Hits, Siri Suggestions (with
Safari's pictures), your search engine's suggestions, history, bookmarks, iCloud Tabs and Switch to
Tab, all ranked by Safari.

## How it works

1. Command-T: tabby puts a cover over the page area (the page as last captured, frosted and
   dimmed), shows the bar, then sends Safari its own Command-T. Safari opens a real new tab with
   its address field focused. That tab's Start Page and Safari's suggestion popup draw under the
   cover and are never seen.
2. You type into Safari's address field, so typing, ↑ ↓, Tab, inline completion and Return are all
   Safari's own. tabby reads the field and the suggestion list through Accessibility and redraws them
   in the bar: section headers, titles, subtitles, Safari's selection and its inline completion.
3. Return: Safari opens the pick in the new tab, or switches to an open tab, and the bar closes.
   **Esc**, a click outside the bar, or Command-T again closes the bar and the new tab, which
   returns to the tab you were on. Clicking a row moves Safari's selection there and presses
   Return.

Pictures: Siri Suggestions come with Safari's own picture data. Other rows use the site's icon
(from tabby's favicon cache), a magnifying glass for searches, and a clock for recent searches and
history, as in Safari.

## Permissions

Needs **Accessibility** for tabby (System Settings → Privacy & Security → Accessibility). The first
Command-T asks. Until it's granted, the bar falls back to tabby's own search, the earlier version of
this prototype. That version reads Safari's history, bookmarks, Reading List and iCloud Tabs with
Full Disk Access, and Google suggestions directly.

## Tested (macOS 27.3, Safari 27.3)

Tested with a build of tabby's own code run from Terminal, which has Accessibility. The installed
tabby doesn't have it yet.

- Opens in 75–100 ms, measured up to sending Safari's Command-T.
- Typing, inline completion, ↓ moving the selection, Return opening a site (bar closes itself) and
  Esc (new tab closed, back to the previous tab) all work.
- Section headers, Top Hit, Switch to Tab, search suggestions with descriptions ("louvre · Art
  museum · Paris, France") and history rows all mirror correctly.
- CPU, only while the bar is open: about 25% of one core while typing (Safari is read about 30
  times a second), and close to nothing once idle, when only the field is watched.

## Things that were tried and don't work

- Hiding or moving Safari's popup: it can't be moved, made transparent, or clicked from outside.
- Running the search in a hidden or off-screen helper window: Safari builds no list unless the
  popup is actually on screen, and macOS keeps at least 40 pt of any window on screen. A helper
  window kept behind yours works, but it shows up in Mission Control and ⌘`, and only Safari's
  default row could be opened exactly. The cover approach has neither problem.
- Siri Suggestions without Safari: Apple's framework only answers Apple's own apps.

## Limits

- The page under the bar is a frosted copy from the last capture, not live. Pages Safari won't
  capture (Start Page, a brand-new window) get a plain background.
- The real new tab appears in the tab bar while the bar is open.
- It depends on Safari's internal accessibility names (`CompletionListTableView`,
  `WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD`). A Safari update could rename them; tabby would then need
  updating.
- Safari decides when to show Siri Suggestions; they didn't appear for every query in testing.
