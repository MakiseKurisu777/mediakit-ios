import { createReadStream } from "node:fs";
import { stat } from "node:fs/promises";
import { createServer } from "node:http";
import { networkInterfaces } from "node:os";
import { extname } from "node:path";

const port = Number(process.argv[2] || 8391);
const host = process.argv[3] || "0.0.0.0";
const types = {
    ".html": "text/html; charset=utf-8",
    ".m3u8": "application/vnd.apple.mpegurl",
    ".ts": "video/mp2t",
    ".mp4": "video/mp4",
    ".m4s": "video/iso.segment",
};

createServer(async (req, res) => {
    if (!["GET", "HEAD"].includes(req.method)) {
        res.writeHead(405, { Allow: "GET, HEAD" });
        return res.end();
    }
    let route = (req.url || "").split("?")[0];
    if (route === "/") route = "/index.html";
    if (route === "/playlist") {
        const source = createReadStream(new URL("ts/index.m3u8", import.meta.url), "utf8");
        let text = "";
        try {
            for await (const chunk of source) text += chunk;
            res.writeHead(200, { "Content-Type": types[".m3u8"] });
            return res.end(req.method === "HEAD" ? undefined : text.replace(/^clip\d+\.ts$/gm, (name) => "/ts/" + name));
        } catch {
            res.writeHead(404);
            return res.end();
        }
    }
    if (!/^\/(?:index\.html|(?:ts|split|range)\/[\w-]+\.(?:m3u8|mp4|ts|m4s))$/.test(route)) {
        res.writeHead(404);
        return res.end();
    }
    const file = new URL("." + route, import.meta.url);
    const info = await stat(file).catch(() => null);
    if (!info?.isFile()) {
        res.writeHead(404);
        return res.end();
    }
    const headers = {
        "Content-Type": types[extname(route)],
        "Accept-Ranges": "bytes",
        "Cache-Control": "no-store",
    };
    const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || "");
    let start = 0;
    let end = info.size - 1;
    if (range) {
        start = Number(range[1]);
        end = range[2] ? Math.min(Number(range[2]), end) : end;
    }
    if ((req.headers.range && !range) || start > end) {
        res.writeHead(416, { "Content-Range": `bytes */${info.size}` });
        return res.end();
    }
    headers["Content-Length"] = end - start + 1;
    if (range) headers["Content-Range"] = `bytes ${start}-${end}/${info.size}`;
    res.writeHead(range ? 206 : 200, headers);
    if (req.method === "HEAD") return res.end();
    const stream = createReadStream(file, { start, end });
    stream.on("error", () => res.destroy());
    res.on("close", () => stream.destroy());
    stream.pipe(res);
}).listen(port, host, () => {
    if (host !== "0.0.0.0") return console.log(`http://${host}:${port}/`);
    for (const entry of Object.values(networkInterfaces()).flat()) {
        if (entry?.family === "IPv4" && !entry.internal) console.log(`http://${entry.address}:${port}/`);
    }
});
