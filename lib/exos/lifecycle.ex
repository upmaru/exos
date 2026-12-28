defmodule ExOS.Lifecycle do
  @moduledoc """
  Moves a governed record and appends the journal entry of that change, in one
  transaction of the journal writer. The journal is the only history of a record.
  Its row holds the current state.

  A record governs `:current_state` with `lock: :lock_version`. Its Event module names
  the transitions and uses `:resource` as parent and `ExOS.Lifecycle.Actor` as actor.
  Eventful 3.4 can only build a transition together with a row for an events table.
  `move/3` takes the checked update out of it and leaves that row out, so there is no
  such table.
  """

  import Ecto.Query

  alias Ecto.Multi
  alias ExOS.Admission.Admitted
  alias ExOS.{Journal, Repo}
  alias ExOS.Journal.{Entry, Writer}
  alias ExOS.Lifecycle.Actor

  @doc """
  Moves the record with a `transition` entry. Call after authorization, with the
  admitted request or the internal atom `:system`. Nothing comes from the request body.
  """
  @spec transition(struct(), Admitted.t() | :system, String.t()) ::
          {:ok, struct()}
          | {:error, :invalid_actor | :invalid_transition | :state_changed | :journal_unavailable}
  def transition(record, caller, name) when is_binary(name),
    do: Writer.run(fn -> transition_in_transaction(record, caller, name) end)

  @doc "The same inside a larger write of the journal writer."
  @spec transition_in_transaction(struct(), Admitted.t() | :system, String.t()) ::
          {:ok, struct()}
          | {:error, :invalid_actor | :invalid_transition | :state_changed | :journal_unavailable}
  def transition_in_transaction(record, caller, name) when is_binary(name) do
    # An unknown caller is refused inside the move, so that this rolls back the write too.
    entry = fn moved ->
      with {:ok, identity} <- resolve(caller), do: append(moved, record, name, identity)
    end

    with {:ok, {moved, _}} <- move(record, name, entry), do: {:ok, moved}
  end

  @doc """
  Moves the record inside a larger write of the journal writer. `record_entry` gets the
  moved record and returns `{:ok, entry}`, normally with the entry it appended. Its error
  is the result.

  On any error the whole write rolls back, also what the caller did before. So a write
  moves all of its records or none.
  """
  @spec move(struct(), String.t(), (struct() -> {:ok, Entry.t()} | {:error, term()})) ::
          {:ok, {struct(), Entry.t()}}
          | {:error, :invalid_transition | :state_changed | :journal_unavailable | term()}
  def move(record, name, record_entry) when is_binary(name) do
    # The checks run inside as well. An error of this inner transaction rolls back the
    # whole write, even if the caller ignores the error.
    if self() == Process.whereis(Writer) and Repo.in_transaction?(),
      do: Repo.transact(fn -> move_and_record(record, name, record_entry) end),
      else: {:error, :journal_unavailable}
  end

  defp move_and_record(record, name, record_entry) do
    with {:ok, changeset, options} <- checked_update(record, name),
         {:ok, moved} <- store(changeset, options),
         {:ok, entry} <- entry(record_entry.(moved)),
         do: {:ok, {moved, entry}}
  end

  @doc "The state in which `name` puts this record, or nil if its graph does not allow it."
  @spec next_state(struct(), String.t()) :: String.t() | nil
  def next_state(%schema{current_state: from}, name) do
    Enum.find_value(graph(schema), &if(&1.from == from and &1.via == name, do: &1.to))
  end

  @doc """
  The state in which `name` puts a record of `schema`, for a reader who has only the entry
  and not the state before it. No name of such a graph may lead to two states.
  """
  @spec state_after(module(), String.t()) :: String.t()
  def state_after(schema, name) do
    [state] = for %{via: ^name, to: to} <- graph(schema), uniq: true, do: to
    state
  end

  defp graph(schema), do: governor(schema).module.all()
  defp governor(schema), do: Enum.find(schema.governors(), &(&1.governs == :current_state))

  defp checked_update(%schema{} = record, name) do
    %{via: event, lock: :lock_version} = governor(schema)

    case event.multi(record, %Actor{}, %{name: name, domain: schema.__schema__(:source)}) do
      {:ok, multi} ->
        # A trigger would be a third step. None may be left out without notice.
        [event: _, resource: {:update, changeset, options}] = Multi.to_list(multi)
        {:ok, versioned(changeset), Keyword.put(options, :force, true)}

      {:error, %Eventful.Error{}} ->
        {:error, :invalid_transition}
    end
  end

  # Eventful 3.4 checks the state and the version only when the state changes. A
  # transition to the same state (e.g. revising a draft) needs both as well.
  defp versioned(%{changes: %{current_state: _}} = changeset), do: changeset

  defp versioned(%{data: record} = changeset) do
    %{changeset | filters: Map.put(changeset.filters, :current_state, record.current_state)}
    |> Ecto.Changeset.optimistic_lock(:lock_version)
  end

  defp store(changeset, options) do
    with {:error, %{errors: errors}} <- Repo.update(changeset, options) do
      stale? = Enum.any?(errors, fn {_, {_, opts}} -> opts[:stale] end)
      {:error, if(stale?, do: :state_changed, else: :invalid_transition)}
    end
  end

  defp entry({:ok, %Entry{}} = ok), do: ok
  defp entry({:error, _} = error), do: error
  defp entry(_), do: {:error, :journal_unavailable}

  defp resolve(:system), do: {:ok, %{principal: "system:exos"}}

  defp resolve(%Admitted{assertion: a, journal_sequence: sequence}) do
    # Bind the actor and routing context to the durable admission, even
    # when a later handler has a copy of the assertion struct.
    query =
      from e in Entry,
        where: e.sequence == ^sequence and e.kind == "routed_request",
        where: e.gateway == ^a.gateway and e.target == ^a.target and e.principal == ^a.principal,
        where: fragment("json_extract(?, '$.assertion_sha256')", e.metadata) == ^a.sha256,
        where: e.principal != "system:exos",
        select: map(e, [:gateway, :target, :principal])

    case Repo.one(query) do
      nil -> {:error, :invalid_actor}
      identity -> {:ok, identity}
    end
  end

  defp resolve(_), do: {:error, :invalid_actor}

  defp append(moved, record, name, identity) do
    metadata = %{
      "record_type" => moved.__struct__.__schema__(:source),
      "record_id" => record.id,
      "name" => name,
      "from" => record.current_state,
      "to" => moved.current_state
    }

    attrs = Map.merge(identity, %{kind: "transition", metadata: metadata})

    with {:error, _} <-
           Journal.append_in_transaction(attrs, System.system_time(:millisecond)),
         do: {:error, :journal_unavailable}
  end
end
