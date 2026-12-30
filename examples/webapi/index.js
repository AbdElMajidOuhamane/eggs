// examples/webapi/index.js
// Exercises Web Platform APIs built into Fairyfly.

function toHex(buf) {
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export default {
  async fetch(req, ctx) {
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method !== "GET" || (path !== "/" && path !== "/all")) {
      return Response.json({ error: "not found", path }, { status: 404 });
    }

    const demoUrl = new URL("https://example.com/items?a=1&b=two");
    const params = new URLSearchParams(demoUrl.search);
    const hdrs = new Headers({ "x-egg": ctx.id, "content-type": "application/json" });

    const enc = new TextEncoder();
    const dec = new TextDecoder();
    const encoded = enc.encode("eggs-webapi");
    const decoded = dec.decode(encoded);
    const b64 = btoa("hello:eggs");
    const unb64 = atob(b64);

    const uuid = crypto.randomUUID();
    const shaBuf = await crypto.subtle.digest("SHA-256", enc.encode("abc"));
    const sha256 = toHex(shaBuf);

    const key = await crypto.subtle.importKey(
      "raw",
      enc.encode("secret-key"),
      { name: "HMAC", hash: "SHA-256" },
      false,
      ["sign", "verify"],
    );
    const hmacMsg = enc.encode("payload");
    const sig = await crypto.subtle.sign("HMAC", key, hmacMsg);
    const hmacValid = await crypto.subtle.verify("HMAC", key, sig, hmacMsg);

    const blob = new Blob(["hello ", "blob"], { type: "text/plain" });
    const blobText = await blob.text();

    const target = new EventTarget();
    let eventDetail = null;
    target.addEventListener("ping", (ev) => {
      eventDetail = ev.detail ?? "ok";
    });
    const ev = typeof CustomEvent === "function"
      ? new CustomEvent("ping", { detail: "pong" })
      : new Event("ping");
    target.dispatchEvent(ev);

    return Response.json({
      egg: ctx.id,
      url: { host: demoUrl.host, pathname: demoUrl.pathname, a: params.get("a"), b: params.get("b") },
      headers: { xEgg: hdrs.get("x-egg"), contentType: hdrs.get("content-type") },
      encoding: { byteLength: encoded.length, roundTrip: decoded, b64, unb64 },
      crypto: {
        uuidOk: typeof uuid === "string" && uuid.length === 36,
        sha256,
        hmacValid,
        hmacHexPrefix: toHex(sig).slice(0, 12),
      },
      blob: { size: blob.size, type: blob.type, text: blobText },
      eventTarget: { fired: eventDetail !== null, detail: eventDetail },
    });
  },
};
