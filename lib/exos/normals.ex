defmodule ExOS.Normals do
  @moduledoc """
  Approved normals: what the owner of a host called normal for one agent in one namespace
  (`add-approved-normals`). A normal is a list of limits (`ExOS.Normals.Document`).

  The journal is the source of truth. An entry of the kind `normal` sets a revision or
  withdraws it, and names who did. The table is a projection of these entries
  (`ExOS.Normals.Projection`). A revision is `active` until the next one replaces it or it is
  withdrawn. Revisions of one key never repeat a number, also after a withdrawal, so a
  number always means the same limits.

  `set/4` and `withdraw/2` are parts of a larger write of the journal writer. They do not
  decide who may do it. That is for their caller, before.
  """

  alias Ecto.Changeset
  alias ExOS.{Journal, Lifecycle, Repo, UUIDv7}
  alias ExOS.Normals.{Document, Normal, Projection}

  @typedoc """
  Who makes a change and what they saw. `by` is the owner of an admitted request, or
  `:system` for a withdrawal by ExOS itself. `base_revision` is the active revision, 0 for
  none. `execution_id` names the write whose decision brought the normal.
  """
  @type change :: %{
          required(:by) => %{gateway: String.t(), principal: String.t()} | :system,
          required(:base_revision) => non_neg_integer(),
          required(:now) => integer(),
          optional(:execution_id) => String.t()
        }

  @doc "The active normal of this key, or nil. It raises if the row is not what the journal says."
  @spec active(Document.key()) :: Normal.t() | nil
  def active(key), do: key |> Projection.checked() |> newest()

  @doc "The whole document of a revision, as it was set."
  @spec document(Normal.t()) :: Document.t()
  def document(%Normal{} = normal) do
    limits = %{"instance" => normal.instance, "namespace_total" => normal.namespace_total}
    Document.new(key(normal), normal.revision, limits)
  end

  defp key(normal) do
    Map.new(~w(gateway principal target namespace operation)a, &{"#{&1}", Map.fetch!(normal, &1)})
  end

  @doc """
  Sets a new normal in place of the active one. `limits` has the fields `instance` and
  `namespace_total` of the document. `restricted` has the settings that are known to be
  restricted, as `ExOS.Policy.Request.restricted/1` gives them. A normal cannot list one.
  """
  @spec set(Document.key(), map(), Document.restricted(), change()) ::
          {:ok, Normal.t()}
          | {:error, :invalid_normal | :normal_changed | :journal_unavailable}
  def set(key, limits, restricted, change) do
    history = Projection.checked(key)
    document = Document.new(key, history.revision + 1, limits)

    with {:ok, active} <- seen(history, change.base_revision),
         {:ok, document} <- Document.check(document, restricted) do
      metadata = document |> Document.metadata() |> Map.put("normal_id", UUIDv7.generate())

      metadata = Map.merge(metadata, decision(change))
      record(history, active, key, Map.put(metadata, "event", "set"), change)
    end
  end

  @doc "Withdraws the active normal, which has to be the revision that the caller saw."
  @spec withdraw(Document.key(), change()) ::
          {:ok, Normal.t()} | {:error, :normal_changed | :journal_unavailable}
  def withdraw(key, change) do
    history = Projection.checked(key)

    case seen(history, change.base_revision) do
      {:ok, %Normal{} = active} -> withdraw(history, active, change)
      _ -> {:error, :normal_changed}
    end
  end

  @doc """
  Ends normals whose grant has gone, inside the policy writer's transaction.
  A failed check or withdrawal aborts the entire activation.
  """
  @spec withdraw_unless((Normal.t() -> boolean()), integer(), (-> :ok | {:error, term()})) :: :ok
  def withdraw_unless(kept?, now, check) do
    check! = fn ->
      case check.() do
        :ok -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end

    Enum.each(Projection.checked_active(check!), fn active ->
      check!.()
      unless kept?.(active), do: withdraw_for_policy(active, now)
    end)
  end

  defp withdraw_for_policy(active, now) do
    history = %{revision: active.revision, normals: [active]}

    case withdraw(history, active, %{by: :system, now: now}) do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp withdraw(history, active, change) do
    key = key(active)

    ended =
      key |> Map.take(~w(gateway principal operation)) |> Map.put("revision", active.revision)

    record(history, active, key, Map.put(ended, "event", "withdrawn"), change)
  end

  defp seen(history, base) do
    active = newest(history)

    if base == if(active, do: active.revision, else: 0),
      do: {:ok, active},
      else: {:error, :normal_changed}
  end

  defp decision(%{execution_id: id}), do: %{"execution_id" => id}
  defp decision(_), do: %{}

  # The entry comes first. The rows get what replay derives from it, so they cannot differ.
  defp record(history, active, key, metadata, change) do
    attrs =
      change.by
      |> identity()
      |> Map.merge(%{kind: "normal", target: key["target"], namespace: key["namespace"]})
      |> Map.put(:metadata, metadata)

    append = fn -> Journal.append_in_transaction(attrs, change.now) end

    with {:ok, {moved, entry}} <- end_active(active, Normal.event("normal", metadata), append) do
      %{normals: [newest | _] = normals} = Projection.follow(history, entry)
      ended = if moved, do: store_ended(moved, normals)
      {:ok, if(metadata["event"] == "set", do: Repo.insert!(newest), else: ended)}
    end
  end

  defp identity(:system), do: %{principal: "system:exos"}
  defp identity(%{gateway: _, principal: _} = by), do: Map.take(by, [:gateway, :principal])

  defp end_active(nil, _, append), do: with({:ok, entry} <- append.(), do: {:ok, {nil, entry}})

  defp end_active(active, transition, append) do
    case Lifecycle.move(active, transition, fn _ -> append.() end) do
      {:error, reason} when reason in [:invalid_transition, :state_changed] ->
        {:error, :journal_unavailable}

      result ->
        result
    end
  end

  # Eventful moved the state and the version. What else changed comes from the entry.
  defp store_ended(moved, normals) do
    ended = Enum.find(normals, &(&1.id == moved.id))
    moved = moved |> Changeset.change(ended_sequence: ended.ended_sequence) |> Repo.update!()
    :ok = Projection.verify!([moved], [ended])
    moved
  end

  defp newest(%{normals: [%{current_state: "active"} = active | _]}), do: active
  defp newest(_), do: nil
end
