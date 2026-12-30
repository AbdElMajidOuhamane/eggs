// examples/body/index.js
// Demonstrates request/response body handling: text, JSON, SHA-256 hash, ReadableStream, and Blob.

function toHex(buf) {
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export default {
  async fetch(req) {
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/echo/text") {
      const text = req.text();
      const byteLen = new TextEncoder().encode(text).length;
      return new Response(text, {
        status: 200,
        headers: {
          "content-type": "text/plain; charset=utf-8",
          "x-byte-length": String(byteLen),
        },
      });
    }

    if (req.method === "POST" && path === "/echo/json") {
      let data;
      try {
        data = req.json();
      } catch {
        return Response.json({ error: "invalid JSON body" }, { status: 400 });
      }
      const keyCount = data && typeof data === "object" && !Array.isArray(data)
        ? Object.keys(data).length
        : 0;
      return Response.json({ keyCount, echo: data });
    }

    if (req.method === "POST" && path === "/echo/hash") {
      const bytes = new TextEncoder().encode(req.text());
      const digest = await crypto.subtle.digest("SHA-256", bytes);
      return Response.json({ bytes: bytes.length, sha256: toHex(digest) });
    }

    if (req.method === "GET" && path === "/stream") {
      const chunks = Math.max(1, Math.min(20, Math.floor(Number(parsed.searchParams.get("chunks")) || 4)));
      let i = 0;
      const stream = new ReadableStream({
        pull(controller) {
          if (i >= chunks) {
            controller.close();
            return;
          }
          i += 1;
          controller.enqueue(`chunk-${i}\n`);
        },
      });
      return new Response(stream, {
        status: 200,
        headers: { "content-type": "text/plain; charset=utf-8" },
      });
    }

    if (req.method === "GET" && path === "/blob") {
      const full = new Blob(["eggs-body-demo"], { type: "text/plain" });
      const slice = full.slice(5, 9, "text/plain");
      return Response.json({
        size: full.size,
        type: full.type,
        sliceText: await slice.text(),
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
