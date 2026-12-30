# Insurance claims: AGLedger vertical recipe

A tested set of contract types for notarizing an automated auto-insurance claims
pipeline on AGLedger, plus the Notify subscriptions it expects. It is a **starting
point you adapt**, not a turnkey product: a working scaffold meant to be imported
into your own Server and reshaped to your carrier's process and systems of record.
("Meridian" is a sample carrier; rename the types to whatever you like.)

**What AGLedger does here:** it records each step's intent and outcome (attributed,
hash-chained, and tamper-evident) and holds the verdict on the settlement. Whether a
fraud score, damage estimate, or payout is *correct* is the carrier's call: the fraud
score and the estimate are recorded as their producers stated them, and on the payout
the Gate applies the authority rules you registered or your reviewer renders the
verdict. AGLedger signs what was decided, by whom, and when into the record.

This recipe was shaped by running the full pipeline cold across multiple agent
models, at scale, on live cloud infrastructure (with live Notify delivery and
offline chain verification), so the authority gate and the settlement signal hold
up under real agent behavior.

## What you get

Ten contract types in `types/`, registered in the order below. Eight are
notarize-only (they record what happened and terminalize in one signed call); two
are prescriptive gates whose output has to conform.

| # | Type | Lifecycle | Purpose |
|---|------|-----------|---------|
| 01 | `meridian-claim-intake-v1` | notarize-only | First Notice of Loss; the root record every step references by `claimNumber`. |
| 02 | `meridian-coverage-check-v1` | notarize-only | Coverage determination; a denial requires both a factual and legal basis (`if determination=denied then …`). |
| 03 | `meridian-damage-assessment-v1` | notarize-only | Property/vehicle loss estimate, method, and evidence reference. |
| 04 | `meridian-fraud-score-v1` | notarize-only | Fraud score; an SIU referral requires red flags + a referral reference (`if referSIU=true then …`). |
| 05 | `meridian-siu-referral-v1` | notarize-only | Flag-and-refer to the human SIU; the engine does not stop the referring agent settling, so give it and the settling principal distinct keys. |
| 06 | `meridian-authority-band-v1` | **auto-gate** | The **engine** decides if the proposed amount is within the band ceiling. FULFILLED = within authority; FAILED = over → escalate. |
| 07 | `meridian-settlement-decision-v1` | **principal-gate** | The human-verdict override path, entered only when the band check FAILED (or a flag forces review). |
| 08 | `meridian-settlement-outcome-v1` | notarize-only | Terminal posted outcome + system-of-record reference + downstream notify targets. |
| 09 | `meridian-reserve-v1` | notarize-only | Claim reserve (evolving ultimate-cost estimate) with amount/type/basis; `supersedesRef` is a criteria field the client follows to find the current reserve (the engine does not read it). |
| 10 | `meridian-injury-assessment-v1` | notarize-only | Bodily-injury counterpart to `03`: a medical-specials / future-medical / lost-wages / general-damages buildup. |

Beyond the linear spine, the types model **multi-exposure** claims (one accident,
several exposures (collision, third-party property, bodily injury), each settling
on its own sub-chain under one `claimNumber` via `exposureId`), **reserves** with
indemnity/expense revisions, and **appeals** that re-determine against an original
outcome.

### The authority model

Settlement authority is decided by the **engine**, not asserted by the agent. The
`meridian-authority-band-v1` auto-gate compares the agent's `proposedAmount` against
an operator-configured `authorityCeiling` (`denomination:max-inclusive`): within the
ceiling settles FULFILLED; over it settles FAILED and routes to the human override
path (`meridian-settlement-decision-v1`, a principal-gate). An agent cannot
assert its way past the ceiling, and the over-authority attempt is still recorded,
attributed, and tamper-evident. Band ceilings are operator policy: configure a
per-band table (illustrative: junior $10k, senior $50k, manager $250k, committee
above) and supply `authorityCeiling` from it; do not invent a ceiling per claim.

## Install

You administer your own Server, so registering these types *is* the install: no
external registry, no shared signing infrastructure.

```bash
export AGLEDGER_API_URL=https://agledger.internal.example
export AGLEDGER_API_KEY=agl_adm_...   # an admin key with schemas:write; register.sh refuses a platform key
./register.sh
```

`register.sh` POSTs each type to `POST /v1/schemas` in order and prints what landed.
Re-running registers a new version of any type whose schema changed compatibly, and a type whose file is unchanged answers 200 with its current version
and registers nothing; an
incompatible change is rejected and reported. See `register.sh` for the
`RECIPE_FORCE=1` reset option (destructive; scratch orgs only).

For the per-call mechanics (preview, compatibility modes, versioning, retiring, and
sharing types across Servers), see the **Define Custom Types** guide. For the Notify
subscriptions in `notify.yaml`, see the **Webhooks** guide.

## Run it with no API key in any agent

`oidc/` runs the same claim flow on OIDC workload identity: each agent authenticates with a
token from your own identity provider, exchanges it for a short-lived cert, and every write
carries the agent's own signature, re-checkable offline. It includes a Keycloak realm, the
operator setup, an SDK walkthrough, and what bringing it up teaches. Its walkthrough installs
`@agledger/sdk` from npm, or from your internal mirror on an air-gapped host.

## Air-gapped

This recipe is files. Once you have this directory and `../register-types.sh` on the target host, `register.sh`
talks only to the `AGLEDGER_API_URL` you give it (your own Server) and makes no
outbound calls to any registry, our website, Docker Hub, or npm.

## Adapt it

Imported types are ordinary, editable contract types under your org. Keep, edit,
rename, or delete any of them. AGLedger ships a deliberately minimal core rather than
opinionated built-in types; a recipe is a head start you own, not a platform-managed
type kept in lockstep with your business.
