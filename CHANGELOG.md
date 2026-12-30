# Changelog

This changelog tracks changes to the AGLedger installer (this repository) and, from v1.7.0 on, the server changes each release ships against.

Releases here are tagged to match the AGLedger server version they ship against.

## v4.2.0 - 2026-12-30

Scripts, Compose files, and Helm chart synced to AGLedger server v4.2.0.

`install.sh`, `upgrade.sh`, `restore.sh` and `helm-install.sh` say where the install stands after TERM, HUP or Ctrl-C, and a re-run after a stop at any step carries on from there. `backup.sh` never leaves a truncated archive under its name. `helm-install.sh` generates no secret over one the cluster already holds: against a release whose Secret lost its vault key it stops and prints the way back. `upgrade.sh` at the current version no longer answers "Nothing to do" over a worker that is stopped or runs another image.

`restore.sh` reads revocations through `DATABASE_URL_MIGRATE` when it is set, and its privilege refusal names that variable. A restore stopped during the load leaves the revocations it read beside the archives; the next run on the same archive replays them. An external-database restore needs `psql` on the host.

Preflight fails a vault signing key the key registry does not hold. A database migration is added (`006`), and the previous release runs against the new schema, so a rollback within 4.x needs no restore. The README says what a rollback past permits does to the gate and to older client libraries.

`examples/` gains four gateway examples for the gate check (Envoy, Traefik, NGINX, Caddy) with one walkthrough, `GATE.md`, and a conformance script. The ten recipes register their types through one shared script, and their setup scripts finish an interrupted run and keep what an operator set. The chart's NetworkPolicy names the private ranges on the database port.

Server changes in v4.2.0:

No routes are removed.

Permits: a Type that declares an `approval` block is a permit Type. A permit is a request for approval of one action, created with `POST /v1/records` and decided with the new `POST /v1/records/{id}/approve`, `/deny`, `/revoke` and `/redeem`; `GET /v1/records/{id}/permit-evidence` serves the signed entries. Approvers are keys holding `permits:approve`, a requester cannot approve its own request, and an approver can decide over A2A.

Gate check: `POST /v1/gate/check/{requestPath}` and the forward-auth entries `GET /v1/gate/forward-auth` and `/basic` answer a gateway's question before it forwards a request, under the policy read and written at `GET` and `PUT /v1/admin/gate/policy` or declared in the provisioning directory. A refused policy fails closed. The check refuses a credential in the query, a caller named twice, and a path an upstream could read differently.

Requests: a body member named `__proto__`, a NUL or a lone surrogate answers 400 naming the field. A UUID names one row in any letter case. `POST /v1/admin/agents` refuses a `displayName` with surrounding whitespace, a control character or a zero-width space, and a name in use answers 409 with the agent that holds it.

Records: a bulk create and an admin import share one schema-validation budget across their items; an item past it is refused by name and the earlier ones stand. A record response always carries `supersedesRecordId` and `supersededByCount`. A create, a dispute and a deadline are each decided, dated and answered by one database instant. The parent, root and dispute-status filters reach records projected from a federation peer.

Schemas: `GET /v1/schemas/{type}/template` carries the source's `defaultGateMode`. A gate expression reads the parent record only as `parent.<field>`.

Federation: the sender verifies a peer's acknowledgement signature before it reads the answer, and a leg whose acknowledgement does not verify reads `lastErrorReason: ack_signature_invalid`. A leg keeps 1000 characters of its last error.

Identity: `PATCH /v1/admin/trusted-issuers/{id}` takes `subjectAllowlistAdd` and `subjectAllowlistRemove`. An ephemeral cert is valid from 30 seconds before its mint.

OpenAPI: every operation carries one tag.

Dependency updates: Fastify 5.12.10 and `@fastify/rate-limit` 11.3.1.

## v4.1.0 - 2026-12-16

Scripts, Compose files, and Helm chart synced to AGLedger server v4.1.0.

The image runs on Node 26 (Red Hat `ubi10/nodejs-26-minimal`). Under `--permission`, Node 26 denies the network unless `--allow-net` is passed, so the image, the Compose files and the chart now pass it. A command or healthcheck override of your own that passes `--permission` needs `--allow-net` added. Use this release's install files with this release's image: the 4.0.0 files do not start it, and these files do not start an earlier release. `install.sh --version`, `upgrade.sh --version` and a restore that returns to an earlier release ask the target image first, and refuse before anything stops. Each process prints one `ExperimentalWarning` about the flag at start; it is expected.

The API NetworkPolicy admits the chart's `helm test` pod, which failed on a cluster whose CNI enforces NetworkPolicy. On Amazon EKS with network policy support on, a database on a private address needs an entry under `networkPolicy.extraEgress`; the install notes and `values.yaml` show it. `vault-dump.sh` prints a verifier command pinned to the major version that can read the chain. `smoke-test.sh` can run more than once against one Server.

The Compose monitoring profile runs Grafana 13.4.0, Prometheus v3.17.0 and `otel/opentelemetry-collector-contrib` 0.167.0. That collector no longer accepts the filter processor's `exclude` block; a collector config of your own needs the same edit the bundled one has. The bundled PostgreSQL pin is a rebuild of 18.7.

Server changes in v4.1.0:

No routes are added or removed, and there is no database migration.

Webhooks: each delivery is settled as it finishes and the next is fetched at once, so one slow endpoint no longer holds up the other subscriptions. When a subscription is paused, deactivated or has an open circuit breaker, its due deliveries move to its dead-letter queue together. Retries still waiting out their delay stay queued.

Requests: a JSON body that is not valid UTF-8 answers 400 `INVALID_JSON_BODY`, and a charset other than UTF-8 or a compressed body answers 415 `UNSUPPORTED_BODY_ENCODING`; the unreadable bytes used to be replaced. A body that stalls past the deadline answers 408 `REQUEST_BODY_TIMEOUT` instead of 503.

Records: the creation entry of a record with a completion phase signs `deadline`, `gateMode`, `maxSubmissions`, `maxRevisions`, `tolerance` and `enforcementOverrides`, with an explicit null where there is no limit. `GET /v1/records` with a guessed assignee parameter or an unknown status names `?actionable=true`.

OpenAPI: `requestBody.required` is false on the 22 operations that run without a body, 408, 413 and 415 are declared on the operations that take one, and a `typescript-fetch` client generated from the document compiles.

AWS Marketplace: a replica whose license check is refused because another replica holds the entitlement takes up that replica's answer. The Marketplace image is `linux/amd64` only.

Security updates: Fastify 5.12.9, undici 8.14.1, pg-boss 12.42.1 and qs 6.17.2. A stored pg-boss background migration that matches none of the installed release is refused and counted under `backgroundMigrations` on the system health routes.

## v4.0.0 - 2026-12-04

Scripts, Compose files, and Helm chart synced to AGLedger server v4.0.0.

4.0 signs with post-quantum keys by default. A new install generates an ML-DSA-87 vault key and an ML-DSA-87 federation key, or ES384 keys on a FIPS host, and every key is generated by the AGLedger image rather than host OpenSSL. An install upgrading from 3.x with an Ed25519 or ES256 vault key, or an Ed25519 federation key, must move that key to `VAULT_SIGNING_KEY_PREVIOUS` (or `AGLEDGER_FEDERATION_SIGNING_KEY_PREVIOUS`) and set a new key beside it; the old key then signs the handover to its successor. `install.sh`, `upgrade.sh` and `init` stop on a key the 4.0 Server would refuse before they change anything, and name the move. On Kubernetes the chart refuses such a key at render when it can see it, and the migration Job checks both keys in an init container, so a key left in place fails the release with nothing migrated. To move classical history onto a FIPS host, change the key and retire the old one before turning FIPS mode on.

The database records the `AGLEDGER_EXTERNAL_URL` it was first booted under, and `install.sh`, `upgrade.sh`, preflight and the chart refuse a changed value before any process stops. Change it through `POST /v1/admin/issuer/change`. Helm refuses an upgrade that changes the release's instance id unless `instanceIdChange.confirmedId` names the new value, and the api, worker and post-restore pods read a runtime ConfigMap Helm writes only after every hook passes. `backup.sh` and the chart's backup Jobs record each successful backup in the database, and the Server reports its age. `restore.sh` re-runs the post-restore step when the image it restores onto is 2.0.0 or 2.1.0. `helm-install.sh` takes `--image-tag` apart from the chart version. The Compose monitoring profile runs Grafana 13.3.2, and cosign 3.1.6 verifies the image.

An offline verifier of a 4.0 chain needs `@agledger/verify` 3.0.0 or later. Each published key states its own floor: 2.0.0 for Ed25519 and ES256 history.

Server changes in v4.0.0:

No routes are removed. `AGLEDGER_ALLOW_NON_DEFAULT_SIGNING_ALG` is no longer read; a process that finds it set logs a WARN. The Node floor is 24.6.0.

Signing: Ed25519 and ES256 vault keys verify history and sign key statements but no longer sign entries. A KMS vault key may be `ML_DSA_87`, `ECC_NIST_P384` or `ECC_NIST_P256`. Retiring a classical key under an ML-DSA key writes a history seal: the new key signs a Merkle root over the tip of every chain, so history written under the old key is held by a post-quantum signature (`GET /v1/audit-vault/history-seals`). `AGLEDGER_VAULT_SIGNING_CADENCE=batched` signs one batch head over many entries in place of one signature per entry. Agent certs bind ML-DSA or P-384 keys; an Ed25519 key is refused for a new cert. Licenses are ML-DSA-87 signed, ES384 on FIPS hosts, and Ed25519 and ES256 licenses keep verifying. The Server reads request heads up to 64 KiB to fit ML-DSA agent headers; a proxy in front needs the same.

New routes: `POST /v1/records/{id}/decline` (a performer hands work back), `POST /v1/records/{id}/performer-response` (a performer acknowledges or contests a notarize-only record), `PATCH /v1/schemas/{type}/versions/{version}/disable` and `/enable`, `GET /v1/admin/issuer` with `POST /v1/admin/issuer/change` and `/change/withdraw`, `GET /v1/admin/ephemeral-certs` and `POST /v1/admin/agents/{id}/revoke-certs`, `GET /v1/scitt/checkpoints` and `GET /v1/scitt/consistency-proof`, `GET /v1/audit-vault/history-seals` with its proof route, `GET /v1/audit-vault/schema-chain/export`, and on federation, peer pause, resume and resend, `GET /federation/v1/admin/legs`, `GET /federation/v1/admin/peers/{peerHubId}/records`, and dead-letter read and discard.

Records: a FAILED record can be cancelled. A dispute resolved OVERTURNED on a FULFILLED or REMEDIATED record moves it to FAILED with a HOLD Settlement Signal, and every Settlement Signal carries `supersedes`. A record's creation entry signs the schema registration its criteria were checked against. `AGLedger-On-Behalf-Of` is validated and sealed on every record, dispute and compliance write. Agents can write their own agent row under the new `agents:self` scope. An admin OIDC bearer authenticates on every route whose action admits an admin. Keys that authenticate under `API_KEY_SECRET_PREVIOUS` are rewritten to the current secret.

Migration 005 adds tables for SCITT tree heads, anchor reconciliation, history seals and batched signing, records the issuer on `server_identity`, and widens signature caps for post-quantum keys. Rollback without a restore holds within a major only: to go back to 3.0.0, restore the backup the upgrade takes.

## v3.0.0 - 2026-11-23

Scripts, Compose files, and Helm chart synced to AGLedger server v3.0.0.

`upgrade.sh` names the variables the new release no longer reads before it changes anything, and refuses an upgrade that would leave the Server without the signing key a retired secret source (SSM or Vault) held. A failure after `.env` names the new target says how to restore the previous version. `restore.sh` stops before the drop when it cannot read the previous database's revocations (`--skip-revocations` proceeds without them), refuses a database URL the image's driver would refuse before stopping anything, and a second restore from the same backup carries the revocations made since the first. `install.sh` refuses `--external-db` with no `DATABASE_URL` before writing anything and names each host port held by this install's own stack. The chart's backup Job connects with the Server's `DATABASE_URL` as libpq reads it, so `sslrootcert` or `uselibpqcompat` in the URL no longer fails every backup. The chart runs under the FIPS provider with `fips.enabled`, and refuses an Ed25519 key there at render. The Compose monitoring profile runs Grafana 13.3.1, Prometheus v3.16.0, Jaeger 2.23.0 and `otel/opentelemetry-collector-contrib` 0.165.0, and the bundled PostgreSQL pin carries 18.7.

The pharma GxP recipe gains a Part 11 signer variant (`oidc/`): a person signs the release under a cert from their identity provider login, sending `signatureMeaning`, and the Server seals their name and the meaning on the verdict.

Server changes in v3.0.0:

Removed routes and what does that work now: `POST /v1/admin/auth-cache/flush` (key changes already invalidate the cache on every process); `POST /v1/admin/schemas/cache/flush` (the schema cache load retries on its own); `POST /v1/admin/support-bundle/upload` (`GET /v1/admin/support-bundle` or `scripts/support-bundle.sh`, sent by the operator); `POST /v1/schemas/{type}/check-compatibility` (`POST /v1/schemas/preview`); `POST /v1/schemas/{type}/export` (`GET /v1/schemas/{type}/manifest` with `POST /v1/schemas/import`, or `GET /v1/schemas/{type}/versions/{version}` for a local type). A request to a removed route answers 404 naming the replacement.

The Server no longer fetches secrets from AWS SSM or HashiCorp Vault: every secret comes from its variable or its `<NAME>_FILE` sibling. Swagger UI is gone and `/docs` redirects to agledger.ai/api. `SECRETS_PROVIDER`, `SSM_PREFIX`, `SSM_PARAMETERS`, `VAULT_SECRET_PATH`, `AGLEDGER_SUPPORT_BUNDLE_URL` and `SWAGGER_UI_ENABLED` are no longer read, and a process that finds one logs a WARN naming where its job is done now.

New: `GET /v1/records/counts` counts the records the search filters list, grouped by up to two dimensions. `GET /v1/records/search` takes numeric bounds on `criteria` and `metadata`, `producedBy[key]` and `traceId`. A record and a completion take an optional signed `producedBy` (model, agent software, prompt and config digests). A record created with a W3C `metadata.traceparent` serves its `traceId`. A verdict sent with `signatureMeaning` is a person's electronic signature, and `GET /v1/records/{id}/audit-export?format=html` is the record's readable copy that shows it. `SIEM_START_AT` starts push export at an instant instead of the install's beginning. `work-context-v1` is seeded into every new Org.

Migration 004 adds columns and tables (`records.trace_id`, `produced_by` on records and completions, an Idempotency-Key lease, `compliance_exports.next_from`, `security_posture`), drops `ai_impact_assessments.overseer_name`, which nothing writes, and clears the unexpired ephemeral cert JWS values, which nothing reads. It takes its locks up front with NOWAIT retries, and records written before it get their `trace_id` from the worker afterwards in short batches.

A retried write whose first attempt committed answers 409 `IDEMPOTENT_WRITE_COMMITTED` with `refreshUrl`, and one still in flight answers 409 `IDEMPOTENCY_KEY_IN_FLIGHT` with `Retry-After`. A request arriving at shutdown answers 503 `SERVER_SHUTTING_DOWN`. A request head over the header limit answers 431 as an RFC 9457 problem. A delete refused by a RESTRICT key on PostgreSQL 18 answers 409 instead of 500. A federation peer drives only records it originated. SIEM push export treats a 3xx from the collector as a rejection. An AWS Marketplace Enterprise license is perpetual: an install License Manager has granted stays licensed after the contract ends.

## v2.2.0 - 2026-11-05

Scripts, Compose files, and Helm chart synced to AGLedger server v2.2.0.

`backup.sh` and the chart's backup Job record the cluster's 64-bit next transaction id (`next_xid`) in place of `wal_lsn`, which a server that does not report `pg_current_wal_lsn` (Aurora among them) left empty, so a restore from such a backup replayed no revocations. `restore.sh` runs any non-latest image tag the install records, a mirrored or `v`-prefixed one included, prints the failed revocation read under its WARN, and on a same-cluster restore reapplies the pg-boss default privileges as the runtime role. A failed external-database clock read in `backup.sh` names its cause: the CA the run used when the certificate does not verify, otherwise the libpq error.

`install.sh` runs on macOS (bash 3.2) past the external-database check, bounds its host port probe at 2 seconds, verifies the database against the CA the containers use, and pulls each image absent from the host on its own after a failed compose pull, refusing only an image that is neither present nor pullable. `init` masks a `DATABASE_URL` password given as a query parameter. The NetworkPolicy note `helm install` prints says the policy is enforced only where the cluster's CNI enforces NetworkPolicy. The bundled PostgreSQL pin moves to the current `postgres:18-alpine` index.

Server changes in v2.2.0:

Migration 003 adds `federation_key_statements`, a signed history of this Server's federation signing keys. A 2.1.0 pod runs against it for the length of a rollout and after a rollback. The history is served unauthenticated at `GET /.well-known/agledger-federation-keys.json`, so a receiver in another company can verify entries sealed under an earlier key. To change the federation key, boot the new `AGLEDGER_FEDERATION_SIGNING_KEY` with the old one in `AGLEDGER_FEDERATION_SIGNING_KEY_PREVIOUS`; holding only the old key's digest, set `AGLEDGER_FEDERATION_SIGNING_KEY_PREVIOUS_SPKI_SHA256`. Boot refuses a previous key that cannot sign the succession.

Co-sign counter-signatures and protocol acks are signed under their own domains (`agledger.federation.co-sign.v1`, `agledger.federation.ack.v1`). Co-sign between a 2.2.0 Server and an earlier peer fails in both directions until both run 2.2.0; their other federation legs keep working. A failed co-sign is recorded on the peer row and the leg. A 401 from a peer stays on the retry ladder instead of failing the record, since a re-handshake cures it.

A record with no completion phase serves `gateMode`, `maxRevisions` and `maxDisputes` as null on every record body and on `GET /v1/records/{id}/gate-status`. A principal-mode record whose type has no gate rules is held for the principal with one `GATE_HELD` entry and nothing evaluated. The signed `DISPUTE_EVIDENCE` entry carries `payloadHash`, and `GET /v1/records/{id}/audit-export?evidence=true` inlines each filed payload. An `OVERTURNED` dispute that re-renders the verdict as accept replaces `lastVerdictReason`.

A create that pins `contractVersion` to a DISABLED version is refused with 422 naming the version and the ACTIVE alternatives. `POST /v1/schemas` numbers a new version after the highest the type holds, so a type whose versions are all DISABLED no longer collides. The rationale on revision, accept, reject and verdict may be given as `notes`, `reason` or `message`; different texts under two names are refused. `SIEM_FORMAT` other than `ocsf` or `raw` refuses boot. `/openapi.json` validates as OpenAPI 3.0.3.

## v2.1.0 - 2026-10-22

Scripts, Compose files, and Helm chart synced to AGLedger server v2.1.0.

`backup.sh` and `restore.sh` verify an external database on `sslmode=verify-ca` or `verify-full` with the CA the Server verifies it with: `sslrootcert` from the URL, else `NODE_EXTRA_CA_CERTS` from `compose/.env`, read from the host or copied out of the Server image (the bundled AWS RDS and Aurora CA). On Kubernetes, with `config.nodeExtraCaCerts` set, the backup Job copies that CA into the dump container through a `database-ca` init container. A URL written as the install docs write it, with no `sslrootcert`, now connects where it was refused.

`install.sh` and `upgrade.sh` verify a custom image whose registry serves the release signature, as an `oras cp -r` mirror does, with the same keyless check the official image gets. `install.sh`'s advice for changing the signing algorithm moves the current key to `VAULT_SIGNING_KEY_PREVIOUS` before setting the new one. The image pins the RDS global CA bundle AWS serves since 2026-10-14, which adds the three sa-west-1 root CAs. The Compose monitoring profile runs `otel/opentelemetry-collector-contrib` 0.163.2.

Adds the pharma GxP example recipe: six contract types for a read-only complaint investigation and a batch record release held behind a deterministic precondition check and a QA signature.

Server changes in v2.1.0:

A record's `contractVersion` must name a registered version of its type, in the form `GET /v1/schemas/{type}/versions` lists it (`"1"`, `"2"`). A value that names none, such as `"v1"`, `"1.0"` or `"2024-Q1"`, is refused with 400 and the registered versions in `allowedValues`, where it used to bind the current version. This applies to `POST /v1/records`, each item of a bulk create, the A2A `create_record` intent and `POST /v1/admin/records/import`. Omit `contractVersion` to bind the current version.

Migration 002 only drops and adds indexes. A 2.0.0 pod runs against it for the length of a rollout and after a rollback.

`POST /v1/compliance/export` writes one read-transparency leaf per exported record under one `exportBatchId`, as `GET /v1/audit-vault/export` does, and its 201 carries the batch as `bulkExport`. On a receiving Server, the chain entry for an inbound federation message carries the message as the sender signed it (`payload.wire`), so the receiver's audit export proves what the publishing Server asserted to anyone holding its federation key.

`GET /v1/admin/system-health` and the support bundle report pg-boss background migrations as `backgroundMigrations`, and system health reports the V8 heap limit and degrades when under 15% of it is free. pg-boss warnings are counted in `agledger_pgboss_warnings_total` by type.

Gate expressions compare objects and arrays by structure: `==` and `contains()` no longer treat any two objects as equal. A delegation parent whose only open children are FAILED ones their principal can still revise waits on its performer. A refused bulk-create item carries the same `recoveryHint` and fields a single-record 400 does.

## v2.0.0 - 2026-10-05

Scripts, Compose files, and Helm chart synced to AGLedger server v2.0.0.

2.0 does not upgrade a 1.x install. `upgrade.sh` refuses an install whose recorded or running version is 1.x before it writes `.env`, takes a backup or stops anything, and `restore.sh --keep-version` refuses a 1.x archive before anything is stopped or dropped. On Helm with the bundled PostgreSQL, the 2.0 chart refuses to render over a release a 1.x chart installed, so `helm upgrade` fails before any pod is replaced; the check reads the release through `lookup`, which answers nothing under `helm template` or Argo CD. Install 2.0 as a new release against a new, empty database, and keep the 1.x database for the 1.x install that wrote it. After a refused upgrade, put the checkout back on the 1.x tree: a `docker compose` command run from the 2.0 tree starts 2.0 against the 1.x database.

The API and worker no longer connect as the database owner. On the bundled PostgreSQL they serve as `agledger_app`, and the migration runs as the owner and gives `agledger_app` its login from `AGLEDGER_APP_ROLE_PASSWORD` on every run. `install.sh` generates that password, and the chart derives it from the owner password. With an external database, put the owner in `DATABASE_URL_MIGRATE` and `agledger_app` in `DATABASE_URL`, and set `AGLEDGER_APP_ROLE_PASSWORD` where the migration runs. Preflight warns when the runtime role owns the audit chain, since an owner passes every privilege check and the chain's append-only revokes then bind nothing.

The installers print the vault signing key's pin (`sha256:` of its public key) and the verifier floor: anyone verifying a 2.0 chain offline needs `@agledger/verify` 2.0.0 or later, and passes the pin as `--trust-anchor`. `install.sh` and `upgrade.sh` stop on an `API_KEY_SECRET` or `WEBHOOK_ENCRYPTION_KEY` the Server would refuse in production before pulling images.

On Kubernetes, `instanceId` (`AGLEDGER_INSTANCE_ID`) is generated on install and kept across upgrades. `serviceAccount.automountToken` defaults to false, so no pod the chart creates mounts a Kubernetes API token. Each `networkPolicy.ingressFrom` entry needs a `namespaceSelector` beside its pod label, and `networkPolicy.extraEgress` opens api and worker egress to anything beyond the shipped rules, such as an anchor store that is not public S3. A `postRestore` CronJob, which never fires on its own, runs the post-restore steps in the api image on a cluster. On the bundled PostgreSQL the migrate Job's name carries a hash of its rendered spec, so Argo CD and Flux migrate on a new image. `helm-install.sh` waits for the worker as well as the api, refuses a bundled install on a cluster with no default StorageClass, and keeps the release's image tag on a re-run without `--version`.

The bundled PostgreSQL image is pinned by digest, the same reference in Compose, the chart and the backup fallback. `backup.sh` writes its archive under umask 077.

The alert rules grow from 43 to 56. New alerts cover chain writes refused after a detected rewind (`AGLedgerChainWritesRefused`), entries signed outside their key's window (`AGLedgerVaultKeyWindowViolation`), anchors not landing and checkpoints falling behind, dead-lettered webhooks and subscriptions that deliver nothing, federation deliveries given up, stuck disputes, failing trusted-issuer JWKS fetches, provisioning errors and a downed cache-invalidation listener. The rules assume the direct `/metrics` scrape.

Adds two example recipes: `agent-drift`, an ops loop over `GET /v1/agents/drift`, and an OIDC workload-identity variant of `insurance`.

Server changes in v2.0.0:

2.0 does not upgrade a 1.x database in place. The schema ships as a single baseline, `001_consolidated.sql`, and the migration runner refuses a database a 1.x release migrated before it applies anything, exiting 65 and saying to install against a new, empty database: point `DATABASE_URL` (and `DATABASE_URL_MIGRATE` and `DATABASE_URL_DIRECT` where set) at one, or start the bundled PostgreSQL from a fresh data volume. A 1.x backup restored onto 2.0 by any route is refused the same way. The API and worker refuse to start against a database that has not applied every migration their image ships.

Chains, vault dumps and audit exports from a 2.0 Server verify with `@agledger/verify` 2.0.0 or later. Each key at `GET /v1/verification-keys` publishes the floor as `minVerifierVersion`.

A vault signing key is trusted only through signed key statements that link it to a key a process holds outside the database: `VAULT_SIGNING_KEY`, the KMS key, its predecessor, or a `VAULT_TRUST_ANCHORS` pin. A key row the runtime database role inserts verifies no entry and is published on no key surface. To stage a new key, set `VAULT_SIGNING_KEY_PREVIOUS` (or `VAULT_SIGNING_KEY_PREVIOUS_KMS_ARN`) to the running key, which signs the succession. `VAULT_DISTRUSTED_KEYS` lists the pins of keys that leaked, each optionally with the instant from which what it signs counts for nothing. A forced retirement revokes every unexpired ephemeral cert the key minted and reports `revokedCertCount`.

Error bodies carry `detail` as the one human-readable field. `message`, which repeated it, is gone from every Problem Details response, along with `migratedTo`, `docs` and `signInputTemplate`; the JSON-RPC `error.message` on `/a2a` stays. A body 400 lists every independent violation rather than the first.

Vocabulary 1.7.0 removed is now refused rather than translated: an `escalated` dispute action, a `tier` field or a `PENDING_ARBITRATION` state fails body validation, and a provisioning file naming `commissionSourceField` fails as an unknown key. The nine routes 1.7.0 retired and `GET /v1/records/summary` no longer answer 410 with a pointer; they get the ordinary 400 or 404. Use `GET /v1/records/search` in place of the summary. `GET /v1/events` refuses `eventType=record.settled`.

Adds `DELETE /v1/webhooks/{webhookId}/dlq/{dlqId}` and `DELETE /v1/admin/webhook-dlq/{dlqId}`, which discard a dead-lettered delivery without delivering it; on an inactive subscription this is the only way to clear an entry. `DELETE /v1/webhooks/{webhookId}` answers 200 naming the dead letters the subscription still holds, where it answered 204. The webhook ping response carries `statusCode` and `durationMs` without the `httpStatus` and `latencyMs` twins. Record reads take `?view=compact`, which drops top-level nulls and trims `nextSteps`.

Keyset listings page by `nextCursor` alone and refuse `?offset=`. The agent card is served at `/.well-known/agent-card.json` only; `/.well-known/agent.json` is gone. `/a2a` answers the A2A 1.0 PascalCase methods and the A2A 0.3 slash-separated methods, and an `a2a.`-prefixed name such as `a2a.SendMessage` is METHOD_NOT_FOUND. A2A `ListTasks` filters on `status` only.

Opening, adding evidence to, withdrawing and resolving a dispute require the new `disputes:write` scope, which `agent-full` and `admin-standard` carry and `admin-observer` and `agent-readonly` do not. An IdP that asserts an explicit scope list through a trusted issuer must add it.

Federation messages are signed addressed to the receiving Server under `agledger.federation.v2` and require the `X-AGLedger-Recipient-Hub-Id` header. The v1 sign input is neither built nor accepted, so a 2.0 Server does not federate with a 1.x one. Every federation body requires `schemaRef`.

`RATE_LIMIT_AUTH_FAILURES` (default 60, 0 turns it off) caps the refused credentials one source address, or one IPv6 /64, may present per window before its credentialed requests get 429 with no lookup; a credential that already verified from that address is not held back. `/a2a` is limited in operations rather than requests, 200 a minute by default with a batch of N costing N, set by `RATE_LIMIT_A2A_OPS`, and each state-changing action also spends its REST route's cap. `RATE_LIMIT_EXEMPT_IPS` takes CIDR blocks. Self-service API key rotation never extends a key's expiry.

Production refuses an `API_KEY_SECRET` or `WEBHOOK_ENCRYPTION_KEY` shorter than 32 characters or equal to the development fallback. A numeric setting that is not a whole number in its stated range refuses boot, naming the variable, where it fell back to the default. A malformed `SSRF_ALLOW_CIDRS` stops boot, and loopback, unspecified and cloud metadata addresses are refused whatever it says. `SIEM_HTTP_URL` and `AGLEDGER_SUPPORT_BUNDLE_URL` refuse only cloud metadata, so a loopback or private-range collector needs no `SSRF_ALLOW_CIDRS` entry. `TRUST_PROXY=true` boots with a warning that clients can forge their address. Removes `AGLEDGER_LAUNCH_FROZEN` and `AGLEDGER_FEDERATION_SCHEMA_REF_POLICY`.

The image trusts the current AWS RDS global CA bundle, which adds the me-west-1 root CAs.

## v1.8.0 - 2026-09-22

Scripts, Compose files, and Helm chart synced to AGLedger server v1.8.0.

Compose keeps Prometheus series on a named `prometheus-data` volume, bounded at 30 days or 10 GB, so they survive `docker compose down`. The first start on this version begins an empty Prometheus store: the previous store sits on an anonymous volume the new mount no longer reads. Grafana dashboards and the chain are unaffected.

Every shipped alert links to a runbook section in `monitoring/runbooks.md`, and a new `agledger-targets` rule group covers a process that stops being scraped, a failing scrape, restarts and event-loop lag. On Kubernetes, `monitoring.prometheusRule.overrides` retunes a named alert's severity, `for`, `keep_firing_for` or `expr` without forking the file, `monitoring.prometheusRule.runbookUrl` rebases the runbook links, and `config.otelExporterOtlpEndpoint` enables tracing and opens egress to the collector. Dashboards read through `datasource` and `job` variables.

Every release publishes a signed offline-verification bundle, and an air-gapped install verifies a release from bundles carried into the enclave with no registry and no Rekor. `helm-install.sh` takes a chart and an image override, so the guided path works against a mirror. `AGLEDGER_REQUIRE_VERIFY` refuses a mirrored image and outranks `AGLEDGER_SKIP_VERIFY`.

Server changes in v1.8.0:

Staging a vault signing key now activates it beside the keys already active, and retiring one is a separate admin step at `POST /v1/admin/vault/signing-keys/{keyId}/retire`. More than one key can be active at once during a rolling key change, so a consumer of `GET /v1/verification-keys` resolves by `keyId` rather than taking the active one. A process whose key reads retired stops signing, answers 503 on `/health/ready`, and on the worker stops consuming jobs.

The vault signing key can live in AWS KMS: set `VAULT_SIGNING_KEY_KMS_ARN` and no key material is held by the Server. A Sign that fails rolls its write back and answers 503, and repeated failures close a gate that the key watch reopens.

Adds `GET /v1/admin/vault/rewind`, `POST /v1/admin/vault/rewind/acknowledge` and `POST /v1/admin/vault/anchors/reconcile`. External anchors now catch a database that has been rolled back behind a position it already anchored, and the chain refuses writes until an operator acknowledges the rewind.

Removes `environment` from the api-key create body, the create response and the key listing: a live-or-test label on a row in one Server's own database named nothing the engine read. Removes `previousKeyId` from the signing-key rotate response, which no longer describes what rotation does.

A database outage answers 503 naming the dependency, on every door the API serves, rather than a generic error.

The SIEM feed validates against OCSF 1.4.0 and gains an HTTP push sink: `SIEM_HTTP_URL` with `SIEM_HTTP_MODE` of `ndjson` or `hec` for Splunk HEC. A collector that rejects the request is told apart from one that is down, and the file sink follows a logrotate rename-and-create rotation.

`DATABASE_URL_DIRECT` carries LISTEN, the session advisory locks and migrations, so the transactional pool can run through a connection pooler in transaction mode. `WEBHOOK_ENCRYPTION_KEY_PREVIOUS` lets a webhook secret stored under a previous encryption key keep delivering while it is re-encrypted under the current one. `RATE_LIMIT_POST_RECORDS` and `RATE_LIMIT_POST_RECORDS_BULK` make those two caps configurable.

A receiver or peer that answers with `Retry-After` gets the next attempt at the instant it named, and a rate limit no longer walks a healthy subscription to an open circuit breaker.

Migration 008 repairs signing-key activation windows that opened after the entries they cover, and from this release only the retirement path may retire a key. Rolling back to 1.7.0 after a key change leaves that pod logging a warning with a cold verification-key cache; it keeps serving and keeps publishing its keys.

## v1.7.0 - 2026-09-12

Scripts, Compose files, and Helm chart synced to AGLedger server v1.7.0.

Server changes in v1.7.0:

Removes commission tracking: the engine no longer accepts `commissionPct` on a record or `commissionSourceField` on a registered type, and no longer computes or returns `commissionAmount`.

Removes nine routes and answers each with a 410 naming its replacement: counter-proposal (`POST /v1/records/{id}/counter-propose`, `POST /v1/records/{id}/accept-counter`), the dispute tier ladder (`POST /v1/records/{recordId}/dispute/escalate`), agent reputation (`GET /v1/agents/{agentId}/reputation`, `GET /v1/agents/{agentId}/reputation/{type}`, `GET /federation/v1/agents/{agentId}/reputation`, `POST /federation/v1/reputation/contribute`), and the peer agent directory (`POST /federation/v1/peer/agent-sync`, `POST /federation/v1/admin/peers/{peerHubId}/resync`).

Adds agent drift (`GET /v1/agents/drift`, `GET /v1/agents/{agentId}/drift`) in place of the removed reputation score, `POST /v1/disputes/{id}/resolve`, and `POST /v1/admin/agents/{id}/reactivate` and `POST /v1/admin/orgs/{id}/reactivate`.

`/v1/events`, SIEM polling and `GET /v1/agents/{agentId}/history` project record status at read time, including for rows written before this upgrade: `DRAFT` and `REGISTERED` read as `CREATED`, `COMPLETION_ACCEPTED` and `PENDING_VERDICT` read as `PROCESSING`, `COMPLETION_INVALID` reads as `ACTIVE`, `VERDICT_REJECTED` reads as `FAILED`, `TIMED_OUT` reads as `EXPIRED`, and both cancel states read as `CANCELLED` with the distinction carried in `terminalReason`. Migration 007 takes exclusive locks on the record tables and wants a maintenance window.

## v1.6.0 - 2026-08-29

Scripts, Compose files, and Helm chart synced to AGLedger server v1.6.0.


## v1.5.0 - 2026-08-21

Scripts, Compose files, and Helm chart synced to AGLedger server v1.5.0.


- New horizontal recipe: `examples/recipes/work-context/` (Agent Work Context). Durable work state for AI agents: signed checkpoint records under a root, schema-enforced supersedes lineage, cold-start resume/handoff, a client-side lineage checker, and an importable manifest (publisher `agledger-recipes`) alongside the `register.sh` path. Validated against a live v1.4.0 Compose install.

## v1.4.0 - 2026-08-09

Scripts, Compose files, and Helm chart synced to AGLedger server v1.4.0.


## v1.3.4 - 2026-07-27

Scripts, Compose files, and Helm chart synced to AGLedger server v1.3.4.


## v1.3.3 - 2026-07-18

Scripts, Compose files, and Helm chart synced to AGLedger server v1.3.3.


- Removed the telemetry-heartbeat references from the installer text (`install.sh` banner, `SECURITY.md`, `air-gap/README.md`, `README.md`, `compose/.env.example`). There is no telemetry and no phone-home; the earlier text described placeholder scaffolding that has been removed from the server. Ships in the binary with the next server release.

## v1.3.2 - 2026-07-13

Scripts, Compose files, and Helm chart synced to AGLedger server v1.3.2.


## v1.2.0 - 2026-07-04

Scripts, Compose files, and Helm chart synced to AGLedger server v1.2.0.


## v1.1.0 - 2026-06-25

Scripts, Compose files, and Helm chart synced to AGLedger server v1.1.0.


## v1.0.3 - 2026-06-22

Scripts, Compose files, and Helm chart synced to AGLedger server v1.0.3.


## v1.0.2 - 2026-06-11

Scripts, Compose files, and Helm chart synced to AGLedger server v1.0.2.


## v1.0.1 - 2026-06-11

Scripts, Compose files, and Helm chart synced to AGLedger server v1.0.1.


## v1.0.0 - 2026-06-08

Scripts, Compose files, and Helm chart synced to AGLedger server v1.0.0.


## v0.27.9 - 2026-06-08

Scripts, Compose files, and Helm chart synced to AGLedger server v0.27.9.


## v0.27.8 - 2026-06-08

Scripts, Compose files, and Helm chart synced to AGLedger server v0.27.8.


## v0.27.7 - 2026-06-06

Scripts, Compose files, and Helm chart synced to AGLedger server v0.27.7.


## v0.27.6 - 2026-06-04

Scripts, Compose files, and Helm chart synced to AGLedger server v0.27.6.


## v0.27.5 - 2026-06-04

Scripts, Compose files, and Helm chart synced to AGLedger server v0.27.5.


## v0.27.2 - 2026-06-03

Scripts, Compose files, and Helm chart synced to AGLedger server v0.27.2.


## v0.27.1 - 2026-06-02

Scripts, Compose files, and Helm chart synced to AGLedger server v0.27.1.


## v0.27.0 - 2026-06-02

Scripts, Compose files, and Helm chart synced to AGLedger server v0.27.0.


## v0.26.5 - 2026-05-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.26.5.


## v0.26.4 - 2026-05-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.26.4.


## v0.26.3 - 2026-05-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.26.3.


## v0.26.2 - 2026-05-28

Scripts, Compose files, and Helm chart synced to AGLedger server v0.26.2.


## v0.26.1 - 2026-05-27

Scripts, Compose files, and Helm chart synced to AGLedger server v0.26.1.


## v0.26.0 - 2026-05-27

Scripts, Compose files, and Helm chart synced to AGLedger server v0.26.0.


## v0.25.5 - 2026-05-27

Scripts, Compose files, and Helm chart synced to AGLedger server v0.25.5.


## v0.25.4 - 2026-05-26

Scripts, Compose files, and Helm chart synced to AGLedger server v0.25.4.


## v0.25.3 - 2026-05-25

Scripts, Compose files, and Helm chart synced to AGLedger server v0.25.3.


## v0.25.2 - 2026-05-25

Scripts, Compose files, and Helm chart synced to AGLedger server v0.25.2.


## v0.25.1 - 2026-05-24

Scripts, Compose files, and Helm chart synced to AGLedger server v0.25.1.


## v0.25.0 - 2026-05-24

Scripts, Compose files, and Helm chart synced to AGLedger server v0.25.0.


## v0.24.1 - 2026-05-22

Scripts, Compose files, and Helm chart synced to AGLedger server v0.24.1.


## v0.24.0 - 2026-05-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.24.0.


## v0.23.9 - 2026-05-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.9.


## v0.23.8 - 2026-05-20

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.8.


## v0.23.7 - 2026-05-20

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.7.


## v0.23.5 - 2026-05-20

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.5.


## v0.23.4 - 2026-05-19

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.4.


## v0.23.3 - 2026-05-19

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.3.


## v0.23.2 - 2026-05-19

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.2.


## v0.23.1 - 2026-05-19

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.1.


## v0.23.0 - 2026-05-19

Scripts, Compose files, and Helm chart synced to AGLedger server v0.23.0.


## v0.22.36 - 2026-05-18

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.36.


## v0.22.34 - 2026-05-18

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.34.


## v0.22.33 - 2026-05-18

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.33.


## v0.22.32 - 2026-05-16

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.32.


## v0.22.31 - 2026-05-11

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.31.


## v0.22.30 - 2026-05-09

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.30.


## v0.22.29 - 2026-05-09

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.29.


## v0.22.28 - 2026-05-09

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.28.


## v0.22.27 - 2026-05-08

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.27.


## v0.22.26 - 2026-05-08

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.26.


## v0.22.25 - 2026-05-07

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.25.


## v0.22.24 - 2026-05-07

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.24.


## v0.22.23 - 2026-05-07

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.23.


## v0.22.22 - 2026-05-07

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.22.


## v0.22.20 - 2026-05-06

Scripts, Compose files, and Helm chart synced to AGLedger server vv0.22.20.


## v0.22.19 - 2026-05-06

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.19.


## v0.22.18 - 2026-05-02

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.18.


## v0.22.17 - 2026-05-01

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.17.


## v0.22.15 - 2026-05-01

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.15.


## v0.22.14 - 2026-05-01

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.14.


## v0.22.13 - 2026-05-01

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.13.


## v0.22.12 - 2026-05-01

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.12.


## v0.22.11 - 2026-04-30

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.11.


## v0.22.10 - 2026-04-30

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.10.


## v0.22.9 - 2026-04-30

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.9.


## v0.22.8 - 2026-04-30

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.8.


## v0.22.7 - 2026-04-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.7.


## v0.22.6 - 2026-04-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.6.


## v0.22.5 - 2026-04-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.5.


## v0.22.4 - 2026-04-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.4.


## v0.22.3 - 2026-04-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.3.


## v0.22.1 - 2026-04-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.1.


## v0.22.0 - 2026-04-29

Scripts, Compose files, and Helm chart synced to AGLedger server v0.22.0.


## v0.21.7 - 2026-04-28

Scripts, Compose files, and Helm chart synced to AGLedger server v0.21.7.


## v0.21.6 - 2026-04-28

Scripts, Compose files, and Helm chart synced to AGLedger server v0.21.6.


## v0.21.5 - 2026-04-27

Scripts, Compose files, and Helm chart synced to AGLedger server v0.21.5.


## v0.21.4 - 2026-04-27

Scripts, Compose files, and Helm chart synced to AGLedger server v0.21.4.


## v0.21.3 - 2026-04-27

Scripts, Compose files, and Helm chart synced to AGLedger server v0.21.3.


## v0.21.2 - 2026-04-25

Scripts, Compose files, and Helm chart synced to AGLedger server v0.21.2.


## v0.21.1 - 2026-04-25

Scripts, Compose files, and Helm chart synced to AGLedger server v0.21.1.


## v0.20.4 - 2026-04-24

Scripts, Compose files, and Helm chart synced to AGLedger server v0.20.4.


## v0.20.3 - 2026-04-24

Scripts, Compose files, and Helm chart synced to AGLedger server v0.20.3.


## v0.20.2 - 2026-04-23

Scripts, Compose files, and Helm chart synced to AGLedger server v0.20.2.


## v0.20.1 - 2026-04-23

Scripts, Compose files, and Helm chart synced to AGLedger server v0.20.1.


## v0.20.0 - 2026-04-23

Scripts, Compose files, and Helm chart synced to AGLedger server v0.20.0.


## v0.19.26 - 2026-04-22

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.26.


## v0.19.25 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.25.


## v0.19.24 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.24.


## v0.19.23 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.23.


## v0.19.22 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.22.


## v0.19.21 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.21.


## v0.19.20 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.20.


## v0.19.19 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.19.


## v0.19.18 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.18.


## v0.19.17 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.17.


## v0.19.16 - 2026-04-21

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.16.


## v0.19.15 - 2026-04-20

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.15.


## v0.19.14 - 2026-04-20

Scripts, Compose files, and Helm chart synced to AGLedger server v0.19.14.


- Initial public release. Install scripts, Compose files and the Helm chart moved into this repository.
- `install.sh` resolves the default version from the live Docker Hub tag list rather than a hardcoded string, so fresh clones always install the current stable release.
