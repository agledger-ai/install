# Approvals in front of an API, with NGINX

NGINX sits in front of a sample API and asks an AGLedger Server about each request
before it forwards it (`auth_request`). A request your gate policy names is refused
until someone approves it. The API itself knows nothing of approvals.

**An approval here covers the method, host, path, query and named headers, and not the
body.** NGINX passes no body to the check. Someone who approves `POST /v1/refunds`
approves any refund, once, and is not shown the amount: `criteria` on the permit has
`bodyBound: false`. Where the body decides what the
action is, use Envoy (`../gate-envoy/`) or Traefik (`../gate-traefik/`).

How to run it, and what is the same behind Envoy, Traefik and Caddy, is in
[GATE.md](../GATE.md).

| File | What it is |
|------|------------|
| `docker-compose.yml` | NGINX on the Server's Compose network, and the sample API on an internal one |
| `docker-compose.host.yml` | Added to it when the Server runs on the host instead |
| `nginx.conf.template` | The NGINX config, with the reason beside each setting the guarantee rests on |
| `../gate-envoy/upstream.py` | The sample API: it logs and echoes what reaches it |
| `../gate-conformance.sh` | Checks a gateway, this one or yours, from the client's side |

## Run it

Set these two in the shell you will use, in this directory, then follow the steps under
[Run it](../GATE.md#run-it) in the shared page. `none` is the only value that works
behind NGINX: any other refuses every request on the route.

```bash
BODY=none
BODY_CHECK=--body-unbound
```

## What is bound, and what is not

NGINX asks with a request of its own to `/v1/gate/forward-auth/basic`, and describes the
client's in headers that `nginx.conf.template` sets.

| Part of the request | Bound by an approval |
|---|---|
| Method, host, path and query | Yes, from `$request_method`, `$http_host` and `$request_uri` |
| Body | No. `"body": "full"` and `"digest"` refuse every request on the route |
| Headers in `boundHeaders` | Yes, when `/_gate` sets them too |
| Any other header | No |

## What the client reads

`auth_request` understands 2xx, 401 and 403, makes a 500 of anything else, and keeps the
body of a refusal to itself. So at `/v1/gate/forward-auth/basic` the Server answers every
refusal with 403 and says which one it is in response headers:

| Header | What it carries |
|---|---|
| `AGLedger-Gate-Problem` | The problem's `type`, such as `/problems/approval-required` |
| `AGLedger-Permit-Id` | The permit waiting for an approver, or denied |
| `Retry-After` | Seconds to leave before sending the same request again. Absent on a denial, which is not to be sent again |

`auth_request_set` keeps them, and the `@gate_refused` location writes the client's
answer from them. An answer without `permitId` leaves the client nothing to give the
person who approves, so keep that part when you change the rest. The body the Server
writes says more than these headers carry: when the permit expires (`expiresAt`), how
an earlier permit for the same request ended, how many of the caller's other actions
wait, which approvals the caller holds unused for another request to the same path, and
an approver's reason for a denial. A client behind NGINX does not get those. The sentence
for `/problems/approval-required` names what the example's policy binds, the method,
path, query and `Content-Type`: change it when your `boundHeaders` differ. `@gate_unavailable` is
for a Server that did not answer.

## What the guarantee rests on

The Server decides; the gateway enforces. [The conditions that hold behind every
gateway](../GATE.md#what-the-guarantee-rests-on) are in the shared page. These are
NGINX's part.

- **NGINX writes the headers that describe the request.** The Server believes
  `X-Forwarded-Method`, `X-Forwarded-Host` and `X-Forwarded-Uri` because the gate key
  came with them. `proxy_pass_request_headers off` in `/_gate` sends nothing of the
  client's that is not named there. Use `$request_uri`, never `$uri`: the second is the
  path after NGINX decoded it, which is not what the API gets.
- **The check is on every location.** Keep `auth_request` in one `location /`, and let the
  gate policy say what is gated. A `location` without it is a way around the gate, and a
  `rewrite` or a URI on `proxy_pass` sends the API a path the gate did not see.
- **No answer is a refusal.** NGINX refuses when the Server is down, and has no setting to
  do otherwise.
- **One delivery per approval.** Keep `proxy_next_upstream off`. The default sends some
  requests again on an error or a timeout, which performs the action twice.
- **No request upgrades the connection.** NGINX sends the API no `Upgrade` header unless
  `proxy_set_header Upgrade` is written, and `location /` here does not write it. With
  it, NGINX passes bytes both ways after the API's 101 and asks about none of them.
  A websocket request to this listener gets the API's ordinary answer to that path
  (a 200 where the path serves one) and no upgrade.
- **The gateway authenticates the caller.** See below.
- **Each bound header is set in both places.** Set it in `location /` and in `/_gate`, from
  the same variable: NGINX joins a header sent twice into one value, and
  this way the API gets the value that was approved.
- **A header that replaces the method or path is removed.** If the API honours one, set it
  to `""` in `location /`.

## The caller's identity

Replace the made-up user in both `location /` and `/_gate` with a variable that NGINX
itself verified:

- `$remote_user` with `auth_basic`, which NGINX checks before it asks the gate;
- `$ssl_client_s_dn` with `ssl_verify_client on`;
- `$jwt_claim_sub` and `$jwt_claim_iss` with `auth_jwt`, in the commercial build.

Leave `underscores_in_headers` off, so that a client's `X_Authenticated_Subject` does not
reach an API that reads it as the same header.

## Things to know

[What holds behind every gateway](../GATE.md#things-to-know) is in the shared page: what
spends an approval, the rate limit and the query. For NGINX:

- A 503 `/problems/gate-unavailable` also means that the Server did not get one of the
  three headers, or did not answer. When its log shows no request at all, NGINX did not
  reach it.
- A request with no Host header (HTTP/1.0) is refused the same way.
- `large_client_header_buffers` is below the Server's own limit on a request head, so NGINX
  answers a longer one itself, with 400 or 414.
- NGINX looks up the Server's address once, as it starts. Restart it when the Server's
  container is replaced: until then every request is refused.
- The check is plain HTTP here. For TLS, use `https` in `/_gate`'s `proxy_pass`, with
  `proxy_ssl_verify on`.
