# SPDX-FileCopyrightText: 2026 ash_evidence contributors <https://github.com/lukegalea/ash_evidence>
#
# SPDX-License-Identifier: MIT

defmodule AshEvidence.Atomize do
  @moduledoc """
  Pure text-to-input helpers for the store loop: turn decoded instrument
  output into the `[input()]` lists `AshEvidence.Domain.keep_atoms/6`
  records. No database, no instrument call, no dependency beyond the
  standard library — the host decodes its workbook or document and hands
  the pieces over.

  Every returned input is a plain map with the fields `keep_atoms/6`
  writes into an `AshEvidence.AddressedAtom`: `seq` (continuous from 1),
  `text`, `kind`, and optional `page`, `geometry` and `source_ids`.
  """

  @typedoc since: "0.2.0"
  @type input :: %{
          required(:seq) => pos_integer(),
          required(:text) => String.t(),
          required(:kind) => AshEvidence.AtomKind.t(),
          optional(:page) => pos_integer() | nil,
          optional(:geometry) => map() | nil,
          optional(:source_ids) => [String.t()]
        }

  @typedoc since: "0.2.0"
  @type lines_opt :: {:pages, :form_feed | :none} | {:blank, :skip} | {:trim, :trailing}

  @doc """
  Split a text document into one `:line` atom per non-blank line.

  ## Options

    * `:pages` — `:none` (default) leaves every atom's `page` `nil`;
      `:form_feed` splits the text on form-feed characters and numbers the
      parts 1-based. Two or more parts produce pages; a single part (no
      form feed at all) leaves `page` `nil`.
    * `:blank` — `:skip` (default) drops blank lines.
    * `:trim` — `:trailing` (default) trims trailing whitespace off each
      line before storing it.

  Returns `{:error, :not_text}` when the content is not text (not a
  binary, or not valid UTF-8).
  """
  @doc since: "0.2.0"
  @spec lines(binary(), [lines_opt()]) :: {:ok, [input()]} | {:error, :not_text}
  def lines(content, opts \\ [])

  def lines(content, _opts) when not is_binary(content), do: {:error, :not_text}

  def lines(content, opts) do
    if String.valid?(content) do
      {:ok, atom_lines(content, opts)}
    else
      {:error, :not_text}
    end
  end

  @doc """
  Turn decoded workbook sheets into `:cell` atoms.

  `sheets` is the decoded workbook — one `{sheet_name, cells}` entry per
  sheet, `cells` an enumerable of `{key, value}` pairs. `texts` names,
  per sheet, the text entries to keep: one `{sheet_name, entries}` per
  sheet, `entries` again an enumerable of `{key, value}` pairs whose
  values must be text. (Passing `sheets` as the second argument too is
  the keep-exported case: every text cell becomes an atom.)

  Each text value yields one input with `kind: :cell` and `page` set to
  the sheet's 1-based position in `sheets`; a sheet named in `texts` but
  absent from `sheets` gets `page: nil`. Blank values are skipped
  (`blank: :skip`, the only behaviour). A non-text value returns
  `{:error, {:not_text, sheet_name, key}}` naming the offending entry.
  `seq` is continuous from 1 across the whole call.
  """
  @doc since: "0.2.0"
  @spec cells(
          [{sheet :: String.t(), cells :: term()}],
          [{sheet :: String.t(), text :: term()}],
          keyword()
        ) ::
          {:ok, [input()]} | {:error, {:not_text, sheet :: String.t(), key :: term()}}
  def cells(sheets, texts, _opts \\ []) do
    positions = Map.new(Enum.with_index(sheets, 1), fn {{name, _cells}, idx} -> {name, idx} end)

    texts
    |> Enum.flat_map(fn {sheet, entries} ->
      Enum.map(entries || [], fn {key, value} -> {sheet, key, value} end)
    end)
    |> keep_text_entries(positions)
  end

  @doc """
  Lowercase-hex SHA-256 of `content`, no prefix. The store loop passes
  the digest in — the host keeps its identity (some hosts store a
  prefixed digest) — so this is only the common way to compute it.
  """
  @doc since: "0.2.0"
  @spec sha256(binary()) :: String.t()
  def sha256(content) when is_binary(content) do
    :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
  end

  defp keep_text_entries(entries, positions) do
    entries
    |> Enum.reduce_while({:ok, [], 1}, fn {sheet, key, value}, {:ok, acc, seq} ->
      cond do
        blank?(value, blank: :skip) ->
          {:cont, {:ok, acc, seq}}

        is_binary(value) and String.valid?(value) ->
          input = %{
            seq: seq,
            text: String.trim_trailing(value),
            kind: :cell,
            page: positions[sheet],
            geometry: nil,
            source_ids: []
          }

          {:cont, {:ok, [input | acc], seq + 1}}

        true ->
          {:halt, {:error, {sheet, key}}}
      end
    end)
    |> case do
      {:ok, inputs, _} -> {:ok, Enum.reverse(inputs)}
      {:error, {sheet, key}} -> {:error, {:not_text, sheet, key}}
    end
  end

  defp atom_lines(content, opts) do
    if Keyword.get(opts, :pages, :none) == :form_feed do
      content |> String.split("\f") |> pages(opts)
    else
      content |> keep_lines(opts) |> number(nil)
    end
  end

  defp pages([texts], opts), do: number(keep_lines(texts, opts), nil)

  defp pages(parts, opts) do
    parts |> Enum.map(&keep_lines(&1, opts)) |> Enum.with_index(1) |> paged() |> number_pages()
  end

  defp paged(parts) do
    parts |> Enum.flat_map(fn {texts, page} -> Enum.map(texts, &{&1, page}) end)
  end

  defp number_pages(text_pages) do
    {inputs, _} =
      Enum.map_reduce(text_pages, 1, fn {text, page}, seq ->
        {line_input(text, page, seq), seq + 1}
      end)

    inputs
  end

  defp keep_lines(part, opts) do
    part
    |> split_lines()
    |> Enum.map(&trim_line(&1, opts))
    |> Enum.reject(&blank?(&1, opts))
  end

  defp split_lines(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.replace_suffix(&1, "\r", ""))
  end

  defp trim_line(line, opts) do
    if Keyword.get(opts, :trim, :trailing) == :trailing do
      String.trim_trailing(line)
    else
      line
    end
  end

  defp number(texts, page) do
    {inputs, _} =
      Enum.map_reduce(texts, 1, fn text, seq -> {line_input(text, page, seq), seq + 1} end)

    inputs
  end

  defp line_input(text, page, seq) do
    %{seq: seq, text: text, kind: :line, page: page, geometry: nil, source_ids: []}
  end

  defp blank?(value, _opts) when not is_binary(value), do: false

  defp blank?(value, _opts) do
    String.trim_trailing(value) == ""
  end
end
