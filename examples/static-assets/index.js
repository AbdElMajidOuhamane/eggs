// examples/static-assets/index.js
// Static asset server with _redirects and _headers rules.

function dirname(filePath) {
  const idx = filePath.lastIndexOf("/");
  if (idx <= 0) return ".";
  return filePath.slice(0, idx);
}

const baseDir = process.env.EGG_ENTRY ? dirname(process.env.EGG_ENTRY) : ".";
const publicDir = `${baseDir}/public`;

function loadRedirects() {
  const file = `${baseDir}/_redirects`;
  if (!fs.exists(file)) return [];
  const raw = fs.readFile(file);
  if (!raw) return [];
  const rules = [];
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const parts = trimmed.split(/\s+/);
    if (parts.length >= 2) {
      const status = parts.length >= 3 ? Number(parts[2]) : 302;
      rules.push({
        from: parts[0],
        to: parts[1],
        status: Number.isInteger(status) && status >= 300 && status < 400 ? status : 302,
      });
    }
  }
  return rules;
}

function loadHeaders() {
  const file = `${baseDir}/_headers`;
  if (!fs.exists(file)) return [];
  const raw = fs.readFile(file);
  if (!raw) return [];
  const rules = [];
  let current = null;
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    if (!line.startsWith(" ") && !line.startsWith("\t") && trimmed.startsWith("/")) {
      current = { prefix: trimmed, headers: [] };
      rules.push(current);
      continue;
    }
    if (current) {
      const colon = trimmed.indexOf(":");
      if (colon > 0) {
        const k = trimmed.slice(0, colon).trim().toLowerCase();
        const v = trimmed.slice(colon + 1).trim();
        current.headers.push([k, v]);
      }
    }
  }
  return rules;
}

const redirects = loadRedirects();
const headerRules = loadHeaders();

function matchRedirect(pathname) {
  for (const r of redirects) {
    if (r.from === pathname) return r;
  }
  return null;
}

function applyHeaders(pathname, resHeaders) {
  for (const rule of headerRules) {
    const prefix = rule.prefix.endsWith("/*") ? rule.prefix.slice(0, -1) : rule.prefix;
    if (rule.prefix === "/*" || pathname === rule.prefix || (rule.prefix.endsWith("/*") && pathname.startsWith(prefix))) {
      for (const [k, v] of rule.headers) {
        resHeaders.set(k, v);
      }
    }
  }
}

export default {
  async fetch(req) {
    if (req.method !== "GET" && req.method !== "HEAD") {
      return new Response("method not allowed", { status: 405 });
    }
    const parsed = new URL(req.url, "http://egg.local");
    let pathname = decodeURIComponent(parsed.pathname);

    if (pathname.includes("\0") || pathname.includes("..")) {
      return new Response("bad path", { status: 400 });
    }

    const redir = matchRedirect(pathname);
    if (redir) {
      return new Response(null, {
        status: redir.status,
        headers: { location: redir.to },
      });
    }

    if (pathname === "/") pathname = "/index.html";
    const filePath = `${publicDir}${pathname}`;
    if (!fs.exists(filePath)) {
      return new Response("not found", { status: 404 });
    }

    const fileRes = Response.file(filePath);
    const outHeaders = new Headers(fileRes.headers);
    applyHeaders(pathname, outHeaders);

    if (req.method === "HEAD") {
      return new Response(null, { status: 200, headers: outHeaders });
    }
    const bytes = await fileRes.arrayBuffer();
    return new Response(new Uint8Array(bytes), { status: 200, headers: outHeaders });
  },
};
