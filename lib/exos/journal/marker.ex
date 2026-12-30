defmodule ExOS.Journal.Marker do
  @moduledoc """
  What a removed journal prefix leaves behind: used dispatch IDs, so a stale repeat
  cannot create work again, refusal keys, so replaying an old assertion adds
  nothing, the reader key history, and approved normals.

  A normal lasts longer than its entry. So its marker has the whole document of the entry
  as canonical JSON, and in `key` the five fields that say for whom and where it holds.
  Only the last entry of each key in a prefix leaves one. If that entry ended the normal,
  the marker says so to those of earlier cuts, and which revision was the last.

  The snapshot digest folds the markers in sequence order from 64 zeros:

      digest = hex SHA-256("exos-journal-snapshot/1" <> <<0>> <> canonical JSON of
        previous, sequence, kind, gateway, key, code and document)

  absent fields left out. A gateway that verified the previous cut therefore needs
  only the entries since then to check the next one.
  """

  use ExOS.Schema

  alias ExOS.CanonicalJSON
  alias ExOS.Normals.Document

  @domain "exos-journal-snapshot/1" <> <<0>>
  @fields [:sequence, :kind, :gateway, :key, :code, :document]

  schema "journal_markers" do
    field(:sequence, :integer)
    field(:kind, :string)
    field(:gateway, :string)
    field(:key, :string)
    field(:code, :string)
    field(:document, :string)
  end

  @type t :: %__MODULE__{}

  @doc "The marker one entry document leaves, if any."
  @spec from_document(map()) :: t() | nil
  def from_document(%{"sequence" => sequence, "kind" => kind, "metadata" => metadata} = document) do
    case marker(kind, metadata, document) do
      nil ->
        nil

      fields ->
        struct!(__MODULE__, [sequence: sequence, gateway: document["gateway"]] ++ fields)
    end
  end

  @doc "What of the markers of one removed range is kept, in the same order."
  @spec kept([t()]) :: [t()]
  def kept(markers) do
    last = for %{kind: "normal"} = marker <- markers, into: %{}, do: {marker.key, marker.sequence}
    Enum.filter(markers, &(&1.kind != "normal" or last[&1.key] == &1.sequence))
  end

  @doc "Folds one marker into the snapshot digest."
  @spec digest(t(), String.t()) :: String.t()
  def digest(%__MODULE__{} = marker, previous) do
    fields =
      marker
      |> Map.take(@fields)
      |> Map.put(:previous, previous)
      |> Map.reject(fn {_, value} -> is_nil(value) end)

    :crypto.hash(:sha256, @domain <> CanonicalJSON.encode!(fields)) |> Base.encode16(case: :lower)
  end

  defp marker("execution_recorded", %{"dispatch_id" => id}, _), do: [kind: "dispatch", key: id]

  defp marker("refusal", %{"assertion_id" => id, "code" => code}, _),
    do: [kind: "refusal", key: id, code: code]

  defp marker("policy", %{"event" => "reader_key"} = metadata, _),
    do: [kind: "reader_key", key: metadata["key_id"]]

  # Those who read the journal get the hash beside the document.
  defp marker("normal", _, entry) do
    document = Map.delete(entry, "entry_hash")
    [kind: "normal", key: normal(entry), document: CanonicalJSON.encode!(document)]
  end

  defp marker(_, _, _), do: nil

  @doc "The `key` of the markers of this normal."
  @spec normal(map()) :: String.t()
  def normal(entry), do: entry |> Document.key() |> CanonicalJSON.encode!()
end
