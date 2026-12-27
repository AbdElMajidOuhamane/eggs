// examples/router/index.js
// Gateway Egg that forwards requests and fans out calls to target Eggs over HTTP.

function getHeader(headers, name) {
  if (!headers) return null;
  if (typeof headers.get === "function") return headers.get(name);
  const lower = name.toLowerCase();
  for (const k of Object.keys(headers)) {
    if (k.toLowerCase() === lower) return headers[k];
  }
  return null;
}

function buildTargetUrl(base, app, target, subpath, search) {
  const cleanBase = base.replace(/\/+$/, "");
  const cleanPath = subpath.startsWith("/") ? subpath : `/${subpath}`;
  const prefix = app ? `/apps/${encodeURIComponent(app)}` : "";
  return `${cleanBase}${prefix}/eggs/${encodeURIComponent(target)}${cleanPath}${search}`;
}

export default {
  async fetch(req, ctx) {
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/fanout") {
      const body = req.json() ?? {};
      const targets = Array.isArray(body.targets) ? body.targets : [];
      if (targets.length === 0) {
        return Response.json({ error: "targets array required" }, { status: 400 });
      }
      const base = typeof body.base === "string" && body.base
        ? body.base
        : (getHeader(req.headers, "x-eggs-base") || "http://127.0.0.1:8787");
      const app = typeof body.app === "string" && body.app ? body.app : null;
      const targetPath = typeof body.path === "string" && body.path ? body.path : "/";
      const method = typeof body.method === "string" && body.method ? body.method.toUpperCase() : "GET";

      const results = await Promise.all(
        targets.map(async (target) => {
          const url = buildTargetUrl(base, app, String(target), targetPath, "");
          const res = await fetch(url, {
            method,
            headers: { "x-routed-by": ctx.id },
          });
          const text = await res.text();
          let data = text;
          try { data = JSON.parse(text); } catch {}
          return { target, status: res.status, data };
        }),
      );
      return Response.json({ routedBy: ctx.id, results });
    }

    if (path.startsWith("/to/")) {
      const rest = path.slice("/to/".length);
      const slash = rest.indexOf("/");
      const target = slash >= 0 ? rest.slice(0, slash) : rest;
      const subpath = slash >= 0 ? rest.slice(slash) : "/";
      if (!target) return Response.json({ error: "target egg id required" }, { status: 400 });

      const base = parsed.searchParams.get("base")
        || getHeader(req.headers, "x-eggs-base")
        || "http://127.0.0.1:8787";
      const app = parsed.searchParams.get("app") || null;

      const fwdParams = new URLSearchParams(parsed.searchParams);
      fwdParams.delete("base");
      fwdParams.delete("app");
      const qs = fwdParams.toString();
      const url = buildTargetUrl(base, app, target, subpath, qs ? `?${qs}` : "");

      const fetchOpts = {
        method: req.method,
        headers: {
          "x-routed-by": ctx.id,
          "content-type": getHeader(req.headers, "content-type") || "application/json",
        },
      };
      if (req.method !== "GET" && req.method !== "HEAD" && req.body) {
        fetchOpts.body = req.body;
      }

      const res = await fetch(url, fetchOpts);
      const text = await res.text();
      return new Response(text, {
        status: res.status,
        headers: {
          "content-type": res.headers.get("content-type") || "text/plain; charset=utf-8",
          "x-routed-by": ctx.id,
        },
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
