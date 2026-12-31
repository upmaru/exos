defmodule ExOS.Policy.ActivationTest do
  use ExOS.DataCase

  import ExOS.PolicyFixtures

  alias ExOS.Journal
  alias ExOS.Journal.Entry
  alias ExOS.Policy.{Revision, Store}

  @host "host"
  @targets ["one", "two"]

  setup do
    start_supervised!({Store, mode: :baseline, issuer: "macus", target: @host})
    :ok
  end

  defp bytes(kind, revision, grants) do
    fields(kind, %{"target" => @host, "revision" => revision, "grants" => grants})
    |> Jason.encode!()
  end

  defp baseline(revision, names) do
    grant = open_grant(%{"targets" => @targets, "namespaces" => names})
    grants = [grant, %{grant | "id" => "also", "targets" => ["one"]}]
    Store.activate(bytes("baseline", revision, grants))
  end

  defp owner(revision, grants) do
    document = bytes("owner_grants", revision, grants)
    Store.activate_owner_grants(document, "owner", %{gateway: "macus"})
  end

  defp entries do
    Repo.all(from e in Entry, where: e.kind == "policy", order_by: e.sequence)
  end

  defp changes do
    for entry <- entries(), entry.namespace != nil do
      assert entry.content_sha256 == nil
      {entry.target, entry.namespace, Journal.metadata(entry)["event"]}
    end
  end

  test "opens and closes once per target, even with overlapping grants" do
    for {revision, names, expected} <- [
          {1, ["api"], [{"api", "namespace_opened"}]},
          {2, ["api", "web"], [{"web", "namespace_opened"}]},
          {3, ["web"], [{"api", "namespace_closed"}]},
          {4, ["api"], [{"api", "namespace_opened"}, {"web", "namespace_closed"}]},
          {5, ["api"], []},
          {6, [], [{"api", "namespace_closed"}]}
        ] do
      before = length(changes())
      assert {:ok, :activated} = baseline(revision, names)
      assert {:ok, :unchanged} = baseline(revision, names)
      additions = Enum.drop(changes(), before)

      assert Enum.sort(additions) ==
               for(target <- @targets, {name, event} <- expected, do: {target, name, event})
    end

    assert Enum.count(entries(), &is_nil(&1.namespace)) == 6
    assert Enum.all?(entries(), &(&1.principal == "system:exos" and is_nil(&1.gateway)))
    assert {:ok, _} = Journal.verify_chain()
  end

  test "only a change to the principals on that target and namespace changes access" do
    assert {:ok, :activated} = baseline(1, ["api", "web"])
    first = grant(%{"targets" => @targets, "namespaces" => ["api"]})
    also = %{first | "id" => "also", "targets" => ["one"]}
    assert {:ok, :activated} = owner(1, [first, also])
    assert {:ok, :unchanged} = owner(1, [first, also])
    smaller = put_in(first, ["limits", "cpu"], 2)
    assert {:ok, :activated} = owner(2, [smaller, also])
    assert {:ok, :activated} = owner(3, [smaller])
    extra = %{also | "principals" => ["agent:build"]}
    assert {:ok, :activated} = owner(4, [extra, smaller])
    assert {:ok, :activated} = owner(5, [extra])
    before = entries()
    assert {:error, {:outside_baseline, _}} = owner(6, [%{extra | "namespaces" => ["other"]}])
    assert entries() == before

    access =
      for entry <- entries(),
          entry.namespace && Journal.metadata(entry)["event"] == "namespace_access" do
        assert entry.namespace == "api"
        assert entry.principal == "owner"
        assert entry.gateway == "macus"
        assert is_nil(entry.content_sha256)
        metadata = Journal.metadata(entry)
        assert metadata["added_more"] == 0
        assert metadata["removed_more"] == 0
        {entry.target, metadata["added"], metadata["removed"]}
      end

    assert [
             {"one", ["agent:claude"], []},
             {"two", ["agent:claude"], []},
             {"one", ["agent:build"], []},
             {"one", [], ["agent:claude"]},
             {"two", [], ["agent:claude"]}
           ] == access
  end

  test "grants with no principal or no operation add nobody" do
    assert {:ok, :activated} = baseline(1, ["api"])
    first = grant(%{"targets" => @targets, "namespaces" => ["api"]})
    no_operation = %{first | "operations" => []}
    no_principal = %{first | "id" => "other", "principals" => []}
    assert {:ok, :activated} = owner(1, [no_operation, no_principal])
    assert changes() == [{"one", "api", "namespace_opened"}, {"two", "api", "namespace_opened"}]
  end

  test "lists the first 32 distinct additions and removals separately and counts the rest" do
    assert {:ok, :activated} = baseline(1, ["api"])
    old = for i <- 1..35, do: "agent:old#{i}"
    new = for i <- 1..34, do: "agent:new#{i}"

    change = fn people ->
      grant(%{
        "targets" => ["one"],
        "namespaces" => ["api"],
        "principals" => ["agent:keep" | people]
      })
    end

    assert {:ok, :activated} = owner(1, [change.(old)])
    assert {:ok, :activated} = owner(2, [change.(new)])
    last = Journal.metadata(List.last(entries()))
    assert last["event"] == "namespace_access"
    assert last["added"] == Enum.take(Enum.sort(new), 32)
    assert last["removed"] == Enum.take(Enum.sort(old), 32)
    assert last["added_more"] == 2
    assert last["removed_more"] == 3
  end

  defp revoke(:baseline), do: baseline(2, [])
  defp revoke(:owner_grants), do: owner(2, [])

  for kind <- [:baseline, :owner_grants] do
    test "a missing second namespace entry rolls back the entire #{kind} activation" do
      assert {:ok, :activated} = baseline(1, ["api"])
      grants = [grant(%{"targets" => @targets, "namespaces" => ["api"]})]
      assert {:ok, :activated} = owner(1, grants)
      assert {:ok, before} = Store.current()
      journal = entries()

      Repo.query!("""
      CREATE TRIGGER block_second BEFORE INSERT ON journal_entries
      WHEN NEW.kind = 'policy' AND NEW.target = 'two' AND NEW.namespace IS NOT NULL
      BEGIN SELECT RAISE(IGNORE); END
      """)

      assert {:error, :policy_unavailable} = revoke(unquote(kind))
      assert Store.current() == {:ok, before}
      assert Repo.aggregate(Revision, :count) == 2
      assert entries() == journal
      Repo.query!("DROP TRIGGER block_second")
      assert {:ok, :activated} = revoke(unquote(kind))
      assert length(entries()) == length(journal) + 3
      assert {:ok, _} = Journal.verify_chain()
    end
  end
end
