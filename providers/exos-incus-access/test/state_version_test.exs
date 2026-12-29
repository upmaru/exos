defmodule ExOS.IncusAccess.StateVersionTest do
  use ExUnit.Case, async: true

  alias ExOS.IncusAccess.{Disk, Lists, Record, State}
  alias ExOS.StateVersion

  @moduletag :tmp_dir

  test "the state of a first list has the recorded format", %{tmp_dir: tmp} do
    {directory, owner} = Disk.state(tmp)
    {:ok, record, :none} = State.open(directory, owner, Lists.now())
    {:ok, record} = State.prepare(record, Lists.accepted(), Lists.now())
    {pair, _} = Record.present(record)

    files =
      for {path, {type, mode, content}} <- Enum.sort(Disk.snapshot(directory)) do
        [String.replace(path, pair.id, "ID"), "#{type}", mode, shape(path, content)]
      end

    # Every state that a pair can have belongs to the format too.
    moves = for move <- Record.moves(), do: move |> Tuple.to_list() |> Enum.map(&to_string/1)
    StateVersion.check("state.json", StateVersion.digest([files, moves]))
  end

  defp shape(_, nil), do: nil

  # The names of the fields and the kind of each value.
  defp shape("record.json", content), do: content |> JSON.decode!() |> kinds()
  defp shape(_, pem), do: pem |> String.split("\n") |> hd()

  defp kinds(map) when is_map(map),
    do:
      for(
        {key, value} <- Enum.sort(map),
        do: [key, if(key == "format", do: value, else: kinds(value))]
      )

  defp kinds(list) when is_list(list), do: Enum.map(list, &kinds/1)
  defp kinds(value) when is_integer(value), do: "number"
  defp kinds(value) when is_binary(value), do: "text"
end
