defmodule ExOS.TestProvider do
  @moduledoc """
  The smallest provider on `providers/sdk`, for the VM test of `services.exos.providers`.

  It has one operation and no backend. It proves that it got its credentials by writing
  their SHA-256 to its state directory.
  """
  use Application
  @behaviour ExOS.ProviderKit.Handler

  alias ExOS.ProviderKit.{Bundle, Digest, Server}

  @version Mix.Project.config()[:version]

  @doc "Writes the bundle of the provider `id`, when the package is built."
  def package(id, directory) do
    {:ok, _} = Application.ensure_all_started(:exqlite)
    File.mkdir_p!(directory)
    {:ok, _} = Bundle.build(contracts(), directory, provider: id, version: @version)
  end

  @impl true
  def start(_, _) do
    identity = [provider: System.fetch_env!("EXOS_PROVIDER_ID"), version: @version]
    state = System.fetch_env!("STATE_DIRECTORY")
    write_credentials(System.get_env("CREDENTIALS_DIRECTORY"), state)

    bundle =
      case System.get_env("EXOS_PROVIDER_BUNDLE") do
        nil -> Bundle.routed(identity)
        directory -> Bundle.load!(contracts(), directory, identity)
      end

    peers = "EXOS_PROVIDER_PEERS" |> System.fetch_env!() |> String.split(",")

    server =
      {Server,
       bundle: bundle,
       handler: __MODULE__,
       target: System.fetch_env!("EXOS_PROVIDER_TARGET"),
       generation: System.fetch_env!("EXOS_PROVIDER_GENERATION"),
       socket: System.fetch_env!("EXOS_PROVIDER_SOCKET"),
       peers: Enum.map(peers, &String.to_integer/1),
       routed: {ExOS.TestProvider.Routed, state},
       streamed_bodies: uploads(System.get_env("EXOS_PROVIDER_UPLOAD_MIB")),
       state_directory: state}

    Supervisor.start_link([server], strategy: :one_for_one)
  end

  defp uploads(nil), do: nil
  defp uploads(mebibytes), do: String.to_integer(mebibytes) * 1_048_576

  defp write_credentials(nil, _), do: :ok

  defp write_credentials(directory, state) do
    for name <- File.ls!(directory) do
      hash = :crypto.hash(:sha256, File.read!(Path.join(directory, name)))
      File.write!(Path.join(state, name <> ".sha256"), Base.encode16(hash, case: :lower))
    end
  end

  @impl true
  def prepare("echo", input, _),
    do: {:ok, %{plan: input, digest: Digest.of(input), effects: %{}}}

  @impl true
  def digest("echo", plan), do: Digest.of(plan)

  @impl true
  def submit("echo", plan, _, _), do: {:completed, nil, plan}

  @impl true
  def lookup("echo", _, _), do: :unavailable

  defp contracts do
    content = %{
      "application/json" => %{
        "schema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["text"],
          "properties" => %{"text" => %{"type" => "string", "maxLength" => 64}}
        }
      }
    }

    %{
      "openapi" => "3.1.1",
      "info" => %{"title" => "Test operations", "version" => "1"},
      "x-tama-profile" => "tama-operations/1",
      "x-tama-source" => "exos_test",
      "paths" => %{
        "/operations/echo" => %{
          "post" => %{
            "operationId" => "echo",
            "summary" => "Echo a text",
            "description" => "Return the text that was sent.",
            "x-tama-scopes" => ["echo.write"],
            "x-tama-destructive" => false,
            "x-exos-contract-version" => "1",
            "x-exos-namespace" => "text",
            "requestBody" => %{"required" => true, "content" => content},
            "responses" => %{"200" => %{"description" => "Result", "content" => content}}
          }
        }
      }
    }
  end
end
