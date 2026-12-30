defmodule ExOS.IncusAccess.Application do
  @moduledoc """
  The program, and its settings from the environment.

  | Variable | Value |
  | --- | --- |
  | `EXOS_INCUS_ACCESS_SOCKET` | The Unix socket of Incus |
  | `EXOS_INCUS_ACCESS_URL` | The HTTPS origin of Incus for the provider |
  | `EXOS_INCUS_ACCESS_AUTHORITY` | The ID of the gateway in the seed that signs access lists |
  | `EXOS_SEED_FILE` | The seed of ExOS |
  | `STATE_DIRECTORY` | A directory for root only, which holds the certificate |
  | `RUNTIME_DIRECTORY` | One below `/run` for root only. It has to stay when the program restarts |

  `remove/0` is for root when ExOS leaves the machine, while the program does not run.
  """
  use Application

  alias ExOS.IncusAccess.{Control, Keeper, Listener, Removal}

  @root 0

  @impl true
  def start(_, _), do: System.get_env() |> options(@root) |> start_program()

  @doc "Starts the keeper and then its socket. If one stops, both start again."
  def start_program(options) do
    control = [socket: options.control, keeper: Keeper, peer: options.owner]
    keeper = options |> Map.delete(:control) |> Map.put(:name, Keeper) |> Map.to_list()
    Supervisor.start_link([{Keeper, keeper}, {Control, control}], strategy: :one_for_all)
  end

  @doc "Removes the certificate, or stops with an error that says why not."
  def remove do
    {:ok, _} = Application.ensure_all_started(:opsmaru_incus)

    case System.get_env() |> options(@root) |> Removal.run() do
      :ok ->
        IO.puts("The certificate of ExOS and its entry in Incus are gone.")

      {:error, reason} ->
        IO.puts(:stderr, "Nothing more was removed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  @doc "The options of the keeper and the control socket. Raises if a setting is missing."
  @spec options(%{String.t() => String.t()}, non_neg_integer()) :: map()
  def options(env, owner) do
    url = setting(env, "EXOS_INCUS_ACCESS_URL")
    _ = Listener.origin!(url)
    runtime = setting(env, "RUNTIME_DIRECTORY")

    %{
      directory: setting(env, "STATE_DIRECTORY"),
      runtime: runtime,
      control: Path.join(runtime, "control.sock"),
      owner: owner,
      socket: setting(env, "EXOS_INCUS_ACCESS_SOCKET"),
      url: url,
      seed: setting(env, "EXOS_SEED_FILE"),
      gateway: setting(env, "EXOS_INCUS_ACCESS_AUTHORITY")
    }
  end

  # The error of `Map.fetch!/2` would put the whole environment in the log.
  defp setting(env, name) do
    case env do
      %{^name => value} when value != "" -> value
      _ -> raise ArgumentError, "#{name} is not set"
    end
  end
end
