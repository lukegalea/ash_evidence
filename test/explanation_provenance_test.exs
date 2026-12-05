# SPDX-FileCopyrightText: 2026 ash_evidence contributors <https://github.com/lukegalea/ash_evidence>
#
# SPDX-License-Identifier: MIT

defmodule AshEvidence.ExplanationProvenanceTest do
  @moduledoc """
  The atoms an observation cited, as `ash_provenance` steps and gaps, and the walk past each atom to the parse run that
  cut it and the document version that run read: every link that resolves is a step, and every one that does not is a
  typed gap, never a silent drop. No atom text reaches the output.
  """

  use ExUnit.Case, async: true

  alias AshEvidence.Explanation
  alias AshEvidence.Test.Fixtures
  alias AshProvenance.{Address, Gap, Step}

  @moduletag :db

  @base "https://example.test/ae"

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshEvidence.Repo)
    version = Fixtures.ingest_document(91)
    run = Fixtures.start_run(version)
    atoms = Fixtures.seed_atoms(version, run, ["secret clause one", "secret clause two"])

    derived = Address.new!(base: @base, type: "observation", id: Ash.UUID.generate())
    {:ok, version: version, run: run, atoms: atoms, derived: derived}
  end

  defp address(type, id), do: Address.new!(base: @base, type: type, id: id)

  defp relations(steps), do: Enum.map(steps, & &1.relation)

  test "a resolved atom is a was_derived_from step to the atom's address", %{
    atoms: [a, b],
    derived: derived
  } do
    %{steps: steps, gaps: gaps} = Explanation.provenance(derived, [a.id, b.id])

    assert gaps == []

    assert [%Step{relation: :was_derived_from} = first, %Step{relation: :was_derived_from} | _] =
             steps

    assert first.entity == derived
    assert first.antecedent == address("addressed_atom", a.id)
    assert first.granularity == :record
    assert %DateTime{} = first.at
  end

  describe "the walk past the atom" do
    test "names the run that cut each atom, its instrument and status, and the version it read",
         %{
           atoms: [a, b],
           run: run,
           version: version,
           derived: derived
         } do
      AshEvidence.Domain.mark_parse_run_ok!(run)

      %{steps: steps, gaps: []} = Explanation.provenance(derived, [a.id, b.id])

      assert relations(steps) ==
               [:was_derived_from, :was_derived_from] ++
                 [:was_generated_by, :was_generated_by, :was_associated_with, :used]

      activity = "parse_run:" <> run.id

      [gen_a, gen_b] = Enum.filter(steps, &(&1.relation == :was_generated_by))
      assert gen_a.entity == address("addressed_atom", a.id)
      assert gen_b.entity == address("addressed_atom", b.id)
      assert gen_a.activity == activity
      assert %DateTime{} = gen_a.at

      assert %Step{agent_label: "synthetic-test-instrument", activity: ^activity} =
               instrument = Enum.find(steps, &(&1.relation == :was_associated_with))

      assert instrument.summary == "parse run #{run.id}, ok"
      assert instrument.at == run.created_at

      used = Enum.find(steps, &(&1.relation == :used))
      assert used.entity == address("document_version", version.id)
      assert used.activity == activity
      assert used.summary =~ version.id
      assert used.summary =~ version.sha256
    end

    test "is one instrument and one version step per run, however many atoms it cut", %{
      version: version,
      run: run,
      derived: derived
    } do
      atoms = Fixtures.seed_atoms_from(version, run, 3, Enum.map(1..40, &"line #{&1}"))

      %{steps: steps, gaps: []} = Explanation.provenance(derived, Enum.map(atoms, & &1.id))

      counts = Enum.frequencies(relations(steps))

      assert counts == %{
               was_derived_from: 40,
               was_generated_by: 40,
               was_associated_with: 1,
               used: 1
             }
    end

    test "names each run once when the cited atoms come from two runs", %{
      atoms: [a, _],
      version: version,
      derived: derived
    } do
      second = Fixtures.start_run(version, instrument: "synthetic-second-pass")
      [c] = Fixtures.seed_atoms_from(version, second, 3, ["third clause"])

      %{steps: steps, gaps: []} = Explanation.provenance(derived, [a.id, c.id])

      assert steps
             |> Enum.filter(&(&1.relation == :was_associated_with))
             |> Enum.map(& &1.agent_label) ==
               ["synthetic-test-instrument", "synthetic-second-pass"]

      assert [%Step{}, %Step{}] = Enum.filter(steps, &(&1.relation == :used))
    end

    test "a run the reader may not read is an unreadable gap of the atom, and stops there", %{
      derived: derived
    } do
      # The atom is filed under a version in the reader's tenant; the run that cut it read a version in another one.
      mine = Fixtures.ingest_document(92, tenant: "tenant-a")
      theirs = Fixtures.ingest_document(93, tenant: "tenant-b")
      run = Fixtures.start_run(theirs)
      [atom] = Fixtures.seed_atoms(mine, run, ["clause"])

      %{steps: steps, gaps: gaps} =
        Explanation.provenance(derived, [atom.id], tenant: "tenant-a", existence_opts: [])

      assert relations(steps) == [:was_derived_from]
      assert gaps == [Gap.new!(kind: :unreadable, of: address("addressed_atom", atom.id))]
      refute inspect(gaps) =~ run.id
    end

    test "a run that is gone is an erased gap of the atom", %{
      atoms: [a, _],
      run: run,
      derived: derived
    } do
      orphan!(:parse_run, run.id)

      %{steps: steps, gaps: [gap]} = Explanation.provenance(derived, [a.id], existence_opts: [])

      assert relations(steps) == [:was_derived_from]
      assert %Gap{kind: :erased, receipt: nil} = gap
      assert gap.of == address("addressed_atom", a.id)
      assert gap.summary == "the parse run that cut this atom is gone"
    end

    test "a document version that is gone is an erased gap of the run, after the run's instrument",
         %{
           atoms: [a, _],
           run: run,
           version: version,
           derived: derived
         } do
      orphan!(:document_version, version.id)

      %{steps: steps, gaps: [gap]} = Explanation.provenance(derived, [a.id], existence_opts: [])

      assert relations(steps) == [:was_derived_from, :was_generated_by, :was_associated_with]
      assert %Gap{kind: :erased} = gap
      assert gap.of == address("parse_run", run.id)
      assert gap.summary == "the document version this run read is gone"
    end

    test "an atom that does not resolve is not walked", %{atoms: [a, b], derived: derived} do
      Ash.destroy!(b, authorize?: false)

      %{steps: steps} = Explanation.provenance(derived, [a.id, b.id])

      assert Enum.all?(
               Enum.filter(steps, &(&1.relation == :was_generated_by)),
               &(&1.entity == address("addressed_atom", a.id))
             )
    end
  end

  test "no atom text reaches the output", %{atoms: [a, b], derived: derived} do
    out = Explanation.provenance(derived, [a.id, b.id, Ash.UUID.generate()])

    refute inspect(out) =~ "secret clause"
  end

  test "a repeated id is walked once", %{atoms: [a, _], derived: derived} do
    assert %{steps: steps, gaps: []} = Explanation.provenance(derived, [a.id, a.id])
    assert relations(steps) == [:was_derived_from, :was_generated_by, :was_associated_with, :used]
  end

  describe "an id that does not resolve" do
    test "is an erased gap, listed by id, when the row is gone", %{
      atoms: [a, b],
      derived: derived
    } do
      Ash.destroy!(b, authorize?: false)

      %{steps: steps, gaps: gaps} = Explanation.provenance(derived, [a.id, b.id])

      assert [%Step{relation: :was_derived_from} | _walk] = steps
      assert [%Gap{kind: :erased, of: ^derived, receipt: nil} = gap] = gaps
      assert gap.summary =~ b.id
    end

    test "carries the erasure receipt as the gap's receipt and a was_invalidated_by step", %{
      atoms: [a, _],
      derived: derived
    } do
      Ash.destroy!(a, authorize?: false)
      receipt = "shred_receipt:" <> Ash.UUID.generate()

      %{steps: [step], gaps: [gap]} =
        Explanation.provenance(derived, [a.id], receipts: %{a.id => receipt})

      assert %Step{relation: :was_invalidated_by, activity: ^receipt} = step
      assert step.entity == Address.new!(base: @base, type: "addressed_atom", id: a.id)
      assert %Gap{kind: :erased, receipt: ^receipt} = gap
    end

    test "is unreadable, with nothing else, when it still exists for the existence read", %{
      atoms: [a, _],
      derived: derived
    } do
      %{steps: [], gaps: [gap]} =
        Explanation.provenance(derived, [a.id], tenant: "another-tenant", existence_opts: [])

      assert gap == Gap.new!(kind: :unreadable, of: derived)
    end

    test "is erased, not unreadable, when no existence read is given", %{
      atoms: [a, _],
      derived: derived
    } do
      %{gaps: [%Gap{kind: :erased}]} =
        Explanation.provenance(derived, [a.id], tenant: "another-tenant")
    end

    test "that is not a UUID never named an atom: not_recorded", %{derived: derived} do
      assert %{steps: [], gaps: [%Gap{kind: :not_recorded, of: ^derived}]} =
               Explanation.provenance(derived, ["not-a-uuid"])
    end
  end

  test "no cited atoms is an empty answer", %{derived: derived} do
    assert %{steps: [], gaps: []} = Explanation.provenance(derived, [])
  end

  # A version's runs and atoms are deleted with it, by cascade, so a walk only meets a missing run or version when an
  # erasure removed it between the walk's reads. The test leaves that state directly: with this sandboxed
  # transaction's foreign-key triggers off, the one row goes and its children stay. Test-only raw SQL: no action
  # deletes a row without its cascade, by design.
  defp orphan!(table, id) do
    repo = AshEvidence.Repo
    Ecto.Adapters.SQL.query!(repo, "SET LOCAL session_replication_role = replica", [])
    Ecto.Adapters.SQL.query!(repo, delete(table), [Ecto.UUID.dump!(id)])
    Ecto.Adapters.SQL.query!(repo, "SET LOCAL session_replication_role = DEFAULT", [])
  end

  defp delete(:parse_run), do: "DELETE FROM parse_runs WHERE id = $1"
  defp delete(:document_version), do: "DELETE FROM document_versions WHERE id = $1"
end
