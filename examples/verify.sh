#!/bin/sh
# End-to-end verification suite for all 25 examples in examples/.
set -eu

cd "$(dirname "$0")/.."
EGGS=./zig-out/bin/eggs
[ -x "$EGGS" ] || { echo "eggs binary not found at $EGGS — run zig build -Doptimize=ReleaseFast"; exit 1; }
command -v ff >/dev/null 2>&1 || { echo "ff binary not found in PATH"; exit 1; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/eggs-examples-verify.XXXXXX")
PID_A=""
PID_B=""
PID_S3=""
PASS=0
FAIL=0

cleanup() {
  for p in "$PID_A" "$PID_B" "$PID_S3"; do
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      kill -TERM "$p" 2>/dev/null || true
    fi
  done
  wait 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

wait_ready() {
  url=$1
  i=0
  while [ "$i" -lt 60 ]; do
    if curl -fsS "$url" >/dev/null 2>&1; then
      return 0
    fi
    i=$((i + 1))
    sleep 0.1
  done
  echo "timed out waiting for $url" >&2
  for f in "$TMP/eggs-a.log" "$TMP/eggs-b.log" "$TMP/s3.log"; do
    if [ -f "$f" ]; then echo "--- $f ---" >&2; cat "$f" >&2; fi
  done
  return 1
}

assert_contains() {
  label=$1
  haystack=$2
  needle=$3
  case "$haystack" in
    *"$needle"*)
      return 0
      ;;
    *)
      echo "FAIL [$label]: expected substring '$needle' in: $haystack" >&2
      return 1
      ;;
  esac
}

run_check() {
  name=$1
  shift
  if "$@"; then
    echo "OK   $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL $name"
    FAIL=$((FAIL + 1))
  fi
}

# Start minimal in-memory mock S3 + webhook receiver server for r2 and webhooks examples.
cat > "$TMP/mock_s3.js" <<'EOF'
const objects = new Map();
let webhookAttempts = 0;

function getHeader(headers, name) {
  if (!headers) return "";
  if (typeof headers.get === "function") return headers.get(name) || "";
  const lower = name.toLowerCase();
  for (const k of Object.keys(headers)) {
    if (k.toLowerCase() === lower) return headers[k] || "";
  }
  return "";
}

http.serve({ hostname: "127.0.0.1", port: 18789 }, (url, method, body, headers) => {
  const parsed = new URL(url, "http://127.0.0.1:18789");
  const path = parsed.pathname;
  if (method === "POST" && path === "/webhook") {
    webhookAttempts += 1;
    if (webhookAttempts === 1) {
      return new Response("transient failure", { status: 500 });
    }
    return Response.json({
      received: true,
      attempt: webhookAttempts,
      signature: getHeader(headers, "x-webhook-signature"),
      event: getHeader(headers, "x-webhook-event"),
    });
  }
  if (method === "GET" && parsed.searchParams.get("list-type") === "2") {
    const keys = [...objects.keys()].map((k) => `<Contents><Key>${k}</Key></Contents>`).join("");
    return new Response(`<?xml version="1.0"?><ListBucketResult>${keys}</ListBucketResult>`, {
      status: 200,
      headers: { "content-type": "application/xml" },
    });
  }
  if (method === "PUT") {
    objects.set(path, body ?? "");
    return new Response("", { status: 200 });
  }
  if (method === "GET") {
    if (!objects.has(path)) return new Response("NoSuchKey", { status: 404 });
    return new Response(objects.get(path), { status: 200, headers: { "content-type": "text/plain" } });
  }
  if (method === "HEAD") {
    if (!objects.has(path)) return new Response(null, { status: 404 });
    const val = objects.get(path);
    return new Response(null, { status: 200, headers: { "content-length": String(val.length) } });
  }
  if (method === "DELETE") {
    objects.delete(path);
    return new Response(null, { status: 204 });
  }
  return new Response("bad method", { status: 405 });
});
EOF

ff --allow-net=127.0.0.1:18789 "$TMP/mock_s3.js" > "$TMP/s3.log" 2>&1 &
PID_S3=$!
wait_ready "http://127.0.0.1:18789/test-bucket?list-type=2"

# Start Group A (core & storage examples)
"$EGGS" \
  --port 18781 \
  --base-port 19100 \
  --data-dir "$TMP/data-a" \
  --allow-net=127.0.0.1:18789 \
  --entry examples/counter/index.js \
  --app counter_compat=examples/counter.js \
  --app hello=examples/hello/index.js \
  --app webapi=examples/webapi/index.js \
  --app static=examples/static-assets/index.js \
  --app vectordb=examples/vectordb/index.js \
  --app d1=examples/d1/index.js \
  --app r2=examples/r2/index.js \
  --app kv=examples/kv/index.js \
  --app queues=examples/queues/index.js \
  --app async=examples/async/index.js \
  --app body=examples/body/index.js \
  --app auth_jwt=examples/auth-jwt/index.js \
  --app ratelimit=examples/ratelimit/index.js \
  --app schema_api=examples/schema-api/index.js \
  --app sse=examples/sse/index.js \
  --log-format json \
  > "$TMP/eggs-a.log" 2>&1 &
PID_A=$!

# Start Group B (networking, scheduling, workflow, RPC, agent examples)
"$EGGS" \
  --port 18782 \
  --base-port 19300 \
  --data-dir "$TMP/data-b" \
  --allow-net=127.0.0.1:18782,127.0.0.1:18789 \
  --entry examples/router/index.js \
  --app counter=examples/counter/index.js \
  --app wsecho=examples/wsecho/index.js \
  --app wsclient=examples/wsclient/index.js \
  --app alarm=examples/alarm/index.js \
  --app cron=examples/cron/index.js \
  --app workflow=examples/workflow/index.js \
  --app rpc=examples/rpc/index.js \
  --app pi=examples/pi/index.js \
  --app collab_doc=examples/collab-doc/index.js \
  --app webhooks=examples/webhooks/index.js \
  --log-format json \
  > "$TMP/eggs-b.log" 2>&1 &
PID_B=$!

wait_ready "http://127.0.0.1:18781/_eggs/health"
wait_ready "http://127.0.0.1:18782/_eggs/health"

A="http://127.0.0.1:18781"
B="http://127.0.0.1:18782"

check_hello() {
  r1=$(curl -fsS "$A/apps/hello/eggs/h1/")
  assert_contains "hello /" "$r1" "Hello from Eggs!" || return 1
  r2=$(curl -fsS "$A/apps/hello/eggs/h1/hello?name=eggs")
  assert_contains "hello /hello" "$r2" "Hello, eggs!" || return 1
  r3=$(curl -fsS "$A/apps/hello/eggs/h1/health")
  assert_contains "hello /health" "$r3" '"ok":true' || return 1
}

check_webapi() {
  r=$(curl -fsS "$A/apps/webapi/eggs/w1/")
  assert_contains "webapi uuid" "$r" '"uuidOk":true' || return 1
  assert_contains "webapi sha256" "$r" 'ba7816bf8f01cfea' || return 1
  assert_contains "webapi hmac" "$r" '"hmacValid":true' || return 1
  assert_contains "webapi blob" "$r" '"text":"hello blob"' || return 1
  assert_contains "webapi event" "$r" '"fired":true' || return 1
  assert_contains "webapi b64" "$r" '"unb64":"hello:eggs"' || return 1
}

check_static() {
  hdrs=$(curl -fsSI "$A/apps/static/eggs/s1/")
  assert_contains "static x-powered-by" "$hdrs" "eggs-static" || return 1
  body=$(curl -fsS "$A/apps/static/eggs/s1/")
  assert_contains "static html" "$body" "Hello from Eggs Static Assets" || return 1
  hello_hdrs=$(curl -fsSI "$A/apps/static/eggs/s1/hello.txt")
  assert_contains "static cache-control" "$hello_hdrs" "max-age=300" || return 1
  redir=$(curl -sS -o /dev/null -D - "$A/apps/static/eggs/s1/old")
  assert_contains "static 302" "$redir" "302" || return 1
  assert_contains "static location" "$redir" "/index.html" || return 1
}

check_counter() {
  r1=$(curl -fsS -X POST "$A/eggs/c1/inc")
  assert_contains "counter inc" "$r1" '"count":1' || return 1
  r2=$(curl -fsS -X POST "$A/eggs/c1/increment?by=4")
  assert_contains "counter inc by 4" "$r2" '"count":5' || return 1
  r3=$(curl -fsS -X POST "$A/eggs/c1/dec?by=2")
  assert_contains "counter dec" "$r3" '"count":3' || return 1
  r4=$(curl -fsS -X POST "$A/eggs/c1/reset")
  assert_contains "counter reset" "$r4" '"count":0' || return 1
  r5=$(curl -fsS -X POST "$A/apps/counter_compat/eggs/c2/inc")
  assert_contains "counter compat" "$r5" '"count":1' || return 1
}

check_vectordb() {
  u=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"id":"gold","label":"Gold","vec":[255,215,0]}' \
    "$A/apps/vectordb/eggs/v1/upsert")
  assert_contains "vectordb upsert" "$u" '"ok":true' || return 1
  s=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"vec":[250,210,10],"k":2}' \
    "$A/apps/vectordb/eggs/v1/search")
  assert_contains "vectordb match" "$s" '"id":"gold"' || return 1
}

check_d1() {
  c=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"author":"ada","message":"hello sqlite"}' \
    "$A/apps/d1/eggs/db1/entries")
  assert_contains "d1 create" "$c" '"author":"ada"' || return 1
  l=$(curl -fsS "$A/apps/d1/eggs/db1/entries")
  assert_contains "d1 list" "$l" 'hello sqlite' || return 1
  d=$(curl -fsS -X DELETE "$A/apps/d1/eggs/db1/entries/1")
  assert_contains "d1 delete" "$d" '"deleted":true' || return 1
  st=$(curl -fsS "$A/apps/d1/eggs/db1/stats")
  assert_contains "d1 stats" "$st" '"count":0' || return 1
}

check_r2() {
  cfg=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"endpoint":"http://127.0.0.1:18789","region":"us-east-1","bucket":"test-bucket","accessKeyId":"AKIAEXAMPLE","secretAccessKey":"SECRETEXAMPLE"}' \
    "$A/apps/r2/eggs/r1/config")
  assert_contains "r2 config" "$cfg" '"ok":true' || return 1
  pre=$(curl -fsS "$A/apps/r2/eggs/r1/presign?key=notes/a.txt&method=GET&expiresIn=300")
  assert_contains "r2 presign" "$pre" 'X-Amz-Signature=' || return 1
  put=$(curl -fsS -X PUT -d 'hello-r2-body' "$A/apps/r2/eggs/r1/objects/notes/a.txt")
  assert_contains "r2 put" "$put" '"ok":true' || return 1
  got=$(curl -fsS "$A/apps/r2/eggs/r1/objects/notes/a.txt")
  assert_contains "r2 get" "$got" 'hello-r2-body' || return 1
  hd=$(curl -fsSI "$A/apps/r2/eggs/r1/objects/notes/a.txt")
  assert_contains "r2 head" "$hd" '200' || return 1
  lst=$(curl -fsS "$A/apps/r2/eggs/r1/objects")
  assert_contains "r2 list" "$lst" 'notes/a.txt' || return 1
  del=$(curl -fsS -X DELETE "$A/apps/r2/eggs/r1/objects/notes/a.txt")
  assert_contains "r2 delete" "$del" '"ok":true' || return 1
}

check_kv() {
  p=$(curl -fsS -X PUT -H "content-type: application/json" -d '{"role":"admin"}' "$A/apps/kv/eggs/k1/keys/user:1")
  assert_contains "kv put" "$p" '"ok":true' || return 1
  g=$(curl -fsS "$A/apps/kv/eggs/k1/keys/user:1")
  assert_contains "kv get" "$g" '"role":"admin"' || return 1
  inc=$(curl -fsS -X POST "$A/apps/kv/eggs/k1/incr/hits?delta=3")
  assert_contains "kv incr" "$inc" '"value":3' || return 1
  lst=$(curl -fsS "$A/apps/kv/eggs/k1/list?prefix=user:")
  assert_contains "kv list" "$lst" 'user:1' || return 1
  del=$(curl -fsS -X DELETE "$A/apps/kv/eggs/k1/keys/user:1")
  assert_contains "kv delete" "$del" '"deleted":true' || return 1
}

check_queues() {
  okj=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"payload":{"task":"send-mail"}}' \
    "$A/apps/queues/eggs/q1/enqueue")
  assert_contains "queues enqueue ok" "$okj" '"queued":true' || return 1
  badj=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"payload":{"fail":true,"reason":"boom"},"maxRetries":1}' \
    "$A/apps/queues/eggs/q1/enqueue")
  assert_contains "queues enqueue fail" "$badj" '"queued":true' || return 1
  sleep 0.6
  proc=$(curl -fsS "$A/apps/queues/eggs/q1/processed")
  assert_contains "queues processed" "$proc" 'send-mail' || return 1
  dead=$(curl -fsS "$A/apps/queues/eggs/q1/dead")
  assert_contains "queues dead letter" "$dead" 'boom' || return 1
}

check_async() {
  sl=$(curl -fsS -X POST "$A/apps/async/eggs/a1/sleep?ms=30")
  assert_contains "async sleep" "$sl" '"requestedMs":30' || return 1
  pt=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"key":"k","value":{"done":true},"delayMs":20}' \
    "$A/apps/async/eggs/a1/put")
  assert_contains "async put" "$pt" '"ok":true' || return 1
  gt=$(curl -fsS "$A/apps/async/eggs/a1/get?key=k")
  assert_contains "async get" "$gt" '"done":true' || return 1
}

check_body() {
  tx=$(curl -fsS -X POST -d 'hello body' "$A/apps/body/eggs/b1/echo/text")
  assert_contains "body text" "$tx" 'hello body' || return 1
  js=$(curl -fsS -X POST -H "content-type: application/json" -d '{"a":1,"b":2}' "$A/apps/body/eggs/b1/echo/json")
  assert_contains "body json" "$js" '"keyCount":2' || return 1
  hs=$(curl -fsS -X POST -d 'abc' "$A/apps/body/eggs/b1/echo/hash")
  assert_contains "body hash" "$hs" 'ba7816bf8f01cfea' || return 1
  st=$(curl -fsS "$A/apps/body/eggs/b1/stream?chunks=3")
  assert_contains "body stream" "$st" 'chunk-3' || return 1
  bl=$(curl -fsS "$A/apps/body/eggs/b1/blob")
  assert_contains "body blob" "$bl" '"sliceText":"body"' || return 1
}

check_router() {
  fwd=$(curl -fsS -X POST "$B/eggs/gw/to/r-one/inc?base=$B&app=counter")
  assert_contains "router forward" "$fwd" '"count":1' || return 1
  fan=$(curl -fsS -X POST -H "content-type: application/json" \
    -d "{\"targets\":[\"r-one\",\"r-two\"],\"path\":\"/count\",\"base\":\"$B\",\"app\":\"counter\"}" \
    "$B/eggs/gw/fanout")
  assert_contains "router fanout r-one" "$fan" '"target":"r-one"' || return 1
  assert_contains "router fanout r-two" "$fan" '"target":"r-two"' || return 1
}

check_wsecho() {
  out=$(ff --allow-net=127.0.0.1:18782 -e '
    const ws = new WebSocket("ws://127.0.0.1:18782/apps/wsecho/eggs/room1/ws");
    const timer = setTimeout(() => { console.error("timeout"); process.exit(1); }, 3000);
    ws.onopen = () => ws.send("hi-ws");
    ws.onmessage = (ev) => {
      process.stdout.write(String(ev.data) + "\n");
      clearTimeout(timer);
      ws.close();
      setTimeout(() => process.exit(0), 20);
    };
  ' 2>&1)
  assert_contains "wsecho reply" "$out" '[room1] hi-ws' || return 1
  hist=$(curl -fsS "$B/apps/wsecho/eggs/room1/history")
  assert_contains "wsecho history" "$hist" 'hi-ws' || return 1
}

check_wsclient() {
  pr=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"url":"ws://127.0.0.1:18782/apps/wsecho/eggs/room1/ws","message":"hello-from-wsclient"}' \
    "$B/apps/wsclient/eggs/cli1/probe")
  assert_contains "wsclient ok" "$pr" '"ok":true' || return 1
  assert_contains "wsclient received" "$pr" '[room1] hello-from-wsclient' || return 1
  hist=$(curl -fsS "$B/apps/wsclient/eggs/cli1/history")
  assert_contains "wsclient history" "$hist" 'hello-from-wsclient' || return 1
}

check_alarm() {
  sc=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"delayMs":150,"note":"wake-up"}' \
    "$B/apps/alarm/eggs/al1/schedule")
  assert_contains "alarm schedule" "$sc" '"ok":true' || return 1
  sleep 0.6
  st=$(curl -fsS "$B/apps/alarm/eggs/al1/status")
  assert_contains "alarm firedCount" "$st" '"firedCount":1' || return 1
  assert_contains "alarm note" "$st" 'wake-up' || return 1
}

check_cron() {
  st=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"schedule":"@every 80ms"}' \
    "$B/apps/cron/eggs/cr1/start")
  assert_contains "cron start" "$st" '"started":true' || return 1
  sleep 0.45
  tk=$(curl -fsS "$B/apps/cron/eggs/cr1/ticks")
  assert_contains "cron mode" "$tk" '"mode":"ff.cron"' || return 1
}

check_workflow() {
  sync=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"id":"run-sync","title":"Sync","items":[10,20,30]}' \
    "$B/apps/workflow/eggs/wf1/run")
  assert_contains "workflow sync status" "$sync" '"status":"completed"' || return 1
  assert_contains "workflow sync sum" "$sync" '"sum":60' || return 1

  asy=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"id":"run-async","title":"Async","items":[5,15],"asyncStep":true}' \
    "$B/apps/workflow/eggs/wf1/run")
  assert_contains "workflow async waiting" "$asy" '"status":"waiting_alarm"' || return 1
  sleep 0.55
  done_run=$(curl -fsS "$B/apps/workflow/eggs/wf1/runs/run-async")
  assert_contains "workflow async completed" "$done_run" '"status":"completed"' || return 1
  assert_contains "workflow async sum" "$done_run" '"sum":20' || return 1
}

check_rpc() {
  add=$(curl -fsS -X POST -H "content-type: application/json" \
    -d "{\"args\":[19,23],\"base\":\"$B\",\"app\":\"rpc\"}" \
    "$B/apps/rpc/eggs/caller/call/callee/add")
  assert_contains "rpc add" "$add" '"result":42' || return 1
  rem=$(curl -fsS -X POST -H "content-type: application/json" \
    -d "{\"args\":[\"city\",\"paris\"],\"base\":\"$B\",\"app\":\"rpc\"}" \
    "$B/apps/rpc/eggs/caller/call/callee/remember")
  assert_contains "rpc remember" "$rem" '"stored":true' || return 1
  rec=$(curl -fsS -X POST -H "content-type: application/json" \
    -d "{\"args\":[\"city\"],\"base\":\"$B\",\"app\":\"rpc\"}" \
    "$B/apps/rpc/eggs/caller/call/callee/recall")
  assert_contains "rpc recall" "$rec" '"result":"paris"' || return 1
}

check_pi() {
  c1=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"message":"calc (6 + 4) * 3"}' \
    "$B/apps/pi/eggs/agent1/chat")
  assert_contains "pi calc" "$c1" '= 30' || return 1
  c2=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"message":"save note ship examples"}' \
    "$B/apps/pi/eggs/agent1/chat")
  assert_contains "pi save_note" "$c2" 'ship examples' || return 1
  c3=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"message":"list notes"}' \
    "$B/apps/pi/eggs/agent1/chat")
  assert_contains "pi list_notes" "$c3" '1 note(s)' || return 1
  h=$(curl -fsS "$B/apps/pi/eggs/agent1/history")
  assert_contains "pi history" "$h" 'calc' || return 1
  assert_contains "pi history note" "$h" 'save_note' || return 1
}

check_auth_jwt() {
  reg=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"email":"alice@example.com","password":"secret","role":"admin"}' \
    "$A/apps/auth_jwt/eggs/u1/register")
  assert_contains "auth register" "$reg" '"email":"alice@example.com"' || return 1
  tok=$(curl -fsS -X POST -H "content-type: application/json" \
    -c "$TMP/auth.cookies" \
    -d '{"email":"alice@example.com","password":"secret"}' \
    "$A/apps/auth_jwt/eggs/u1/login")
  assert_contains "auth login token" "$tok" '"token":"' || return 1
  me=$(curl -fsS -b "$TMP/auth.cookies" "$A/apps/auth_jwt/eggs/u1/me")
  assert_contains "auth me cookie" "$me" '"role":"admin"' || return 1
  lo=$(curl -fsS -X POST -b "$TMP/auth.cookies" "$A/apps/auth_jwt/eggs/u1/logout")
  assert_contains "auth logout" "$lo" '"loggedOut":true' || return 1
  code=$(curl -s -o /dev/null -w "%{http_code}" -b "$TMP/auth.cookies" "$A/apps/auth_jwt/eggs/u1/me")
  if [ "$code" != "401" ]; then
    echo "FAIL [auth revoked]: expected 401, got $code" >&2
    return 1
  fi
}

check_ratelimit() {
  r1=$(curl -s -w "\n%{http_code}" -X POST -H "content-type: application/json" -d '{"key":"ip1","maxRequests":2,"windowMs":60000}' "$A/apps/ratelimit/eggs/rl1/check")
  assert_contains "ratelimit 1" "$r1" '"allowed":true' || return 1
  r2=$(curl -s -w "\n%{http_code}" -X POST -H "content-type: application/json" -d '{"key":"ip1","maxRequests":2,"windowMs":60000}' "$A/apps/ratelimit/eggs/rl1/check")
  assert_contains "ratelimit 2" "$r2" '"allowed":true' || return 1
  r3=$(curl -s -w "\n%{http_code}" -X POST -H "content-type: application/json" -d '{"key":"ip1","maxRequests":2,"windowMs":60000}' "$A/apps/ratelimit/eggs/rl1/check")
  assert_contains "ratelimit 3 denied" "$r3" '"allowed":false' || return 1
  assert_contains "ratelimit 3 429" "$r3" '429' || return 1
  cp=$(curl -fsS -X PUT -H "content-type: application/json" -d '{"value":{"fast":true}}' "$A/apps/ratelimit/eggs/rl1/cache/greeting")
  assert_contains "cache put" "$cp" '"ok":true' || return 1
  cg=$(curl -fsS "$A/apps/ratelimit/eggs/rl1/cache/greeting")
  assert_contains "cache get" "$cg" '"fast":true' || return 1
  st=$(curl -fsS "$A/apps/ratelimit/eggs/rl1/stats")
  assert_contains "ratelimit stats" "$st" '"blockedTotal":1' || return 1
}

check_schema_api() {
  bad=$(curl -s -w "\n%{http_code}" -X POST -H "content-type: application/json" \
    -d '{"customerEmail":"not-an-email","item":"","qty":0,"priority":"overnight"}' \
    "$A/apps/schema_api/eggs/ord1/orders")
  assert_contains "schema invalid 400" "$bad" '400' || return 1
  assert_contains "schema invalid ok false" "$bad" '"ok":false' || return 1
  good=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"customerEmail":"bob@example.com","item":"widget","qty":3,"priority":"express"}' \
    "$A/apps/schema_api/eggs/ord1/orders")
  assert_contains "schema valid" "$good" '"item":"widget"' || return 1
  lst=$(curl -fsS "$A/apps/schema_api/eggs/ord1/orders")
  assert_contains "schema list" "$lst" 'bob@example.com' || return 1
}

check_sse() {
  p1=$(curl -fsS -X POST -H "content-type: application/json" -d '{"event":"msg","data":{"n":1}}' "$A/apps/sse/eggs/feed1/publish")
  assert_contains "sse publish 1" "$p1" '"id":1' || return 1
  p2=$(curl -fsS -X POST -H "content-type: application/json" -d '{"event":"msg","data":{"n":2}}' "$A/apps/sse/eggs/feed1/publish")
  assert_contains "sse publish 2" "$p2" '"id":2' || return 1
  rep=$(curl -fsS -H "Last-Event-ID: 1" "$A/apps/sse/eggs/feed1/events?once=1")
  assert_contains "sse replay id 2" "$rep" 'id: 2' || return 1
  assert_contains "sse replay payload" "$rep" '"n":2' || return 1
  case "$rep" in
    *"id: 1"*) echo "FAIL [sse replay]: should not include id 1" >&2; return 1 ;;
  esac
}

check_collab_doc() {
  out=$(ff --allow-net=127.0.0.1:18782 -e '
    const ws = new WebSocket("ws://127.0.0.1:18782/apps/collab_doc/eggs/doc1/ws");
    const timer = setTimeout(() => { console.error("timeout"); process.exit(1); }, 4000);
    let sawSync = false;
    ws.onmessage = (ev) => {
      const msg = String(ev.data);
      process.stdout.write(msg + "\n");
      if (msg.includes("\"type\":\"sync\"")) {
        sawSync = true;
        fetch("http://127.0.0.1:18782/apps/collab_doc/eggs/doc1/edit", {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ content: "v1 text", expectedVersion: 0, author: "ada" }),
        });
      } else if (sawSync && msg.includes("\"type\":\"update\"")) {
        clearTimeout(timer);
        ws.close();
        setTimeout(() => process.exit(0), 20);
      }
    };
  ' 2>&1)
  assert_contains "collab sync" "$out" '"type":"sync"' || return 1
  assert_contains "collab update" "$out" 'v1 text' || return 1

  conflict=$(curl -s -w "\n%{http_code}" -X POST -H "content-type: application/json" \
    -d '{"content":"stale","expectedVersion":0,"author":"eve"}' \
    "$B/apps/collab_doc/eggs/doc1/edit")
  assert_contains "collab 409" "$conflict" '409' || return 1
  assert_contains "collab conflict err" "$conflict" 'version_conflict' || return 1

  e2=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"content":"v2 text","expectedVersion":1,"author":"bob"}' \
    "$B/apps/collab_doc/eggs/doc1/edit")
  assert_contains "collab v2" "$e2" '"version":2' || return 1

  rev=$(curl -fsS -X POST "$B/apps/collab_doc/eggs/doc1/revert/1")
  assert_contains "collab revert" "$rev" 'v1 text' || return 1
  assert_contains "collab revert v3" "$rev" '"version":3' || return 1
}

check_webhooks() {
  sub=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"id":"sub1","url":"http://127.0.0.1:18789/webhook","secret":"whsec_test"}' \
    "$B/apps/webhooks/eggs/wh1/subscriptions")
  assert_contains "webhooks sub" "$sub" '"ok":true' || return 1

  disp=$(curl -fsS -X POST -H "content-type: application/json" \
    -d '{"subscriptionId":"sub1","event":"order.paid","payload":{"total":42}}' \
    "$B/apps/webhooks/eggs/wh1/dispatch")
  assert_contains "webhooks ok" "$disp" '"ok":true' || return 1
  assert_contains "webhooks retry attempts" "$disp" '"attempts":2' || return 1
  assert_contains "webhooks signature" "$disp" 'sha256=' || return 1

  brk=$(curl -fsS "$B/apps/webhooks/eggs/wh1/breaker")
  assert_contains "webhooks breaker" "$brk" '"state":"closed"' || return 1
}

run_check "hello" check_hello
run_check "webapi" check_webapi
run_check "static-assets" check_static
run_check "counter" check_counter
run_check "vectordb" check_vectordb
run_check "d1" check_d1
run_check "r2" check_r2
run_check "kv" check_kv
run_check "queues" check_queues
run_check "async" check_async
run_check "body" check_body
run_check "router" check_router
run_check "wsecho" check_wsecho
run_check "wsclient" check_wsclient
run_check "alarm" check_alarm
run_check "cron" check_cron
run_check "workflow" check_workflow
run_check "rpc" check_rpc
run_check "pi" check_pi
run_check "auth-jwt" check_auth_jwt
run_check "ratelimit" check_ratelimit
run_check "schema-api" check_schema_api
run_check "sse" check_sse
run_check "collab-doc" check_collab_doc
run_check "webhooks" check_webhooks

echo ""
echo "Summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
