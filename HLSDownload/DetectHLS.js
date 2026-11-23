(() => {
    "use strict";
    const bridge = window.webkit?.messageHandlers?.hlsCandidate;
    if (!bridge) return;
    const reported = new Map();
    const hlsMime = /(?:mpegurl|vnd\.apple\.mpegurl)/i;

    function emit(raw, verified = false) {
        if (!raw || reported.size >= 100) return;
        try {
            const url = new URL(raw, document.baseURI);
            if (!/^https?:$/.test(url.protocol) || url.username || url.password) return;
            if (!verified && !/\.m3u8?$/i.test(url.pathname)) return;
            url.hash = "";
            if (reported.has(url.href) && (!verified || reported.get(url.href))) return;
            reported.set(url.href, verified);
            bridge.postMessage({ url: url.href, manifest: verified });
        } catch (_) { /* Invalid URL or a bridge removed during navigation. */ }
    }

    const originalFetch = window.fetch;
    if (typeof originalFetch === "function") {
        window.fetch = function (...args) {
            const result = originalFetch.apply(this, args);
            result.then(response => {
                const manifest = hlsMime.test(response.headers.get("content-type") || "");
                const url = response.url || (args[0] instanceof Request ? args[0].url : args[0]);
                if (response.ok || response.type === "opaque") emit(url, manifest);
            }).catch(() => {});
            return result;
        };
    }

    const originalOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (...args) {
        const result = originalOpen.apply(this, args);
        const requestURL = args[1];
        this.addEventListener("load", () => {
            if (this.status < 200 || this.status >= 300) return;
            const mime = this.getResponseHeader("content-type") || "";
            let manifest = hlsMime.test(mime);
            if (!manifest && (this.responseType === "" || this.responseType === "text")) {
                manifest = /^(?:\uFEFF)?#EXTM3U(?:\r?\n|$)/.test(this.responseText.slice(0, 30));
            }
            emit(this.responseURL || requestURL, manifest);
        }, { once: true });
        return result;
    };

    if ("PerformanceObserver" in window) {
        try {
            const observer = new PerformanceObserver(list => {
                for (const entry of list.getEntries()) emit(entry.name);
            });
            observer.observe({ type: "resource", buffered: true });
        } catch (_) {}
    }

    function check(node) {
        if (!(node instanceof Element)) return;
        if (node.matches("video, video source")) {
            emit(node.currentSrc || node.getAttribute("src"), hlsMime.test(node.getAttribute("type") || ""));
        }
        for (const source of node.querySelectorAll("video, video source")) {
            emit(source.currentSrc || source.getAttribute("src"), hlsMime.test(source.getAttribute("type") || ""));
        }
    }
    document.addEventListener("DOMContentLoaded", () => check(document.documentElement), { once: true });
    for (const event of ["loadstart", "loadedmetadata", "playing"]) {
        document.addEventListener(event, observed => check(observed.target), true);
    }
    new MutationObserver(mutations => {
        for (const mutation of mutations) {
            if (mutation.type === "attributes") {
                if (mutation.target.matches("video, video source")) check(mutation.target);
            } else {
                for (const node of mutation.addedNodes) check(node);
            }
        }
    }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ["src", "type"] });
})();
