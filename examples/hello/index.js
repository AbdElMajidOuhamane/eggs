// examples/hello/index.js
// Minimal stateless fetch handler Egg.

export default {
  async fetch(req, ctx) {
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "GET" && path === "/") {
      return new Response("Hello from Eggs!", {
        status: 200,
        headers: { "content-type": "text/plain; charset=utf-8" },
      });
    }

    if (req.method === "GET" && path === "/hello") {
      const name = parsed.searchParams.get("name") || "world";
      return Response.json({ message: `Hello, ${name}!`, egg: ctx.id });
    }

    if (req.method === "GET" && path === "/health") {
      return Response.json({ ok: true });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
