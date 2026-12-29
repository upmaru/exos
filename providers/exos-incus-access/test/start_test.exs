defmodule ExOS.IncusAccess.StartTest do
  use ExUnit.Case, async: true

  alias ExOS.IncusAccess.Start

  @moduletag :tmp_dir

  test "the value stays until the directory is empty again", %{tmp_dir: tmp} do
    value = Start.value(tmp)
    assert value =~ ~r/\A[0-9a-f]{32}\z/
    assert Start.value(tmp) == value

    File.rm!(Path.join(tmp, "start"))
    assert Start.value(tmp) != value
  end

  test "an unusable file gets a new value", %{tmp_dir: tmp} do
    for content <- ["", "9f2c", String.duplicate("0", 32) <> "\n"] do
      File.write!(Path.join(tmp, "start"), content)
      value = Start.value(tmp)
      assert value =~ ~r/\A[0-9a-f]{32}\z/
      assert Start.value(tmp) == value
    end
  end

  test "a directory in the place of a file stops the program and stays", %{tmp_dir: tmp} do
    for {name, error} <- [{"start", File.RenameError}, {"start.new", File.Error}] do
      directory = Path.join([tmp, name <> "-case", name])
      File.mkdir_p!(directory)
      assert_raise error, fn -> Start.value(Path.dirname(directory)) end
      assert File.dir?(directory)
    end
  end
end
