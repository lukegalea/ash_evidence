# AshEvidence

**The evidence pipeline substrate for Ash: immutable document versions, instrument
parse runs, and the addressed atoms a pass produces.**

A document enters the pipeline as an immutable, content-hashed version. An instrument
pass over that version is a *run row* that starts `:pending` and closes once — `:ok`
or `:failed`. What the pass produced lands as *addressed atoms*: text spans at a
sequence within the version, each a declared kind (word, line, cell or region) on a
page, carrying the atom ids they cite and their normalised page geometry. Atom
**ids** are the only thing downstream packets carry; text and geometry resolve from
the store.

On top of that substrate, **retrieval** finds candidates for a claim: hybrid (lexical
full-text over the atoms' own text + vector cosine over host-supplied embeddings),
run under competing hypotheses (`:supports` / `:contradicts`, `:exception` opt-in) so
adjudication receives contrastive candidate sets, not a flat list. The host embeds —
the package records and scores; it never calls a model. Each retrieval can persist a
`CandidateSet`: the hashes, index versions and ranked ids that prove what was
searched.

On top of retrieval, **packets and assertions** close the loop: an
`EvidenceEvaluation` run row (the ParseRun terminal lifecycle), a `Packet` that
carries **atom ids and ledger observation ids only** — never text, never copied
answers — and the assertion: a **host-composable fragment**
(`AshEvidence.Assertions.Fragment`, the Ledger.Fragment pattern — the host's
AshEvents audit, tenancy and policies apply to the persisted record) whose
aggregate comes from the versioned, deterministic aggregation rule
(`AshEvidence.Assertions.Aggregation` — marginals composed as marginals, and the
fixed invariant that a credible contradiction dominates support). The assertion is
envelope-class by construction — ids, digests, decimal strings — so it **survives
document erasure** while the packet, evaluation and candidate sets cascade with the
version; its dangling references read sanely afterwards and its `record_hash` still
verifies. `AshEvidence.explanation/1` is the display-time data function for review
surfaces: cited atom content resolved now, never stored.

## The contract

**This package records; it never calls an instrument.** There is no HTTP client, no
model id, no endpoint, no key literal, no Req in this codebase. OCR/LLM wiring lives
with the host; `AshEvidence.ParseRun` is the seam where it plugs in — start the run,
do the pass outside, close the run. It also never narrows citations (the
`source_ids`-narrowing discipline belongs to the instrument client — this package
stores the narrowed result) and never decides anything (no thresholds, no policy, no
verdicts).

## The resources

| Resource | Contract |
|---|---|
| `AshEvidence.DocumentVersion` | The immutable bytes of one document + SHA-256. **No update action exists** — a new rendition is a new version. Content-addressed per tenant (`unique_content` on tenant and hash; multitenant by attribute, `global? true`); `bytes` is not public surface. |
| `AshEvidence.ParseRun` | One instrument pass over a version. Directed, terminal lifecycle: `:pending → :ok` / `:pending → :failed`; the close actions take **no inputs** and a closed run cannot be re-closed. Deleted with its version by cascade. A version may carry many runs (OCR pass, extraction pass, re-parse). `instrument` + `config` pin what the pass was. A deterministic check whose outcome is known at once is one closed run: `record_check` writes `:ok` for `passed?: true` and `:failed` for `false`, in a single insert, and refuses any non-boolean outcome. |
| `AshEvidence.AddressedAtom` | A text span at `seq` within its version (`unique_seq_per_version`), produced by a run. `kind` (`AshEvidence.AtomKind`: `:word`, `:line`, `:cell`, `:region`) is required; `page` is 1-based (`nil` only when the input has no pages); optional `geometry` (`AshEvidence.AtomGeometry`: `page_w`, `page_h`, `unit` `:pt`/`:px`, `rotation_applied` degrees, and `bbox` `%{x0, y0, x1, y1}` normalised to `[0, 1]`, origin top-left, `x0 <= x1`, `y0 <= y1`) — an atom with geometry must name its page. `source_ids` are the other atoms it derives from: a `:line`'s are its `:word` atoms in reading order, a `:cell`'s or `:region`'s the atoms inside it. Deleted with its version or its run by cascade. Sorted `for_version` / `for_run` reads. Its `text` carries the lexical retrieval leg (`to_tsvector`, GIN-indexed). A run that rotated or deskewed a page records the transform under its `config`'s `"page_transforms"` key. |
| `AshEvidence.AtomRepresentation` | The **replaceable projection** of one atom — what the vector leg scores. One per atom (`unique_atom`); `representation` is the text the host chose to project, `embedding` the vector its model produced (`embedding_model` + `embedding_model_version` recorded). Re-projecting voids the stale embedding. The column is a dimensionless pgvector `vector`: dimensionality is the host model's business; exact cosine scan keeps retrieval deterministic, and a host wanting ANN adds an `hnsw` index host-side. |
| `AshEvidence.CandidateSet` | The durable proof of ONE retrieval: claim + query text **hashes** (never the text itself), lexical config, embedding model + version, k, and the ranked id-shaped candidates. Immutable by action shape; cascades away with its version. |
| `AshEvidence.EvidenceEvaluation` | One adjudication run (predicate × subject × version × question-set hash): cites the persisted CandidateSets (initial + one per expansion step), records each step's observation **ids**, the instrument profile and call shape. ParseRun's terminal lifecycle (`:pending → :ok | :failed`, no-input closes). Cascades with the version. |
| `AshEvidence.Packet` | The evidence unit: `candidate_atom_ids`, the observation **join** (`atom_id → %{observation_id, question_hash}` — ledger ids, answers never copied, enforced by validation), `selected`/`limiting_atom_ids`, `missing_dimensions`, `requires_expansion`. Atom ids only, never text. Cascades with its evaluation. |
| `AshEvidence.Assertions.Fragment` | The assertion — **host-composable** (the host defines the persisted resource on its own base; audit/tenancy/policies are the host's). Frozen disposition vocabulary; distribution as **decimal strings**; the aggregation rule version rides every row; `record_hash` over canonical JSON of inputs only. Envelope-class: survives erasure; packet/evaluation references are opaque (may dangle); the `:record` create is inputs-only with one pure derived change — AshEvents-replay safe by construction. |
| `AshEvidence.EvalSet` / `AshEvidence.EvalItem` | The eval-set layer: a versioned, split-drawn collection of labelled (document version, claim, expected outcome) items. `:open → :publish` is the one terminal transition; items are immutable and never move between splits (a correction is a new set version); the draw is recorded on the set and reconstructible from its seed; `:audit` rows arrive with their explicit split, never drawn. The shipped synthetic corpus (500 items — supports/contradicts/insufficient with near-duplicate pairs and distractors) is generated CC0; the measured AC-4 false-supports rate lives in `test/ac4_false_supports_test.exs`. See `docs/eval-sets.md` and `docs/eval-corpus.md`. |

Domain surface (`AshEvidence.Domain`): `ingest_document/3`,
`get_document_version/1`, `destroy_document_version/1-2` (takes the version id),
`start_parse_run/2-3`, `mark_parse_run_ok/1`, `mark_parse_run_failed/1`,
`record_check/4-5`,
`ingest_atom/5-6`, `atoms_for_version/1`, `atoms_for_run/1`,
`atoms_by_ids/1`, `project_atom/3`, `record_embedding/4`,
`representations_for_version/1`, `record_candidate_set/1`,
`get_candidate_set/1`, `start_evaluation/1`, `get_evaluation/1`,
`mark_evaluation_ok/1`, `mark_evaluation_failed/1`,
`evaluations_for_version/1`, `assemble_packet/1`, `get_packet/1`,
`record_packet_adjudication/2`, `packets_for_evaluation/1`,
`open_eval_set/5`, `get_eval_set/1`, `get_eval_set_by_name_version/2`,
`publish_eval_set/1`, `add_eval_item/1`, `get_eval_item/1`, `items_for_set/1`.

Retrieval surface (`AshEvidence.retrieve/3`, `retrieve!/3` — the engine is
`AshEvidence.Retrieval`):

```elixir
{:ok, result} =
  AshEvidence.retrieve(version, "the certificate expires on 2026-05-28",
    hypotheses: [:supports, :contradicts, :exception],
    vector: claim_embedding,              # the host's embedder ran outside
    embedding_model: "host-embedder",
    k: 10,
    persist?: true                        # record the CandidateSet proof
  )

result.by_hypothesis.contradicts   # contrastive set, fused-ranked
result.candidates                  # merged ranked list; each candidate
                                   # carries score, hypotheses, per-leg ranks
```

The adjudication loop the host orchestrates around it (the host calls
its own judge actions; this package records and composes):

```elixir
evaluation = Domain.start_evaluation!(%{
  subject: %{type: "vendor", id: "v-1"},
  predicate: "judgment:v0:certificate#judgments/coverage_valid",
  document_version_id: version.id,
  question_set_hash: qset_hash,
  candidate_set_ids: [result.candidate_set_id],
  profile: "host-profile", call_shape: :candidate_local
})

packet = Domain.assemble_packet!(%{
  evaluation_id: evaluation.id,
  candidate_atom_ids: ids,
  candidate_observations: %{id => %{observation_id: obs_id, question_hash: qhash}}
})

{:ok, aggregate} = AshEvidence.Assertions.Aggregation.aggregate(observations)

# The assertion: a HOST-defined resource including the fragment
# (AshEvidence.Assertions.Fragment) on its own base — recorded
# inputs-only; replay-safe by construction; survives erasure.
```

And for the review surface (AST-57 shape), the explanation data
function — `AshEvidence.explanation(observations)` — resolves cited
atom content at display time and never stores it.
`AshEvidence.Explanation.provenance/3` answers the same question on the
[`ash_provenance`](https://github.com/lukegalea/ash_provenance) contract, without reading any
atom text: the atoms that still resolve are steps, and an id that does not is a typed gap
(erased, unreadable or not recorded), never a silent drop. It walks past each atom to the parse
run that cut it (the run's instrument and status) and the document version that run read (its
content hash), with a typed gap for a link that does not resolve.

## Provenance

The shapes are ported from the slice-0 private pipeline
(`ash_enterprise` VPM proof-of-concept, `AshEnterprise.Evidence`):

- `Blob` → `DocumentVersion` (bytes + sha256, immutable by action shape) — deltas:
  slice-0's `subject_ref` and zone data-class/residency machinery are host posture,
  not pipeline; content addressing replaces subject-scoped uniqueness.
- `TextAtom` → `AddressedAtom` (seq + text, `unique_seq_per_version`, sorted read) —
  deltas: atoms hang off a run, and carry `source_ids`, `kind`, `page` and `geometry`.
- `Observation` → partially `ParseRun` (enum status, named no-input transitions,
  honest failure) — deltas: the envelope's digest-only machinery (`state_digest`,
  `record_hash`, `raw` + tombstoning) and the shadow/calibration mode gate are NOT
  here; they land with the tickets that need them.
- The rungs' discipline (`source_ids` narrowed per call, cited-atoms-only verify
  states, 1,024-token states) stays with the host's instrument client — by contract.

## Seams: what the later tickets hang off

- **AST-50 (retrieval)** — built on this base: the lexical leg scores the
  atoms' text (`addressed_atoms_text_fts_index`, the expression must
  match the engine's query verbatim); the vector leg scores
  `AtomRepresentation` embeddings the host recorded. Deterministic by
  construction (fixed framing queries, deterministic SQL ordering,
  reciprocal-rank fusion, exact scan). `queries:` overrides are the seam
  for model-written counter-hypothesis queries; `CandidateSet` is the
  proof a packet cites. Out of scope here: reranking with a model, the
  brute-force sweep, adjudication.
- **AST-51a (packets + assertions)** — built: the three records, the
  aggregation rule (v1), the explanation function. The **orchestrator**
  (the thing that calls judge actions per candidate, narrows
  `source_enum` to the packet, and runs the proof-growth loop) is the
  HOST's — the seam mirrors retrieval's own: the host supplies the
  inference, the package records and composes. That's AST-51b.
- **AST-51c (eval sets)** — built: `EvalSet` / `EvalItem`, versioned and
  keyed against `DocumentVersion`s, with the seeded split draw and the
  synthetic CC0 corpus (see `docs/eval-sets.md`, `docs/eval-corpus.md`);
  AC-4's measured false-supports rate rides it
  (`test/ac4_false_supports_test.exs`).
- **AST-51b+ (packets, next)** carries **atom ids only** — enforced by
  the packet's shape and validation. The admission handoff keys on the
  assertion (`subject`, `predicate`, `subject_state_digest`,
  `question_set_hash`) are what the banding→admission→materialiser
  chain reads; the assertion never touches facts.
- **The observation envelope** (digest-only state, `record_hash`, payload
  tombstoning, shadow/calibration mode gate) is the proven slice-0 shape to port when
  run outcomes need tamper-evidence — `ParseRun` deliberately did not grow it in this
  ticket.

## Installation

```elixir
def deps do
  [
    {:ash_evidence, github: "lukegalea/ash_evidence"}
  ]
end
```

The resources are package-owned and use `AshEvidence.repo/0` (`AshEvidence.Repo`
by default); the host owns the database — point the repo at it
(`config :ash_evidence, AshEvidence.Repo, ...`, including `priv: "priv/repo"`, the
package's migrations (ecto resolves it against this dependency's app dir), and
`types:` for the pgvector encode/decode). Call the `AshEvidence.Domain` code
interfaces directly and do not list the domain in your `config :ash, ash_domains`. PostgreSQL 18 is the
declared floor (`min_pg_version/0`); `btree_gist`, `uuid-ossp`, `citext`,
`ash-functions` and `vector` (pgvector) are the installed extensions. pgvector is
optional: on a server without it the migrations skip it and the
`atom_representations.embedding` column, and retrieval is lexical-only.

The tables live in `public` unless the host says otherwise. A host that keeps its
tables in a schema of its own sets `default_prefix:` and `migration_default_prefix:`
under the same repo config to that schema and puts it first on the repo's
`search_path`:

```elixir
config :ash_evidence, AshEvidence.Repo,
  default_prefix: "evidence",
  migration_default_prefix: "evidence",
  parameters: [search_path: "evidence,public"]
```

The tables, foreign keys and migration history then all land in that schema, and
reads and writes go there: the resources name no schema, so their queries resolve
through the search path, and the migrations use `prefix()`, never a literal schema.

### Using your own repo

By default the resources use `AshEvidence.Repo`. To write a version and your own
records in one transaction, point them at your repo:

```elixir
config :ash_evidence, :repo, MyApp.Repo
```

`AshEvidence.repo/0` reads this at runtime; all nine resources and retrieval follow
it together. Your repo must have the `vector` extension, Postgrex `types:` that
include `AshPostgres.Extensions.Vector`, PostgreSQL 18, `"ash-functions"` in
`installed_extensions/0` (the atomic close actions use `error/1`), and a
`default_prefix/0` naming the schema the evidence migrations ran into. Keep `AshEvidence.Repo`
configured (and in `ecto_repos`) against the same database so its migrations run,
and do not add `AshEvidence.Domain` to your own `ash_domains`.

## Development

Any PostgreSQL 18 works. The suite reads the usual env vars (`DB_USER`, `DB_PASSWORD`,
`DB_HOST` falling back to `PGHOST`, `PGPORT`), creates and migrates its own
`ash_evidence_test` database on the fly, and runs DB tests under the `:db` tag —
`SKIP_DB=1 mix test` excludes them for runs without a database.

On the programme's development host, the `ash_enterprise` devenv provides Postgres
18.4 and the Elixir toolchain, so the suite runs as:

```bash
cd /home/lukegalea/ash_enterprise && devenv shell -- \
  bash -c 'cd /home/lukegalea/ast-forks/ash_evidence && mix test'
```

The house pre-commit gate is `mix precommit` (compile with warnings as errors, unlock
check, format, the iron-laws judge, tests, docs validation).

## Licence

MIT — see [LICENSE](LICENSES/MIT.txt). REUSE-compliant from day one: every source file
carries its SPDX header, everything else is annotated in [REUSE.toml](REUSE.toml).
