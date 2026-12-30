# Provisioning Examples

Example YAML configuration files for AGLedger's provisioning directory feature. These files demonstrate how to declare orgs, agents, webhooks, custom contract schemas, and gate policies as code.

## Usage

1. Copy this directory to your desired location:

   ```bash
   cp -r examples/provisioning/ /etc/agledger/provisioning/
   ```

2. Customize the YAML files for your environment.

3. Set the `PROVISIONING_CONFIG_PATH` environment variable:

   ```bash
   export PROVISIONING_CONFIG_PATH=/etc/agledger/provisioning
   ```

4. Start AGLedger. The provisioning directory is read at startup. Resources with `managed_by = 'provisioning'` are reconciled on each boot.

## The org

A Server runs one org. When `orgs/` declares exactly one, first boot creates the org under that name (in place of `AGLEDGER_DEFAULT_ORG_NAME`) and provisioning manages it from then on. If the org file fails to load on first boot (an unset `${VAR}`, say), the org is not created until a reconcile loads it, so the name cannot be decided by a file that did not load. On a Server whose org already exists and is not yet managed, declare it under its existing name, read from `GET /v1/admin/orgs`, and the next reconcile takes it over with its config, inline agents and keys. A deactivated org is not taken over; reactivate it first.

An org entry under any other name is refused rather than created as a second org. The error names the org the Server holds. An org cannot be renamed from YAML.

An install that already runs two orgs (the bootstrapped one and one provisioning created beside it) keeps both, and provisioning keeps managing its own. If nothing uses the bootstrapped one, retire it with `POST /v1/admin/orgs/{id}/deactivate`.

## Hot Reload

Reload without restarting by sending `SIGHUP` or calling:

```
POST /v1/admin/provisioning/reload
```

## Dry Run

Preview what would change without applying:

```bash
export PROVISIONING_DRY_RUN=true
```

## Environment Variable Substitution

All string values in YAML files support `${VAR}` and `${VAR:-default}` syntax. Substitution runs on parsed YAML values (not raw text), so env var contents cannot inject YAML structure.

```yaml
url: ${WEBHOOK_URL}                          # required, fails if unset
displayName: ${AGENT_NAME:-My Agent}         # with default
secret: ${WEBHOOK_HMAC_SECRET}               # HMAC webhook shared secret
```

A bare `${VAR}` with no default is a **hard parse error** when the variable is
unset, and it fails the whole file: every resource in it is skipped, the rest of
the run continues, and the Server boots reporting "Provisioning completed with
errors". Use `${VAR:-default}` wherever a sensible default exists, and check
`GET /v1/admin/provisioning/status` after a config change: it reports the failed
files under `loadErrors`.

Secrets referenced this way must be present in the pod environment. With the
Helm chart, inject them via `extraEnv` / `extraEnvFrom` (see values.yaml), e.g.
a `secretKeyRef` to an operator-managed Secret, rather than committing the
value to YAML. The engine's own keys (`API_KEY_SECRET`, `VAULT_SIGNING_KEY`, …)
are blocked from substitution.

## API keys

Each `apiKeys[]` entry under an org or an agent provisions one `api_keys` row,
keyed on its `label`. There are two shapes.

A provisioned key carries the same lifetime every other mint door gives:
`API_KEY_DEFAULT_LIFETIME_SECONDS`, 90 days unless the install changes it.
Every reconcile (a boot, a SIGHUP, or `POST /v1/admin/provisioning/reload`)
pushes that window forward on the keys it manages, with the material unchanged,
so reconcile at least as often as the lifetime or set the knob to `0`. A key
that does lapse is revived by the next reconcile rather than re-minted. Keys
that predate the install having a default keep no expiry; the reconciler never
adds one to them.

**Supply the material (recommended for GitOps).** Set `apiKey` to an env-var
reference and the reconciler stores only the HMAC hash of the value:

```yaml
apiKeys:
  - role: admin
    label: gitops-admin-key
    scopeProfile: admin-iac
    apiKey: ${ACME_INTEGRATION_KEY}
```

The key then already exists in your secret store (External Secrets, a sealed
Secret, `extraEnv` / `extraEnvFrom` on the chart) before the Server boots, so
nothing has to be captured out of a response. The same value on the next boot is
a no-change: no re-mint, and no new `ADMIN_KEY_CREATED` audit entry.

Three rules govern supplied material.

**Each entry needs its own value.** `api_keys.key_hash` is UNIQUE, so two
entries referencing one env var (an org key and its inline agent key, say)
cannot both exist. The reconciler reports that as a per-entry error naming the
entry, and provisions the rest of the org normally. Disabling a key does not
release its value for reuse either: a rotation has to introduce new material.

**The value is trimmed, and may not contain whitespace inside it.** A leading
byte-order mark and surrounding whitespace are stripped before hashing, exactly
as the `Authorization: Bearer` parser strips them, so a value that reached the
environment through `kubectl create secret --from-file` (or any `$(cat
key.txt)`) still works with its trailing newline. A value with whitespace in the
middle is refused at load time: it would hash and store fine and could then
never be presented in a bearer header.

**Provisioning never rotates key material in place.** Changing the referenced
value is reported as a reconcile error rather than applied silently. Across an
`API_KEY_SECRET` rotation, a supplied key whose stored hash is still the
`API_KEY_SECRET_PREVIOUS` one is rewritten under the new `API_KEY_SECRET` on the
next reload, so it no longer depends on the previous secret. A hash that matches
neither secret, because `API_KEY_SECRET` rotated past `API_KEY_SECRET_PREVIOUS`,
is reported as a reconcile error: from the row's point of view that is the same
situation as a changed value, and the stored hash is dead to the auth hook too.
Either way: disable the existing key (`PATCH /v1/admin/api-keys/{keyId}` with
`isActive: false`) and reload, or declare new material under a new label.

**Let the Server mint one.** Omit `apiKey` and the reconciler generates a random
key. The plaintext is returned in the `POST /v1/admin/provisioning/reload`
response body, under `apiKeys.generated[].apiKey`, and on that one surface only:

```json
{
  "apiKeys": {
    "created": 1,
    "skipped": 0,
    "generated": [
      {
        "ownerName": "Default",
        "ownerType": "org",
        "label": "primary-api-key",
        "keyId": "019603f1-6a1c-7c9a-9c1e-4f2b8a7d5e30",
        "source": "generated",
        "apiKey": "agl_adm_..."
      }
    ]
  }
}
```

**That readout is one-shot.** The plaintext is never written to the log and
cannot be retrieved afterwards. A boot or SIGHUP reload logs the key id, owner
and label only, so a key minted at startup has no readout at all: mint through
the reload endpoint when you need the value, or supply the material yourself. If
you lose it, disable the key and reload to mint another.

This is why the shipped `orgs/example.yaml` and `agents/example.yaml` declare no
keys. Both shapes are there, commented, with the env var to set for the first
and the reload call to make for the second. Copying the starter directory
verbatim provisions the org and the agents and no credential, so a first boot
cannot leave you holding an admin key nobody can read.

## Kubernetes ConfigMap

Mount the provisioning directory as a ConfigMap. Only the subdirectories
below are read, and a ConfigMap key cannot contain `/`. The key names the file;
`items[].path` puts it in its subdirectory. A file mounted at the provisioning
root instead is never opened, and the Server starts with nothing provisioned:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: agledger-provisioning
data:
  my-org.yaml: |
    orgs:
      - name: My Org
```

> Using the AGLedger Helm chart? Don't hand-roll the ConfigMap: declare
> provisioning content under `provisioning.*` in values.yaml; the chart renders
> and mounts it for you.

Then in your Deployment or Helm values:

```yaml
env:
  - name: PROVISIONING_CONFIG_PATH
    value: /etc/agledger/provisioning

volumeMounts:
  - name: provisioning
    mountPath: /etc/agledger/provisioning

volumes:
  - name: provisioning
    configMap:
      name: agledger-provisioning
      items:
        # `path` is what creates the subdirectory. Without it the file lands at
        # /etc/agledger/provisioning/my-org.yaml, which nothing reads.
        - key: my-org.yaml
          path: orgs/my-org.yaml
```

## Directory Structure

```
provisioning/
  orgs/                  # Org definitions with inline agents and API keys
  agents/                # Standalone agent definitions (reference their org by name)
  webhooks/              # Webhook subscriptions (reference orgs/agents by name)
  schemas/               # Custom contract type schemas (inline or file references)
  gate-policies/         # Which requests an API gateway holds for an approval, one entry per org
  trusted-issuers.yaml   # IdP trust anchors, at the provisioning root
```

`trusted-issuers.yaml` is read by its own loader, from either the provisioning
root (shown above, and what Docker Compose and bare-metal installs use) or
`trusted-issuers/trusted-issuers.yaml`, which is where the Helm chart projects
it: a ConfigMap mounted into a single file through `subPath` never receives an
update, so an edit could not reach a running pod, while a directory mount is
refreshed in place. The file name is the same either way. It is also the only
config-as-code door to `autoProvisionAgents`. A minimal entry:

```yaml
trusted_issuers:
  - issuerUrl: https://login.microsoftonline.com/TENANT/v2.0
    expectedAudience: agledger
    # Which doors this anchor serves: agent (the cert exchange), admin (the
    # SSO bearer on /v1/admin/* and the /v1 governance routes), principal (the
    # AGLedger-On-Behalf-Of header), or
    # any, which is the default and serves all three.
    appliesTo: agent
    orgId: 018f2b6c-1234-7abc-8def-0123456789ab
    # jwksUri is auto-discovered from the issuer's OIDC well-known when omitted.
    claimMapping:
      scopes: agledger_scopes
    # Create an agent on first exchange for a subject we have not seen.
    # Requires orgId: a global row names an IdP but no tenant, so there is no
    # answer to which org a new agent would belong to.
    autoProvisionAgents: true
    autoProvisionScopeProfile: agent-full
    autoProvisionMaxAgents: 50
    # The exact `sub` values this row admits. Omit it, or write null, to admit
    # every subject the IdP will issue a token for. With autoProvisionAgents on
    # this list is what stops an IdP-side assignment mistake from creating an
    # agent here: a verified token whose subject is not listed is refused with
    # 401 and reason `subject_not_allowlisted` instead.
    subjectAllowlist:
      - 11111111-2222-3333-4444-555555555555
```

The two remaining keys bound how a token may be presented:

- `subjectAllowlist` (list of strings, or null, default null): the exact `sub`
  values this row admits, compared as whole strings. Which subject is compared
  depends on the door the row serves: the admin bearer's own `sub`, the
  exchanging workload's `sub` at `POST /v1/auth/oidc/cert`, and the delegation
  token's `sub` (the principal acted for, never `act.sub`) on the
  `AGLedger-On-Behalf-Of` header. An `appliesTo: any` row serves all three, so
  one list gates all three: split the row per `appliesTo` before adding a list
  only one door should carry. Narrowing the list stops the next cert exchange
  and does not revoke certs already minted, which run to their own `expiresAt`;
  `POST /v1/admin/trusted-issuers/{id}/revoke-certs` ends the live ones.
- `jtiSingleUse` (boolean, default false): accept each admin bearer's token id
  once, across every replica, and refuse a second presentation with 401 and
  reason `jti_replayed`. Set it when the client mints a token per request, such
  as a per-call `client_credentials` grant against Okta or Keycloak; leave it
  off for a polling dashboard holding one token for a session, for a
  quota-limited grant, and for a projected Kubernetes service-account token,
  which the kubelet rewrites only at 80 percent of its TTL (about 48 minutes on
  the 1h default), so a pod re-presents one token for that whole window.

  The id is the `jti` claim, or the claim named under the `claimMapping`
  logical name `jti`; the standard `jti` wins when the token carries both.
  Okta and Keycloak mint `jti` by default. Entra ID mints none on an access or
  an ID token and has no setting that adds one; it mints `uti`, documented as
  the equivalent and unique per token, so an Entra row writes
  `claimMapping: { jti: uti }`. Auth0's default access-token profile mints
  neither: switch that API to the RFC 9068 profile, which mints a `jti`, or
  leave the flag off and accept a reusable bearer. A Google service-account ID
  token carries no per-token id under any name and cannot be made single use.

  The flag governs the admin bearer alone, but the id it reads is shared.
  `POST /v1/auth/oidc/cert` is single use per token id whatever the flag says
  and resolves the id the same way, so a `jti` entry in `claimMapping` makes
  that door single use per the mapped claim too. A token resolving no id is
  exchangeable repeatedly there, and an empty resolved id is refused with a
  400 rather than stored.

  A token with no id at all is admitted on every request even with the flag
  set, which is the flag enforcing nothing: each such admission increments
  `agledger_oidc_admin_jti_unenforceable_total` and the engine logs one WARN
  per row per process naming the fix. An id that is empty or over 512
  characters is refused with reason `jti_unregistrable`. The on-behalf-of
  header is never deduplicated on any id.

`trusted-issuers.yaml` in this directory is a fuller worked file with a live
admin anchor, a live principal anchor, and an auto-provisioning agent anchor
left commented out because it needs an `orgId` only your install can supply.

Every key is validated at load, and a key this loader does not read is refused
rather than ignored, because the defaults applied in place of an ignored key are
the permissive ones. Removing an entry deletes the row, EXCEPT when it has
already minted ephemeral certs: the cert ledger needs the issuer row to stay in
place, so that deletion is reported and skipped. Set `enabled: false` on the
entry instead to stop accepting new tokens while issued certs run to expiry.

## Schema entries

Each entry under `schemas:` uses the same top-level placement as `POST /v1/schemas` for the keys it supports: `type` and `recordSchema`, and optionally `completionSchema`, `displayName`, `description`, `category`, `fieldMappings`, `approval`, `defaultGateMode`, and `compatibilityMode`. An `approval` block (`pendingTtlSeconds`, `approvedTtlSeconds`, optional `maxRedemptions`) declares a permit Type: the entry fails if it also declares a structured `completionSchema`, `fieldMappings` or `defaultGateMode`, and an edit that adds or drops the block on a type already registered is reported in `errors[]`, whatever its `compatibilityMode`. Gate rules go in `fieldMappings` at the top level, exactly as in a register body (see `schemas/example.yaml`). Register fields outside that list (`defaultShare`, `coSignRequired`, and the other row-only federation toggles) are not provisioning-configurable; declaring them, or any other unknown key, fails the entry at load time rather than silently dropping it, so misplaced gate config can never provision a type that enforces nothing. The entry is what fails, not the file: the valid entries beside it still reconcile. What a failed entry does cost is pruning, which is suppressed for the whole run (see [Pruning](#pruning)). Every failed entry is reported under `loadErrors` on `GET /v1/admin/provisioning/status`, and a key or shape the entry validators reject is also logged as a WARN naming the file and the entry index. Rule wiring is validated at load with the same checks as the register API: malformed mapping elements, a negative `maxTolerance`, more `fieldMappings` than the register API accepts on any type, duplicate ruleIds, unknown verbs, and criteria/evidence paths that do not resolve against the schemas each fail the entry with a per-type error. An entry with more `fieldMappings` than `POST /v1/schemas` allows on a type with no org, but not more than it accepts on any type, still loads and applies; it is reported under `loadWarnings` on the reload response and on `GET /v1/admin/provisioning/status`, naming the entry and the cap the API would apply. A warning does not suppress prune.

The schema bodies themselves are validated at load too, by the same meta-schema walk and Ajv trial compile `POST /v1/schemas` runs. A `recordSchema` or `completionSchema` must be a JSON object with `type: object` and a non-empty root `required` array; `$id`, `$data`, `$code`, `$async`, `prefixItems` and `contentSchema` are rejected; `format` must be one of the allowed values; regexes are checked for catastrophic backtracking; the body is bounded at depth 5, 200 nodes and 50 KB; and it must compile under Ajv, so a typo like `type: strng` fails here rather than on the first record. `GET /v1/schemas/meta-schema` serves the authoritative constraints, including the allowed formats and applicator keywords.

Omit `completionSchema`, or write `completionSchema: {}`, for a notarize-only type; `POST /v1/schemas` takes both and stores `{}`. A bare `completionSchema:` is YAML null and is refused, and `{"type": "object", "additionalProperties": false}` is not treated as empty: it has no root `required`, so it is refused like any other body without one.

Compatibility against existing versions needs a database round-trip, so it runs at reconcile rather than at load. Everything else the register API validates without touching the database runs at load, including the reserved-record-field guard.

A change to anything the manifest digest covers (the schema bodies, `displayName`, `description`, `category`, `fieldMappings`, `approval`, `compatibilityMode`) is registered as the next version, as `POST /v1/schemas` registers one, and is held to the same compatibility check under the current version's `compatibilityMode`; the version existing records and completions were validated against stays as it was, and the new version takes its status, so an edit does not re-enable a disabled type. An edit that mode refuses is reported in `errors[]` and nothing is written: reload once with the schemas unchanged and `compatibilityMode: none` (which registers the next version under that mode), then reload with the change, or use a new type name. Each version registered writes a signed `SCHEMA_REGISTERED` entry carrying the new digest to the platform schema chain, and a `schema.registered` row to `system_audit_log` that also names the digest it replaced, both marked `source: provisioning`. `defaultGateMode` is outside the digest, so a change to it writes no chain entry; it writes a `schema.default_gate_mode_changed` row to `system_audit_log` instead, naming the previous and new values. Any change to the stored compatibility mode also writes a `schema.compatibility_changed` row with the previous and new values, including the file putting back its own mode over one set through `PATCH /v1/schemas/{type}/versions/{version}`. A reload that changes nothing writes nothing and reports the type as neither created nor updated.

`compatibilityMode` takes the same four values as `POST /v1/schemas` and is part of the manifest digest. Declared, it behaves exactly as it does on the API, so one body registered through either door with the same value carries one digest. Omitted, it is `backward`, the API's default, so a body registered through either door with the key omitted also carries one digest.

A schema entry that fails any of this is skipped with a per-type error, and the rest of the directory still applies. The previously provisioned version of that type stays live and stays managed.

The same per-entry rule holds for `orgs/`, `agents/`, `webhooks/` and `gate-policies/`: an entry that fails its own validation is skipped and its siblings load. A file is skipped whole only when the document itself is unreadable: a YAML parse error (including a bare `${VAR}` with no default, above), or a missing `orgs:` / `agents:` / `webhooks:` / `schemas:` / `gatePolicies:` array. A gate policy is one org's whole list, so when a file under `gate-policies/`, or an entry there that names no org, does not load, no gate policy of that run is applied (see [Gate policies](#gate-policies)). In every partial case prune is suppressed, because an absence in a config that did not fully load cannot be read as a deliberate removal. The one check that spans entries rather than living inside one, two agents claiming the same `oidcIss` + `oidcSub`, is reported but does not skip either entry: it is refused at apply time by the unique index, per agent.

## Gate policies

An entry under `gatePolicies:` is one org's whole list of requests that need an approval before its API gateway forwards them: `orgName`, and `routes` exactly as `PUT /v1/admin/gate/policy` takes them. The first route that matches decides, and a request none matches is allowed.

```yaml
gatePolicies:
  - orgName: Default
    routes:
      - methods: [POST, DELETE]
        path: { prefix: /v1/refunds }
        type: permit-http-request-v1
        boundHeaders: [content-type]
        body: full
        caller:
          subjectHeader: x-authenticated-subject
          issuerHeader: x-authenticated-issuer
```

An entry is held to the validation that route runs. The shape is checked at load, and an error names the route and field (`gatePolicies[0].routes[2].path.prefix`). Whether each `type` is an active permit Type is checked at reconcile, after `schemas/` and the example Types of a new org, so an entry can name a Type the same directory declares. An entry that is refused changes no list: the one in force stays. An org that has no list yet has every gate check refused (503) until one applies, and `declaredUnapplied` on `GET /v1/admin/gate/policy` says why; system health and `GET /v1/admin/provisioning/status` name the org. When another file under `gate-policies/` is the one that did not load, the same holds for each org with no list whose own entry loaded with any route. **The exception is an org named only in a file or entry that did not load:** the Server cannot know which org that is, so its gate stays as it was, and with no list it allows every request. The load error is the only sign of it. `permit-http-request-v1` is seeded into an org when the org is created, so an org older than the release that ships it needs that Type registered before an entry can name it. An org has one list, so two entries for one org are both refused; put every route in one entry.

While an entry declares the list, `PUT /v1/admin/gate/policy` answers 409 `PROVISIONING_MANAGED`, and `GET` reports `managedBy: "provisioning"`. Declaring a list for an org that wrote one through the API takes it over; the `admin.gate_policy_replaced` row in `system_audit_log` keeps the routes it replaced. A reload that changes nothing writes nothing.

**Removing an entry does not lift the gate.** The last list declared stays in force. Without `PROVISIONING_PRUNE` it also stays managed, and each reload logs a WARN naming the org. With it, and at least one YAML file left in the directory, the list is handed back to the PUT with its routes unchanged, and an `admin.gate_policy_released` row is written. An org whose entry never applied has no last list: once every file under `gate-policies/` loads and none names it, its refused checks are allowed again, as before the entry was written, and an `admin.gate_policy_checks_restored` row is written (`admin.gate_policy_checks_refused` is the one from when they began to be refused). As with a prune, at least one YAML file has to be left in the directory. To hold no request, say so:

```yaml
gatePolicies:
  - orgName: Default
    routes: []
```

A change to the list never touches a permit. One that is waiting stays waiting, and an approval already given can still be used.

## Pruning

By default, resources removed from YAML files are left in place (orphaned). To offboard removed resources on reload:

```bash
export PROVISIONING_PRUNE=true
```

For an org or agent, a prune is a full offboarding in one transaction: its API keys are revoked, management is released (`managed_by` becomes NULL) and the account is deactivated. A deactivated account refuses every credential bound to it, including an SSO bearer and a live ephemeral cert, and `POST /v1/admin/api-keys` refuses to mint it a new one. Confirm it on `GET /v1/admin/orgs` or `GET /v1/admin/agents`, which report `deactivatedAt` and `managedBy` per row. To undo it, `POST /v1/admin/{orgs|agents}/{id}/reactivate` with a platform credential; a platform key is bound to neither an org nor an agent, so it still authenticates after a prune that took every org offline.

Webhook subscriptions are deactivated the same way. A pruned schema type is only un-managed, not withdrawn: it stays registered and servable, so records already written against it keep validating. A gate policy is released the same way, with its routes in force (see [Gate policies](#gate-policies)), and an entry that declares it again takes it back.

A pruned org, agent, webhook or type name is not re-adoptable. Putting it back in the YAML does not pick the row up again, because the row is no longer managed and the reconciler will not adopt a resource it did not create; it reports the name as in use instead. Reactivate the existing row rather than re-declaring it. The Server's org is the one exception: once reactivated, it is taken over again by the org entry that names it (see [The org](#the-org)), while it is still deactivated that entry is refused with the reactivate call to make.

On a single-org Server, a run in which an org entry is refused skips the prune, so renaming the org in YAML cannot deactivate the Server's only org.

Pruning is skipped entirely for any reload whose config did not load cleanly, and the run reports that it was skipped. Absence from a broken config is not evidence that the operator removed anything, so a file with a typo in it never causes the resources it declares to be un-managed. Fix the reported load errors and reconcile again to prune.
