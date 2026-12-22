defmodule ExOS.Lifecycle do
  @moduledoc """
  Commits one Eventful transition and its hash-chained journal entry in
  the writer. Call after authorization, with the admitted request or the
  internal atom `:system`. No event parameters come from the request body.

  A record governs `:current_state` with `lock: :lock_version`. Its Event
  uses the shared lifecycle_events table, ExOS.UUIDv7, :resource as parent
  and :actor as principal. The Eventful domain is the record's table name.
  """

  import Ecto.Query

  alias Ecto.Multi
  alias ExOS.Admission.Admitted
  alias ExOS.{Journal, Principal, Repo}
  alias ExOS.Journal.{Entry, Writer}

  @spec transition(struct(), Admitted.t() | :system, String.t()) ::
          {:ok, struct()}
          | {:error, :invalid_actor | :invalid_transition | :state_changed | :journal_unavailable}
  def transition(%schema{} = record, caller, name) when is_binary(name) do
    Writer.run(fn ->
      with {:ok, actor, context} <- resolve(caller),
           {:ok, multi} <- build(schema, record, actor, name) do
        multi
        |> Multi.run(:versioned, &version(&1, &2, record))
        |> Multi.run(:journal_entry, &append(&1, &2, record, actor, context))
        |> Repo.transact()
        |> result()
      end
    end)
  end

  defp resolve(:system), do: {:ok, Repo.get_by!(Principal, key: "system:exos"), %{}}

  defp resolve(%Admitted{assertion: a, journal_sequence: sequence}) do
    # Bind the actor and routing context to the durable admission, even
    # when a later handler has a copy of the assertion struct.
    query =
      from e in Entry,
        join: p in Principal,
        on: p.key == e.principal,
        where: e.sequence == ^sequence and e.kind == "routed_request",
        where: e.gateway == ^a.gateway and e.target == ^a.target and e.principal == ^a.principal,
        where: fragment("json_extract(?, '$.assertion_sha256')", e.metadata) == ^a.sha256,
        where: p.kind != "system",
        select: {p, %{gateway: e.gateway, target: e.target}}

    case Repo.one(query) do
      {actor, context} -> {:ok, actor, context}
      nil -> {:error, :invalid_actor}
    end
  end

  defp resolve(_), do: {:error, :invalid_actor}

  defp build(schema, record, actor, name) do
    %{via: event, lock: :lock_version} =
      Enum.find(schema.governors(), &(&1.governs == :current_state))

    case event.multi(record, actor, %{name: name, domain: schema.__schema__(:source)}) do
      {:ok, multi} -> {:ok, multi}
      {:error, %Eventful.Error{}} -> {:error, :invalid_transition}
    end
  end

  # Eventful 3.4 applies the optimistic lock only when the state changes.
  # A self-transition (e.g. revising a draft) still consumes its version.
  defp version(repo, %{resource: changed}, record)
       when changed.current_state == record.current_state and
              changed.lock_version == record.lock_version do
    query =
      from r in record.__struct__,
        where: r.id == ^record.id and r.current_state == ^record.current_state,
        where: r.lock_version == ^record.lock_version

    case repo.update_all(query, inc: [lock_version: 1]) do
      {1, _} -> {:ok, %{changed | lock_version: record.lock_version + 1}}
      {0, _} -> {:error, :state_changed}
    end
  end

  defp version(_, %{resource: changed}, _), do: {:ok, changed}

  defp append(_repo, %{versioned: changed, event: event}, record, actor, context) do
    metadata = %{
      "record_type" => event.domain,
      "record_id" => record.id,
      "event_id" => event.id,
      "name" => event.name,
      "from" => record.current_state,
      "to" => changed.current_state
    }

    attrs = Map.merge(context, %{kind: "transition", principal: actor.key, metadata: metadata})
    Journal.append_in_transaction(attrs, System.system_time(:millisecond))
  end

  defp result({:ok, %{versioned: record}}), do: {:ok, record}
  defp result({:error, :versioned, :state_changed, _}), do: {:error, :state_changed}

  defp result({:error, :resource, changeset, _}) do
    if Enum.any?(changeset.errors, fn {_, {_, opts}} -> opts[:stale] end),
      do: {:error, :state_changed},
      else: {:error, :invalid_transition}
  end

  defp result(_), do: {:error, :journal_unavailable}
end
