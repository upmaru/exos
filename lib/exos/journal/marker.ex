defmodule ExOS.Journal.Marker do
  @moduledoc """
  What a removed journal prefix leaves behind: used dispatch IDs, so a stale repeat
  cannot create work again, refusal keys, so replaying an old assertion adds
  nothing, and the reader key history.

  The snapshot digest folds the markers in sequence order from 64 zeros:

      digest = hex SHA-256("exos-journal-snapshot/1" <> <<0>> <> canonical JSON of
        previous, sequence, kind, gateway, key and code)

  absent fields left out. A gateway that verified the previous cut therefore needs
  only the entries since then to check the next one.
  """

  use ExOS.Schema

  alias ExOS.CanonicalJSON

  @domain "exos-journal-snapshot/1" <> <<0>>
  @fields [:sequence, :kind, :gateway, :key, :code]

  schema "journal_markers" do
    field(:sequence, :integer)
    field(:kind, :string)
    field(:gateway, :string)
    field(:key, :string)
    field(:code, :string)
  end

  @type t :: %__MODULE__{}

  @doc "The marker one entry document leaves, if any."
  @spec from_document(map()) :: t() | nil
  def from_document(%{"sequence" => sequence, "kind" => kind, "metadata" => metadata} = document) do
    case marker(kind, metadata) do
      nil ->
        nil

      fields ->
        struct!(__MODULE__, [sequence: sequence, gateway: document["gateway"]] ++ fields)
    end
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

  # A receipt from before dispatch IDs were hashed has its ID in the binding.
  defp marker(kind, %{"dispatch_id" => id}) when kind in ["execution_recorded", "receipt_bound"],
    do: [kind: "dispatch", key: id]

  defp marker("refusal", %{"assertion_id" => id, "code" => code}),
    do: [kind: "refusal", key: id, code: code]

  defp marker("policy", %{"event" => "reader_key"} = metadata),
    do: [kind: "reader_key", key: metadata["key_id"]]

  defp marker(_, _), do: nil
end
