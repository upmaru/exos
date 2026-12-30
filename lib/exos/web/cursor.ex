defmodule ExOS.Web.Cursor do
  @moduledoc """
  The signed query of a read: the exclusive journal cursor and the filter by namespace.
  """

  alias ExOS.Journal.Filter

  @type error :: {:error, :invalid_cursor | :invalid_request}

  @doc """
  Reads `after=17&namespace=web&target=pi`, in any order. `fields` are the names that the
  route takes. Without `after` it starts at the beginning, and without `namespace` there is
  no filter. The values are taken as they are, so nothing may be percent-encoded.
  """
  @spec parse(String.t(), [String.t()]) :: {:ok, non_neg_integer(), Filter.t() | nil} | error()
  def parse(query, fields) do
    with {:ok, values} <- values(query, fields),
         {:ok, cursor} <- sequence(Map.get(values, "after", "0")),
         {:ok, filter} <- Filter.new(values["namespace"], values["target"]),
         do: {:ok, cursor, filter}
  end

  defp values("", _), do: {:ok, %{}}

  defp values(query, fields) do
    pairs = query |> String.split("&") |> Enum.map(&String.split(&1, "=", parts: 2))
    names = Enum.map(pairs, &hd/1)

    if Enum.all?(pairs, &match?([_, _], &1)) and names -- fields == [],
      do: {:ok, Map.new(pairs, &List.to_tuple/1)},
      else: {:error, :invalid_cursor}
  end

  @doc "Reads a canonical journal sequence."
  @spec sequence(String.t()) :: {:ok, non_neg_integer()} | {:error, :invalid_cursor}
  def sequence(value) when byte_size(value) in 1..16 do
    with {n, ""} when n in 0..9_007_199_254_740_991 <- Integer.parse(value),
         ^value <- Integer.to_string(n) do
      {:ok, n}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  def sequence(_), do: {:error, :invalid_cursor}
end
