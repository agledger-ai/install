# Approvals in front of an API, with Envoy

Envoy sits in front of a sample API and asks an AGLedger Server about each request
before it forwards it (`ext_authz`, HTTP-service mode). A request your gate policy
names is refused until someone approves it, and an approval covers that exact
request. The API itself knows nothing of approvals.

How to run it, and what is the same behind Traefik, Caddy and NGINX, is in
[GATE.md](../GATE.md).

| File | What it is |
|------|------------|
| `docker-compose.yml` | Envoy on the Server's Compose network, and the sample API on an internal one |
| `docker-compose.host.yml` | Added to it when the Server runs on the host instead |
| `envoy.yaml` | The Envoy config, with the reason beside each setting the guarantee rests on |
| `upstream.py` | The sample API: it logs and echoes what reaches it |
| `../gate-conformance.sh` | Checks a gateway, this one or yours, from the client's side |

## Run it

Set these two in the shell you will use, in this directory, then follow the steps under
[Run it](../GATE.md#run-it) in the shared page. `full` binds the body, which Envoy sends with
the check.

```bash
BODY=full
BODY_CHECK=--body-bound
```

## What the guarantee rests on

The Server decides; the gateway enforces. [The conditions that hold behind every
gateway](../GATE.md#what-the-guarantee-rests-on) are in the shared page. These are
Envoy's part.

- **No answer is a refusal.** `failure_mode_allow: false`. With `true`, a Server that
  is down or answers 5xx lets every request through.
- **No upstream retries on gated routes.** Leave `retry_policy` off those routes.
- **The gateway authenticates the caller.** See below.
- **The gateway sends the body.** Keep `with_request_body`. Without it Envoy sends the
  same check as for a client that sent no body, so the Server cannot tell, and one
  approval covers any body. `"body": "none"` in the policy is for a route that takes
  no body: the approver is shown `bodyBound: false`, that the approval covers any body.
- **No request upgrades the connection.** Envoy forwards no upgrade unless
  `upgrade_configs` names it: it refuses `Upgrade: websocket` with 403 and sends the
  API an `Upgrade: h2c` request with no such header. Leave `upgrade_configs` off this listener. After an upgrade
  Envoy passes bytes both ways and asks about none of them.
- **One spelling of each header reaches the API.**
  `headers_with_underscores_action: DROP_HEADER` removes a client's
  `X_Authenticated_Subject` or `AGLedger_Permit_Id`, which Envoy holds as another
  header than the one it sets and an API on CGI or WSGI reads as the same one.
  The setting is not limited to those names: every request header with an underscore
  in its name (`X_Custom_Thing`) is dropped before the API sees it. A client that
  needs such a header sends it with hyphens.
- **The path is checked as it was sent.** Do not have Envoy, or a filter after
  `ext_authz`, rewrite the path into one the gate did not see. The gate refuses a
  path with an encoded slash, a dot segment or a double slash on every route.

## The caller's identity

Replace the two demo `append` entries in `envoy.yaml` with entries that remove the
headers, so a client's own never survive:

```yaml
- remove: x-authenticated-subject
- remove: x-authenticated-issuer
```

and put an authentication filter ahead of `ext_authz` that sets them from a verified
token:

```yaml
- name: envoy.filters.http.jwt_authn
  typed_config:
    "@type": type.googleapis.com/envoy.extensions.filters.http.jwt_authn.v3.JwtAuthentication
    providers:
      idp:
        issuer: https://idp.example.com
        audiences: [refunds-api]
        forward: true
        # The one place a token is read from. Without this Envoy also reads
        # `?access_token=`, and writes each claim once per token it finds.
        from_headers:
          - { name: Authorization, value_prefix: "Bearer " }
        remote_jwks:
          http_uri: { uri: https://idp.example.com/jwks, cluster: idp, timeout: 5s }
        claim_to_headers:
          - { header_name: x-authenticated-subject, claim_name: sub }
          - { header_name: x-authenticated-issuer, claim_name: iss }
    rules:
      - match: { prefix: / }
        requires: { provider_name: idp }
```

`remote_jwks` fetches the keys through a cluster, here named `idp`, which goes beside
the `agledger` and `api` clusters. An `https` URL needs the TLS `transport_socket`:

```yaml
- name: idp
  type: STRICT_DNS
  connect_timeout: 5s
  load_assignment:
    cluster_name: idp
    endpoints:
      - lb_endpoints:
          - endpoint: { address: { socket_address: { address: idp.example.com, port_value: 443 } } }
  transport_socket:
    name: envoy.transport_sockets.tls
    typed_config:
      "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext
      sni: idp.example.com
      common_tls_context:
        validation_context:
          trusted_ca: { filename: /etc/ssl/certs/ca-certificates.crt }
          # Without this Envoy checks the chain and not the name, and any
          # publicly trusted certificate could serve the keys.
          match_typed_subject_alt_names:
            - san_type: DNS
              matcher: { exact: idp.example.com }
```

- **Keep `from_headers`.** A provider with neither `from_headers` nor `from_params`
  reads the token from `Authorization` and from the `access_token` query parameter. A
  client that sends its token in both gets each claim written twice, and Envoy joins
  them: `x-authenticated-subject: alice,alice`. The Server refuses a caller named that
  way with 403 `/problems/caller-unidentified`, and logs why. With `from_headers` a
  token in the query is not read at all.
- **Envoy answers for the token itself.** A request with no token, an expired one or one
  for another audience gets Envoy's own 401 with a `text/plain` body (`Jwt is missing`,
  `Jwt is expired`, `Audiences in Jwt are not allowed`), on every route, and never
  reaches the gate. Only what comes after it is a problem document.
- **The identity provider is on the request path once.** Envoy caches the keys, and
  requests pass while it holds them. An Envoy that starts while the provider is down has
  none, and answers every route 401 `Jwks remote fetch is failed` until a fetch
  succeeds. `async_fetch` on `remote_jwks` fetches the keys as Envoy starts and not on
  the first request, and its `failed_refetch_duration` sets how soon a failed fetch is
  tried again.

## Things to know

[What holds behind every gateway](../GATE.md#things-to-know) is in the shared page: what
spends an approval, the rate limit and the query. For Envoy:

- If Envoy loses the answer to an allowed check and the request is sent again, that
  spends another use of the approval, or is refused and needs a new one.
- Envoy reads the body before it asks. A body over `max_request_bytes` is answered
  413 by Envoy itself on every route, gated or not. Turn the check off with
  `ExtAuthzPerRoute` on a route that takes uploads and needs no approval.
- `max_request_headers_kb` is below the Server's own limit on a request head, so Envoy
  answers a longer one itself, with 431.
- Keep `max_request_bytes` at or below the Server's `AGLEDGER_GATE_MAX_BODY_BYTES`.
- A 503 `/problems/gate-unavailable` also means that the Server did not answer. Envoy
  relays no body of a 5xx, so `local_reply_config` writes the one the client reads, and it
  is the same for each cause: the client's own credential is not at fault. When the
  Server's log shows no request at all, Envoy did not reach it.
- The original Host header goes to the Server, and it is part of the approved action.
  Point Envoy at the Server directly: a proxy that routes by host would not recognize
  it.
- Put Envoy's CORS filter ahead of `ext_authz` so that it answers a browser's preflights
  (`OPTIONS`) itself.
- `uri` in `server_uri` is plain HTTP here. For TLS, give the `agledger` cluster a
  `transport_socket`.
