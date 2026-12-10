# SPDX-FileCopyrightText: 2026 ash_evidence contributors <https://github.com/lukegalea/ash_evidence>
#
# SPDX-License-Identifier: MIT

defmodule AshEvidence.Domain do
  @moduledoc """
  The Ash domain of the evidence pipeline: document versions, parse runs,
  addressed atoms, their retrieval projections, and the candidate sets
  retrieval records.

  Hosts call the code interfaces directly and do not list this module in
  their `ash_domains`: the resources use `AshEvidence.repo/0`, and a listed
  domain would make the host's `mix ash.codegen` write these tables into the
  host's own migrations. The code interfaces mirror the slice-0 pipeline
  sequence: ingest a document version, start a parse run, seed/record
  atoms, close the run — and the retrieval seams: project an atom for the
  vector leg, record the embedding the host's model produced.

  `validate_config_inclusion?: false` because this is a library-shipped
  domain that is deliberately not in any app's `ash_domains`.

  The store loop is `keep_atoms/6`: hosts never hand-roll the
  version-lookup, run-lifecycle and failure-cleanup sequence around it.
  """

  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource AshEvidence.DocumentVersion do
      define :ingest_document, action: :ingest, args: [:kind, :bytes, :sha256]
      define :get_document_version, action: :read, get_by: [:id]
      define :destroy_document_version, action: :destroy, get_by: [:id]
    end

    resource AshEvidence.ParseRun do
      define :start_parse_run, action: :start, args: [:document_version_id, :instrument]
      define :mark_parse_run_ok, action: :mark_ok
      define :mark_parse_run_failed, action: :mark_failed

      define :record_check,
        action: :record_check,
        args: [:document_version_id, :instrument, :config, :passed?]
    end

    resource AshEvidence.AddressedAtom do
      define :ingest_atom,
        action: :ingest,
        args: [:document_version_id, :parse_run_id, :seq, :text, :kind]

      define :atoms_for_version, action: :for_version, args: [:document_version_id]
      define :atoms_for_run, action: :for_run, args: [:parse_run_id]
      define :atoms_by_ids, action: :by_ids, args: [:ids]
    end

    resource AshEvidence.EvidenceEvaluation do
      define :start_evaluation, action: :start
      define :get_evaluation, action: :read, get_by: [:id]
      define :mark_evaluation_ok, action: :mark_ok
      define :mark_evaluation_failed, action: :mark_failed
      define :evaluations_for_version, action: :for_version, args: [:document_version_id]
    end

    resource AshEvidence.Packet do
      define :assemble_packet, action: :assemble
      define :get_packet, action: :read, get_by: [:id]
      define :record_packet_adjudication, action: :record_adjudication
      define :packets_for_evaluation, action: :for_evaluation, args: [:evaluation_id]
    end

    resource AshEvidence.AtomRepresentation do
      define :project_atom,
        action: :project,
        args: [:addressed_atom_id, :document_version_id, :representation]

      define :record_embedding,
        action: :record_embedding,
        args: [:embedding, :embedding_model, :embedding_model_version]

      define :representations_for_version,
        action: :for_version,
        args: [:document_version_id]
    end

    resource AshEvidence.CandidateSet do
      define :record_candidate_set, action: :record
      define :get_candidate_set, action: :read, get_by: [:id]
    end

    resource AshEvidence.EvalSet do
      define :open_eval_set,
        action: :open,
        args: [:name, :version, :description, :split_seed, :split_provenance]

      define :get_eval_set, action: :read, get_by: [:id]
      define :get_eval_set_by_name_version, action: :by_name_version, args: [:name, :version]
      define :publish_eval_set, action: :publish
    end

    resource AshEvidence.EvalItem do
      define :add_eval_item, action: :add
      define :get_eval_item, action: :read, get_by: [:id]
      define :items_for_set, action: :for_set, args: [:eval_set_id]
    end
  end

  @doc """
  The store loop: make sure `bytes` has a `DocumentVersion` addressed by
  `sha256` in the tenant, then record `inputs` as the addressed atoms of
  one `ParseRun` with `instrument`.

  The version is looked up by `sha256` (passed in, never computed — a
  host whose intake stores a prefixed digest keeps that identity);
  `kind` and `bytes` are used only to ingest the version when absent.
  When the version already has atoms, they are returned with `run: nil,
  cut?: true` — a re-parse is a cut, not a second run. Otherwise a run is
  started, one atom is ingested per input (its `seq`, `text`, `kind`,
  `page`, `geometry` and `source_ids`), and the run is closed `:ok`.
  An empty input list is a valid closed run with no atoms.

  `inputs` is a list of `AshEvidence.Atomize.input()` maps, or a function
  of the started run returning `{:ok, inputs}` or `{:error, reason}` —
  for hosts that derive the atom inputs from the run row itself.

  On an `{:error, reason}` return, or a raise, from the inputs function
  or from any atom ingest: the run's atoms are destroyed, the run is
  marked `:failed`, and the error is returned (or the raise re-raised).

  Options: `:tenant` (the version's tenant), `:config` (a map stored on
  the run row).
  """
  @doc since: "0.2.0"
  @spec keep_atoms(
          kind :: String.t(),
          bytes :: binary(),
          sha256 :: String.t(),
          instrument :: String.t(),
          inputs ::
            [AshEvidence.Atomize.input()]
            | {:ok, [AshEvidence.Atomize.input()]}
            | (AshEvidence.ParseRun.t() ->
                 {:ok, [AshEvidence.Atomize.input()]} | {:error, term()}),
          opts :: keyword()
        ) ::
          {:ok,
           %{
             version: AshEvidence.DocumentVersion.t(),
             run: AshEvidence.ParseRun.t() | nil,
             atoms: [AshEvidence.AddressedAtom.t()],
             cut?: boolean()
           }}
          | {:error, term()}
  def keep_atoms(kind, bytes, sha256, instrument, inputs, opts \\ []) do
    require Ash.Query

    tenant = opts[:tenant]

    version =
      AshEvidence.DocumentVersion
      |> Ash.Query.filter(sha256 == ^sha256)
      |> Ash.read_one!(tenant: tenant, authorize?: false)

    version = version || ingest_document!(kind, bytes, sha256, tenant: tenant)

    case atoms_for_version!(version.id) do
      [] ->
        run = start_run(version.id, instrument, opts[:config])

        try do
          atom_inputs = resolve_inputs(inputs, run)
          atoms = ingest_atoms(version.id, run.id, atom_inputs)
          run = mark_parse_run_ok!(run)
          {:ok, %{version: version, run: run, atoms: atoms, cut?: false}}
        rescue
          e ->
            fail_run(run)
            reraise e, __STACKTRACE__
        catch
          :exit, reason ->
            fail_run(run)
            exit(reason)

          {:keep_atoms_error, reason} ->
            fail_run(run)
            {:error, reason}
        end

      existing ->
        {:ok, %{version: version, run: nil, atoms: existing, cut?: true}}
    end
  end

  defp start_run(version_id, instrument, config) do
    start_parse_run!(version_id, instrument, %{config: config || %{}})
  end

  defp resolve_inputs(inputs, run)

  defp resolve_inputs(inputs, _run) when is_list(inputs), do: inputs
  defp resolve_inputs({:ok, inputs}, _run) when is_list(inputs), do: inputs

  defp resolve_inputs(inputs, run) do
    case inputs.(run) do
      {:ok, list} when is_list(list) -> list
      {:error, reason} -> throw({:keep_atoms_error, reason})
      other -> throw({:keep_atoms_error, other})
    end
  end

  defp ingest_atoms(version_id, run_id, inputs) do
    Enum.map(inputs, fn input ->
      ingest_atom!(version_id, run_id, input.seq, input.text, input.kind, %{
        page: input[:page],
        geometry: input[:geometry],
        source_ids: input[:source_ids] || []
      })
    end)
  end

  defp fail_run(run) do
    Enum.each(atoms_for_run!(run.id), &Ash.destroy!(&1, authorize?: false))
    mark_parse_run_failed!(run)
  end
end
