# AshEvidence

<!-- package-card:overview:start -->

Records the documents a decision rests on: immutable versions, parse runs and addressed text spans, with search over them. It never calls a model.

- **Status:** early. 0.x and git only. The test suite runs against real PostgreSQL.
- **On the [spectrum](https://github.com/lukegalea/ash_enterprise/blob/main/docs/manifesto/08-models-observe-declarations-decide.md#the-spectrum):** underneath it: every rung uses this. It keeps what was read and searched. It decides nothing.
- **Where it fits:** [the domain map](https://github.com/lukegalea/ash_enterprise/blob/main/docs/DOMAIN-MAP.md).

<!-- package-card:overview:end -->

## The idea in thirty seconds

A document goes in as immutable bytes with their hash. A pass over it (OCR, extraction) is a run that
you open and close. What the pass read lands as addressed atoms. Then you search them.

```elixir
sha256 = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
version = AshEvidence.Domain.ingest_document!("image/png", bytes, sha256)

run = AshEvidence.Domain.start_parse_run!(version.id, "my-ocr-pass")
# Your OCR or model call happens here, outside the package.
AshEvidence.Domain.ingest_atom!(version.id, run.id, 1, "DATE: 2026-10-07", :line)
AshEvidence.Domain.mark_parse_run_ok!(run)

{:ok, result} =
  AshEvidence.retrieve(version, "the certificate is dated 2026-10-07",
    hypotheses: [:supports, :contradicts],
    k: 10
  )

result.candidates # ranked candidates, with scores and the hypotheses each answers
```

## The contract

**This package records. It never calls an instrument.** There is no HTTP client, model id, endpoint or
key in it. OCR and model calls live in your code, and `AshEvidence.ParseRun` is where they plug in. It
also never narrows citations and never decides anything: no thresholds, no policy, no verdicts.

The bytes and text are payload. What travels between steps is atom ids. An assertion, which your own
resource records from a fragment, holds ids, digests and decimal strings, so it survives erasing the
document.

## Installation

Not yet on Hex. As a git dependency:

```elixir
def deps do
  [
    {:ash_evidence, github: "lukegalea/ash_evidence"}
  ]
end
```

- Elixir 1.20 or later, and PostgreSQL 18.
- The extensions `uuid-ossp`, `citext`, `ash-functions`, `btree_gist` and, if the server has it, `vector`
  (pgvector). Without pgvector, retrieval is lexical only.
- The package brings its own repo, `AshEvidence.Repo`. Configure it, add it to your `ecto_repos` and your
  supervision tree, and set `priv: "priv/repo"` so the package's migrations run. To use your own repo
  instead, see [database setup](docs/database.md).
- Do not add `AshEvidence.Domain` to your `ash_domains`.

## Works with

<!-- package-card:works-with:start -->

| With | You get | How it arrives | Where they join |
|---|---|---|---|
| `ash_provenance` | Where a cited atom came from: its parse run and document version, with a typed gap for what is missing. | required dependency | [code](lib/ash_evidence/explanation.ex) |
| `ash_events` | Assertions recorded on your audited resource and rebuilt by replay without calling a model. | development and tests | [code](lib/ash_evidence/assertions/fragment.ex) |
| `ash_judgments` | A judgment's explanation can walk on to the atoms it cited. | joined by the host, or by the other package | [code](lib/ash_evidence/explanation.ex) |

<!-- package-card:works-with:end -->

## What it adds

<!-- package-card:surfaces:start -->

| Surface | Kind |
|---|---|
| [`AshEvidence.Domain`](lib/ash_evidence/domain.ex) | code interfaces: versions, runs, atoms, packets and eval sets |
| [`AshEvidence.retrieve/3`](lib/ash_evidence/retrieval.ex) | lexical and vector search under competing hypotheses |
| [`AshEvidence.Assertions.Fragment`, `Aggregation`](lib/ash_evidence/assertions/fragment.ex) | fragment for your assertion resource, and its versioned aggregation rule |
| [`AshEvidence.explanation/1`](lib/ash_evidence/explanation.ex) | cited atom content, resolved at display time |
| [`AshEvidence.Repo`](lib/ash_evidence/repo.ex) | the package's repo, or yours |

<!-- package-card:surfaces:end -->

## See it working

<!-- package-card:journeys:start -->

- [Acknowledge a policy](https://github.com/lukegalea/ash_enterprise/blob/main/docs/journeys/en/acknowledge_a_policy.md)

A worked example that CI runs: [`test/pipeline_scratch_test.exs`](test/pipeline_scratch_test.exs).

<!-- package-card:journeys:end -->

## What it does not do

<!-- package-card:limits:start -->

- It never calls an instrument or an embedder. You run OCR, models and embeddings, and record the results.
- It decides nothing. The adjudication loop, thresholds and policy are your code.
- It needs PostgreSQL 18.
- Without pgvector, retrieval is lexical only.
- The assertion resource is yours to define from the fragment; the package persists no assertions itself.
- Packets and eval sets are not scoped by tenant. Runs and atoms are scoped only when you pass `tenant:`.

<!-- package-card:limits:end -->

## Guides

- [Resources, interfaces and retrieval](docs/resources.md): each resource, the code interfaces and the loop.
- [Database setup](docs/database.md): the repo, extensions, schemas and using your own repo.
- [Eval sets](docs/eval-sets.md): versioned, split-drawn labelled sets.
- [The synthetic corpus](docs/eval-corpus.md): what it holds and its CC0 dedication.
- [Usage rules](usage-rules.md) and [changelog](CHANGELOG.md).

## Development

Any PostgreSQL 18 works. The suite reads `DB_USER`, `DB_PASSWORD`, `DB_HOST` (falling back to `PGHOST`)
and `PGPORT`, and creates and migrates its own `ash_evidence_test` database. `SKIP_DB=1 mix test` leaves
out the database tests. `mix precommit` is the gate before a commit: compile with warnings as errors,
unused-lock check, format, the iron-laws judge, tests and a docs check.

## Licence

MIT: see [LICENSE](LICENSES/MIT.txt). Every source file carries an SPDX header, and everything else is
annotated in [REUSE.toml](REUSE.toml).
