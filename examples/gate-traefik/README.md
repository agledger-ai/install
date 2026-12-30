# Approvals in front of an API, with Traefik

Traefik sits in front of a sample API and asks an AGLedger Server about each request
before it forwards it (the `forwardAuth` middleware). A request your gate policy names
is refused until someone approves it, and an approval covers that exact request. The
API itself knows nothing of approvals.

How to run it, and what is the same behind Envoy, Caddy and NGINX, is in
[GATE.md](../GATE.md).

| File | What it is |
|------|------------|
| `docker-compose.yml` | Traefik on the Server's Compose network, and the sample API on an internal one |
| `docker-compose.host.yml` | Added to it when the Server runs on the host instead |
| `traefik.yaml` | What Traefik listens on |
| `dynamic.yaml` | The routes and the check, with the reason beside each setting the guarantee rests on |
| `../gate-envoy/upstream.py` | The sample API: it logs and echoes what reaches it |
| `../gate-conformance.sh` | Checks a gateway, this one or yours, from the client's side |

## Run it

Set these two in the shell you will use, in this directory, then follow the steps under
[Run it](../GATE.md#run-it) in the shared page. `full` binds the body, which Traefik
sends with the check. For a route of your own with `"body": "none"`, give the script
`--body-unbound` instead.

```bash
BODY=full
BODY_CHECK=--body-bound
```

## What is bound, and what is not

Traefik asks with a request of its own to `/v1/gate/forward-auth`, and describes the
client's in headers.

| Part of the request | Bound by an approval |
|---|---|
| Method, host, path and query | Yes, from `X-Forwarded-Method`, `X-Forwarded-Host` and `X-Forwarded-Uri` |
| Body | Yes, with `forwardBody: true` and `"body": "full"` or `"digest"` |
| Headers in `boundHeaders` | Yes, when `authRequestHeaders` names them too |
| Any other header | No |

A route whose `body` is `full` or `digest` refuses a request that brings no body, with
422 `/problems/action-not-approvable`: the Server cannot tell a client that sent none
from a Traefik that kept it back. Give a method that takes no body, such as `DELETE`, a
route of its own with `"body": "none"`. While `forwardBody` is on, a request that brings
a body there is refused.

## What the guarantee rests on

The Server decides; the gateway enforces. [The conditions that hold behind every
gateway](../GATE.md#what-the-guarantee-rests-on) are in the shared page. These are
Traefik's part.

- **The gateway writes the headers that describe the request.** The Server believes
  `X-Forwarded-Method`, `X-Forwarded-Host` and `X-Forwarded-Uri` because the gate key
  came with them. `trustForwardHeader: false` drops what the client sent and writes them
  from the request itself. Traefik has deprecated this option and removes it in its next
  major version. With `true`, forwardAuth sends on any of the three that reach it, so a
  client chooses what the gate is asked on an entry point with `forwardedHeaders.insecure`,
  and also behind a load balancer in `forwardedHeaders.trustedIPs` that passes a client's
  headers through. Before you set `true`, remove the three ahead of the gate, and Traefik
  writes them from the request:

  ```yaml
  # in dynamic.yaml, with the router's `middlewares: [identity, as-received, gate]`
  as-received:
    headers:
      customRequestHeaders:
        X-Forwarded-Method: ""
        X-Forwarded-Host: ""
        X-Forwarded-Uri: ""
  ```
- **A gated request names a host.** forwardAuth describes a request without one (HTTP/1.0,
  or an empty `Host`) by an empty `X-Forwarded-Host`, and the `gate` entry point fills in
  its own address. The approver would then see a host the client never asked for, and a
  route with `hosts` would not match, so the request would pass unapproved. The `api`
  router's rule therefore takes only a request with a host, and any other gets Traefik's
  404. Keep a host in the rule of every router that uses `gate`: `Host(...)`, or
  ``HostRegexp(`.+`)``.
- **The gate key stays off the client's request.** `forwardAuth` cannot add a header of
  its own, so here the check goes through a second entry point, on the container's
  loopback, whose router adds the key. Setting `Authorization` with a `headers`
  middleware ahead of `forwardAuth` would send the key to your API instead.
- **No answer is a refusal.** Traefik refuses when the Server is down (502) and has no
  setting to do otherwise.
- **No way around the check.** A second router to the same service without the `gate`
  middleware skips it.
- **One delivery per approval.** Leave the `retry` middleware off gated routes, and keep
  `maxIdleConnsPerHost: -1`. Without that, Traefik sends a request with no body again
  when a reused connection to the API drops, which performs the action twice.
- **No request upgrades the connection.** Traefik relays `Upgrade: websocket` and
  `Upgrade: TLS/1.0` to the API, and after the API's 101 it passes bytes both ways
  without asking about any of them. The `no-upgrade` middleware removes the header, so
  the API gets an ordinary request. Keep it first on every router that uses `gate`.
  Websockets do not pass through such a router for that reason.
- **The gateway authenticates the caller.** See below.
- **A header that replaces the method or path is removed.** If the API honours one, remove
  it in the `identity` middleware.
- **The path checked is the path forwarded.** Traefik resolves dot segments and double
  slashes before the check, so the gate is asked about the resolved path and the API
  gets the same one. Put a middleware that rewrites the path ahead of `gate`.

## The caller's identity

Traefik's open-source build verifies no tokens itself. Replace the `identity`
middleware with one that authenticates and sets both headers over what the client sent:

- another `forwardAuth`, to your identity proxy, with
  `authResponseHeaders: [X-Authenticated-Subject, X-Authenticated-Issuer]`. Traefik
  removes the client's own copies of the headers it lists;
- `basicAuth` with `headerField: X-Authenticated-Subject`, and a `headers` middleware for
  the issuer.

Keep `aliasHeadersStrategy: delete`, so that a client's `X_Authenticated_Subject` does not
reach an API that reads it as the same header.

## Things to know

[What holds behind every gateway](../GATE.md#things-to-know) is in the shared page: what
spends an approval, the rate limit and the query. For Traefik:

- Traefik answers a body over `maxBodySize` itself with 401 and no text, on every route,
  gated or not. Keep it well above the Server's `AGLEDGER_GATE_MAX_BODY_BYTES`, so that a
  gated request that is too large gets the Server's 413, which says so.
- `maxHeaderBytes` is below the Server's own limit on a request head, so Traefik answers a
  longer one itself, with 431.
- Traefik passes the Server's refusals to the client as they are. A 503
  `/problems/gate-unavailable` also means that the check lacked one of the three headers.
- A 502 `Bad Gateway` with no problem document means Traefik did not reach the Server, or
  the API.
- The check is plain HTTP here. For TLS, use an `https` URL for the `agledger` service.
