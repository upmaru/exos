defmodule ExOS.Incus.Usage do
  @moduledoc """
  What the projects of the provider's certificate use, for ExOS core alone.

  It counts every instance, whoever made it, running or not, with the limits that it has
  after its profiles. ExOS gives the rest of the host to agents, so nothing may be missing
  without the answer saying so. An instance whose CPUs, memory or disk have no known limit
  counts in `unlimited` and in none of the amounts. If Incus cannot be asked or an answer
  cannot be read, there is no answer at all.

  One request lists the instances of all projects. Only for what is free does each project
  cost one more, because Incus may hide a storage pool from one project and show it to
  another. Nothing of an instance leaves this module but its part of the sums.
  """
  alias ExOS.Incus.Backend
  alias Opsmaru.Incus
  alias Opsmaru.Incus.Operations.InstancePlan

  # A certificate of `exos-incus-access` has no more, and neither has the answer.
  @max_projects 64

  # The status code of an instance that is stopped. Every other one counts as running, also
  # `Frozen`, which keeps its memory, and `Error`, where Incus does not know.
  @stopped 102

  @none %{
    instances: 0,
    running: 0,
    unlimited: 0,
    cpu: 0,
    memory_bytes: 0,
    memory_running_bytes: 0,
    disk_bytes: 0
  }

  @doc "Reads the use of every project, and what is free on the machine."
  @spec read(Incus.t()) ::
          {:ok, %{namespaces: map(), free: map() | nil}} | {:error, Backend.refusal()}
  def read(client) do
    # Incus gives an empty list, and no error, for a project that the certificate lost. So
    # only a project that it has before and after the list is in the answer.
    with {:ok, before} <- projects(client),
         {:ok, instances} <- instances(client),
         {:ok, now} <- projects(client) do
      names = Enum.filter(before, &(&1 in now))
      {:ok, %{namespaces: count(names, instances), free: free(client, names, instances)}}
    end
  end

  # These are the projects that Incus itself lets the certificate see at this moment. The
  # trust entry can have a new one a little earlier, while its instances are still hidden.
  defp projects(client) do
    with {:ok, names} <- Backend.get(client, "GetProjectNames", %{}) do
      if length(names) <= @max_projects,
        do: {:ok, names},
        else: refuse("too_many_projects", "the certificate covers more than 64 projects")
    end
  end

  defp instances(client) do
    with {:ok, models} <-
           Backend.get(client, "GetInstancesAllProjects", %{"instance_type" => ""}) do
      instances = Enum.map(models, & &1.data)

      if Enum.all?(instances, &match?(%{"project" => <<_, _::binary>>}, &1)),
        do: {:ok, instances},
        else: refuse("incus_unavailable", "Incus listed an instance without its project")
    end
  end

  defp count(names, instances) do
    Enum.reduce(instances, Map.new(names, &{&1, @none}), fn %{"project" => name} = one, all ->
      if is_map_key(all, name), do: Map.update!(all, name, &add(&1, one)), else: all
    end)
  end

  defp add(use, instance) do
    running = if instance["status_code"] == @stopped, do: 0, else: 1
    use = %{use | instances: use.instances + 1, running: use.running + running}

    case InstancePlan.limits(instance) do
      %{"cpu" => cpu, "memory_bytes" => memory, "disk_bytes" => disk}
      when is_integer(cpu) and is_integer(memory) and is_integer(disk) ->
        %{
          use
          | cpu: use.cpu + cpu,
            memory_bytes: use.memory_bytes + memory,
            memory_running_bytes: use.memory_running_bytes + running * memory,
            disk_bytes: use.disk_bytes + disk
        }

      _ ->
        %{use | unlimited: use.unlimited + 1}
    end
  end

  # One number for the machine. It is not known if there are several pools, because the
  # question does not say on which one the next instance goes, or several machines.
  defp free(_, [], _), do: nil

  defp free(client, names, instances) do
    with %{"environment" => %{"server_clustered" => false}} <- client.server.raw,
         {:ok, pool} <- only_pool(client, names, Enum.uniq(pools(instances))),
         {:ok, %{data: %{"memory" => memory}}} <- Backend.get(client, "GetServerResources", %{}),
         {:ok, memory} <- left(memory),
         {:ok, %{data: %{"space" => space}}} <-
           Backend.get(client, "GetStoragePoolResources", %{"name" => pool}),
         {:ok, disk} <- left(space) do
      %{memory_bytes: memory, disk_bytes: disk}
    else
      _ -> nil
    end
  end

  # The one pool that the instances have and the projects may use. Without a project Incus
  # would answer for `default`, from which a pool of the agents can be hidden. A second pool
  # settles it, so no further project is asked then.
  defp only_pool(_, _, [_, _ | _]), do: :several
  defp only_pool(_, [], [pool]), do: {:ok, pool}
  defp only_pool(_, [], []), do: :none

  defp only_pool(client, [name | names], known) do
    with {:ok, pools} <- Backend.get(Incus.project(client, name), "GetStoragePoolNames", %{}),
         do: only_pool(client, names, Enum.uniq(known ++ pools))
  end

  # An instance can still be on a pool that its project may no longer use.
  defp pools(instances) do
    for %{"expanded_devices" => %{} = devices} <- instances,
        {_, %{"pool" => <<_, _::binary>> = pool}} <- devices,
        do: pool
  end

  defp left(%{"total" => total, "used" => used})
       when is_integer(total) and is_integer(used) and used in 0..total//1 and total > 0,
       do: {:ok, total - used}

  defp left(_), do: :unknown

  defp refuse(kind, message), do: {:error, %{kind: kind, message: message}}
end
