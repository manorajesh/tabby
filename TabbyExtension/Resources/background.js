// tabby background: tracks most-recently-used tabs per window, captures thumbnails,
// mirrors both to tabby.app, and switches tabs on the app's command.
//
// Start with each window’s active tab, then track creations and activations. Background
// tabs join just behind the current one. Closing the current tab goes back in history.
// After Safari restarts, the tabs used last time follow (see "the last session's tabs").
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

// A page that keeps changing its title (a countdown, a chat flashing "New message") is sent at
// most every two seconds: the first change at once, the last one when the time is up. Whatever
// else is sent meanwhile carries the new title too.
const TITLE_MS = 2000;
function titleChanged(tabId) {
    const t = tabs.get(tabId);
    if (t.titleTimer) return;
    const wait = (t.titleAt || 0) + TITLE_MS - Date.now();
    if (wait > 0) {
        t.titleTimer = setTimeout(() => titleDue(tabId), wait);
    } else {
        titleDue(tabId);
    }
}

function titleDue(tabId) {
    const t = tabs.get(tabId);
    if (!t) return;
    t.titleTimer = null;
    t.titleAt = Date.now();
    scheduleFlush();
}

// What the app last received: a state that says nothing new isn't sent again.
let lastState = null;
let refused = false;       // the handler couldn't store the last state: it has no key yet
const VERSION = browser.runtime.getManifest?.().version ?? null;

function flush() {
    clearTimeout(flushTimer);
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
            // A page can cut its title in the middle of an emoji, and Safari sends no message with half a one.
            list.push({ id: t.id, title: (t.title || "").toWellFormed(), url: t.url || "", index: t.index,
                        icon: iconFor(t) || null, audible: !!t.audible, muted: !!t.muted,
                        ...(t.pinned && { pinned: true }) });
            if (list.length === MAX_TABS) break;
        }
        windows.push(isPrivate ? { id: windowId, tabs: list, private: true } : { id: windowId, tabs: list });
    }
    const message = { type: "state", focusedWindowId, focusedAt, windows, version: VERSION };
    const body = JSON.stringify(message);
    if (body !== lastState) {
        // At once, not when it's stored: a quick switch there and back has to be sent as well.
        lastState = body;
        send(message).then((reply) => {
            // Refused, the handler has asked tabby for its key, and the state goes again with the
            // hello that brings it. If tabby isn't running, that comes when it starts.
            refused = reply?.stored === false;
            if ((!reply || refused) && lastState === body) lastState = null;
        });
    }
    loadIcons(windows);
}

// Closed tabs' thumbnails go in one message, however many tabs a closing window had.
const drops = [];
function drop(tabId) {
    captured.delete(tabId);
    const t = tabs.get(tabId);
    if (t) t.bare = true;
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

// The name a site is listed under: no port, no trailing dot, international names in their xn-- form.
function siteOf(url) {
    try { return new URL(url).hostname.toLowerCase().replace(/\.$/, ""); } catch { return ""; }
}

function remember(tab) {
    const prev = tabs.get(tab.id) || {};
    // Safari leaves out what the extension may not read (a site without access, the Start Page): it
    // isn't still the page before it.
    const url = tab.url ?? "";
    // Safari never fills in favIconUrl; keep the icon read from the page while the tab stays on that site.
    const keepIcon = prev.url && hostOf(prev.url) === hostOf(url);
    if (url !== prev.url) matchSoon();
    if (!keepIcon) clearTimeout(prev.probeTimer);
    tabs.set(tab.id, {
        id: tab.id,
        windowId: tab.windowId,
        title: tab.title ?? "",
        url,
        favIconUrl: tab.favIconUrl || (keepIcon ? prev.favIconUrl : null) || null,
        index: tab.index ?? prev.index ?? 0,
        incognito: tab.incognito ?? prev.incognito ?? false,
        audible: tab.audible ?? prev.audible ?? false,
        muted: tab.mutedInfo?.muted ?? prev.muted ?? false,
        pinned: tab.pinned ?? prev.pinned ?? false,
        loading: tab.status ? tab.status === "loading" : (prev.loading ?? false),
        // tabby's own notes about the tab.
        icon: (keepIcon && prev.icon) || null,            // the icon file its card shows
        probed: !!keepIcon && !!prev.probed,              // its page was asked for its icon
        probeTimer: (keepIcon && prev.probeTimer) || null,
        titleAt: prev.url === url ? prev.titleAt : 0,     // when a title change was last sent
        titleTimer: prev.titleTimer || null,
        bare: prev.bare ?? false,                         // no thumbnail is stored for it
    });
}

// ---------- favicons ----------
// Safari's tab bar shows the icon the page declares (<link rel="icon">, often added by script),
// which can differ from /favicon.ico. Read it from the live page; prefer ~64px or SVG.
// An icon can be its own address, as data: one longer than this is passed over.
const MAX_ICON_ADDRESS = 64 * 1024;
const ICON_PROBE = `(() => {
    const links = [...document.querySelectorAll("link[rel][href]")].filter((l) => l.href.length <= ${MAX_ICON_ADDRESS});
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

const ICON_WAIT_MS = 3000;
async function probeIcon(tabId, loaded = false) {
    const t = tabs.get(tabId);
    if (!t || !/^https?:/.test(t.url)) return;
    const host = hostOf(t.url);
    let icon = null, timer;
    try {
        // While a page is still on its way, the tab holds the one before it.
        const code = `location.host === ${JSON.stringify(host)} ? ${ICON_PROBE} : null`;
        const late = new Promise((resolve) => { timer = setTimeout(() => resolve([]), ICON_WAIT_MS); });
        [icon] = await Promise.race([browser.tabs.executeScript(tabId, { code }), late]);
    } catch { /* page not loaded, or not scriptable */ }
    clearTimeout(timer);
    const now = tabs.get(tabId);
    if (!now || hostOf(now.url) !== host) return;
    if (!icon && now.loading && !loaded) return; // too early to tell: asked again once it has loaded
    if (now.probed && (!icon || icon === now.favIconUrl)) return;
    now.probed = true;
    if (icon) now.favIconUrl = icon;
    if (inTop(tabId)) scheduleFlush();
}

// A page is asked for its icon once it has loaded. One that Safari restored without loading it, or
// that never finishes, is asked anyway after a while.
function probeLater(t) {
    if (t.probed || t.probeTimer || !/^https?:/.test(t.url)) return;
    t.probeTimer = setTimeout(() => {
        const now = tabs.get(t.id);
        if (!now) return;
        now.probeTimer = null;
        if (!now.probed) probeIcon(t.id, true);
    }, ICON_WAIT_MS);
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

let settingsKnown = false; // no thumbnail is taken before the settings are in

function withoutThumbnail(url) {
    const host = siteOf(url);
    return noThumbnails.some((site) => host === site || host.endsWith("." + site));
}

// Listed sites are compared as `siteOf` names them. The handler gets this list too, and applies the
// same rule (`SiteList`).
function takeSites(sites) {
    noThumbnails = sites.map((site) => siteOf("https://" + site) || String(site).toLowerCase()).filter(Boolean);
}

browser.runtime.onMessage.addListener((message, sender) => {
    if (message?.type === "command-s") {
        send({ type: "command-s", answer: message.used ? "used" : "unused" });
        return;
    }
    if (message?.type !== "pip") return;
    const muted = sender.tab?.mutedInfo?.muted ?? tabs.get(sender.tab?.id)?.muted;
    // Asked as the page is hidden: only when another tab took its place. Its tab is still the
    // window's current one when the window was minimised or hidden, or Safari was.
    const switched = !message.hidden || sender.tab?.active === false;
    return Promise.resolve({ pip: autoPiP && !muted && switched });
});

// Pages playing video ask again after the setting is turned on or a tab's mute changes.
const PIP_CHANGED = `document.dispatchEvent(new Event("tabby:pip-changed"))`;
function pipChanged(tabId) {
    const notify = (id) => browser.tabs.executeScript(id, { code: PIP_CHANGED, allFrames: true }).catch(() => {});
    if (tabId != null) return notify(tabId);
    browser.tabs.query({}).then((all) => all.forEach((t) => notify(t.id)), () => {});
}

// The script is in pages only while the setting is on. Safari keeps the registration when it quits
// (and forgets it when the extension is updated), so the first pages of a session have it too.
const PIP_SCRIPT = { id: "pip", js: ["pip.js"], matches: ["<all_urls>"], allFrames: true,
                     runAt: "document_start", persistAcrossSessions: true };
let pipByHand = false;     // Safari wouldn't register it: each page gets it once it has loaded

function injectPiP(tabId) {
    return browser.tabs.executeScript(tabId, { file: "pip.js", allFrames: true, runAt: "document_start" }).catch(() => {});
}

async function registerPiP() {
    const on = autoPiP, ids = [PIP_SCRIPT.id];
    pipByHand = false;
    try {
        const registered = (await browser.scripting.getRegisteredContentScripts({ ids })).length > 0;
        if (registered === on) return;
        if (on) await browser.scripting.registerContentScripts([PIP_SCRIPT]);
        else await browser.scripting.unregisterContentScripts({ ids });
    } catch {
        pipByHand = on;
    }
    if (!on) return;           // open pages keep the script until they reload, and are told no
    try { for (const t of await browser.tabs.query({})) injectPiP(t.id); } catch { /* the next pages have it */ }
}

// One at a time, each with the setting as it is by then.
let pipWork = Promise.resolve();
function takePiP(on) {
    const changed = on !== autoPiP;
    autoPiP = on;
    pipWork = pipWork.then(registerPiP);
    // Turned off, a page is told no when it's hidden: it asks every time.
    if (changed && on) pipChanged();
}

// The handler keeps what tabby last told it: a profile whose first window opens later starts here.
async function loadSettings() {
    const reply = await send({ type: "settings" });
    if (settingsKnown) return; // tabby itself was quicker
    settingsKnown = true;
    if (typeof reply?.autoPiP === "boolean") takePiP(reply.autoPiP);
    if (typeof reply?.thumbnails === "boolean") thumbnails = reply.thumbnails;
    if (Array.isArray(reply?.noThumbnails)) takeSites(reply.noThumbnails);
}

// ---------- Command-S ----------
// tabby's Command-S is for what a page leaves: this runs in the page's frames just before tabby
// sends the key, and hears that one press after the page's own listeners. Returns whether this frame
// has the keyboard. A page uses the key if it prevents what Safari would do; if it doesn't, this
// does, or Safari would open Save As.
function hearCommandS() {
    if (!document.hasFocus() || /^I?FRAME$/.test(document.activeElement?.tagName ?? "")) return false;
    globalThis.tabbyStopHearing?.();
    let press = null, path = [];
    const stop = () => {
        for (const node of [window, ...path]) {
            node.removeEventListener("keydown", hear, true);
            node.removeEventListener("keydown", hear, false);
        }
        globalThis.tabbyStopHearing = null;
    };
    const answer = (used) => {
        stop();
        browser.runtime.sendMessage({ type: "command-s", used }).catch(() => {});
    };
    function hear(event) {
        if (!press) {
            if (!event.isTrusted || !event.metaKey || event.key === "Meta") return;
            press = event;
            // A page may stop the event anywhere on its way: listen at every step, added now to come
            // after the page's own.
            path = event.composedPath().filter((node) => node !== window);
            for (const node of path) {
                node.addEventListener("keydown", hear, true);
                node.addEventListener("keydown", hear, false);
            }
            // Stopped at once, before the listener there: it was still used if it was prevented.
            setTimeout(() => { if (globalThis.tabbyStopHearing === stop && press.defaultPrevented) answer(true); }, 0);
        } else if (event !== press) {
            return;
        }
        if (event.defaultPrevented) return answer(true);
        const last = event.cancelBubble || (event.currentTarget === window && event.eventPhase !== Event.CAPTURING_PHASE);
        if (!last) return;
        event.preventDefault();
        answer(false);
    }
    globalThis.tabbyStopHearing = stop;
    window.addEventListener("keydown", hear, true);
    window.addEventListener("keydown", hear, false);
    setTimeout(() => { if (globalThis.tabbyStopHearing === stop) stop(); }, 1000);
    return true;
}

async function commandS(windowId) {
    let listening = false;
    try {
        const [tab] = await browser.tabs.query({ active: true, windowId });
        const frames = await browser.tabs.executeScript(tab.id, { code: `(${hearCommandS})()`, allFrames: true, runAt: "document_start" });
        listening = frames.some((heard) => heard === true);
    } catch { /* the Start Page, or a site without access */ }
    send({ type: "command-s", answer: listening ? "listening" : "unused" });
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
    const h = hostname.toLowerCase().replace(/^\[|\]$/g, "").replace(/\.$/, "");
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
    if (url.length > MAX_ICON_ADDRESS) return false;
    let icon;
    try { icon = new URL(url); } catch { return false; }
    if (icon.protocol === "data:") return true;
    if (!/^https?:$/.test(icon.protocol)) return false;
    if (page.protocol === "https:" && icon.protocol !== "https:") return false;
    return icon.hostname === page.hostname || !isLocal(icon.hostname);
}

// Best first: the icon the page declares, then the site's /favicon.ico, once the page has been
// asked: most declare one, and the other is never needed.
function iconSources(t) {
    let page;
    try { page = new URL(t.url); } catch { return []; }
    if (!/^https?:$/.test(page.protocol) || !page.hostname) return [];
    const list = [];
    if (t.favIconUrl && iconAllowed(t.favIconUrl, page)) list.push(t.favIconUrl);
    const fallback = `${page.origin}/favicon.ico`;
    if (t.probed && !list.includes(fallback)) list.push(fallback);
    return list;
}

// The best icon there is. While a better one loads, the card keeps the icon it has.
function iconFor(t) {
    const sources = iconSources(t);
    let loading = sources.length === 0;
    for (const url of sources) {
        const file = icons.get(url);
        if (file && !(loading && t.icon)) t.icon = file;
        if (file) return t.icon;
        if (file === undefined) loading = true;
    }
    if (!loading) t.icon = null;
    return t.icon;
}

async function loadIcons(windows) {
    const wanted = new Map(); // icon URL -> private
    retryFailedIcons();
    for (const w of windows) {
        for (const item of w.tabs) {
            const t = tabs.get(item.id);
            if (!t) continue;
            probeLater(t);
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
    // The last private window may have closed meanwhile.
    if ([...wanted.values()].includes(true)) forgetPrivateIconsIfDone();
    scheduleFlush();
}

const MAX_ICON_BYTES = 1024 * 1024;
async function fetchIcon(url, isPrivate) {
    try {
        const options = { credentials: "omit", cache: isPrivate ? "no-store" : "default" };
        if (typeof AbortSignal !== "undefined" && AbortSignal.timeout) options.signal = AbortSignal.timeout(10000);
        const response = await fetch(url, options);
        if (!response.ok) return null;
        if (Number(response.headers?.get("content-length")) > MAX_ICON_BYTES) {
            response.body?.cancel().catch(() => {});
            return null;
        }
        const blob = await response.blob();
        if (blob.size === 0 || blob.size > MAX_ICON_BYTES) return null;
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
    if (!had) return;
    for (const t of tabs.values()) if (t.icon?.startsWith("private/")) t.icon = null;
    send({ type: "forget-private" });
}

function listFor(windowId) {
    let ids = mru.get(windowId);
    if (!ids) {
        if (windowId >= 0 && !hasWindow()) restoringSince = Date.now();
        ids = [];
        mru.set(windowId, ids);
    }
    return ids;
}

function hasWindow() {
    return [...mru.keys()].some((id) => id >= 0);
}

function detach(tabId, windowId) {
    const ids = mru.get(windowId);
    if (!ids) return;
    const i = ids.indexOf(tabId);
    if (i > -1) ids.splice(i, 1);
}

function touch(windowId, tabId) {
    unvisited.delete(tabId);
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
        // Safari may still be opening the last session's tabs. One with an opener is the user's.
        if (tab.openerTabId == null && Date.now() - restoringSince < RESTORING_MS) unvisited.add(tab.id);
    }
    scheduleFlush();
}

// ---------- the last session's tabs ----------
// After Safari restarts, or this page does, only each window's current tab counts as visited. tabby
// knows which tabs were used before, and says so with its first hello, as salted hashes of their
// addresses, most recent first. The ones that are open again follow the tabs visited since.

const RESTORING_MS = 15000;    // Safari may take this long to open every tab, or to know its address
let restoringSince = 0;        // when the profile got its first window, which can be long after this page
let lastSession;               // { salt, hashes, known: address -> its hash }; null once it's done with
const unvisited = new Set();   // tabs in the history that nobody has selected in this session
let matchTimer = null;

function takeLastSession(recent) {
    // Without a window there's nothing to match yet: tabby sends the list again once there is one.
    if (lastSession !== undefined || !recent || !profile || !hasWindow()) return;
    const mine = recent[profile];
    lastSession = null;
    if (typeof mine?.salt !== "string" || !Array.isArray(mine.tabs) || !globalThis.crypto?.subtle) return;
    lastSession = { salt: mine.salt, hashes: mine.tabs, known: new Map() };
    setTimeout(() => { lastSession = null; unvisited.clear(); }, RESTORING_MS);
    matchSoon();
}

function matchSoon() {
    if (lastSession && !matchTimer) matchTimer = setTimeout(matchLastSession, 30);
}

async function hashOf(text) {
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
    return [...new Uint8Array(digest, 0, 16)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function matchLastSession() {
    matchTimer = null;
    const session = lastSession;
    if (!session) return;
    const { salt, known } = session, urls = new Set();
    for (const t of tabs.values()) if (t.url && !t.incognito && !known.has(t.url)) urls.add(t.url);
    await Promise.all([...urls].map(async (url) => known.set(url, await hashOf(salt + url))));
    if (lastSession !== session) return;
    for (const [windowId, ids] of mru) if (windowId >= 0) putBack(windowId, ids, session);
}

function putBack(windowId, ids, { hashes, known }) {
    const visited = (t) => ids.includes(t.id) && !unvisited.has(t.id);
    // Of tabs with one address, a visited one stands for it first, then the leftmost.
    const open = [...tabs.values()].filter((t) => t.windowId === windowId && !t.incognito && known.has(t.url))
        .sort((a, b) => visited(b) - visited(a) || a.index - b.index);
    const found = [];
    for (const hash of hashes) {
        const i = open.findIndex((t) => known.get(t.url) === hash);
        if (i === -1) continue;
        const [t] = open.splice(i, 1);
        if (!visited(t)) found.push(t.id);
    }
    // Tabs Safari has opened again but nobody used come last.
    const others = ids.filter((id) => !found.includes(id));
    const front = others.filter((id) => !unvisited.has(id));
    const next = [...front, ...found.slice(0, Math.max(0, MAX_TABS - front.length)),
                  ...others.filter((id) => unvisited.has(id))];
    if (next.join() === ids.join()) return;
    for (const id of found) unvisited.add(id);
    ids.splice(0, ids.length, ...next);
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
    flush();
    for (const ids of mru.values()) ids.forEach((id) => probeIcon(id));
    await loadSettings();
    const active = windows.find((w) => w.focused) || windows[0];
    const tab = active && (active.tabs || []).find((t) => t.active);
    if (tab) scheduleCapture(active.id, tab.id, 400);
}

// ---------- sound and pins ----------
// Safari reports which tabs are playing sound, muted or pinned, but sends no update when that
// changes: tabby asks at the start of each switch instead (with the "capture" command), so nothing
// runs in between.

async function refreshAudible() {
    try {
        const now = new Map((await browser.tabs.query({})).map((t) => [t.id, t]));
        for (const t of tabs.values()) {
            t.audible = !!now.get(t.id)?.audible;
            t.muted = !!now.get(t.id)?.mutedInfo?.muted;
            t.pinned = !!now.get(t.id)?.pinned;
        }
        flush();   // sends nothing if nothing has changed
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

// A page asking for a password (a sign-in, a bank's login) or a code sent to the user gets no
// screenshot either. The field may be shown as plain text, or be inside a web component.
const PASSWORD_PROBE = `(() => {
    const fields = ["[type=password]", "[autocomplete~=current-password i]", "[autocomplete~=new-password i]",
                    "[autocomplete~=one-time-code i]"].map((f) => "input" + f).join();
    const asks = (root) => {
        if (root.querySelector(fields)) return true;
        for (const e of root.querySelectorAll("*")) if (e.shadowRoot && asks(e.shadowRoot)) return true;
        return false;
    };
    return asks(document);
})()`;
// Throws if the page couldn't be asked. A frame that couldn't be, such as one of a site the
// extension has no access to, says nothing about the page.
async function asksForPassword(tabId) {
    const frames = await browser.tabs.executeScript(tabId, { code: PASSWORD_PROBE, allFrames: true });
    return frames.some((answer) => answer === true);
}

async function capture(windowId, tabId, retries = 2) {
    if (!thumbnails || !settingsKnown || tabbyGone()) return;
    try {
        const [active] = await browser.tabs.query({ active: true, windowId });
        if (!active || (tabId != null && active.id !== tabId)) return;
        // Private pages never get a screenshot on disk; their cards show the site's icon instead.
        if (active.incognito) return;
        const id = active.id, url = active.url || "";
        if (withoutThumbnail(url) || (await asksForPassword(id))) {
            if (!tabs.get(id)?.bare) drop(id);
            return;
        }
        // Safari's picture is of whatever tab is current by now, and doesn't say which: asked in the
        // same breath, it does. After a switch or a new page, the picture isn't this tab's.
        const [data, [now]] = await Promise.all([
            browser.tabs.captureVisibleTab(windowId, { format: "jpeg", quality: 80 }),
            browser.tabs.query({ active: true, windowId }),
        ]);
        if (!data || now?.id !== id || !tabs.has(id)) return;
        if ((now.url || "") !== url) {
            // Pages change their own address too (a map as it moves), without loading again.
            if (retries > 0) setTimeout(() => capture(windowId, id, retries - 1), ARRIVED_MS);
            return;
        }
        if (withoutThumbnail(url)) return;
        const print = fingerprint(data);
        if (captured.get(id) === print) return;
        captured.delete(id);
        tabs.get(id).bare = false;
        const reply = await send({ type: "thumb", tabId: id, host: siteOf(url), data });
        // Closed or listed meanwhile: the picture may have been written after its removal.
        if (!tabs.has(id) || withoutThumbnail(url)) return drop(id);
        if (reply?.stored) captured.set(id, print);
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
    unvisited.delete(tabId);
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
    const url = tabs.get(tabId)?.url;
    if (!tabs.has(tabId)) join(tab);
    else remember(tab);
    if (inTop(tabId)) {
        if ("url" in change || "favIconUrl" in change || "audible" in change || "mutedInfo" in change
            || tabs.get(tabId).url !== url) scheduleFlush();
        else if ("title" in change) titleChanged(tabId);
    }
    if ("mutedInfo" in change) pipChanged(tabId);
    if (change.status === "complete") {
        probeIcon(tabId, true);
        if (pipByHand) injectPiP(tabId);
        if (tab.active) scheduleCapture(tab.windowId, tabId, 150);
        // Without tabby no picture is taken: at least the last page's doesn't stay.
        if (tabbyGone() && !tabs.get(tabId).bare) drop(tabId);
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
    if (windowId === WINDOW_NONE) return; // another app is in front, which tabby knows
    focusedAt = Date.now();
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
    downSince = null;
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
    } else if (name === "commandS") {
        // Only this window's profile may answer.
        if (info.profile && info.profile === profile) await commandS(Number(info.windowId));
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
            takeSites(info.noThumbnails);
            for (const t of tabs.values()) if (withoutThumbnail(t.url)) drop(t.id);
        }
        settingsKnown = true;
        if (typeof info.autoPiP === "boolean") takePiP(info.autoPiP);
        await send({ type: "key", key: info.key, names: info.names, autoPiP, thumbnails, hideText, noThumbnails });
        takeLastSession(info.recent);   // the reply above says which profile this is
        // Anything the handler couldn't store before can be stored now, and thumbnails are taken
        // afresh: tabby deletes them when their settings change.
        captured.clear();
        for (const url of iconFailures.keys()) if (icons.get(url) === null) icons.delete(url);
        iconFailures.clear();
        lastState = null;
        flush();
    } else if (name === "capture") {
        // tabby is starting a switch: it shows the titles as they are now.
        if (flushTimer || [...tabs.values()].some((t) => t.titleTimer)) flush();
        refreshAudible();
        if (focusedWindowId !== WINDOW_NONE) capture(focusedWindowId, null);
    }
}

// While tabby isn't running the connection keeps failing: wait longer each time, up to five
// seconds (so tabby's commands arrive soon after it starts), and start again from 2 seconds once a
// connection has lasted.
let port = null;
let retryDelay = 2000;
let openedAt = 0;
let downSince = null;      // when tabby was last there, if it has gone; null once it's back
const HELD_MS = 2000;      // a connection that lasts this long has tabby at the other end

// tabby was quit: nobody is there to show a thumbnail, or to delete it when Safari quits. The state
// still goes out, so tabby finds the tabs as they are when it starts.
function tabbyGone() {
    if (downSince === null || (port && Date.now() - openedAt > HELD_MS)) return false;
    return Date.now() - downSince > 5000;
}

function connect() {
    openedAt = Date.now();
    try {
        const opened = port = browser.runtime.connectNative(APP_ID);
        // The hello tabby sent as it started can have found no connection. Sent again now, the
        // state has the handler ask for another.
        if (refused) setTimeout(() => { if (port === opened && refused) flush(); }, HELD_MS);
        port.onMessage.addListener(onAppMessage);
        port.onDisconnect.addListener(() => {
            port = null;
            if (downSince === null || Date.now() - openedAt > HELD_MS) downSince = Date.now();
            if (Date.now() - openedAt > 30000) retryDelay = 2000;
            retry();
        });
    } catch (e) {
        port = null;
        downSince ??= openedAt;
        retry();
    }
}

function retry() {
    setTimeout(connect, retryDelay);
    retryDelay = Math.min(retryDelay * 2, 5000);
}

connect();
seed();
