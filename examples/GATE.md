# Approvals in front of an API

A gateway sits in front of a sample API and asks an AGLedger Server about each request
before it forwards it. A request your gate policy names is refused until someone approves
it, and the approval is spent when the same request is sent again. The API itself knows
nothing of approvals.

This page is the part that is the same behind every gateway. Start from the example for
yours, whose README has its files, its settings and what they rest on:

| Example | An approval covers the body |
|---|---|
| [Envoy](gate-envoy/README.md) | Yes |
| [Traefik](gate-traefik/README.md) | Yes |
| [Caddy](gate-caddy/README.md) | No: Caddy passes no body to the check |
| [NGINX](gate-nginx/README.md) | No: NGINX passes no body to the check |

## Run it

You need a running Server, installed with [`install.sh`](../scripts/install.sh), and
`jq`. Run every command from the example's own directory, in one shell, after you set
`BODY` and `BODY_CHECK` there as its README says.

The install wrote a platform key to `.env` in the `compose` directory. The commands below
use it throughout, except where a step names another key:

```bash
AGLEDGER=http://localhost:3001
PLATFORM_KEY=$(grep '^PLATFORM_API_KEY=' ../../compose/.env | cut -d= -f2-)
api() { curl -s -X "$1" "$AGLEDGER$2" -H "Authorization: Bearer $PLATFORM_KEY" -H 'content-type: application/json' ${3:+-d "$3"}; }
ORG_ID=$(api GET /v1/admin/orgs | jq -r '.data[0].id')
```

A platform key belongs to no org, so the policy call names one with `?orgId=`. An
admin key of the org makes the agent, key and policy calls too, and needs no `?orgId=`.
It cannot list orgs (`GET /v1/admin/orgs` answers it 403 `PLATFORM_REQUIRED` and
`ORG_ID` reads `null`), so with one, put it in `PLATFORM_KEY` and read the org from
the key itself:

```bash
ORG_ID=$(api GET /v1/auth/me | jq -r .orgId)
```

1. Create two agents, one for the gateway and one for the approver, and a key for each.
   Keep them apart: the party that asks can never approve.

   ```bash
   GATEWAY=$(api POST /v1/admin/agents "{\"orgId\":\"$ORG_ID\",\"displayName\":\"API gateway\"}" | jq -r '.id // .existingId')
   APPROVER=$(api POST /v1/admin/agents "{\"orgId\":\"$ORG_ID\",\"displayName\":\"Approver\"}" | jq -r '.id // .existingId')
   export GATE_KEY=$(api POST /v1/admin/api-keys "{\"role\":\"agent\",\"ownerType\":\"agent\",\"ownerId\":\"$GATEWAY\",\"scopeProfile\":\"agent-checker\"}" | jq -r .apiKey)
   APPROVER_KEY=$(api POST /v1/admin/api-keys "{\"role\":\"agent\",\"ownerType\":\"agent\",\"ownerId\":\"$APPROVER\",\"scopeProfile\":\"agent-approver\"}" | jq -r .apiKey)
   ```

   On a Server where this step ran before, the two agent calls answer 409 (the names are
   in use) with the id of the agent that holds the name in `existingId`, so the same four
   lines read the agents that exist and mint the two keys again.

   An id or a key that reads `null` was not created: send the same call without `| jq`
   and read the answer's `detail` and `recoveryHint`. Check all four before you go on,
   since `docker compose up` starts with `GATE_KEY=null` and every route then answers 503
   `/problems/gate-unavailable`:

   ```bash
   echo "$GATEWAY $APPROVER ${GATE_KEY:0:8} ${APPROVER_KEY:0:8}"
   ```

2. Say which requests need an approval. This replaces the whole list.

   ```bash
   api PUT "/v1/admin/gate/policy?orgId=$ORG_ID" '{
     "routes": [{
       "methods": ["POST", "DELETE"],
       "path": { "prefix": "/v1/refunds" },
       "type": "permit-http-request-v1",
       "boundHeaders": ["content-type"],
       "body": "'"$BODY"'",
       "caller": { "subjectHeader": "x-authenticated-subject", "issuerHeader": "x-authenticated-issuer" }
     }]
   }'
   ```

   An org created before the Server shipped `permit-http-request-v1` does not have that
   Type, and the call answers 422. Register it from the manifest in the Server image
   with an admin key of the org, then send the policy again. A platform key registers
   a Type that belongs to no org (`orgId: null`). Every org reads such a Type and a
   gate policy that names it is accepted, but no admin key can disable, edit or
   delete it, which is why the command uses the org's key:

   ```bash
   ADMIN_KEY=$(api POST /v1/admin/api-keys "{\"role\":\"admin\",\"ownerType\":\"org\",\"ownerId\":\"$ORG_ID\",\"scopeProfile\":\"admin-standard\"}" | jq -r .apiKey)
   (cd ../../compose &&
   docker compose exec -T -e NODE_OPTIONS= agledger-api /nodejs/bin/node -e '
     const m = require("/app/dist/src/static/schemas/permit-http-request-v1.json");
     const keys = ["type","displayName","description","category","recordSchema","completionSchema","approval"];
     console.log(JSON.stringify(Object.fromEntries(keys.map((k) => [k, m[k]]))));' |
   curl -s -X POST "$AGLEDGER/v1/schemas" \
     -H "Authorization: Bearer $ADMIN_KEY" -H 'content-type: application/json' --data-binary @-)
   ```

   The list is by path, and holds more spellings than it lists: `/v1/refunds.json` is
   held by a route for `/v1/refunds`, as are `/v1/refunds%20` and `/v1/refunds%3Fx`, and
   a route that lists GET also holds HEAD.

   On a Server with a provisioning directory, declare the same `routes` under
   `gate-policies/` instead (see [provisioning](provisioning/README.md)). The PUT is then
   refused with 409.

3. Start the gateway and the sample API. `GATE_KEY` is the gateway's own key, from step 1.

   ```bash
   docker compose up -d
   ```

   The gateway joins the Server's network, `compose_default`, and reaches it there as
   `agledger-api:3000`. Set `AGLEDGER_NETWORK` when the Server runs under another
   `COMPOSE_PROJECT_NAME` (`agledger-2_default`). For a Server that runs on the host
   itself, such as a dev Server on port 3001, which has to listen on more than
   127.0.0.1 for the gateway's container to reach it (`HOST`, `0.0.0.0` unless set):

   ```bash
   AGLEDGER_PORT=3001 docker compose -f docker-compose.yml -f docker-compose.host.yml up -d
   ```

   The gateway listens on `http://localhost:10000`. `GATE_PORT` sets another port.

4. Send a request the policy names, as a client would, with no AGLedger key. The answer is
   403 `/problems/approval-required`, with the permit in `permitId`.

   ```bash
   refund() { curl -s -X POST http://localhost:10000/v1/refunds -H 'content-type: application/json' -d '{"orderId":"4711","amountMinor":12500}'; }
   PERMIT=$(refund | tee /dev/stderr | jq -r .permitId)
   ```

5. Approve it with the approver's key, and send the same request again. It reaches the API.

   ```bash
   curl -s -X POST "$AGLEDGER/v1/records/$PERMIT/approve" -H "Authorization: Bearer $APPROVER_KEY" -H 'content-type: application/json' -d '{}'
   refund
   ```

6. Send it once more. The approval is spent, so it is refused with a new permit. A
   request the policy does not name, such as `GET /v1/orders`, passes with nothing
   recorded.

7. Check the gateway itself. [`gate-conformance.sh`](gate-conformance.sh) sends the same
   request spelled other ways, with forged headers, with a `Connection` header that names
   the headers the gateway sets, with another body, with no host and with an oversized
   head, and prints what got past. It opens permits, and approves one, so the gated
   request reaches the API once.

   ```bash
   APPROVER_KEY=$APPROVER_KEY ../gate-conformance.sh --gateway http://localhost:10000 \
     --gated 'POST /v1/refunds' --ungated 'GET /v1/orders' \
     --header 'content-type: application/json' --data '{"orderId":"4711","amountMinor":12500}' \
     --marker 'x-reached: upstream' --server "$AGLEDGER" "$BODY_CHECK"
   ```

   `--body-bound` says that an approval has to cover the body, and fails when two different
   bodies open one permit. `--body-unbound` says that an approval is known to cover any
   body, as on a route with `"body": "none"`. With the approver key the script also checks
   that the permit's `criteria.bodyBound` tells the approver the truth.

   Run it against your own gateway before you rely on it, and after each change to its
   config. `--help` lists the options.

`docker compose down` removes the example, and leaves the Server's network as it was.

## What the guarantee rests on

The Server decides; the gateway enforces. Each of these is yours to hold, and the
example's README names the settings that hold it.

- **No answer is a refusal.** The gateway refuses when the Server is down.
- **The API is reachable only through the gateway.** Here it is on an internal network
  with no published port. In your deployment this is network policy.
- **One delivery per approval.** A gateway that retries after the check performs the
  action again under the same approval.
- **The gateway authenticates the caller, and overwrites the identity headers.** The
  example sets a made-up user on every request and is not fit to run as it is. Send the
  issuer as well as the subject: it is what lets the Server tell the person who asked
  from the person who approves.
- **The policy names everything the API acts on.** Bind each header that changes what a
  request does: `content-type`, a tenant, a currency. If the API honours a header that
  replaces the method or path (`x-http-method-override`, `x-original-url`), remove it at
  the gateway. Leave `hosts` out of a route unless the gateway itself routes by host,
  since the client chooses the Host header.
- **The path checked is the path forwarded.** Nothing after the check rewrites it.
- **Every request is checked, so no connection leaves HTTP.** The check covers one
  request. Once an API answers `101 Switching Protocols` to `Upgrade: h2c` or
  `Upgrade: websocket`, a gateway that relayed the upgrade passes bytes both ways and
  asks about none of them: every later request on that connection reaches the API
  unchecked, with whatever caller and permit id the client writes. Each example here
  forwards no upgrade: a request that asks for one is checked and forwarded as an
  ordinary request, or refused. An API that serves websockets takes them on a
  listener the gateway does not front, and that listener serves the websocket
  endpoints alone: a gated route reachable on it is reachable unchecked. An API
  behind the gateway has cleartext HTTP/2 upgrade (h2c) off.
- **One spelling of each header reaches the API.** An API on CGI or WSGI reads
  `X_Authenticated_Subject` and `X-Authenticated-Subject` as one header. Each example
  here drops or refuses the underscore spelling of a client's header. Envoy, NGINX, Caddy and Traefik
  do so for every header with an underscore in its name, not only the identity
  and permit headers, so an API that needs such a header does not get it through them.

## Things to know

- Every check that is allowed spends one use of the approval, whatever headers the
  client sends.
- A caller may have a limited number of undecided permits at once (20 by default), and
  the next gated request is answered 429 `/problems/approval-queue-full` until one is
  decided or ends. The count is per gateway key and caller: the same caller behind a
  second gateway key has a second queue.
- The query is part of the action exactly as it was sent: the same parameters in another
  order need another approval.
- A path that two readers could take differently is refused with 400
  `/problems/request-refused`, whether or not a route gates it: an encoded slash or
  backslash, a `.` or `..` segment, a double slash, or a segment that holds more than 16
  dots. An API whose paths carry longer dotted names (`com.example.a.b.c` and on past 16
  dots) cannot take those requests through the gate.
  Traefik is the exception for three of these: it resolves a `.` or `..` segment and a
  double slash before the check, so the request is not refused and the resolved path is
  the one checked and forwarded (`gate-traefik/README.md`).
- The query is shown to the approver and kept in the permit, so the Server refuses a held
  request whose query carries a credential (`access_token`, `id_token`, `api_key` and
  the like) with 400 `/problems/request-refused`, and keeps nothing of it.
  A parameter is taken for one when any part of its name (`access_token[0]` is read as `access_token`) ends in `token`, `secret`, `password`, `passphrase`, `apikey`, `privatekey`, `assertion`, `credential`, `signature`, `sessionid` or `sessid`, with `_` and `-` ignored, or is `sig`, `jwt`, `pwd`, `pass`, `passwd`, `auth`, `authorization`, `bearer`, `otp`, `sas`, `SAMLRequest` or `SAMLResponse`; when its name or its value is a JWT or a JWE; or when its value is a URL whose own query names one. A name that ends in `token` after `page`, `pagination`, `next`, `prev`, `previous`, `continuation`, `cursor`, `sync`, `resume`, `skip`, `delta`, `start`, `starting`, `scroll`, `idempotency` or `captcha` is a position or a one-time value and is held, unless its value is a JWE, or holds a JWT with something around it (`page_token=Bearer <JWT>`). A JWT is found where it starts the value or follows a character a token cannot hold, so one written straight after a letter, a digit, `_` or `-` (`page_token=Bearer_<JWT>`) is not found, and is held and shown. A JWT that is the whole value of a parameter that has a part of its name (`filter[page]` is read as `filter` and `page`) ending in `cursor`, or being `after`, `before`, `starting_after`, `ending_before`, `marker`, `next`, `prev`, `previous`, `page`, `continuation`, `offset`, `skip` or `since`, and no part that names a credential (`token[page]` is refused), is a signed paging cursor and is held, in the request's own query and in the query of a URL it carries (`next=https://api.example/items?cursor=<JWT>`). Only a signed cursor is held this way: a JWE is refused under every name, `cursor` and `page_token` included. A JWT or a JWE in a request body or in a bound header is not refused: the approver is shown a bound header, and the body on a route whose policy shows bodies. A secret under a name that says nothing (`key`, `code`, `session`, `pin`, `ticket`) is not told from any other value: it is held, shown to the approver and kept.
  Keep credentials out of the query of a gated route, and out of its path: the path is not
  searched, so a token in a path segment or a matrix parameter (`/items;access_token=...`)
  is held and shown. So is the query of a URL sent under a name that clears its value
  (`page_token=https://api.example/items?access_token=...`).
- A 503 `/problems/gate-unavailable` on every route means the Server refused the gate key
  (wrong, expired, or not an `agent-checker` key), or a fault the example's README names.
  The Server's log has the cause. An agent key expires: `expiresAt` in the answer that
  minted it says when.
- Every check arrives on the gateway's one key, and `RATE_LIMIT_GATE_CHECK` on the Server
  caps it, for each HTTP method apart behind Envoy. Over the limit, requests are refused
  with 429 `/problems/rate-limit-exceeded`, which reaches the client as a 403 behind NGINX.
- A browser's CORS preflight (`OPTIONS`) is a request like any other.
- The check is plain HTTP in these examples. Use TLS when the Server is across a network:
  the gate key travels on every check.
