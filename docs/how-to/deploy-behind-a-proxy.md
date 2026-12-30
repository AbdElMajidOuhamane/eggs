---
title: Deploy Behind a Reverse Proxy
description: Terminate TLS and forward HTTP and WebSocket traffic to eggs with Caddy or Nginx.
type: how-to
audience: competent users
---

# Deploy Behind a Reverse Proxy

`eggs` binds to `127.0.0.1:8787` by default and speaks plain HTTP/1.1 plus raw WebSocket upgrade tunnels. In production, place **Caddy** or **Nginx** in front for TLS termination.

**Prerequisites:** a reachable `eggs` daemon and a domain pointing at the proxy host.

## Caddy

```caddyfile
eggs.example.com {
    reverse_proxy 127.0.0.1:8787
}
```

Caddy forwards `Upgrade`/`Connection` headers for WebSocket upgrades automatically.

**Success check:** `curl -s https://eggs.example.com/_eggs/health` returns `{"ok":true}`.

## Nginx

```nginx
server {
    listen 443 ssl http2;
    server_name eggs.example.com;

    location / {
        proxy_pass http://127.0.0.1:8787;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }
}
```

The `Upgrade` and `Connection` headers are required for WebSocket routes.

## Protect Control Routes

If `--admin-token` is set, `/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, hibernate, alarm, and migrate control routes require `Authorization: Bearer <secret>`. `/_eggs/health` remains public. Without `--admin-token`, **all** of those protected routes — including read-only stats, metrics, and list — require a loopback bind host and reject requests with any non-empty `Origin` header or `Sec-Fetch-Site: cross-site` (`403`). Because browsers send `Origin` on cross-origin fetches, always set `--admin-token` when exposing control routes through a non-loopback proxy. Egg routes (`/eggs/...`, `/apps/...`) are not protected by `--admin-token`, so restrict them at the proxy if they should not be public; `/__eggs/*` internal paths are rejected on Egg routes. See [API & CLI Reference](../reference/api-and-cli.md#authentication) for the exact auth scope.

When proxying SSE (`Accept: text/event-stream`), disable proxy response buffering so events stream immediately. For Nginx, add `proxy_buffering off;` and a longer `proxy_read_timeout`; for Caddy, `reverse_proxy` streams without buffering by default unless `flush_interval` is configured. WebSocket and SSE connections can also be parked/hibernated with `--ws-hibernate-ms`; the proxy should allow long-lived keep-alive connections.

```nginx
location / {
    proxy_pass http://127.0.0.1:8787;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_buffering off;
    proxy_read_timeout 3600s;
}
```

`eggs` only treats `Upgrade: websocket` as a WebSocket when that header is present, and non-WebSocket forwards replace `Connection` for upstream hops, so a constant `Connection "upgrade"` is safe here.

## Related

- [Configure Permissions and Sandboxing](configure-permissions.md) — Linux sandbox and Docker seccomp profile.
- [Deploy New Code](deploy-new-code.md) — rolling deploys with `eggs deploy`.
- [Sync State with S3](sync-state-with-s3.md) — multi-node state and leases.
