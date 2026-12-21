// tabby background: tracks most-recently-used tabs per window, captures thumbnails,
// mirrors both to tabby.app, and switches tabs on the app's command.
//
// Start with each window’s active tab, then track creations and activations. Background
// tabs join just behind the current one. Closing the current tab goes back in history.
"use strict";

const APP_ID = "dev.mano.tabby";
const MAX_TABS = 16;      // the largest history the app lets you choose
const WINDOW_NONE = browser.windows.WINDOW_ID_NONE ?? -1;

const mru = new Map();     // windowId -> [tabId], most recent first
const tabs = new Map();    // tabId -> { id, windowId, title, url, favIconUrl, index, incognito, audible, muted }
let focusedWindowId = WINDOW_NONE;
let focusedAt = 0;
let profile = null;        // learned from the native handler's reply

// Closing the current tab: Safari activates a neighbour, before or after reporting the removal.
const CLOSE_WINDOW_MS = 600;
const lastActivation = new Map(); // windowId -> { tabId, before: [tabId] (history before it), at }
const closing = new Map();        // windowId -> { target, until }: going back to target, ignore other activations

// ---------- native messaging ----------

async function send(message) {
    try {
        const reply = await browser.runtime.sendNativeMessage(APP_ID, message);
        if (reply && reply.profile) profile = reply.profile;
        return reply;
    } catch (e) {
        console.warn("tabby: native message failed", e);
    }
}

let flushTimer = null;
function scheduleFlush() {
    if (flushTimer) return;
    flushTimer = setTimeout(flush, 30);
}

// What the app last received: a state that says nothing new isn't sent again, so a page whose
// title keeps changing wakes nothing up.
let lastState = null;
const VERSION = browser.runtime.getManifest?.().version ?? null;

function flush() {
    flushTimer = null;
    const windows = [];
    for (const [windowId, ids] of mru) {
        // Pages Safari loads ahead of time are tabs in no window, until they replace a real tab.
        if (windowId < 0) continue;
        const list = [];
        let isPrivate = false;
        for (const id of ids) {
            const t = tabs.get(id);
            if (!t) continue;
            if (t.incognito) isPrivate = true;
            list.push({ id: t.id, title: t.title || "", url: t.url || "", index: t.index,
                        icon: iconFor(t) || null, audible: !!t.audible, muted: !!t.muted });
            if (list.length === MAX_TABS) break;
        }
        // The app drops private windows from the file once Safari quits.
        windows.push(isPrivate ? { id: windowId, tabs: list, private: true } : { id: windowId, tabs: list });
    }
    const message = { type: "state", focusedWindowId, focusedAt, windows, version: VERSION };
    const body = JSON.stringify(message);
    if (body !== lastState) {
        send(message).then((reply) => {
            if (reply && reply.stored !== false) lastState = body;
            // tabby hasn't been opened yet, so nothing can be stored: try again shortly.
            else if (reply) setTimeout(scheduleFlush, 5000);
        });
    }
    loadIcons(windows);
}

// Closed tabs' thumbnails go in one message, however many tabs a closing window had.
const drops = [];
function drop(tabId) {
    captured.delete(tabId);
    if (drops.push(tabId) > 1) return;
    setTimeout(() => send({ type: "drop", tabIds: drops.splice(0) }), 30);
}

function inTop(tabId) {
    const t = tabs.get(tabId);
    if (!t) return false;
    const ids = mru.get(t.windowId);
    return !!ids && ids.indexOf(tabId) > -1 && ids.indexOf(tabId) < MAX_TABS;
}

// ---------- MRU bookkeeping ----------

function hostOf(url) {
    try { return new URL(url).host; } catch { return ""; }
}

function remember(tab) {
    const prev = tabs.get(tab.id) || {};
    const url = tab.url ?? prev.url ?? "";
    // Safari never fills in favIconUrl; keep the icon read from the page while the tab stays on that site.
    const keepIcon = prev.url && hostOf(prev.url) === hostOf(url);
    tabs.set(tab.id, {
        id: tab.id,
        windowId: tab.windowId,
        title: tab.title ?? prev.title ?? "",
        url,
        favIconUrl: tab.favIconUrl || (keepIcon ? prev.favIconUrl : null) || null,
        index: tab.index ?? prev.index ?? 0,
        incognito: tab.incognito ?? prev.incognito ?? false,
        audible: tab.audible ?? prev.audible ?? false,
        muted: tab.mutedInfo?.muted ?? prev.muted ?? false,
        loading: tab.status ? tab.status === "loading" : (prev.loading ?? false),
    });
}

// ---------- favicons ----------
// Safari's tab bar shows the icon the page declares (<link rel="icon">, often added by script),
// which can differ from /favicon.ico. Read it from the live page; prefer ~64px or SVG.
const ICON_PROBE = `(() => {
    const links = [...document.querySelectorAll("link[rel][href]")];
    const rels = (l) => l.rel.toLowerCase().split(/\\s+/);
    const px = (l) => {
        const s = (l.getAttribute("sizes") || "").toLowerCase();
        if (s === "any") return 64;
        const m = s.match(/\\d+(?=x)/g);
        return m ? Math.max(...m.map(Number)) : 0;
    };
    const score = (l) => {
        if (/svg/i.test(l.type) || /\\.svg([?#]|$)/i.test(l.href)) return 1000;
        const size = px(l) || 32;
        return size >= 32 ? 1000 - Math.abs(64 - size) : size;
    };
    const icons = links.filter((l) => rels(l).includes("icon")).sort((a, b) => score(b) - score(a));
    const touch = links.filter((l) => rels(l).some((r) => r.startsWith("apple-touch-icon")));
    const pick = icons[0] || touch[0];
    return pick ? pick.href : null;
})()`;

async function probeIcon(tabId) {
    const t = tabs.get(tabId);
    if (!t || !/^https?:/.test(t.url)) return;
    try {
        const [icon] = await browser.tabs.executeScript(tabId, { code: ICON_PROBE });
        const now = tabs.get(tabId);
        if (!now || !icon || icon === now.favIconUrl || hostOf(now.url) !== hostOf(t.url)) return;
        now.favIconUrl = icon;
        if (inTop(tabId)) scheduleFlush();
    } catch { /* page not loaded, or not scriptable */ }
}

// ---------- picture in picture ----------
// Like Arc: switch away from a tab playing a video and the video follows you in Picture in Picture;
// switch back and it returns to the page. pip.js does it inside the page the moment Safari hides
// it, and asks here first: tabby's setting, whether Safari has the tab muted, and whether the page
// was hidden by a switch to another tab.

let autoPiP = true;        // tabby's "Picture in Picture on Tab Switch" setting
let thumbnails = true;     // tabby's "Page Thumbnails" setting
let hideText = true;       // tabby's "Hide Text in Thumbnails" setting, which the handler applies
let noThumbnails = [];     // sites that never get a thumbnail ("example.com" covers its subdomains)

function withoutThumbnail(url) {
    const host = hostOf(url).toLowerCase();
    return noThumbnails.some((site) => host === site || host.endsWith("." + site));
}

browser.runtime.onMessage.addListener((message, sender) => {
    if (message?.type !== "pip") return;
    const muted = sender.tab?.mutedInfo?.muted ?? tabs.get(sender.tab?.id)?.muted;
    // Asked as the page is hidden: only when another tab took its place. Its tab is still the
    // window's current one when the window was minimised or hidden, or Safari was.
    const switched = !message.hidden || sender.tab?.active === false;
    return Promise.resolve({ pip: autoPiP && !muted && switched });
});

// Pages playing video ask again after the setting or a tab's mute changes.
const PIP_CHANGED = `document.dispatchEvent(new Event("tabby:pip-changed"))`;
function pipChanged(tabId) {
    const notify = (id) => browser.tabs.executeScript(id, { code: PIP_CHANGED, allFrames: true }).catch(() => {});
    if (tabId != null) return notify(tabId);
    browser.tabs.query({}).then((all) => all.forEach((t) => notify(t.id)), () => {});
}

async function loadSettings() {
    const reply = await send({ type: "settings" });
    if (typeof reply?.autoPiP === "boolean") autoPiP = reply.autoPiP;
    if (typeof reply?.thumbnails === "boolean") thumbnails = reply.thumbnails;
}

// ---------- favicon files ----------
// Icons are fetched here, inside Safari, rather than by the app: the request goes out with Safari's
// own networking, and the app never touches the network for a page you visit. The handler keeps
// them in the shared container; icons for private windows are kept apart and deleted once the
// last private window closes.

const icons = new Map();      // icon URL -> file name in the container, or null if it can't be loaded
const iconsLoading = new Set();
const ICON_RETRY_MS = 10 * 60 * 1000;
const iconFailures = new Map(); // icon URL -> when it failed: tried again later (offline, a server error)

function iconFailed(url) {
    icons.set(url, null);
    iconFailures.set(url, Date.now());
}

function retryFailedIcons() {
    const now = Date.now();
    for (const [url, at] of iconFailures) {
        if (now - at < ICON_RETRY_MS) continue;
        iconFailures.delete(url);
        if (icons.get(url) === null) icons.delete(url);
    }
}

// A page names its own icon, so the address is checked before anything is fetched from it: only
// http(s) (or the icon itself, as data), never plain http for an https page, and nothing on this
// Mac or the local network unless the page is there too.
function isLocal(hostname) {
    const h = hostname.toLowerCase().replace(/^\[|\]$/g, "");
    if (h.includes(":")) return h === "::1" || h === "::" || /^f[cd]/.test(h) || /^fe[89ab]/.test(h) || h.startsWith("::ffff:");
    const ip = h.match(/^(\d+)\.(\d+)\.\d+\.\d+$/);
    if (ip) {
        const a = Number(ip[1]), b = Number(ip[2]);
        return a === 0 || a === 10 || a === 127 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b < 32)
            || (a === 192 && b === 168) || (a === 100 && b >= 64 && b < 128);
    }
    return !h.includes(".") || /\.(local|localhost|internal|lan|home|home\.arpa)$/.test(h);
}

function iconAllowed(url, page) {
    let icon;
    try { icon = new URL(url); } catch { return false; }
    if (icon.protocol === "data:") return true;
    if (!/^https?:$/.test(icon.protocol)) return false;
    if (page.protocol === "https:" && icon.protocol !== "https:") return false;
    return icon.hostname === page.hostname || !isLocal(icon.hostname);
}

// Best first: the icon the page declares, then the site's /favicon.ico.
function iconSources(t) {
    let page;
    try { page = new URL(t.url); } catch { return []; }
    if (!/^https?:$/.test(page.protocol) || !page.hostname) return [];
    const list = [];
    if (t.favIconUrl && iconAllowed(t.favIconUrl, page)) list.push(t.favIconUrl);
    const fallback = `${page.protocol}//${page.hostname}/favicon.ico`;
    if (!list.includes(fallback)) list.push(fallback);
    return list;
}

function iconFor(t) {
    for (const url of iconSources(t)) {
        const file = icons.get(url);
        if (file) return file;
        if (file === undefined) return null; // the better icon isn't loaded yet
    }
    return null;
}

async function loadIcons(windows) {
    const wanted = new Map(); // icon URL -> private
    retryFailedIcons();
    for (const w of windows) {
        for (const item of w.tabs) {
            const t = tabs.get(item.id);
            if (!t) continue;
            for (const url of iconSources(t)) {
                const file = icons.get(url);
                if (file === null) continue; // failed: try the next source
                if (file === undefined && !iconsLoading.has(url)) wanted.set(url, (wanted.get(url) ?? true) && !!t.incognito);
                break;
            }
        }
    }
    if (wanted.size === 0) return;
    for (const url of wanted.keys()) iconsLoading.add(url);
    const known = (await send({ type: "icon-check", urls: [...wanted.keys()] }))?.icons ?? {};
    // Together: one slow site doesn't hold up the others.
    await Promise.all([...wanted].map(async ([url, isPrivate]) => {
        const file = known[url] || (await fetchIcon(url, isPrivate));
        if (file) icons.set(url, file); else iconFailed(url);
        iconsLoading.delete(url);
    }));
    scheduleFlush();
}

async function fetchIcon(url, isPrivate) {
    try {
        const options = { credentials: "omit", cache: isPrivate ? "no-store" : "default" };
        if (typeof AbortSignal !== "undefined" && AbortSignal.timeout) options.signal = AbortSignal.timeout(10000);
        const response = await fetch(url, options);
        if (!response.ok) return null;
        const blob = await response.blob();
        if (blob.size === 0 || blob.size > 1024 * 1024) return null;
        const data = await new Promise((resolve, reject) => {
            const reader = new FileReader();
            reader.onload = () => resolve(reader.result);
            reader.onerror = reject;
            reader.readAsDataURL(blob);
        });
        return (await send({ type: "icon", url, data, private: isPrivate }))?.icon || null;
    } catch {
        return null;
    }
}

// Once no private window is open, their icons go.
function forgetPrivateIconsIfDone() {
    for (const t of tabs.values()) if (t.incognito) return;
    let had = false;
    for (const [url, file] of icons) {
        if (file && file.startsWith("private/")) { icons.delete(url); had = true; }
    }
    if (had) send({ type: "forget-private" });
}

function listFor(windowId) {
    let ids = mru.get(windowId);
    if (!ids) { ids = []; mru.set(windowId, ids); }
    return ids;
}

function detach(tabId, windowId) {
    const ids = mru.get(windowId);
    if (!ids) return;
    const i = ids.indexOf(tabId);
    if (i > -1) ids.splice(i, 1);
}

function touch(windowId, tabId) {
    detach(tabId, windowId);
    listFor(windowId).unshift(tabId);
    const t = tabs.get(tabId);
    if (t) t.windowId = windowId;
}

// Creation and activation can arrive in either order, or independently. Never promote
// an existing background tab just because its title or URL changed.
function join(tab) {
    remember(tab);
    const ids = listFor(tab.windowId);
    if (tab.active ? ids[0] === tab.id : ids.includes(tab.id)) return;
    lastActivation.delete(tab.windowId);
    if (tab.active) {
        touch(tab.windowId, tab.id);
        captureOnArrival(tab.windowId, tab.id);
    } else {
        ids.splice(1, 0, tab.id);
    }
    scheduleFlush();
}

const refreshes = new Map();
async function refreshIndexes(windowId, joinedId, reconcile = false) {
    const token = { joinedId, reconcile };
    refreshes.set(windowId, token);
    try {
        const list = await browser.tabs.query({ windowId });
        if (refreshes.get(windowId) !== token) return;
        for (const tab of list) {
            if ((tab.id === token.joinedId && tab.active) || !tabs.has(tab.id)) join(tab);
            else remember(tab);
        }
        // History's head is a tab that never became current: start again from the one that is.
        const current = list.find((tab) => tab.active);
        if (token.reconcile && current && !closing.has(windowId) && listFor(windowId)[0] !== current.id) {
            touch(windowId, current.id);
        }
        scheduleFlush();
    } catch (_) {
        // The window may have closed.
    } finally {
        if (refreshes.get(windowId) === token) refreshes.delete(windowId);
    }
}

async function seed() {
    refreshes.clear();
    lastActivation.clear();
    closing.clear();
    mru.clear();
    tabs.clear();
    captured.clear();
    lastState = null;
    const windows = await browser.windows.getAll({ populate: true });
    for (const w of windows) {
        const list = [...(w.tabs || [])];
        list.forEach(remember);
        // Only the active tab counts as visited; the rest join as they're activated.
        const active = list.find((t) => t.active);
        const ids = listFor(w.id);
        if (active && !ids.includes(active.id)) ids.unshift(active.id);
        if (w.focused) { focusedWindowId = w.id; focusedAt = Date.now(); }
    }
    await send({ type: "reset" });
    loadSettings();
    flush();
    const active = windows.find((w) => w.focused) || windows[0];
    const tab = active && (active.tabs || []).find((t) => t.active);
    if (tab) scheduleCapture(active.id, tab.id, 400);
    for (const ids of mru.values()) ids.forEach(probeIcon);
}

// ---------- sound ----------
// Safari reports which tabs are playing sound and which are muted, but sends no update when that
// changes: tabby asks at the start of each switch instead (with the "capture" command), so nothing
// runs in between.

async function refreshAudible() {
    try {
        const now = new Map((await browser.tabs.query({})).map((t) => [t.id, t]));
        let changed = false;
        for (const t of tabs.values()) {
            const audible = !!now.get(t.id)?.audible;
            const muted = !!now.get(t.id)?.mutedInfo?.muted;
            if (!!t.audible === audible && !!t.muted === muted) continue;
            t.audible = audible;
            t.muted = muted;
            if (inTop(t.id)) changed = true;
        }
        if (changed) flush();
    } catch { /* Safari without these */ }
}

// ---------- thumbnails ----------

let captureTimer = null;
function scheduleCapture(windowId, tabId, delay) {
    clearTimeout(captureTimer);
    captureTimer = setTimeout(() => capture(windowId, tabId), delay);
}

// A tab that becomes current is captured a quarter of a second later. One still loading is left
// alone until it has loaded (its capture comes then): a picture of half a page would be replaced
// at once, and taking it gets in the way of the load. A page that never finishes still gets one.
const ARRIVED_MS = 250, STILL_LOADING_MS = 3000;
function captureOnArrival(windowId, tabId) {
    scheduleCapture(windowId, tabId, tabs.get(tabId)?.loading ? STILL_LOADING_MS : ARRIVED_MS);
}

// What each tab's stored thumbnail was taken from. Coming back to a page that looks the same,
// or one switch after another, gives Safari's picture again bit for bit: it isn't sent to the
// handler (which would find its text and write it out) a second time.
const captured = new Map();   // tabId -> fingerprint of the picture
function fingerprint(data) {
    let hash = 0x811c9dc5;   // FNV-1a
    for (let i = 0; i < data.length; i++) hash = Math.imul(hash ^ data.charCodeAt(i), 0x01000193);
    return `${data.length}:${hash >>> 0}`;
}

// A page asking for a password (a sign-in, a bank's login) gets no screenshot either.
const PASSWORD_PROBE = `!!document.querySelector("input[type=password]")`;
async function asksForPassword(tabId) {
    try {
        return (await browser.tabs.executeScript(tabId, { code: PASSWORD_PROBE, allFrames: true })).some(Boolean);
    } catch {
        return false; // not scriptable: Safari won't capture it either
    }
}

async function capture(windowId, tabId) {
    if (!thumbnails) return;
    try {
        const [active] = await browser.tabs.query({ active: true, windowId });
        if (!active || (tabId != null && active.id !== tabId)) return;
        // Private pages never get a screenshot on disk; their cards show the site's icon instead.
        if (active.incognito) return;
        if (withoutThumbnail(active.url || "") || (await asksForPassword(active.id))) return drop(active.id);
        const data = await browser.tabs.captureVisibleTab(windowId, { format: "jpeg", quality: 80 });
        if (!data) return;
        const print = fingerprint(data);
        if (captured.get(active.id) === print) return;
        captured.delete(active.id);
        const reply = await send({ type: "thumb", tabId: active.id, data });
        if (reply?.stored && tabs.has(active.id)) captured.set(active.id, print);
    } catch (_) {
        // Pages Safari won't capture (start page, other extensions' pages) keep their old thumbnail.
    }
}

// ---------- browser events ----------

browser.tabs.onActivated.addListener(({ tabId, windowId }) => {
    const pending = closing.get(windowId);
    closing.delete(windowId);
    // Safari's neighbour after a close; tabby is switching back to `target` instead.
    if (pending && Date.now() < pending.until && tabId !== pending.target) return;
    // A newer activation takes precedence over an in-flight creation snapshot.
    const refresh = refreshes.get(windowId);
    if (refresh) { refresh.joinedId = null; refresh.reconcile = false; }
    // A Start Page may be activated before Safari provides any tab metadata.
    if (!tabs.has(tabId)) {
        remember({ id: tabId, windowId, index: -1 });
        refreshIndexes(windowId);
    }
    const ids = listFor(windowId);
    if (ids[0] !== tabId) {
        lastActivation.set(windowId, { tabId, before: [...ids], at: Date.now() });
        touch(windowId, tabId);
    }
    scheduleFlush();
    captureOnArrival(windowId, tabId);
    if (!tabs.get(tabId)?.favIconUrl) probeIcon(tabId);
});

browser.tabs.onCreated.addListener((tab) => {
    join(tab);
    refreshIndexes(tab.windowId, tab.id);
});

browser.tabs.onUpdated.addListener((tabId, change, tab) => {
    if (!tabs.has(tabId)) join(tab);
    else remember(tab);
    if (inTop(tabId) && ("title" in change || "url" in change || "favIconUrl" in change || "audible" in change
                         || "mutedInfo" in change)) {
        scheduleFlush();
    }
    if ("mutedInfo" in change) pipChanged(tabId);
    if (change.status === "complete") {
        probeIcon(tabId);
        if (tab.active) scheduleCapture(tab.windowId, tabId, 150);
    }
});

browser.tabs.onRemoved.addListener((tabId, { windowId, isWindowClosing }) => {
    if (!isWindowClosing) returnToPrevious(tabId, windowId);
    lastActivation.delete(windowId);
    detach(tabId, windowId);
    tabs.delete(tabId);
    captured.delete(tabId);
    if (isWindowClosing && listFor(windowId).length === 0) mru.delete(windowId);
    drop(tabId);
    if (!isWindowClosing) refreshIndexes(windowId);
    else scheduleFlush();
});

// If `tabId` (being closed) was the current tab, switch to the one before it in history
// instead of the neighbour Safari picks.
function returnToPrevious(tabId, windowId) {
    const ids = listFor(windowId);
    const last = lastActivation.get(windowId);
    let neighbour = null;
    if (last && last.before[0] === tabId && ids[0] === last.tabId && ids[0] !== tabId
        && Date.now() - last.at < CLOSE_WINDOW_MS) {
        // Safari already activated its neighbour: undo that.
        neighbour = last.tabId;
        ids.length = 0;
        ids.push(...last.before.filter((id) => tabs.has(id)));
    } else if (ids[0] !== tabId) {
        return; // a background tab
    }
    const target = ids.find((id) => id !== tabId);
    if (target == null || target === neighbour) {
        if (neighbour != null) touch(windowId, neighbour); // nothing better to go back to
        return;
    }
    closing.set(windowId, { target, until: Date.now() + CLOSE_WINDOW_MS });
    browser.tabs.update(target, { active: true }).catch(() => {
        // The target is closing too (several tabs closed at once): Safari's own choice stands.
        closing.delete(windowId);
        refreshIndexes(windowId, undefined, true);
    });
}

browser.tabs.onMoved.addListener((_tabId, { windowId }) => refreshIndexes(windowId));

browser.tabs.onDetached.addListener((tabId, { oldWindowId }) => {
    lastActivation.delete(oldWindowId);
    detach(tabId, oldWindowId);
    refreshIndexes(oldWindowId);
});

browser.tabs.onAttached.addListener((tabId, { newWindowId }) => {
    const tab = tabs.get(tabId);
    if (tab && !listFor(newWindowId).includes(tabId)) join({ ...tab, windowId: newWindowId, index: -1 });
    refreshIndexes(newWindowId, tabId);
});

if (browser.tabs.onReplaced) {
    browser.tabs.onReplaced.addListener((added, removed) => {
        const old = tabs.get(removed);
        for (const ids of mru.values()) {
            const i = ids.indexOf(removed);
            if (i === -1) continue;
            if (ids.includes(added)) ids.splice(i, 1);
            else ids[i] = added;
        }
        tabs.delete(removed);
        drop(removed);
        if (old) {
            lastActivation.delete(old.windowId);
            if (!tabs.has(added)) remember({ ...old, id: added });
            refreshIndexes(old.windowId);
        } else {
            browser.tabs.get(added).then(join, () => {});
        }
        scheduleFlush();
    });
}

browser.windows.onCreated.addListener((window) => {
    for (const tab of window.tabs || []) join(tab);
    refreshIndexes(window.id);
});

browser.windows.onFocusChanged.addListener((windowId) => {
    focusedWindowId = windowId;
    if (windowId !== WINDOW_NONE) focusedAt = Date.now();
    scheduleFlush();
});

browser.windows.onRemoved.addListener((windowId) => {
    for (const [id, t] of tabs) if (t.windowId === windowId) tabs.delete(id);
    forgetPrivateIconsIfDone();
    refreshes.delete(windowId);
    lastActivation.delete(windowId);
    closing.delete(windowId);
    mru.delete(windowId);
    scheduleFlush();
});

// ---------- commands from Tabby.app ----------

// A slow windows.create can still be in flight when the app retries.
const windowRequests = new Set();

async function onAppMessage(message) {
    const name = message?.name ?? message?.message;
    const info = message?.userInfo ?? message ?? {};
    if (info.profile && profile && info.profile !== profile) return;

    if (name === "activate") {
        const tabId = Number(info.tabId);
        const t = tabs.get(tabId);
        if (!t) return;
        touch(t.windowId, tabId);
        try {
            await browser.tabs.update(tabId, { active: true });
        } catch (e) {
            console.warn("tabby: activate failed", e);
        }
    } else if (name === "close") {
        // tabby's switcher closed this tab and Safari control is off.
        const tabId = Number(info.tabId);
        if (!tabs.has(tabId)) return;
        try {
            await browser.tabs.remove(tabId);
        } catch (e) {
            console.warn("tabby: close failed", e);
        }
    } else if (name === "mute") {
        // M in tabby's switcher.
        const tabId = Number(info.tabId);
        const t = tabs.get(tabId);
        if (!t) return;
        const muted = !!info.muted;
        try {
            await browser.tabs.update(tabId, { muted });
            t.muted = muted;
            pipChanged(tabId);
            if (inTop(tabId)) flush();
        } catch (e) {
            console.warn("tabby: mute failed", e);
        }
    } else if (name === "newWindow" || name === "retryNewWindow") {
        // Control-<n> in tabby: a window for this profile, where the current window is.
        if (!profile) await send({ type: "hello" }); // learn this instance's profile
        if (!info.profile || info.profile !== profile) return;
        const id = info.requestID;
        if (id) {
            if (windowRequests.has(id)) return;
            windowRequests.add(id);
            if (windowRequests.size > 32) windowRequests.delete(windowRequests.values().next().value);
        }
        const bounds = {};
        for (const k of ["left", "top", "width", "height"]) if (Number.isFinite(Number(info[k]))) bounds[k] = Number(info[k]);
        try {
            await browser.windows.create({ focused: true, ...bounds });
        } catch (e) {
            send({ type: "log", text: `create with bounds failed: ${e}` });
            try { await browser.windows.create({}); } catch (e2) {
                windowRequests.delete(id);
                send({ type: "log", text: `create failed: ${e2}` });
            }
        }
    } else if (name === "hello") {
        // tabby has started, changed a setting, or the handler asked: its settings, and the keys
        // the handler seals files with, which only pass through here.
        if (typeof info.thumbnails === "boolean") thumbnails = info.thumbnails;
        if (typeof info.hideText === "boolean") hideText = info.hideText;
        if (Array.isArray(info.noThumbnails)) {
            noThumbnails = info.noThumbnails.map((site) => String(site).toLowerCase());
            for (const t of tabs.values()) if (withoutThumbnail(t.url)) drop(t.id);
        }
        if (typeof info.autoPiP === "boolean" && info.autoPiP !== autoPiP) {
            autoPiP = info.autoPiP;
            pipChanged();
        }
        await send({ type: "key", key: info.key, names: info.names, autoPiP, thumbnails, hideText });
        // Anything the handler couldn't store before can be stored now, and thumbnails are taken
        // afresh: tabby deletes them when their settings change.
        captured.clear();
        for (const url of iconFailures.keys()) if (icons.get(url) === null) icons.delete(url);
        iconFailures.clear();
        lastState = null;
        flush();
    } else if (name === "capture") {
        // tabby is starting a switch.
        refreshAudible();
        if (focusedWindowId !== WINDOW_NONE) capture(focusedWindowId, null);
    }
}

// While tabby isn't running the connection keeps failing: wait longer each time, up to five
// seconds (so tabby's commands arrive soon after it starts), and start again from 2 seconds once a
// connection has lasted.
let port = null;
let retryDelay = 2000;
function connect() {
    const openedAt = Date.now();
    try {
        port = browser.runtime.connectNative(APP_ID);
        port.onMessage.addListener(onAppMessage);
        port.onDisconnect.addListener(() => {
            port = null;
            if (Date.now() - openedAt > 30000) retryDelay = 2000;
            retry();
        });
    } catch (e) {
        port = null;
        retry();
    }
}

function retry() {
    setTimeout(connect, retryDelay);
    retryDelay = Math.min(retryDelay * 2, 5000);
}

connect();
seed();
