# AGLedger industry recipes

A recipe is a tested set of contract types (and the Notify config to go with them)
for a whole domain workflow: a starting point you import into your own Server and
adapt, so you are not designing every schema from a blank editor. Recipes are
starting points you own, not turnkey products and not platform-managed types.

Each recipe is plain files: a `types/` directory of contract-type registration
bodies, a `register.sh` that POSTs them to your Server in order, and (where the
recipe expects a notice channel) a `notify.yaml` describing the webhook
subscriptions. You administer your own Server, so running `register.sh` against
it *is* the install.

Every `register.sh` runs [`register-types.sh`](register-types.sh) from this directory,
so a recipe copied to another host needs that file in the directory above it. The
scripts need `bash`, `curl` and `jq`, and say which is missing.

`register.sh` registers each type under the publisher label `local`, the label
every registration without one takes. Set `RECIPE_PUBLISHER=<label>` to register
under a named publisher instead. Do that when the same types also reach the Org
by manifest import (`POST /v1/schemas/import`) under that label: a type held
under two publishers in one Org has to be named with its `publisher` on every
create, and a bare type name is refused with a 422 that names both.

`RECIPE_FORCE=1 ./register.sh` disables and deletes each type before it registers
it, which resets a scratch Org to the recipe's exact schemas. It is destructive: do
not run it against an Org with real data. The Server refuses to delete a type that
has records; the script then enables the type again if it was `ACTIVE` and prints the
refusal and the status it reads back. The same happens on Ctrl-C. When a type is left
`DISABLED` or unregistered, or its status cannot be read, the script says so and what
to run. `register-types.sh` documents the rest.

An Org holds a capped number of Types, set by `enforcement.maxContractTypes` in the
org config. Every Type the Org holds counts toward it: the example Types seeded at
bootstrap, disabled Types, and each recipe's. Registering every vertical on one Org
exceeds the default cap, and the registration past it is refused with a 403 whose
`recoveryHint` names the cap. Raise it first with a platform key:
`PATCH /v1/admin/orgs/{id}/config` with `{"enforcement": {"maxContractTypes": <n>}}`.

| Recipe | What it covers | Directory |
|--------|----------------|-----------|
| Insurance: auto claims | First notice of loss through coverage, property and bodily-injury assessment, fraud and SIU review, an engine-decided authority gate, and the human settlement decision. | [`insurance/`](insurance/) |
| Healthcare: prior authorization | A PA decision rendered by the payer's utilization-management system (HL7 Da Vinci PAS); contested cases routed to a medical director. | [`healthcare-prior-auth/`](healthcare-prior-auth/) |
| Finance: KYC / sanctions adverse action | Sanctions and PEP screening (built against OpenSanctions), an engine-decided score-band gate, two-tier review, and the regulator-facing no-tip-off notice. | [`finance-kyc/`](finance-kyc/) |
| Payments: disputes / chargebacks | The card-dispute lifecycle with a human-authorized, one-shot decision to contest or concede (built against Stripe's dispute API), the evidence package hash-bound before submission, plus the Visa CE3.0 and inquiry paths. | [`payments-disputes/`](payments-disputes/) |
| Content moderation: DSA takedown / enforcement | The EU Digital Services Act enforcement lifecycle: inbound flag, a human-gated own-decision, the Art. 17 statement to the user, the Art. 24(5) submission to the DSA Transparency Database with its receipt bound on-chain, and the Art. 20 appeal. | [`content-moderation/`](content-moderation/) |
| Software delivery: GitHub | An agent-driven code-delivery flow: the agent's stated intent and claims, the CI conclusion relayed hash-bound, the human merge or deploy authorization rendered before the sha-pinned one-shot (built against live GitHub), and the outcome as GitHub reports it. Composes AGLedger's Gate with GitHub's native gates under a one-decision-one-holder rule. | [`software-delivery/`](software-delivery/) |
| Tax: HMRC MTD VAT filing | A UK VAT return filed to HMRC under Making Tax Digital: the open obligation, the nine-box return, an engine pre-flight arithmetic gate, the officer's statutory "true and complete" declaration held before the irreversible submission, and HMRC's form bundle number or typed rejection bound to the exact bytes filed (built against the HMRC developer sandbox). | [`hmrc-mtd-vat/`](hmrc-mtd-vat/) |
| Employment: FCRA adverse action | Background screening where the gate is a clock: the CRA's adjudication notarized at the seam (built against the Accurate Background sandbox), an engine auto-clear vs human-review gate, the EEOC individualized assessment, the FCRA pre-adverse notice that starts the wait, an engine-enforced waiting period whose gate settles FAILED on a too-early attempt, and the 615(a) final decision with the interval provable offline from two signed timestamps. | [`employment-fcra/`](employment-fcra/) |
| Pharma: GxP complaint investigation and batch record release | Two GMP quality workflows: a read-only complaint investigation whose dataset reads are engine-gated on a computed `mutating` flag and whose close-out binds the systems' own write stamps, and a batch record release where an LLM may propose but a deterministic checker runs the control plan against the quality system (the check record carries the plan's hash, never a list an agent could shorten), the engine refuses the release while the check is open and holds it when the check fails, and QA signs with a Part 11 signature meaning (built against Odoo 18.0 with the OCA quality modules). Ships a validation package: intended use, requirements, traceability, OQ and PQ guidance. | [`pharma-gxp/`](pharma-gxp/) |

## Horizontal recipes

Horizontal recipes are domain-neutral: they scaffold HOW agents use the ledger
rather than WHAT the work is, and they compose with any vertical above.

| Recipe | What it covers | Directory |
|--------|----------------|-----------|
| Agent Work Context | Durable work state for AI agents: one root record per piece of work, immutable signed checkpoints as children, first-class signed supersession so the current head is one query (`?superseded=false`) rather than a guess at the newest row, cold-start resume and tamper-evident succession, and a client-side lineage-coherence checker. The type is seeded into each new Org; `register.sh` adds it to an Org that lacks it. | [`work-context/`](work-context/) |
| Agent drift | An ops loop over `GET /v1/agents/drift`: a standard-library script pages the fleet, selects the agents whose numbers moved in either direction, and gathers the per-type series and record history for each; a brief hands the dossier to the model or person who decides expected, watch or escalate, and each tick's decisions are notarized so the loop's own judgment is on the ledger it watches. No types to register. | [`agent-drift/`](agent-drift/) |

We add and exercise new verticals over time. If you need one that is not here yet,
contact sales@agledger.ai.

See the **Define Custom Types** and **Webhooks** guides in the documentation for the
per-call mechanics behind `register.sh` and `notify.yaml`.
