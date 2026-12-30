defmodule ExOS.Lifecycle.RebuildTest do
  @moduledoc """
  The fixture is a journal that ExOS wrote, with an execution and an approval in every
  state, and the rows and the activity feed that belong to it.
  """
  use ExOS.DataCase

  alias ExOS.Capability.Audit
  alias ExOS.{Executions, Journal}
  alias ExOS.Executions.Events
  alias ExOS.Journal.{Entry, Namespace, Replay}

  @fixture "test/fixtures/journal-every-state.json" |> File.read!() |> Jason.decode!()
  @host "exos-vz-1"

  setup do
    for row <- @fixture["journal_entries"] do
      {columns, values} = Enum.unzip(row)
      marks = Enum.map_join(columns, ", ", fn _ -> "?" end)

      Repo.query!(
        "INSERT INTO journal_entries (#{Enum.join(columns, ", ")}) VALUES (#{marks})",
        values
      )
    end

    assert {:ok, 94} = Journal.verify_chain()
    assert {:ok, 94} = Replay.rebuild()
    :ok
  end

  test "a rebuild gives each record its state, version and other values" do
    states = %{
      "executions" =>
        ~w(awaiting_approval denied failed indeterminate not_submitted recorded running succeeded),
      "capability_approvals" => ~w(approved consumed denied expired pending)
    }

    for {table, all} <- states do
      %{columns: columns, rows: rows} = Repo.query!("SELECT * FROM #{table} ORDER BY id")
      rows = Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
      assert rows == Enum.sort_by(@fixture[table], & &1["id"])
      assert rows |> Enum.map(& &1["current_state"]) |> Enum.uniq() |> Enum.sort() == all
    end

    assert {:ok, 94} = Replay.verify()
  end

  test "every governed write has its namespace, and no metadata names one" do
    for %{"governed" => governed} = row <- @fixture["executions"],
        do: assert(row["namespace"] == if(governed == "write", do: "agents"))

    for entry <- Repo.all(Entry) do
      metadata = Journal.metadata(entry)
      assert Namespace.check(%{Map.from_struct(entry) | metadata: metadata}) == :ok
      for name <- ~w(project projects namespace), do: refute(is_map_key(metadata, name))

      # Only the request for an operation of ExOS core has the digest of its resources.
      core? = entry.kind == "approval_requested" and not is_map_key(metadata, "execution_id")
      assert is_map_key(metadata, "resources_sha256") == core?
    end
  end

  test "the feed names the state after each entry" do
    previous = for key <- [Audit, Executions], do: {key, Application.fetch_env(:exos, key)}
    caller = {"macus", "owner", @host}
    Application.put_env(:exos, Audit, %{caller => ["journal.read"]})
    Application.put_env(:exos, Executions, %{caller => %{read_own: true}})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, prior} -> Application.put_env(:exos, key, prior)
          :error -> Application.delete_env(:exos, key)
        end
      end
    end)

    a = %{
      gateway: "macus",
      principal: "owner",
      target: @host,
      api_version: "1",
      generation: nil,
      scopes: ["executions.read", "journal.read"]
    }

    feed =
      Stream.unfold(0, fn
        nil ->
          nil

        cursor ->
          {:ok, page} = Events.page(a, "activity:" <> @host, cursor)
          {page.events, if(page.more, do: page.after)}
      end)

    events = for page <- feed, {name, payload} <- page, do: [name, payload]
    assert length(events) == 58
    assert events |> Jason.encode!() |> Jason.decode!() == @fixture["feed"]
  end
end
