defmodule ExOS.RepoTest do
  use ExOS.DataCase

  alias ExOS.Journal

  @options [all: true, log: false]

  defp applied(version) do
    Repo.query!("INSERT INTO schema_migrations VALUES (?, ?)", [version, "2026-12-27T00:00:00"])
  end

  test "a database of the earlier implementation is refused before any change" do
    # One migration that a start would apply.
    Repo.query!("DROP INDEX journal_output")
    Repo.query!("DELETE FROM schema_migrations WHERE version = 20261226093740")
    applied(20_261_214_184_203)

    assert_raise RuntimeError, ~r/20261214184203\) and is not upgraded\. Delete it/, fn ->
      Repo.migrate(Repo, :up, @options)
    end

    assert Repo.query!("SELECT 1 FROM sqlite_master WHERE name = 'journal_output'").rows == []
  end

  describe "a database that a later version has migrated" do
    @later 99_991_231_235_959

    # The later version has the migrations of this one and one more, which also changes rows.
    defp as_later_version(tmp, fun) do
      previous = Application.fetch_env!(:exos, Repo)
      migrations = Path.join(tmp, "repo/migrations")
      File.mkdir_p!(Path.dirname(migrations))
      File.cp_r!(Ecto.Migrator.migrations_path(Repo), migrations)

      File.write!(Path.join(migrations, "#{@later}_change_meaning.exs"), """
      defmodule ExOS.Repo.Migrations.ChangeMeaning do
        use Ecto.Migration

        def change do
          create table(:later_records)
          execute("INSERT INTO later_records (id) VALUES (7)", "")
        end
      end
      """)

      # Ecto looks for it below the directory of the application.
      priv = Path.relative_to(Path.join(tmp, "repo"), Application.app_dir(:exos), force: true)
      Application.put_env(:exos, Repo, Keyword.put(previous, :priv, priv))
      # The copies define the same modules.
      Code.put_compiler_option(:ignore_module_conflict, true)

      try do
        fun.()
      after
        Code.put_compiler_option(:ignore_module_conflict, false)
        Application.put_env(:exos, Repo, previous)
      end
    end

    # The whole schema and every row.
    defp contents do
      schema = Repo.query!("SELECT type, name, sql FROM sqlite_master ORDER BY type, name").rows
      tables = for ["table", name, _] <- schema, do: name
      {schema, Map.new(tables, &{&1, Repo.query!(~s(SELECT * FROM "#{&1}")).rows})}
    end

    @tag :tmp_dir
    test "is refused without a change, and that version goes on with it", %{tmp_dir: tmp} do
      {:ok, _} = Journal.append(%{kind: "policy", target: "pi", principal: "system:exos"})
      assert as_later_version(tmp, fn -> Repo.migrate(Repo, :up, @options) end) == [@later]
      # One migration of its own that a start would apply.
      Repo.query!("DROP INDEX journal_output")
      Repo.query!("DELETE FROM schema_migrations WHERE version = 20261226093740")
      before = contents()

      error = assert_raise RuntimeError, fn -> Repo.migrate(Repo, :up, @options) end
      assert error.message =~ "used by a later version of ExOS (migrations #{@later})"
      assert error.message =~ "Start the later version again, or put back a copy of the state"
      refute error.message =~ ~r/delete/i
      assert contents() == before

      assert as_later_version(tmp, fn -> Repo.migrate(Repo, :up, @options) end) ==
               [20_261_226_093_740]

      {_, rows} = contents()
      assert rows["later_records"] == [[7]]
      assert rows["journal_entries"] == elem(before, 1)["journal_entries"]
      assert {:ok, {1, _}} = Journal.verified_tip({0, String.duplicate("0", 64)})
    end

    test "is never to be deleted, also if a migration between its own is missing" do
      applied(20_261_214_184_203)
      applied(@later)

      error = assert_raise RuntimeError, fn -> Repo.migrate(Repo, :up, @options) end
      assert error.message =~ "used by a later version of ExOS (migrations #{@later})"
      refute error.message =~ ~r/delete/i
    end
  end
end
