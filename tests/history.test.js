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
        async sendNativeMessage(_, message) { sent.push(message); if (message.type === "state") state = message; },
    };
    const ctx = vm.createContext({ browser: { tabs, windows, runtime }, setTimeout: (fn, ms) => { timeouts.push({ fn, ms }); return timeouts.length; },
                                  clearTimeout() {}, Date });
    vm.runInContext(source, ctx);
    await settle();
    return {
        events, tabs, updates, sent, timeouts, run: code => vm.runInContext(code, ctx),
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
    assert.deepEqual(delays, [2000, 4000, 8000, 16000, 32000, 60000, 60000]);
});

test("picture in picture follows the playing tab, like Arc", async () => {
    const { tabs, activate, events } = await setup();
    const scripts = [];
    let playing = new Set([1]);
    tabs.get = async id => ({ id, audible: playing.has(id) });
    tabs.executeScript = async (id, { code }) => {
        const kind = code.includes('"picture-in-picture")') && code.includes("best") ? "enter" : "leave";
        scripts.push(`${kind} ${id}`);
        return [kind === "enter"];
    };
    activate(2);                           // leave the playing tab 1
    await settle(); await settle();
    assert.deepEqual(scripts, ["enter 1"]);
    activate(3);                           // between other tabs: nothing
    await settle(); await settle();
    assert.deepEqual(scripts, ["enter 1"]);
    activate(1);                           // back: the video returns to the page
    await settle(); await settle();
    assert.deepEqual(scripts, ["enter 1", "leave 1"]);

    playing = new Set();                   // a silent tab is left alone
    activate(2);
    await settle(); await settle();
    assert.deepEqual(scripts, ["enter 1", "leave 1"]);

    playing = new Set([2]);                // turned off from tabby's settings
    events["port.onMessage"]({ name: "settings", userInfo: { autoPiP: false } });
    await settle();
    activate(1);
    await settle(); await settle();
    assert.deepEqual(scripts, ["enter 1", "leave 1"]);
});

test("closing a window drops its tabs' thumbnails in one message", async () => {
    const { create, events, sent, timeouts } = await setup();
    create(tab(3)); create(tab(4));
    for (const id of [1, 2, 3, 4]) events["tabs.onRemoved"](id, { windowId: 1, isWindowClosing: true });
    for (const t of timeouts.splice(0)) t.fn();
    assert.deepEqual(sent.filter(m => m.type === "drop").map(m => Array.from(m.tabIds)), [[1, 2, 3, 4]]);
});
