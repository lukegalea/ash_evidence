# SPDX-FileCopyrightText: 2026 ash_evidence contributors <https://github.com/lukegalea/ash_evidence>
#
# SPDX-License-Identifier: MIT

defmodule AshEvidence.Explanation do
  @moduledoc """
  The explanation data function: what a review surface (the AST-57
  shape) needs to show WHY an assertion says what it says.

  The explanation IS the evidence — a System One model gives no reasons
  — so the display datum is built from recorded facts only: the cited
  atoms (id, seq, text, kind, page and geometry, resolved from the store
  NOW, at display
  time — never stored on the assertion or the packet), plus the
  observation's own recorded fields (disposition, recorded probability,
  question version, model digest) passed in as data.

  Erasure degrades honestly: a source id whose atom no longer resolves
  comes back in `unresolved_source_ids` — a valid reference to
  something that no longer resolves — and is never silently dropped.
  """

  @moduledoc since: "0.1.0"

  defmodule Item do
    @moduledoc """
    One observation's display datum: the recorded fields the caller
    passed (disposition, probability, question version, model digest)
    plus the resolved sources — atom content fetched at display time.
    """

    defstruct [
      :observation_id,
      :disposition,
      :probability,
      :question_version,
      :model_digest,
      :sources,
      :unresolved_source_ids
    ]

    @type t :: %__MODULE__{
            observation_id: String.t() | nil,
            disposition: String.t(),
            probability: String.t() | nil,
            question_version: pos_integer() | nil,
            model_digest: String.t() | nil,
            sources: [
              %{
                required(:atom_id) => String.t(),
                required(:seq) => pos_integer(),
                required(:text) => String.t(),
                required(:kind) => AshEvidence.AtomKind.t(),
                required(:page) => pos_integer() | nil,
                required(:geometry) => AshEvidence.AtomGeometry.t() | nil
              }
            ],
            unresolved_source_ids: [String.t()]
          }
  end

  alias AshEvidence.{AddressedAtom, DocumentVersion, ParseRun}
  alias AshProvenance.{Address, Gap, Step}

  @atom_fields [:id, :created_at, :parse_run_id, :document_version_id]
  @run_fields [:id, :instrument, :status, :created_at, :document_version_id]
  @version_fields [:id, :sha256]

  require Ash.Query

  @doc """
  Resolve a batch of observations into display items. Each input is a
  map with:

    * `:source_ids` — the cited atom ids (from the ledger observation);
    * `:disposition` — the recorded value (string, as the ledger holds);
    * `:probability` — the recorded probability of that disposition, as
      a decimal string (passed through verbatim);
    * `:observation_id`, `:question_version`, `:model_digest` — as
      recorded.

  Atoms are resolved in ONE query for the whole batch.
  """
  @spec for_observations([map()]) :: [Item.t()]
  def for_observations(items) when is_list(items) do
    source_ids =
      items |> Enum.flat_map(&List.wrap(&1[:source_ids])) |> Enum.uniq()

    by_id = resolve_atoms(source_ids)

    Enum.map(items, fn item ->
      {found, unresolved} =
        Enum.split_with(List.wrap(item[:source_ids]), &Map.has_key?(by_id, &1))

      %Item{
        observation_id: item[:observation_id],
        disposition: item[:disposition] && to_string(item[:disposition]),
        probability: item[:probability],
        question_version: item[:question_version],
        model_digest: item[:model_digest],
        sources: Enum.map(found, fn atom_id -> source(by_id[atom_id]) end),
        unresolved_source_ids: unresolved
      }
    end)
  end

  @doc """
  The provenance steps and gaps for the atoms an observation cited, and where each atom came from, on the
  `ash_provenance` contract.

  `derived` is the `AshProvenance.Address` of the record that cites `atom_ids`, usually a judgment observation. Every
  address below shares its base. Each atom that still resolves for the reader gives a `:was_derived_from` step from
  `derived` to the atom's address (`type: "addressed_atom"`). No atom text or geometry is read or returned.

  The walk then goes past each resolved atom to the parse run that cut it and the document version that run read:

    * `:was_generated_by`, one per atom: the atom was cut by the run (activity `"parse_run:<id>"`), at the atom's
      recording time.
    * `:was_associated_with`, one per run: the run's `instrument` as the agent label, at the run's start, with the
      run's id and status (`pending`, `ok` or `failed`) in the summary.
    * `:used`, one per run: the run read the document version (entity `type: "document_version"`), with the version's
      id and content hash in the summary.

  An observation citing forty atoms from one run adds forty `:was_generated_by` steps and one each of the other two,
  never one per atom.

  Every link that does not resolve for the reader is a gap, never a silent drop:

    * A cited id that does not resolve: `:unreadable` when `:existence_opts` finds the row and the reader's read did
      not (the gap carries nothing else); `:erased` otherwise, with the erasure receipt and a `:was_invalidated_by`
      step when `:receipts` holds one; `:not_recorded` for a cited id that is not a UUID, so it never named an atom.
      These gaps are `of` `derived`.
    * An atom whose parse run does not resolve: `:unreadable` or `:erased` as above, `of` the atom's address.
    * A run whose document version does not resolve: `:unreadable` or `:erased`, `of` the run's address
      (`type: "parse_run"`).

  A version's runs and atoms are deleted with it, so a run or a version that is gone behind an atom the reader just
  read was erased between the walk's reads.

  Options:

    * `:actor`, `:tenant`, `:authorize?` - the reader's reads of the atoms, runs and versions.
    * `:existence_opts` - read options (for example `[authorize?: false]`) used only to ask whether a row that did not
      resolve still exists. Without it every link that does not resolve is `:erased`.
    * `:receipts` - a map of atom id to the erasure receipt's trace reference (`"<type>:<id>"`).

  Each of the three is read in one query for the whole batch, and its existence check is a second one only when
  something did not resolve. Nothing here calls an instrument.
  """
  @spec provenance(Address.t(), [String.t()], keyword()) :: %{steps: [Step.t()], gaps: [Gap.t()]}
  def provenance(%Address{} = derived, atom_ids, opts \\ []) when is_list(atom_ids) do
    ids = Enum.uniq(atom_ids)
    {uuids, malformed} = Enum.split_with(ids, &uuid?/1)
    reader = Keyword.take(opts, [:actor, :tenant, :authorize?])

    found = read(AddressedAtom, uuids, @atom_fields, reader)
    {resolved, unresolved} = Enum.split_with(uuids, &Map.has_key?(found, &1))
    existing = existing_ids(AddressedAtom, unresolved, opts[:existence_opts])
    receipts = Map.new(opts[:receipts] || %{})

    steps = Enum.map(resolved, &derived_step(derived, found[&1]))

    {gone, hidden} = Enum.split_with(unresolved, &(&1 not in existing))

    erased = Enum.map(gone, &erased(derived, &1, receipts[&1]))

    walk = walk(derived, Enum.map(resolved, &found[&1]), reader, opts[:existence_opts])

    %{
      steps: steps ++ Enum.flat_map(erased, &elem(&1, 0)) ++ walk.steps,
      gaps:
        Enum.map(erased, &elem(&1, 1)) ++
          Enum.map(hidden, fn _ -> Gap.new!(kind: :unreadable, of: derived) end) ++
          Enum.map(malformed, fn _ ->
            Gap.new!(kind: :not_recorded, of: derived, summary: "a cited id is not an atom id")
          end) ++ walk.gaps
    }
  end

  # -- Past the atom: the run that cut it and the version that run read --------

  defp walk(_derived, [], _reader, _existence_opts), do: %{steps: [], gaps: []}

  defp walk(derived, atoms, reader, existence_opts) do
    run_ids = atoms |> Enum.map(& &1.parse_run_id) |> Enum.uniq()
    runs = read(ParseRun, run_ids, @run_fields, reader)
    hidden_runs = existing_ids(ParseRun, run_ids -- Map.keys(runs), existence_opts)

    readable_runs = run_ids |> Enum.filter(&Map.has_key?(runs, &1)) |> Enum.map(&runs[&1])
    version_ids = readable_runs |> Enum.map(& &1.document_version_id) |> Enum.uniq()
    versions = read(DocumentVersion, version_ids, @version_fields, reader)

    hidden_versions =
      existing_ids(DocumentVersion, version_ids -- Map.keys(versions), existence_opts)

    {atom_steps, atom_gaps} =
      atoms
      |> Enum.map(&atom_hop(derived, &1, runs, hidden_runs))
      |> split()

    {run_steps, run_gaps} =
      readable_runs
      |> Enum.map(&run_hop(derived, &1, versions, hidden_versions))
      |> split()

    %{steps: atom_steps ++ run_steps, gaps: atom_gaps ++ run_gaps}
  end

  defp atom_hop(derived, atom, runs, hidden_runs) do
    address = address(derived, "addressed_atom", atom.id)

    case Map.fetch(runs, atom.parse_run_id) do
      {:ok, run} ->
        {[
           Step.new!(
             relation: :was_generated_by,
             entity: address,
             activity: run_ref(derived, run.id),
             at: atom.created_at,
             granularity: :record,
             summary: "cut by parse run #{run.id}"
           )
         ], []}

      :error ->
        {[],
         [missing(address, atom.parse_run_id in hidden_runs, "the parse run that cut this atom")]}
    end
  end

  defp run_hop(derived, run, versions, hidden_versions) do
    activity = run_ref(derived, run.id)

    instrument =
      Step.new!(
        relation: :was_associated_with,
        activity: activity,
        agent_label: run.instrument,
        at: run.created_at,
        granularity: :record,
        summary: "parse run #{run.id}, #{run.status}"
      )

    case Map.fetch(versions, run.document_version_id) do
      {:ok, version} ->
        used =
          Step.new!(
            relation: :used,
            entity: address(derived, "document_version", version.id),
            activity: activity,
            at: run.created_at,
            granularity: :record,
            summary: clip("read document version #{version.id}, content hash #{version.sha256}")
          )

        {[instrument, used], []}

      :error ->
        gap =
          missing(
            address(derived, "parse_run", run.id),
            run.document_version_id in hidden_versions,
            "the document version this run read"
          )

        {[instrument], [gap]}
    end
  end

  # A link that did not resolve: one the existence read still finds is the reader's to not see, and says nothing else.
  defp missing(of, true = _hidden?, _what), do: Gap.new!(kind: :unreadable, of: of)
  defp missing(of, false, what), do: Gap.new!(kind: :erased, of: of, summary: "#{what} is gone")

  defp split(pairs) do
    {pairs |> Enum.flat_map(&elem(&1, 0)), pairs |> Enum.flat_map(&elem(&1, 1))}
  end

  defp run_ref(derived, id), do: derived |> address("parse_run", id) |> Address.to_trace_ref()

  defp address(%Address{} = derived, type, id),
    do: Address.new!(base: derived.base, type: type, id: id)

  # The contract caps a summary at 280 bytes; a host's content hash is free-form, so a long one is cut on a codepoint.
  defp clip(text) when byte_size(text) <= 280, do: text
  defp clip(text), do: (text |> String.codepoints() |> Enum.take(69) |> Enum.join()) <> "…"

  # -- The cited atoms ----------------------------------------------------------

  defp derived_step(derived, atom) do
    Step.new!(
      relation: :was_derived_from,
      entity: derived,
      antecedent: address(derived, "addressed_atom", atom.id),
      at: atom.created_at,
      granularity: :record
    )
  end

  defp erased(derived, id, nil) do
    {[], Gap.new!(kind: :erased, of: derived, summary: "atom #{id} was erased")}
  end

  defp erased(derived, id, receipt) do
    step =
      Step.new!(
        relation: :was_invalidated_by,
        entity: address(derived, "addressed_atom", id),
        activity: receipt,
        granularity: :record
      )

    {[step],
     Gap.new!(kind: :erased, of: derived, receipt: receipt, summary: "atom #{id} was erased")}
  end

  defp uuid?(id), do: match?({:ok, _}, Ecto.UUID.cast(id))

  defp read(_resource, [], _fields, _opts), do: %{}

  defp read(resource, ids, fields, opts) do
    resource
    |> Ash.Query.for_read(:read, %{}, opts)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select(fields)
    |> Ash.read!()
    |> Map.new(&{&1.id, &1})
  end

  defp existing_ids(_resource, [], _opts), do: []
  defp existing_ids(_resource, _ids, nil), do: []

  defp existing_ids(resource, ids, opts) do
    resource
    |> Ash.Query.for_read(:read, %{}, opts)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id])
    |> Ash.read!()
    |> Enum.map(& &1.id)
  end

  defp resolve_atoms(source_ids) do
    ids = Enum.filter(source_ids, &uuid?/1)

    if ids == [] do
      %{}
    else
      AddressedAtom
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.load([:id, :seq, :text, :kind, :page, :geometry])
      |> Ash.read!()
      |> Map.new(&{&1.id, &1})
    end
  end

  defp source(atom) do
    %{
      atom_id: atom.id,
      seq: atom.seq,
      text: atom.text,
      kind: atom.kind,
      page: atom.page,
      geometry: atom.geometry
    }
  end
end
