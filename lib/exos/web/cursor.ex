defmodule ExOS.Web.Cursor do
  @moduledoc "The exclusive journal cursor in the signed query of a replay request."

  @doc "Reads `after=17`. No query starts at the beginning."
  @spec parse(String.t()) :: {:ok, non_neg_integer()} | {:error, :invalid_cursor}
  def parse(""), do: {:ok, 0}
  def parse("after=" <> value), do: sequence(value)
  def parse(_), do: {:error, :invalid_cursor}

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
