defmodule ExOS.Incus.Application do
  @moduledoc """
  The provider's release, and its settings from the environment.

  | Variable | Value |
  | --- | --- |
  | `EXOS_PROVIDER_SOCKET` | The path to listen on |
  | `EXOS_PROVIDER_PEERS` | The user IDs that may connect, separated by commas |
  | `EXOS_PROVIDER_TARGET`, `EXOS_PROVIDER_GENERATION` | The binding |
  | `EXOS_PROVIDER_BUNDLE` | The directory that `package/1` wrote |
  | `STATE_DIRECTORY` | A directory that only the provider can reach |
  | `CREDENTIALS_DIRECTORY` | Holds `incus.json`, `incus-client.crt` and `incus-client.key` |

  `incus.json` has the `url` of Incus, an HTTPS origin, and the `fingerprint`, which is the
  SHA-256 of the certificate that Incus serves there. `exos-incus-access` writes it.
  """
  use Application
  alias ExOS.Incus.{Backend, Contracts, Handler}
  alias ExOS.ProviderKit.{Bundle, Server}

  @identity [provider: "exos-incus", version: Mix.Project.config()[:version]]

  @impl true
  def start(_, _) do
    Supervisor.start_link([{Server, options(System.get_env())}], strategy: :one_for_one)
  end

  @doc "Writes the cassette and the manifest, when the provider is packaged."
  @spec package(Path.t()) :: map()
  def package(directory) do
    {:ok, _} = Application.ensure_all_started(:exqlite)
    options = [cassette: "opsmaru_incus"] ++ @identity
    {:ok, manifest} = Bundle.build(Contracts.document(), directory, options)
    manifest
  end

  @doc "The options of `ExOS.ProviderKit.Server`. Raises if a setting is missing or unusable."
  @spec options(%{String.t() => String.t()}) :: keyword()
  def options(env) do
    credentials = setting(env, "CREDENTIALS_DIRECTORY")
    {url, fingerprint} = server(Path.join(credentials, "incus.json"))

    backend =
      Backend.new!(
        url: url,
        fingerprint: fingerprint,
        certfile: Path.join(credentials, "incus-client.crt"),
        keyfile: Path.join(credentials, "incus-client.key")
      )

    peers = env |> setting("EXOS_PROVIDER_PEERS") |> String.split(",")

    [
      bundle: Bundle.load!(Contracts.document(), setting(env, "EXOS_PROVIDER_BUNDLE"), @identity),
      handler: Handler,
      options: backend,
      target: setting(env, "EXOS_PROVIDER_TARGET"),
      generation: setting(env, "EXOS_PROVIDER_GENERATION"),
      socket: setting(env, "EXOS_PROVIDER_SOCKET"),
      peers: Enum.map(peers, &String.to_integer/1),
      state_directory: setting(env, "STATE_DIRECTORY")
    ]
  end

  defp server(path) do
    with {:ok, text} <- File.read(path),
         {:ok,
          %{"url" => <<_, _::binary>> = url, "fingerprint" => <<_, _::binary>> = fingerprint}} <-
           Jason.decode(text) do
      {url, fingerprint}
    else
      _ -> raise ArgumentError, "incus.json does not have the address and fingerprint of Incus"
    end
  end

  # The error of `Map.fetch!/2` would put the whole environment in the log.
  defp setting(env, name) do
    case env do
      %{^name => value} when value != "" -> value
      _ -> raise ArgumentError, "#{name} is not set"
    end
  end
end
