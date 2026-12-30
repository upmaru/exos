defmodule ExOS.Catalog do
  @moduledoc """
  Gateway discovery over the live registry and the active reads of providers. Cache only
  verified documents. Compute visibility before ranking every request, including exact
  lookups.
  """
  use GenServer

  alias ExOS.Capability
  alias ExOS.Capability.{Budget, Governance, Policy, Registry}
  alias ExOS.Catalog.Document
  alias ExOS.Dispatcher
  alias ExOS.Providers.{Contract, Reads, Writes}

  @max_results 10
  @max_bytes 65_536

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  def list(caller), do: request(caller, :list)

  def search(caller, %{"query" => query} = body)
      when is_binary(query) and byte_size(query) <= 256 do
    limit = Map.get(body, "limit", 5)

    if Map.keys(body) -- ["query", "limit"] == [] and valid_query?(query) and
         is_integer(limit) and limit in 1..@max_results do
      request(caller, {:search, String.trim(query), limit})
    else
      {:error, :invalid_search}
    end
  end

  def search(_, _), do: {:error, :invalid_search}

  defp valid_query?(query) do
    String.valid?(query) and
      (Capability.operation_id?(String.trim(query)) or
         length(Regex.scan(~r/[\p{L}\p{N}\p{Co}]+/u, query)) in 1..16)
  end

  defp request(caller, action) do
    GenServer.call(__MODULE__, {caller, action})
  catch
    :exit, _ -> {:error, :catalog_unavailable}
  end

  @impl true
  def init(:ok) do
    # The linked index and the corresponding snapshot share one lifetime.
    with {:ok, index} <- TamaDEX.Index.start_link(path: :memory) do
      {:ok, %{index: index, revision: nil, descriptors: [], reads: %{}}}
    end
  end

  @impl true
  def handle_call({caller, action}, _from, state) do
    with {:ok, current} <- refresh(state, Registry.snapshot(state.revision)),
         {:ok, current} <- refresh_reads(current, caller.target),
         result = discover(current.index, current.descriptors, caller, action),
         :unchanged <- Registry.snapshot(current.revision) do
      {:reply, result, current}
    else
      _ -> {:reply, {:error, :catalog_unavailable}, %{state | revision: nil}}
    end
  catch
    :exit, _ -> {:reply, {:error, :catalog_unavailable}, %{state | revision: nil}}
  end

  defp refresh(state, :unchanged), do: {:ok, state}

  defp refresh(state, {revision, []}) do
    :ok = TamaDEX.unload(state.index, "exos")
    {:ok, %{state | revision: revision, descriptors: []}}
  end

  defp refresh(state, {revision, descriptors}) do
    case TamaDEX.load(state.index, Document.build(descriptors), cassette: "exos", timeout: 3_000) do
      {:ok, _} -> {:ok, %{state | revision: revision, descriptors: descriptors}}
      {:error, _} -> :error
    end
  end

  # Each target has its own document, because its providers can have other contracts. It
  # has the reads of all callers. Who may find one is decided below.
  defp refresh_reads(state, target) do
    writes = for {_, write} <- Writes.active(target), do: write.contract
    document = Document.reads(target, Reads.active(target) ++ writes)
    cassette = Document.cassette(target)

    cond do
      state.reads[target] == document ->
        {:ok, state}

      document == nil ->
        :ok = TamaDEX.unload(state.index, cassette)
        {:ok, %{state | reads: Map.delete(state.reads, target)}}

      true ->
        case TamaDEX.load(state.index, document, cassette: cassette, timeout: 3_000) do
          {:ok, _} -> {:ok, put_in(state.reads[target], document)}
          {:error, _} -> :error
        end
    end
  end

  # What the caller may find, by the private scope of each operation.
  defp discover(index, descriptors, caller, action) do
    core =
      descriptors
      |> Enum.filter(&(Policy.bindings(caller, &1) != []))
      |> Governance.discoverable(caller)
      |> Map.new(&{&1.operation_id, &1})

    # The intake asks the same question about a write.
    writes =
      for {descriptor, _} <- Writes.active(caller.target),
          Governance.namespaces(caller, descriptor) != [],
          do: descriptor

    provided = Map.new(Reads.list(caller) ++ writes, &{Document.scope(caller.target, &1), &1})
    visible = Map.merge(core, provided)

    case Budget.limits() do
      {:ok, limits} ->
        respond(action, index, visible, caller, min(limits.max_output_bytes, @max_bytes))

      _ ->
        {:error, :catalog_unavailable}
    end
  end

  defp respond(:list, _, visible, _, bytes) do
    operations =
      visible
      |> Map.values()
      |> Enum.sort_by(& &1.operation_id)
      |> Enum.map(&Map.take(&1, [:operation_id, :contract_version]))

    bounded(%{execution_api_versions: ["1"], operations: operations}, bytes)
  end

  defp respond({:search, query, limit}, index, visible, caller, bytes) do
    with {:ok, hits, truncated} <- matches(index, query, Map.keys(visible), limit) do
      results =
        for %{scopes: [scope]} <- hits,
            found = Map.fetch!(visible, scope),
            current?(caller, found),
            do: Document.public(found)

      fit(results, truncated, bytes)
    end
  end

  # A read was listed for this same request.
  defp current?(_, %Contract{}), do: true

  defp current?(caller, descriptor),
    do: Dispatcher.describe(caller, descriptor.operation_id) == {:ok, descriptor}

  defp matches(_, _, [], _), do: {:ok, [], false}

  defp matches(index, query, scopes, limit) do
    if Capability.operation_id?(query) do
      case TamaDEX.describe(index, "exos", Document.index_id(query), scopes: scopes) do
        {:ok, hit} -> {:ok, [hit], false}
        {:error, :not_found} -> {:ok, [], false}
        {:error, _} -> {:error, :catalog_unavailable}
      end
    else
      ranked(index, query, scopes, limit)
    end
  end

  defp ranked(index, query, scopes, limit) do
    case TamaDEX.search(index, query, scopes: scopes, limit: limit + 1, include_schemas: false) do
      {:ok, page} ->
        {:ok, Enum.take(page.results, limit), page.truncated or length(page.results) > limit}

      {:error, _} ->
        {:error, :catalog_unavailable}
    end
  end

  # Keep every returned contract complete, including both schemas.
  defp fit(results, truncated, bytes) do
    case bounded(%{results: results, truncated: truncated}, bytes) do
      {:error, :limit_exceeded} when length(results) > 1 ->
        fit(Enum.drop(results, -1), true, bytes)

      result ->
        result
    end
  end

  defp bounded(response, bytes) do
    if byte_size(Jason.encode!(response)) <= bytes,
      do: {:ok, response},
      else: {:error, :limit_exceeded}
  end
end
