"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const vm = require("node:vm");
const source = require("node:fs").readFileSync(__dirname + "/../TabbyExtension/Resources/background.js", "utf8");
const tab = (id, active = false, windowId = 1) => ({ id, windowId, active, index: id - 1 });
const settle = () => new Promise(resolve => setImmediate(resolve));

async function setup() {
    const events = {};
    function api(name) {
        return new Proxy({}, { get(obj, key) {
            if (key.startsWith("on")) return { addListener(fn) { events[name + "." + key] = fn; } };
            return obj[key];
        } });
    }
    const tabs = api("tabs"), windows = api("windows");
    const initial = [tab(1, true), tab(2)];
    const updates = [], sent = [], timeouts = [];
    let state;
    windows.getAll = async () => [{ id: 1, tabs: initial, focused: true }];
    tabs.query = async () => [];
    tabs.update = async id => updates.push(id);
    const runtime = {
        connectNative: () => api("port"),
        onMessage: { addListener(fn) { events["runtime.onMessage"] = fn; } },
        async sendNativeMessage(_, message) { sent.push(message); if (message.type === "state") state = message; },
    };
    const ctx = vm.createContext({ URL, browser: { tabs, windows, runtime }, setTimeout: (fn, ms) => { timeouts.push({ fn, ms }); return timeouts.length; },
                                  clearTimeout() {}, Date });
    vm.runInContext(source, ctx);
    await settle();
    return {
        events, tabs, windows, updates, sent, timeouts, run: code => vm.runInContext(code, ctx),
        create: events["tabs.onCreated"],
        activate: (tabId, windowId = 1) => events["tabs.onActivated"]({ tabId, windowId }),
        ids(windowId = 1) {
            vm.runInContext("flush()", ctx);
            return Array.from(state.windows.find(w => w.id === windowId)?.tabs || [], t => t.id);
        },
    };
}

test("startup, blank foreground creation, navigation and duplicate events", async () => {
    const { ids, create, activate, events } = await setup();
    events["tabs.onUpdated"](2, { title: "Existing" }, tab(2));
    assert.deepEqual(ids(), [1]);
    create(tab(3, true));
    assert.deepEqual(ids(), [3, 1]);
    activate(3);
    create(tab(3, true));
    events["tabs.onUpdated"](3, { url: "https://example.org" }, tab(3, true));
    assert.deepEqual(ids(), [3, 1]);
});

test("activation without metadata, late creation and background children", async () => {
    const { ids, create, activate } = await setup();
    activate(3);
    assert.deepEqual(ids(), [3, 1]);
    create(tab(3));
    create({ ...tab(4), openerTabId: 3 });
    create(tab(5));
    assert.deepEqual(ids(), [3, 5, 4, 1]);
    activate(4);
    assert.deepEqual(ids(), [4, 3, 5, 1]);
});

test("new windows, moved tabs and replacements", async () => {
    const { ids, events, tabs } = await setup();
    events["windows.onCreated"]({ id: 7, tabs: [tab(4, true, 7), tab(5, false, 7)] });
    assert.deepEqual(ids(7), [4, 5]);
    events["tabs.onDetached"](2, { oldWindowId: 1 });
    tabs.query = async () => [tab(2, true, 7)];
    events["tabs.onAttached"](2, { newWindowId: 7 });
    await settle();
    assert.deepEqual(ids(7), [2, 4, 5]);
    assert.deepEqual(ids(), [1]);
    tabs.query = async () => [];
    events["tabs.onReplaced"](6, 4);
    assert.deepEqual(ids(7), [2, 6, 5]);
});

test("update-only creation, background batch, history limit and closing", async () => {
    const { ids, create, events, updates } = await setup();
    events["tabs.onUpdated"](3, {}, tab(3, true));
    assert.deepEqual(ids(), [3, 1]);
    for (let id = 4; id <= 21; id++) create(tab(id));
    assert.equal(ids().length, 16);
    events["tabs.onRemoved"](21, { windowId: 1 });
    assert.deepEqual(updates, []);
    events["tabs.onRemoved"](3, { windowId: 1 });
    assert.deepEqual(updates, [20]);
});

test("Safari selecting a neighbour before reporting the close preserves history", async () => {
    const { ids, activate, create, events, updates } = await setup();
    create(tab(3, true));
    activate(2);
    events["tabs.onRemoved"](3, { windowId: 1 });
    assert.deepEqual(updates, [1]);
    assert.deepEqual(ids(), [1]);
});

test("late active flag and a newer activation during a pending query", async () => {
    const { ids, create, activate, tabs } = await setup();
    tabs.query = async () => [tab(1), tab(3, true)];
    create(tab(3));
    await settle();
    assert.deepEqual(ids(), [3, 1]);
    tabs.query = async () => [tab(4, true)];
    create(tab(4));
    activate(1);
    await settle();
    assert.deepEqual(ids(), [1, 3, 4]);
});

test("the app's activate command switches by tab id, and ignores tabs it doesn't know", async () => {
    const { ids, events, updates } = await setup();
    events["tabs.onUpdated"](2, { title: "Second" }, tab(2));
    await events["port.onMessage"]({ name: "activate", userInfo: { tabId: 2 } });
    assert.deepEqual(updates, [2]);
    assert.deepEqual(ids(), [2, 1]);
    await events["port.onMessage"]({ name: "activate", userInfo: { tabId: 99 } });
    assert.deepEqual(updates, [2]);
});

test("private tabs never get a screenshot", async () => {
    const { tabs, sent, run } = await setup();
    let captures = 0;
    tabs.captureVisibleTab = async () => { captures++; return "data:image/jpeg;base64,AA=="; };
    tabs.query = async () => [{ ...tab(1, true), incognito: true }];
    await run("capture(1, null)");
    assert.equal(captures, 0);
    tabs.query = async () => [tab(1, true)];
    await run("capture(1, null)");
    await settle();
    assert.equal(captures, 1);
    assert.equal(sent.filter(m => m.type === "thumb").length, 1);
});

test("reconnecting to tabby backs off while it isn't running", async () => {
    const { events, timeouts } = await setup();
    const delays = [];
    for (let i = 0; i < 7; i++) {
        const before = timeouts.length;
        events["port.onDisconnect"]();
        const retry = timeouts.slice(before).find(t => t.ms >= 2000);
        delays.push(retry.ms);
        retry.fn();
    }
    assert.deepEqual(delays, [2000, 4000, 5000, 5000, 5000, 5000, 5000]);
});

test("the background answers pip.js with the setting and the tab's mute state", async () => {
    const { events, tabs } = await setup();
    const told = [];
    tabs.executeScript = async (id, { code }) => told.push([id, code]);
    const ask = tab => events["runtime.onMessage"]({ type: "pip" }, { tab });
    assert.equal((await ask({ id: 1, mutedInfo: { muted: false } })).pip, true);
    assert.equal((await ask({ id: 1, mutedInfo: { muted: true } })).pip, false);
    const hidden = tab => events["runtime.onMessage"]({ type: "pip", hidden: true }, { tab });
    assert.equal((await hidden({ id: 1, active: false, mutedInfo: { muted: false } })).pip, true);
    assert.equal((await hidden({ id: 1, active: true, mutedInfo: { muted: false } })).pip, false);   // window minimised or hidden
    assert.equal(events["runtime.onMessage"]({ type: "other" }, {}), undefined);
    tabs.query = async () => [tab(1, true), tab(2)];
    events["port.onMessage"]({ name: "hello", userInfo: { autoPiP: false, thumbnails: true, key: "k", names: "n" } });
    await settle(); await settle();
    assert.equal((await ask({ id: 1, mutedInfo: { muted: false } })).pip, false);
    assert.deepEqual(told.map(t => t[0]), [1, 2]);   // open pages hear the setting changed
});

// pip.js in a fake page: one video, visibility flipped by hand.
function page({ allow = true, switched = true } = {}) {
    const listeners = {}, timers = [], asked = [];
    const on = (target) => (type, fn) => { listeners[target + type] = fn; };
    class HTMLVideoElement {}
    const video = Object.assign(new HTMLVideoElement(), {
        paused: false, ended: false, muted: false, volume: 1, readyState: 4, clientWidth: 640, clientHeight: 360,
        isConnected: true, webkitPresentationMode: "inline", webkitSupportsPresentationMode: () => true,
        webkitSetPresentationMode(mode) { this.webkitPresentationMode = mode; } });
    const document = { hidden: false, visibilityState: "visible", pictureInPictureElement: null,
                       querySelectorAll: () => [video], addEventListener: on("document.") };
    const browser = { runtime: { sendMessage: async (m) => { asked.push(1); return { pip: allow && (!m.hidden || switched) }; },
                                 onMessage: { addListener() { throw new Error("no listener in pages"); } } } };
    vm.runInContext(pipSource, vm.createContext({ document, browser, HTMLVideoElement, addEventListener: on("window."),
                                                  setTimeout: fn => timers.push(fn) }));
    const settle = () => new Promise(resolve => setImmediate(resolve));
    return {
        video, asked,
        async play() { listeners["document.playing"]({ target: video }); await settle(); },
        async show(visible) {
            document.hidden = !visible;
            document.visibilityState = visible ? "visible" : "hidden";
            listeners["document.visibilitychange"]();
            for (const fn of timers.splice(0)) fn();
            await settle();
        },
        async changed() { listeners["document.tabby:pip-changed"](); await settle(); },
        pagehide: () => listeners["window.pagehide"](),
    };
}
const pipSource = require("node:fs").readFileSync(__dirname + "/../TabbyExtension/Resources/pip.js", "utf8");

test("pip.js: a playing video follows the user out of the tab and back", async () => {
    const p = page();
    await p.play();
    assert.equal(p.asked.length, 1);
    await p.show(false);
    assert.equal(p.video.webkitPresentationMode, "picture-in-picture");
    assert.equal(p.asked.length, 2);   // was it a switch to another tab?
    await p.show(true);
    assert.equal(p.video.webkitPresentationMode, "inline");
});

test("pip.js: muted, paused, closing or turned off: the video stays put", async () => {
    for (const setup of [v => { v.muted = true; }, v => { v.paused = true; }]) {
        const p = page();
        setup(p.video);
        await p.play();
        await p.show(false);
        assert.equal(p.video.webkitPresentationMode, "inline");
    }
    const closing = page();
    await closing.play();
    closing.pagehide();
    await closing.show(false);
    assert.equal(closing.video.webkitPresentationMode, "inline");
    const minimised = page({ switched: false });
    await minimised.play();
    await minimised.show(false);
    assert.equal(minimised.video.webkitPresentationMode, "inline");
    const off = page({ allow: false });
    await off.play();
    await off.show(false);
    assert.equal(off.video.webkitPresentationMode, "inline");
});

test("pip.js: muted autoplay asks nothing; a change from tabby asks again", async () => {
    const p = page();
    p.video.muted = true;
    await p.play();
    assert.equal(p.asked.length, 0);
    p.video.muted = false;
    await p.changed();
    assert.equal(p.asked.length, 1);
    await p.show(false);
    assert.equal(p.video.webkitPresentationMode, "picture-in-picture");
});

test("pip.js: with no answer yet, it asks as the page hides", async () => {
    const p = page();
    await p.show(false);
    assert.equal(p.asked.length, 1);
    assert.equal(p.video.webkitPresentationMode, "picture-in-picture");
});

test("pip.js: a Picture in Picture the user started is left alone on return", async () => {
    const p = page();
    await p.play();
    p.video.webkitPresentationMode = "picture-in-picture";   // the user's own
    await p.show(false);
    await p.show(true);
    assert.equal(p.video.webkitPresentationMode, "picture-in-picture");
});

test("closing a window drops its tabs' thumbnails in one message", async () => {
    const { create, events, sent, timeouts } = await setup();
    create(tab(3)); create(tab(4));
    for (const id of [1, 2, 3, 4]) events["tabs.onRemoved"](id, { windowId: 1, isWindowClosing: true });
    for (const t of timeouts.splice(0)) t.fn();
    assert.deepEqual(sent.filter(m => m.type === "drop").map(m => Array.from(m.tabIds)), [[1, 2, 3, 4]]);
});

test("window retries stay in the target profile and never duplicate a pending or completed request", async () => {
    const { events, windows, run } = await setup();
    run('profile = "work"');
    const calls = [];
    let finish;
    windows.create = options => new Promise(resolve => { calls.push(options); finish = resolve; });
    const send = (name, profile = "work") => events["port.onMessage"]({
        name, userInfo: { profile, requestID: "a", left: 42 }
    });
    await send("newWindow", "home");
    assert.equal(calls.length, 0);
    const pending = send("newWindow");
    await send("retryNewWindow");
    assert.equal(calls.length, 1);
    assert.equal(calls[0].left, 42);
    finish();
    await pending;
    await send("retryNewWindow");
    assert.equal(calls.length, 1);
});

test("a retry can arrive first or recover after both window creation attempts failed", async () => {
    const { events, windows, run } = await setup();
    run('profile = "work"');
    let attempts = 0;
    windows.create = async () => { if (++attempts <= 2) throw new Error("busy"); };
    const retry = () => events["port.onMessage"]({ name: "retryNewWindow", userInfo: { profile: "work", requestID: "b" } });
    await retry();
    await retry();
    await retry();
    assert.equal(attempts, 3);
});

test("a failed return to the previous tab follows the tab Safari made current", async () => {
    const { ids, create, activate, events, tabs } = await setup();
    create(tab(3));
    activate(2);
    activate(3);
    tabs.update = async () => { throw new Error("closing"); };
    tabs.query = async () => [tab(1, true)];
    events["tabs.onRemoved"](3, { windowId: 1 });
    activate(1);                       // Safari's neighbour, ignored while going back to 2
    events["tabs.onRemoved"](2, { windowId: 1 });
    await settle();
    await settle();
    assert.deepEqual(ids(), [1]);
});

test("private windows are marked, phantom windows left out, and an unchanged state isn't sent twice", async () => {
    const { events, sent, run, tabs } = await setup();
    tabs.query = async () => [];
    events["windows.onCreated"]({ id: 8, tabs: [{ ...tab(9, true, 8), incognito: true }] });
    events["tabs.onCreated"](tab(10, false, -1));
    run("flush()");
    const last = sent.filter(m => m.type === "state").at(-1);
    assert.deepEqual(Array.from(last.windows, w => [w.id, !!w.private]), [[1, false], [8, true]]);
    assert.equal("favIconUrl" in last.windows[0].tabs[0], false);
    run("globalThis.states = 0; browser.runtime.sendNativeMessage = async (_, m) => { if (m.type === 'state') states++; return { profile: 'default' }; }");
    run("flush()");
    await settle();
    run("flush()");
    await settle();
    assert.equal(run("states"), 1);
});

test("no screenshot of a page asking for a password, or with thumbnails off; tabby's keys go to the handler", async () => {
    const { tabs, sent, run, events } = await setup();
    let password = true;
    tabs.query = async () => [tab(1, true)];
    tabs.executeScript = async () => [false, password];
    tabs.captureVisibleTab = async () => "data:image/jpeg;base64,AA==";
    const thumbs = () => sent.filter(m => m.type === "thumb").length;
    await run("capture(1, 1)");
    assert.equal(thumbs(), 0);
    password = false;
    await run("capture(1, 1)");
    assert.equal(thumbs(), 1);
    await events["port.onMessage"]({ name: "hello", userInfo: { autoPiP: true, thumbnails: false, key: "k", names: "n" } });
    assert.deepEqual({ ...sent.find(m => m.type === "key") }, { type: "key", key: "k", names: "n", autoPiP: true, thumbnails: false, hideText: true });
    await run("capture(1, 1)");
    assert.equal(thumbs(), 1);
});

test("a page's icon is fetched only from the web, or from where the page itself is", async () => {
    const { run } = await setup();
    const allowed = (icon, page) => run(`iconAllowed(${JSON.stringify(icon)}, new URL(${JSON.stringify(page)}))`);
    assert.equal(await allowed("https://cdn.example.com/icon.png", "https://example.com/"), true);
    assert.equal(await allowed("data:image/png;base64,AA==", "https://example.com/"), true);
    for (const icon of ["http://example.com/icon.png", "https://localhost:8080/x", "https://127.0.0.1/x", "https://192.168.1.1/x",
                        "https://10.0.0.5/x", "https://[::1]/x", "https://printer.local/x", "https://router/x",
                        "file:///etc/hosts", "ftp://example.com/x", "not a url"]) {
        assert.equal(await allowed(icon, "https://example.com/"), false, icon);
    }
    // A page on this Mac or the local network may use its own icon.
    assert.equal(await allowed("http://localhost:3000/favicon.ico", "http://localhost:3000/app"), true);
    assert.equal(await allowed("http://192.168.1.1/x", "http://localhost:3000/app"), false);
});

test("a site set to have no thumbnails gets none, and loses the ones it had", async () => {
    const { tabs, sent, run, events } = await setup();
    tabs.query = async () => [{ ...tab(1, true), url: "https://mail.example.com/inbox" }];
    tabs.executeScript = async () => [false];
    tabs.captureVisibleTab = async () => "data:image/jpeg;base64,AA==";
    const count = (type) => sent.filter(m => m.type === type).length;
    await run("capture(1, 1)");
    assert.equal(count("thumb"), 1);
    await events["port.onMessage"]({ name: "hello", userInfo: { key: "k", names: "n", hideText: false, noThumbnails: ["Example.com"] } });
    assert.equal(sent.find(m => m.type === "key").hideText, false);
    await run("capture(1, 1)");
    assert.equal(count("thumb"), 1);
    assert.equal(await run(`withoutThumbnail("https://notexample.com/")`), false);
});

test("a picture that hasn't changed isn't sent again, and a tab still loading waits for its page", async () => {
    const { tabs, sent, run, events, activate, timeouts } = await setup();
    // The handler says when a thumbnail is on disk.
    const native = sent.push.bind(sent);
    sent.push = (message) => { native(message); return sent.length; };
    await run(`send = async (message) => { browser.runtime.sendNativeMessage("", message); return message.type === "thumb" ? { stored: true } : {}; }`);
    let picture = "data:image/jpeg;base64,AAAA";
    tabs.query = async () => [tab(1, true)];
    tabs.executeScript = async () => [false];
    tabs.captureVisibleTab = async () => picture;
    const thumbs = () => sent.filter(m => m.type === "thumb").length;
    await run("capture(1, 1)");
    await run("capture(1, 1)");
    assert.equal(thumbs(), 1);
    picture = "data:image/jpeg;base64,AAAB";
    await run("capture(1, 1)");
    assert.equal(thumbs(), 2);
    // tabby deleted its thumbnails (a setting changed): the same picture is wanted again.
    await events["port.onMessage"]({ name: "hello", userInfo: { key: "k", names: "n" } });
    await run("capture(1, 1)");
    assert.equal(thumbs(), 3);
    // So is a closed tab's id, if Safari gives it to another tab.
    await run("drop(1)");
    await run("capture(1, 1)");
    assert.equal(thumbs(), 4);

    const delay = () => timeouts.filter(t => t.ms === 250 || t.ms === 3000).at(-1).ms;
    events["tabs.onUpdated"](2, { status: "loading" }, { ...tab(2), status: "loading" });
    activate(2);
    assert.equal(delay(), 3000);
    events["tabs.onUpdated"](2, { status: "complete" }, { ...tab(2), status: "complete" });
    activate(1);
    activate(2);
    assert.equal(delay(), 250);
});
