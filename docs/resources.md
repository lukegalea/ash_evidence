<!--
SPDX-FileCopyrightText: 2026 ash_evidence contributors <https://github.com/lukegalea/ash_evidence>

SPDX-License-Identifier: MIT
-->

# Resources, interfaces and retrieval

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
| `AshEvidence.EvalSet` / `AshEvidence.EvalItem` | The eval-set layer: a versioned, split-drawn collection of labelled (document version, claim, expected outcome) items. `:open → :publish` is the one terminal transition; items are immutable and never move between splits (a correction is a new set version); the draw is recorded on the set and reconstructible from its seed; `:audit` rows arrive with their explicit split, never drawn. The shipped synthetic corpus (500 items — supports/contradicts/insufficient with near-duplicate pairs and distractors) is generated CC0; a test (`test/ac4_false_supports_test.exs`) measures the false-supports rate over it. See [eval sets](eval-sets.md) and [the corpus dedication](eval-corpus.md). |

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
`publish_eval_set/1`, `add_eval_item/1`, `get_eval_item/1`, `items_for_set/1`,
`keep_atoms/6`.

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
  subject: %{type: "supplier", id: "s-1"},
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

And for a review surface, the explanation data
function — `AshEvidence.explanation(observations)` — resolves cited
atom content at display time and never stores it.
`AshEvidence.Explanation.provenance/3` answers the same question on the
[`ash_provenance`](https://github.com/lukegalea/ash_provenance) contract, without reading any
atom text: the atoms that still resolve are steps, and an id that does not is a typed gap
(erased, unreadable or not recorded), never a silent drop. It walks past each atom to the parse
run that cut it (the run's instrument and status) and the document version that run read (its
content hash), with a typed gap for a link that does not resolve.

## Retrieval and the adjudication loop

Retrieval is deterministic: fixed framing queries, deterministic SQL ordering, reciprocal-rank fusion and
an exact scan. The lexical leg searches the atoms' text; the vector leg scores the `AtomRepresentation`
embeddings the host recorded. Pass `queries:` to use counter-hypothesis queries your model wrote. The
`CandidateSet` is the proof a packet cites.

The host writes the orchestrator: what calls a judge for each candidate, narrows the answer to the packet
and decides whether to look further. The package records and composes. A packet carries atom ids only,
enforced by its shape and a validation.
