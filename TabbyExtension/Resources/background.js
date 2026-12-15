// tabby background: tracks most-recently-used tabs per window, captures thumbnails,
// mirrors both to tabby.app, and switches tabs on the app's command.
//
// History only holds tabs the user has actually visited since the extension started (each
// window starts with just its active tab), so the switcher never offers tabs it can't rank.
// Links opened in the background join it just behind the current tab. Closing the current tab
// goes back to the previous one in history (like Arc), not to its neighbour.
"use strict";

const APP_ID = "dev.mano.tabby";
const MAX_TABS = 16;      // the largest history the app lets you choose
const WINDOW_NONE = browser.windows.WINDOW_ID_NONE ?? -1;

const mru = new Map();     // windowId -> [tabId], most recent first
const tabs = new Map();    // tabId -> { id, windowId, title, url, favIconUrl, index }
const visited = new Set(); // tabIds activated since the extension started
let focusedWindowId = WINDOW_NONE;
let focusedAt = 0;
let profile = null;        // learned from the native handler's reply

// Closing the current tab: Safari activates a neighbour, before or after reporting the removal.
const CLOSE_WINDOW_MS = 600;
const lastActivation = new Map(); // windowId -> { tabId, before: [tabId] (history before it), wasVisited, at }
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

function flush() {
    flushTimer = null;
    const windows = [];
    for (const [windowId, ids] of mru) {
        const list = [];
        for (const id of ids) {
            const t = tabs.get(id);
            if (!t) continue;
            list.push({ id: t.id, title: t.title || "", url: t.url || "", favIconUrl: t.favIconUrl || null, index: t.index });
            if (list.length === MAX_TABS) break;
        }
        windows.push({ id: windowId, tabs: list });
    }
    send({ type: "state", focusedWindowId, focusedAt, windows });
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
    visited.add(tabId);
    detach(tabId, windowId);
    listFor(windowId).unshift(tabId);
    const t = tabs.get(tabId);
    if (t) t.windowId = windowId;
}

async function refreshIndexes(windowId) {
    try {
        for (const t of await browser.tabs.query({ windowId })) remember(t);
        scheduleFlush();
    } catch (_) {}
}

async function seed() {
    mru.clear();
    tabs.clear();
    visited.clear();
    const windows = await browser.windows.getAll({ populate: true });
    for (const w of windows) {
        const list = [...(w.tabs || [])];
        list.forEach(remember);
        // Only the active tab counts as visited; the rest join as they're activated.
        const active = list.find((t) => t.active);
        mru.set(w.id, active ? [active.id] : []);
        if (active) visited.add(active.id);
        if (w.focused) { focusedWindowId = w.id; focusedAt = Date.now(); }
    }
    await send({ type: "reset" });
    flush();
    const active = windows.find((w) => w.focused) || windows[0];
    const tab = active && (active.tabs || []).find((t) => t.active);
    if (tab) scheduleCapture(active.id, tab.id, 400);
    for (const ids of mru.values()) ids.forEach(probeIcon);
}

// ---------- thumbnails ----------

let captureTimer = null;
function scheduleCapture(windowId, tabId, delay) {
    clearTimeout(captureTimer);
    captureTimer = setTimeout(() => capture(windowId, tabId), delay);
}

async function capture(windowId, tabId) {
    try {
        const [active] = await browser.tabs.query({ active: true, windowId });
        if (!active || (tabId != null && active.id !== tabId)) return;
        const data = await browser.tabs.captureVisibleTab(windowId, { format: "jpeg", quality: 92 });
        if (data) send({ type: "thumb", tabId: active.id, data });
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
    lastActivation.set(windowId, { tabId, before: [...listFor(windowId)], wasVisited: visited.has(tabId), at: Date.now() });
    touch(windowId, tabId);
    scheduleFlush();
    scheduleCapture(windowId, tabId, 250);
    if (!tabs.get(tabId)?.favIconUrl) probeIcon(tabId);
});

browser.tabs.onCreated.addListener((tab) => {
    remember(tab);
    // A tab opened in the background (Command-click, "Open Link in New Tab") joins the history
    // just behind the current tab. Other new tabs join when first activated (onActivated).
    const ids = mru.get(tab.windowId);
    if (!tab.active && ids && ids.length > 0 && !ids.includes(tab.id)) {
        visited.add(tab.id);
        ids.splice(1, 0, tab.id);
    }
    refreshIndexes(tab.windowId);
});

browser.tabs.onUpdated.addListener((tabId, change, tab) => {
    remember(tab);
    if (inTop(tabId) && ("title" in change || "url" in change || "favIconUrl" in change)) scheduleFlush();
    if (change.status === "complete") {
        probeIcon(tabId);
        if (tab.active) scheduleCapture(tab.windowId, tabId, 150);
    }
});

browser.tabs.onRemoved.addListener((tabId, { windowId, isWindowClosing }) => {
    if (!isWindowClosing) returnToPrevious(tabId, windowId);
    detach(tabId, windowId);
    tabs.delete(tabId);
    visited.delete(tabId);
    if (isWindowClosing && listFor(windowId).length === 0) mru.delete(windowId);
    send({ type: "drop", tabIds: [tabId] });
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
        if (!last.wasVisited) visited.delete(neighbour);
    } else if (ids[0] !== tabId) {
        return; // a background tab
    }
    const target = ids.find((id) => id !== tabId);
    if (target == null || target === neighbour) {
        if (neighbour != null) touch(windowId, neighbour); // nothing better to go back to
        return;
    }
    closing.set(windowId, { target, until: Date.now() + CLOSE_WINDOW_MS });
    browser.tabs.update(target, { active: true }).catch(() => closing.delete(windowId));
}

browser.tabs.onMoved.addListener((_tabId, { windowId }) => refreshIndexes(windowId));

browser.tabs.onDetached.addListener((tabId, { oldWindowId }) => {
    detach(tabId, oldWindowId);
    refreshIndexes(oldWindowId);
});

browser.tabs.onAttached.addListener((tabId, { newWindowId }) => {
    const ids = listFor(newWindowId);
    if (visited.has(tabId) && !ids.includes(tabId)) ids.push(tabId);
    refreshIndexes(newWindowId);
});

if (browser.tabs.onReplaced) {
    browser.tabs.onReplaced.addListener((added, removed) => {
        for (const ids of mru.values()) {
            const i = ids.indexOf(removed);
            if (i > -1) ids[i] = added;
        }
        if (visited.delete(removed)) visited.add(added);
        tabs.delete(removed);
        browser.tabs.get(added).then((t) => { remember(t); scheduleFlush(); }, () => {});
    });
}

browser.windows.onFocusChanged.addListener((windowId) => {
    focusedWindowId = windowId;
    if (windowId !== WINDOW_NONE) focusedAt = Date.now();
    scheduleFlush();
});

browser.windows.onRemoved.addListener((windowId) => {
    mru.delete(windowId);
    scheduleFlush();
});

// ---------- commands from Tabby.app ----------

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
    } else if (name === "newWindow") {
        // Control-<n> in tabby: a window for this profile, where the current window is.
        if (!profile) await send({ type: "hello" }); // learn this instance's profile
        if (!info.profile || info.profile !== profile) return;
        const bounds = {};
        for (const k of ["left", "top", "width", "height"]) if (Number.isFinite(Number(info[k]))) bounds[k] = Number(info[k]);
        try {
            await browser.windows.create({ focused: true, ...bounds });
        } catch (e) {
            send({ type: "log", text: `create with bounds failed: ${e}` });
            try { await browser.windows.create({}); } catch (e2) { send({ type: "log", text: `create failed: ${e2}` }); }
        }
    } else if (name === "capture") {
        if (focusedWindowId !== WINDOW_NONE) capture(focusedWindowId, null);
    } else if (name === "resync") {
        seed();
    }
}

let port = null;
function connect() {
    try {
        port = browser.runtime.connectNative(APP_ID);
        port.onMessage.addListener(onAppMessage);
        port.onDisconnect.addListener(() => {
            port = null;
            setTimeout(connect, 2000);
        });
    } catch (e) {
        port = null;
        setTimeout(connect, 5000);
    }
}

connect();
seed();
