// tabby: Picture in Picture on tab switch, from inside the page. The moment Safari hides a page
// for another tab (a switch, a new tab, a click in the tab bar), a video playing there with sound
// goes into Picture in Picture; when the page shows again, the video tabby moved comes back.
// Nothing runs until a video plays with sound or the page is hidden.
"use strict";
(() => {
    // Turning the setting on puts the script in pages already open: once is enough.
    if (globalThis.tabbyPiP === true) return;
    globalThis.tabbyPiP = true;

    let moved = null;      // the video tabby put into Picture in Picture
    let leaving = false;   // the page is being closed or navigated away from

    addEventListener("pagehide", () => { leaving = true; }, true);
    addEventListener("pageshow", () => { leaving = false; }, true);

    // The largest unmuted video playing in this frame.
    function playing() {
        if (document.pictureInPictureElement || document.webkitFullscreenElement) return null;
        let best = null;
        for (const v of document.querySelectorAll("video")) {
            if (v.paused || v.ended || v.muted || v.volume === 0 || v.readyState < 3) continue;
            if (v.webkitPresentationMode !== "inline" || !v.webkitSupportsPresentationMode?.("picture-in-picture")) continue;
            if (!best || v.clientWidth * v.clientHeight > best.clientWidth * best.clientHeight) best = v;
        }
        return best;
    }

    // tabby's setting and whether Safari has the tab muted, asked once a video plays with sound,
    // so the switch itself never waits. tabby tells the page when the tab's sound or a "no" changes;
    // a "yes" is asked about again as the page is hidden.
    let allowed = null;
    async function ask() {
        try { allowed = !!(await browser.runtime.sendMessage({ type: "pip" }))?.pip; } catch { allowed = null; }
    }
    function heard(event) {
        const v = event.target;
        if (allowed === null && v instanceof HTMLVideoElement && !v.paused && !v.muted && v.volume > 0) ask();
    }
    document.addEventListener("playing", heard, true);
    document.addEventListener("volumechange", heard, true);
    // An event, not a runtime message listener: one of those in every frame wakes pages up.
    // A page can send this event too: at most one question a second.
    let changedAt = 0;
    document.addEventListener("tabby:pip-changed", () => {
        allowed = null;
        if (Date.now() - changedAt < 1000) return;   // asked again when the page is hidden
        changedAt = Date.now();
        if (playing()) ask();
    }, true);

    document.addEventListener("visibilitychange", () => {
        if (document.visibilityState === "visible") {
            const v = moved;
            moved = null;
            if (v && v.isConnected && v.webkitPresentationMode === "picture-in-picture") v.webkitSetPresentationMode("inline");
            if (v) { allowed = null; ask(); }   // the tab may have been muted meanwhile
            return;
        }
        const v = playing();
        if (!v || allowed === false) return;
        // After this event a closing tab gets pagehide: leave its video alone. One more question
        // (a millisecond or two): was it a switch to another tab? A minimised or hidden window
        // keeps its video.
        setTimeout(async () => {
            let switched = false;
            try { switched = !!(await browser.runtime.sendMessage({ type: "pip", hidden: true }))?.pip; } catch { /* tabby reloading */ }
            if (!switched || leaving || !document.hidden || v.paused || v.webkitPresentationMode !== "inline") return;
            v.webkitSetPresentationMode("picture-in-picture");
            moved = v;
        }, 0);
    }, true);
})();
