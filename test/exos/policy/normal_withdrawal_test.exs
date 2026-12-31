defmodule ExOS.Policy.NormalWithdrawalTest do
  use ExOS.DataCase

  import ExOS.NormalFixtures, only: [key: 1, set: 2]
  import ExOS.PolicyFixtures

  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Entry, Replay}
  alias ExOS.Policy.{Revision, Store}
  alias ExOS.{Journal, JournalFixtures, Normals}

  @create "incus_instance_create"
  @read "incus_instance_list"
  @scope %{"namespaces" => ["api", "web"], "operations" => [@create, @read]}

  setup do
    start_store(:baseline)
    assert {:ok, :activated} = baseline(1, [open_grant(@scope)])
    assert {:ok, :activated} = owner(1, [access()])
    :ok
  end

  defp start_store(mode) do
    start_supervised!({Store, mode: mode, issuer: "macus", target: host_id()})
  end

  defp access, do: grant(Map.put(@scope, "principals", ["agent:build", "agent:other"]))

  defp bytes(kind, revision, grants),
    do: Jason.encode!(fields(kind, %{"revision" => revision, "grants" => grants}))

  defp baseline(revision, grants), do: Store.activate(bytes("baseline", revision, grants))

  defp owner(revision, grants),
    do:
      Store.activate_owner_grants(bytes("owner_grants", revision, grants), "owner", %{
        gateway: "macus"
      })

  test "losing create while keeping read ends only the affected normal, even after a cut" do
    {public, gateway} = keypair()
    :ok = Keys.put(seed(public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    :ok = Journal.sync_reader_key()

    web = key(%{})
    api = key(%{"namespace" => "api"})
    other = key(%{"principal" => "agent:other"})
    assert {:ok, _} = set(web, 0)
    assert {:ok, active} = set(web, 1)
    JournalFixtures.cut!(host_id(), keypair(), gateway, JournalFixtures.tip())
    assert {:ok, retained} = set(api, 0)
    assert {:ok, kept} = set(other, 0)

    read = %{access() | "operations" => [@read]}
    first = %{access() | "id" => "first", "namespaces" => ["api"]}
    second = %{access() | "id" => "second", "principals" => ["agent:other"]}
    assert {:ok, :activated} = owner(2, [read, first, second])
    assert is_nil(Normals.active(web))
    assert Normals.active(api) == retained
    assert Normals.active(other) == kept

    ended = Repo.reload!(active)
    assert ended.current_state == "withdrawn"
    entry = Repo.get!(Entry, ended.ended_sequence)
    assert %{principal: "system:exos", gateway: nil, namespace: "web"} = entry
    assert entry.target == host_id()

    assert Journal.metadata(entry) ==
             Map.merge(Map.take(web, ~w(gateway principal operation)), %{
               "event" => "withdrawn",
               "revision" => 2
             })

    assert {:ok, :unchanged} = owner(2, [read, first, second])
    assert {:ok, :activated} = owner(3, [access()])
    assert is_nil(Normals.active(web))
    assert {:ok, %{revision: 3}} = set(web, 0)
    assert {:ok, _} = Replay.verify()
  end

  test "the same agent can lose a namespace on just one target" do
    both = Map.put(@scope, "targets", [host_id(), "second"])
    grants = [Map.merge(access(), both)]
    assert {:ok, :activated} = baseline(2, [open_grant(both)])
    assert {:ok, :activated} = owner(2, grants)

    web = key(%{})
    second = key(%{"target" => "second"})
    assert {:ok, kept} = set(web, 0)
    assert {:ok, _} = set(second, 0)
    assert {:ok, :activated} = owner(3, [access()])
    assert Normals.active(web) == kept
    assert is_nil(Normals.active(second))
    assert {:ok, :activated} = owner(4, grants)
    assert is_nil(Normals.active(second))
  end

  test "a baseline prefix names only its gateway even if the namespaces stay open" do
    web = key(%{})
    assert {:ok, active} = set(web, 0)
    smaller = put_in(open_grant(@scope), ["limits", "cpu"], 2)
    assert {:ok, :activated} = baseline(2, [smaller])
    assert Normals.active(web) == active
    other = put_in(smaller, ["new_principals", Access.at(0), "gateway"], "other")
    assert {:ok, :activated} = baseline(3, [other])
    assert is_nil(Normals.active(web))
    assert {:ok, :activated} = baseline(4, [open_grant(@scope)])
    assert is_nil(Normals.active(web))
  end

  test "a failed withdrawal rolls back policy, namespace entries and earlier withdrawals" do
    web = key(%{})
    api = key(%{"namespace" => "api"})
    assert {:ok, first} = set(web, 0)
    assert {:ok, second} = set(api, 0)
    before = JournalFixtures.tip()
    policy = Store.current()

    Repo.query!("""
    CREATE TRIGGER refuse_second BEFORE INSERT ON journal_entries
    WHEN NEW.kind = 'normal' AND NEW.namespace = 'api'
    BEGIN SELECT RAISE(IGNORE); END
    """)

    assert {:error, :policy_unavailable} = owner(2, [])
    assert Store.current() == policy
    assert JournalFixtures.tip() == before
    assert Repo.aggregate(Revision, :count) == 2
    assert Normals.active(web) == first
    assert Normals.active(api) == second
    Repo.query!("DROP TRIGGER refuse_second")
    assert {:ok, :activated} = owner(2, [])
    assert is_nil(Normals.active(web))
    assert is_nil(Normals.active(api))
    assert {:ok, _} = Replay.verify()
  end

  test "a failed checkpoint stops the writer during replay and after the first withdrawal" do
    web = key(%{})
    api = key(%{"namespace" => "api"})
    assert {:ok, first} = set(web, 0)
    assert {:ok, second} = set(api, 0)
    before = JournalFixtures.tip()

    for stage <- [:replay, :withdrawal] do
      check = fn ->
        if stage == :replay or JournalFixtures.tip() > before,
          do: {:error, :assertion_expired},
          else: :ok
      end

      assert {:error, :assertion_expired} =
               ExOS.Journal.Writer.run(fn ->
                 :ok =
                   Normals.withdraw_unless(fn _ -> false end, System.os_time(:millisecond), check)

                 {:ok, :finished}
               end)

      assert JournalFixtures.tip() == before
      assert Normals.active(web) == first
      assert Normals.active(api) == second
    end
  end

  test "a missing active row cannot hide an obligation to withdraw" do
    web = key(%{})
    assert {:ok, active} = set(web, 0)
    before = JournalFixtures.tip()
    Repo.delete!(active)
    assert {:error, :policy_unavailable} = owner(2, [])
    assert JournalFixtures.tip() == before
    assert {:ok, _} = Replay.rebuild()
    assert {:ok, :activated} = owner(2, [])
    assert is_nil(Normals.active(web))
  end

  test "reopening the same installation keeps a normal and changing it ends the normal" do
    web = key(%{})
    assert {:ok, active} = set(web, 0)
    stop_supervised!(Store)
    start_store(:baseline)
    assert Normals.active(web) == active

    stop_supervised!(Store)
    start_store(:standalone)
    assert is_nil(Normals.active(web))
    stop_supervised!(Store)
    start_store(:baseline)
    assert {:ok, :activated} = baseline(1, [open_grant(@scope)])
    assert {:ok, :activated} = owner(1, [access()])
    assert is_nil(Normals.active(web))
    assert {:ok, _} = Replay.verify()
  end
end
