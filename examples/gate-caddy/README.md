# Approvals in front of an API, with Caddy

Caddy sits in front of a sample API and asks an AGLedger Server about each request
before it forwards it (the `forward_auth` directive). A request your gate policy names
is refused until someone approves it. The API itself knows nothing of approvals.

Caddy passes no body to the check, so **an approval here covers the request with any
body**. Where the body decides what the action is, such as an amount, use Traefik
(`../gate-traefik/`) or Envoy (`../gate-envoy/`).

How to run it, and what is the same behind Envoy, Traefik and NGINX, is in
[GATE.md](../GATE.md).

| File | What it is |
|------|------------|
| `docker-compose.yml` | Caddy on the Server's Compose network, and the sample API on an internal one |
| `docker-compose.host.yml` | Added to it when the Server runs on the host instead |
| `Caddyfile` | The site and the check, with the reason beside each setting the guarantee rests on |
| `../gate-envoy/upstream.py` | The sample API: it logs and echoes what reaches it |
| `../gate-conformance.sh` | Checks a gateway, this one or yours, from the client's side |

## Run it

Set these two in the shell you will use, in this directory, then follow the steps under
[Run it](../GATE.md#run-it) in the shared page. `none` is the only value that works
behind Caddy: any other refuses every request on the route. Caddy reads `GATE_KEY` from
its environment, as `{env.GATE_KEY}` in the Caddyfile.

```bash
BODY=none
BODY_CHECK=--body-unbound
```

## What is bound, and what is not

Caddy asks with a `GET` of its own to `/v1/gate/forward-auth`, and describes the
client's request in headers. It has no setting to pass the body.

| Part of the request | Bound by an approval |
|---|---|
| Method, host, path and query | Yes, from `X-Forwarded-Method`, `X-Forwarded-Host` and `X-Forwarded-Uri` |
| Body | No. The approver is shown `bodyBound: false` |
| Headers in `boundHeaders` | Yes. `forward_auth` sends the client's headers on the check |
| Any other header | No |

## What the guarantee rests on

The Server decides; the gateway enforces. [The conditions that hold behind every
gateway](../GATE.md#what-the-guarantee-rests-on) are in the shared page. These are
Caddy's part.

- **A client's `Connection` header names no header.** HTTP lets a client list header
  names in `Connection`, and Caddy removes each header so named from the request it
  sends to the API and to the check, including the ones the gateway itself set: the
  caller's identity and `AGLedger-Permit-Id`. The `@names_a_header` matcher at the
  top of the route refuses such a request with 400, and lets through `close`, `keep-alive`,
  `te`, `upgrade` and `http2-settings`, which name nothing the gateway sets. Keep it first in the route, and in
  every site that uses `forward_auth`.
- **No request upgrades the connection.** Caddy relays an upgrade to the API, and after
  the API's 101 it passes bytes both ways without asking about any of them. With an API
  that accepts `Upgrade: h2c`, a client sends one ungated request and then any number of
  gated ones on the same connection, each with an identity and a permit id of its own
  writing. The route removes `Upgrade` and `HTTP2-Settings` from every request, so the
  API gets an ordinary HTTP/1.1 request and has nothing to answer 101 to, and the
  `@connects` matcher refuses a `CONNECT` with 400. A client that offers HTTP/2 over
  plain HTTP on each request (`curl --http2`, Java's `HttpClient`) is answered as any
  other client is. A websocket request gets the API's ordinary answer to that path and
  no upgrade, so websockets do not pass through this site.
- **The gateway writes the headers that describe the request.** `forward_auth` sends the
  three `X-Forwarded` headers itself. It overwrites the client's method and URI, but
  keeps an incoming `X-Forwarded-Host` when the request comes from an address in the
  `trusted_proxies` server option. A load balancer there that passes the header through
  lets the client choose the host the gate is asked about, so
  `header_up X-Forwarded-Host {hostport}` sets it from the request. Keep that line
  whether or not you use `trusted_proxies`; Caddy logs that it is unnecessary as it
  starts, which is so only without that option.
- **The gate key stays on the check.** `header_up Authorization` inside `forward_auth`
  sets it on the request to the Server alone.
- **No answer is a refusal.** Caddy refuses when the Server is down (502) and has no
  setting to do otherwise.
- **No way around the check.** A second site or route to the same API without
  `forward_auth` skips it.
- **One delivery per approval.** Keep `keepalive off`, and leave `lb_try_duration` and
  `lb_retries` unset on gated routes. Otherwise Caddy sends some requests again, which
  performs the action twice.
- **The gateway authenticates the caller.** Replace the two `request_header` lines with a
  directive that authenticates, and set both headers from what it verified, over what the
  client sent.
- **A header that replaces the method or path is removed.** If the API honours one, remove
  it with `request_header -<name>`.
- **The path checked is the path forwarded.** Put a directive that rewrites the path
  (`uri`, `rewrite`, `handle_path`) ahead of `forward_auth`.

## Things to know

[What holds behind every gateway](../GATE.md#things-to-know) is in the shared page: what
spends an approval, the rate limit and the query. For Caddy:

- Caddy passes the Server's refusals to the client as they are. A 503
  `/problems/gate-unavailable` also means that the gate key is not in Caddy's environment,
  or that the check lacked one of the three headers.
- A 502 with no problem document means Caddy did not reach the Server, or the API.
- `max_header_size` is below the Server's own limit on a request head, so Caddy answers
  a longer one itself, with 431.
- The site here is plain HTTP, and Caddy logs that it serves no HTTP/2 without TLS. A
  client that opens a cleartext HTTP/2 connection without negotiating it is served all
  the same, and its requests are checked like any other.
- The check is plain HTTP here. For TLS, give `forward_auth` an `https://` address.
