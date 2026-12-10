# SPDX-FileCopyrightText: 2026 ash_evidence contributors <https://github.com/lukegalea/ash_evidence>
#
# SPDX-License-Identifier: MIT

defmodule AshEvidence.AtomizeTest do
  @moduledoc """
  The pure atomizing helpers and the `keep_atoms/6` store loop.
  """

  use ExUnit.Case, async: true

  alias AshEvidence.Atomize
  alias AshEvidence.Domain

  @moduletag :db

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshEvidence.Repo)
    :ok
  end

  describe "lines/2" do
    test "one :line atom per non-blank line, seq continuous, no page" do
      {:ok, inputs} = Atomize.lines("alpha\n\nbeta  \n\ngamma")

      assert [
               %{seq: 1, text: "alpha", kind: :line, page: nil},
               %{seq: 2, text: "beta", kind: :line, page: nil},
               %{seq: 3, text: "gamma", kind: :line, page: nil}
             ] = inputs
    end

    test "form-feed pages number 1-based; a single part has no page" do
      {:ok, inputs} = Atomize.lines("one\r\ntwo\fthree", pages: :form_feed)

      assert [
               %{seq: 1, text: "one", page: 1},
               %{seq: 2, text: "two", page: 1},
               %{seq: 3, text: "three", page: 2}
             ] = inputs

      {:ok, inputs} = Atomize.lines("solo", pages: :form_feed)
      assert [%{seq: 1, text: "solo", page: nil}] = inputs
    end

    test "non-text input is refused" do
      assert {:error, :not_text} = Atomize.lines(nil)
      assert {:error, :not_text} = Atomize.lines(<<0xFFFF::16>>)
    end
  end

  describe "cells/3" do
    test "page is the sheet's 1-based position; blanks skipped; seq continuous" do
      sheets = [{"Summary", []}, {"Details", [{"a", "kept"}]}]

      {:ok, inputs} =
        Atomize.cells(sheets, [
          {"Summary", [{"q1", "  "}]},
          {"Details", [{"a", "kept"}, {"b", "also"}]}
        ])

      assert [
               %{seq: 1, text: "kept", kind: :cell, page: 2},
               %{seq: 2, text: "also", kind: :cell, page: 2}
             ] = inputs
    end

    test "a non-text value names the sheet and key" do
      sheets = [{"Sheet1", []}]

      assert {:error, {:not_text, "Sheet1", 2}} =
               Atomize.cells(sheets, [{"Sheet1", [{"q", "ok"}, {2, 42}]}])
    end

    test "a sheet absent from the workbook gets page nil" do
      {:ok, inputs} = Atomize.cells([], [{"Ghost", [{"k", "v"}]}])
      assert [%{text: "v", page: nil, kind: :cell}] = inputs
    end
  end

  describe "sha256/1" do
    test "lowercase hex, no prefix" do
      assert Atomize.sha256("abc") ==
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    end
  end

  describe "Domain.keep_atoms/6" do
    test "ingests a version, a run and the atoms, closed ok" do
      text = "alpha\nbeta"
      sha = Atomize.sha256(text)

      {:ok, result} =
        Domain.keep_atoms("text/plain", text, sha, "host/demo", Atomize.lines(text),
          tenant: tenant(),
          config: %{"mode" => "demo"}
        )

      assert result.cut? == false
      assert result.run.status == :ok
      assert result.run.config == %{"mode" => "demo"}
      assert result.version.sha256 == sha

      assert [%{seq: 1, text: "alpha", kind: :line}, %{seq: 2, text: "beta", kind: :line}] =
               result.atoms
    end

    test "a version that already has atoms is a cut: no run, existing atoms" do
      text = "cut me"
      sha = Atomize.sha256(text)
      t = tenant()

      {:ok, first} =
        Domain.keep_atoms("text/plain", text, sha, "host/demo", Atomize.lines(text), tenant: t)

      {:ok, second} =
        Domain.keep_atoms("text/plain", text, sha, "host/other", Atomize.lines(text), tenant: t)

      assert first.cut? == false
      assert second.cut? == true
      assert second.run == nil
      assert second.version.id == first.version.id
      assert Enum.map(second.atoms, & &1.id) == Enum.map(first.atoms, & &1.id)
    end

    test "an empty input list closes the run ok with no atoms" do
      {:ok, result} = Domain.keep_atoms("text/plain", "x", Atomize.sha256("x"), "host/demo", [])

      assert result.atoms == []
      assert result.run.status == :ok
      assert result.cut? == false
    end

    test "a failing inputs function leaves no atoms and a :failed run" do
      sha = Atomize.sha256("will fail")

      assert {:error, :decode_failed} =
               Domain.keep_atoms("text/plain", "will fail", sha, "host/demo", fn _run ->
                 {:error, :decode_failed}
               end)

      version = version_by_sha(sha)
      assert version
      assert [] == Domain.atoms_for_version!(version.id)

      [run] = runs_for(version.id)
      assert run.status == :failed
    end

    test "a raising inputs function destroys the run's atoms and re-raises" do
      sha = Atomize.sha256("will raise")

      assert_raise RuntimeError, "boom", fn ->
        Domain.keep_atoms("text/plain", "will raise", sha, "host/demo", fn _run ->
          raise "boom"
        end)
      end

      version = version_by_sha(sha)
      [run] = runs_for(version.id)
      assert run.status == :failed
      assert [] == Domain.atoms_for_version!(version.id)
    end

    test "an atom ingest failure cleans the run up" do
      sha = Atomize.sha256("bad atoms")

      assert_raise Ash.Error.Invalid, fn ->
        Domain.keep_atoms("text/plain", "bad atoms", sha, "host/demo", fn _run ->
          {:ok, [%{seq: 1, text: "no such kind", kind: :no_such_kind, page: nil}]}
        end)
      end

      version = version_by_sha(sha)
      assert [] == Domain.atoms_for_version!(version.id)
      [%{status: :failed}] = runs_for(version.id)
    end

    test "the same bytes in another tenant are another version" do
      text = "shared bytes"

      {:ok, a} =
        Domain.keep_atoms(
          "text/plain",
          text,
          Atomize.sha256(text),
          "host/demo",
          Atomize.lines(text),
          tenant: "tenant-a"
        )

      {:ok, b} =
        Domain.keep_atoms(
          "text/plain",
          text,
          Atomize.sha256(text),
          "host/demo",
          Atomize.lines(text),
          tenant: "tenant-b"
        )

      refute a.version.id == b.version.id
    end
  end

  defp tenant, do: "atomize-#{System.unique_integer([:positive])}"

  defp version_by_sha(sha) do
    require Ash.Query

    AshEvidence.DocumentVersion
    |> Ash.Query.filter(sha256 == ^sha)
    |> Ash.read_one!(authorize?: false)
  end

  defp runs_for(version_id) do
    require Ash.Query

    AshEvidence.ParseRun
    |> Ash.Query.filter(document_version_id == ^version_id)
    |> Ash.read!(authorize?: false)
  end
end
