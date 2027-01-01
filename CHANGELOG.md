# Changelog

## Unreleased

### Security

- Lock ash 3.43.2 for this repository's own builds, past their published advisories. The requirements in
  `mix.exs` are unchanged: a host takes the fixes in its own lock.

### Added

- `AshEvidence.Explanation.provenance/3` walks past each resolved atom to where it came from: a
  `:was_generated_by` step to the parse run that cut it, and once per run a `:was_associated_with`
  step naming the run's `instrument` (with its id and status) and a `:used` step to the document
  version it read (with its id and content hash). A run or version that does not resolve is an
  `:unreadable` gap (when `:existence_opts` still finds it) or an `:erased` one, never a drop. The
  runs and versions are read as the reader, one query each for the batch. (#18)

- `AshEvidence.Explanation.provenance/3`: the atoms an observation cited, as `ash_provenance`
  steps and gaps. A resolved atom is a `:was_derived_from` step; an id that does not resolve is
  an `:erased` gap (with the erasure receipt and a `:was_invalidated_by` step when the host
  supplies one), an `:unreadable` gap when `:existence_opts` shows the row still exists, or
  `:not_recorded` for a cited id that is not a UUID. No atom text is read. Adds the
  `ash_provenance` dependency.
- `ParseRun` `:record_check` and `AshEvidence.Domain.record_check/4-5`: records a
  deterministic check whose outcome is already known as one closed run, in a single
  insert — `:ok` when `passed?` is `true`, `:failed` when it is `false`. `passed?` is a
  required boolean, so an errored or unmeasured outcome is refused rather than coerced.
  Replaces the host pattern of `start_parse_run` then `mark_parse_run_ok/failed` inside
  a transaction.

## 0.2.0

### Breaking

- `DocumentVersion` is multitenant by attribute (`tenant`, a string; `global? true`).
  Untenanted use is unchanged, but **an untenanted read sees every tenant's
  versions**: a host that tenants passes the tenant on every version read and write.
- `unique_content` is per tenant: identical bytes in two tenants are two versions.
  The identity keeps its name and its upsert shape; its index is `(tenant, sha256)`
  with nulls not distinct, so untenanted re-ingest of the same bytes is still one row.
  Existing rows get `tenant = NULL`: a tenanted read cannot see them, and a tenanted
  ingest of the same bytes creates a new row. A host that starts passing a tenant
  backfills `tenant` or resets that data. A host with no tenanted resources needs
  nothing. A host whose tenanted resources hold a `belongs_to :document_version` is
  tenanting: Ash passes the parent's tenant into the relationship load, which hides
  every NULL-tenant version. It must ingest with the same tenant in the same release
  (`to_tenant`) and backfill or reset existing rows.
  The migration's `down` fails if two tenants already hold the same bytes.
- Deleting a version, or a parse run, now cascades to its parse runs and atoms.
  Before, a parsed version could not be deleted. No migration path is needed; it is
  the fix. Deleting a version also deletes the eval items that cite it, so erase host
  documents only, never corpus versions.

- Child calls (runs, atoms, representations, candidate sets, evaluations, eval items,
  `retrieve/3`) that pass `tenant:` are scoped through their version: a write to a
  version outside that tenant is a validation error and reads filter by it. Without
  `tenant:` nothing changes. Packets and eval sets are not scoped themselves.

### Changed

- The package's migrations moved from `priv/test_repo/migrations` to
  `priv/repo/migrations`, unchanged (same versions, module names and content), and
  `priv/repo` is now in the Hex `files`. A host that set `priv: "priv/test_repo"`
  must set `priv: "priv/repo"`; its `schema_migrations` rows stay valid. The
  `test_host_assertions` and `test_host_event_log` tables (test-only, declared by no
  package resource) stay in `priv/test_repo/migrations`, so a host no longer gets them.
  A host that already ran them keeps the tables and may drop them.
- The migrations run on a server without pgvector. `CREATE EXTENSION "vector"` runs
  only where `pg_available_extensions` lists it, and `atom_representations.embedding`
  is added only where the `vector` type then exists. Without it, retrieval is
  lexical-only and an embedding cannot be stored. Before, such a server failed the
  migration with 0A000. A database that already ran these migrations is unaffected;
  one migrated without pgvector that later installs it has no `embedding` column.

### Added

- `config :ash_evidence, :repo, MyApp.Repo` and `AshEvidence.repo/0`: all resources
  and `AshEvidence.Retrieval` use the host's repo, so a host can write a version and
  its own records in one transaction. The default is `AshEvidence.Repo`. The host
  repo needs the `vector` extension, Postgrex `types:` including
  `AshPostgres.Extensions.Vector`, PostgreSQL 18, `"ash-functions"` in
  `installed_extensions/0`, and a `default_prefix/0` naming the schema the evidence
  migrations ran into. Migrations still ship under
  `AshEvidence.Repo`, which the host keeps configured against the same database.
- `AshEvidence.Domain.destroy_document_version/1-2` (takes the version id).

### Also since 0.1.0

These landed on `main` without a version bump; hosts pinned before them cross them now.

- `AddressedAtom` has `kind`, `page` and `geometry`, and `ingest_atom` takes `kind`
  as its fifth argument. `bbox` is removed. The migration adds `kind NOT NULL` with no
  default, so it fails on a database that already holds atoms.
- `default_prefix` and `prefix()` in the migrations.
