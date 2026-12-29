defmodule ExOS.StateVersionTest do
  # It captures standard error, which all tests share.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias ExOS.Journal.KeyFile
  alias ExOS.{Repo, StateVersion}

  @moduletag :tmp_dir

  test "the database of a first start has the recorded format", %{tmp_dir: tmp} do
    options = [name: nil, database: Path.join(tmp, "exos.db"), pool: DBConnection.ConnectionPool]
    disk = start_supervised!({Repo, options})
    previous = Repo.put_dynamic_repo(disk)
    # Other tests have loaded the same migrations.
    Code.put_compiler_option(:ignore_module_conflict, true)

    migrations =
      try do
        Repo.migrate(Repo, :up, all: true, log: false)
      after
        Code.put_compiler_option(:ignore_module_conflict, false)
        Repo.put_dynamic_repo(previous)
      end

    :ok = stop_supervised(Repo)
    StateVersion.check("state.json", StateVersion.databases(tmp, migrations))
  end

  test "a new checkpoint key has the recorded form", %{tmp_dir: tmp} do
    [secret, open] = for name <- ~w(secret open), do: Path.join(tmp, name)
    Enum.each([secret, open], &File.mkdir!/1)
    File.chmod!(secret, 0o700)
    key = Path.join(secret, "checkpoint.der")

    assert with_io(:stderr, fn -> KeyFile.run(key, Path.join(open, "public.key")) end) ==
             {0, "ExOS checkpoint key: Made a new key.\n"}

    # The last 32 bytes are the seed.
    der = File.read!(key)
    fixed = Base.encode16(binary_part(der, 0, byte_size(der) - 32), case: :lower)
    form = StateVersion.digest([byte_size(der), fixed])
    StateVersion.check("checkpoint-key.state.json", form)
  end

  describe "a record" do
    defp record(tmp, content) do
      path = Path.join(tmp, "state.json")
      File.write!(path, JSON.encode!(content))
      path
    end

    test "is compared in its highest version", %{tmp_dir: tmp} do
      digests = Map.new(1..10, &{"#{&1}", "digest #{&1}"})
      assert StateVersion.check(record(tmp, digests), "digest 10") == :ok

      error =
        assert_raise ExUnit.AssertionError, fn ->
          StateVersion.check(record(tmp, digests), "digest 9")
        end

      # Both ways on.
      assert error.message =~ ~s(replace its digest.\n    "10": "digest 9")
      assert error.message =~ ~s(add the next version.\n    "11": "digest 9")
    end

    test "has every version from 1", %{tmp_dir: tmp} do
      records =
        for versions <- [[], ["2"], ["1", "3"], ["01"], ["v1"]],
            do: Map.new(versions, &{&1, "digest"})

      for content <- [["digest"] | records] do
        path = record(tmp, content)

        assert_raise ExUnit.AssertionError, ~r/without a gap/, fn ->
          StateVersion.check(path, "digest")
        end
      end
    end
  end
end
