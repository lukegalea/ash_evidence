<!--
SPDX-FileCopyrightText: 2026 ash_evidence contributors <https://github.com/lukegalea/ash_evidence>

SPDX-License-Identifier: MIT
-->

# Database setup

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

## Using your own repo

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
