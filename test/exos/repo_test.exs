defmodule ExOS.RepoTest do
  use ExOS.DataCase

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

  test "a database that a later version has migrated is not refused" do
    applied(99_991_231_235_959)
    assert Repo.migrate(Repo, :up, @options) == []
  end
end
