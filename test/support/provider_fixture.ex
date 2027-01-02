defmodule ExOS.ProviderFixture do
  @moduledoc """
  An enabled provider without a real backend: its packaged files, its entry in an enabled
  set, and a scripted listener on a temporary Unix socket.
  """
  import Plug.Conn

  @version "1.2.3"

  @doc "A short directory: a Unix socket path is limited to about 100 bytes."
  def directory do
    path = Path.join("/tmp", "exc-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower))
    File.mkdir!(path)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  @doc """
  Packages a provider and enables it in `root`. Returns its entry. `:operations` are the
  arguments of `operation/2`, where a mark `:missing` is left out, and `:entry` replaces
  parts of the entry.
  """
  def enable(root, id, opts \\ []) do
    package = Path.join(root, "pkg-#{System.unique_integer([:positive])}")
    File.mkdir_p!(package)
    operations = Keyword.get(opts, :operations, [{"thing_get", read()}, {"thing_create", %{}}])
    manifest = package(package, id, operations, Keyword.get(opts, :cassette, id))
    File.write!(Path.join(package, "manifest.json"), Jason.encode!(manifest))

    entry =
      Map.merge(
        %{
          "provider" => id,
          "version" => @version,
          "target" => "host-1",
          "generation" => "7",
          "label" => nil,
          "socket" => Path.join(root, "#{id}.sock"),
          "manifest" => Path.join(package, "manifest.json"),
          "cassette" => Path.join(package, "cassette.sqlite3")
        },
        Keyword.get(opts, :entry, %{})
      )

    write(root, id, entry)
    entry
  end

  @doc "The directory of the enabled set in `root`."
  def enabled(root), do: Path.join(root, "providers.d")

  @doc "Writes an entry as a new generation would, in one step."
  def write(root, id, entry) do
    File.mkdir_p!(enabled(root))
    path = Path.join(enabled(root), "#{id}.json")
    File.write!(path <> ".new", if(is_binary(entry), do: entry, else: Jason.encode!(entry)))
    File.rename!(path <> ".new", path)
  end

  def disable(root, id), do: File.rm!(Path.join(enabled(root), "#{id}.json"))

  @doc "Changes the packaged manifest of an entry."
  def repackage(entry, fun) do
    manifest = entry["manifest"] |> File.read!() |> Jason.decode!() |> fun.()
    File.write!(entry["manifest"], Jason.encode!(manifest))
  end

  @doc "The marks of a read-only operation without a namespace."
  def read(max \\ 262_144) do
    %{
      "x-exos-effects" => "read_only",
      "x-exos-namespace" => nil,
      "x-tama-bounds" => %{"max_output_bytes" => max}
    }
  end

  @doc "Replaces the input of an operation by an object with one property of this schema."
  def input(schema) do
    input = %{"type" => "object", "properties" => %{"name" => schema}}
    %{"requestBody" => %{"required" => true, "content" => json(input)}}
  end

  @doc "Replaces the input by one with these properties, and declares its namespace."
  def input(properties, required, namespace) do
    schema = %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }

    body = %{"required" => true, "content" => json(schema)}
    %{"requestBody" => body, "x-exos-namespace" => namespace}
  end

  defp package(directory, id, operations, cassette) do
    document = document(operations)
    file = Path.join(directory, "cassette.sqlite3")
    name = String.replace(cassette, "-", "_")
    {:ok, built} = TamaDEX.Cassette.build([document], file, name: name, version: @version)

    %{
      "provider" => id,
      "version" => @version,
      "protocols" => ["exos-provider/1"],
      "operations" =>
        for {id, marks} <- operations do
          version = Map.get(marks, "x-exos-contract-version", "1")
          %{"operation_id" => id, "contract_version" => version}
        end,
      "cassette" => %{
        "file" => "cassette.sqlite3",
        "name" => built.cassette,
        "digest" => built.digest,
        "sha256" => built.sha256
      }
    }
  end

  defp document(operations) do
    %{
      "openapi" => "3.1.1",
      "info" => %{"title" => "Fixture", "version" => "1"},
      "x-tama-profile" => "tama-operations/2",
      "x-tama-source" => "fixture",
      "paths" =>
        Map.new(operations, fn {id, marks} ->
          {"/operations/#{id}", %{"post" => operation(id, marks)}}
        end)
    }
  end

  # Core's own schemas cannot express this input: it has a nested object, a pattern and
  # an enum.
  defp operation(id, marks) do
    input = %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["name"],
      "properties" => %{
        "name" => %{"type" => "string", "pattern" => "^[a-z]+$"},
        "options" => %{
          "type" => "object",
          "properties" => %{"kind" => %{"enum" => ["one", "two"]}}
        }
      }
    }

    Map.merge(
      %{
        "operationId" => id,
        "summary" => "Handle a thing",
        "description" => "Handles one named thing.",
        "x-tama-scopes" => ["thing.use"],
        "x-tama-destructive" => false,
        "x-exos-contract-version" => "1",
        "x-exos-namespace" => "name",
        "requestBody" => %{"required" => true, "content" => json(input)},
        "responses" => %{
          "200" => %{"description" => "Done", "content" => json(%{"type" => "object"})}
        }
      },
      marks
    )
    |> Map.reject(fn {_, mark} -> mark == :missing end)
  end

  defp json(schema), do: %{"application/json" => %{"schema" => schema}}

  @doc """
  Runs a provider for an entry. It answers its manifest like the provider kit does,
  through `fun`, which gets the honest manifest and may change it or return `{status, body}`.
  """
  def run(entry, fun \\ & &1) do
    honest =
      entry["manifest"]
      |> File.read!()
      |> Jason.decode!()
      |> Map.merge(%{
        "target" => entry["target"],
        "generation" => entry["generation"],
        "guard" => "guard-#{System.unique_integer([:positive])}"
      })

    serve(entry["socket"], fn %{method: "GET", request_path: "/provider/manifest"} ->
      case fun.(honest) do
        {status, body} -> {status, body}
        manifest -> {200, manifest}
      end
    end)
  end

  @doc "Serves the provider protocol on a socket. Returns the ID to stop it by."
  def serve(socket, answer) do
    id = make_ref()

    options = [
      plug: {__MODULE__, answer},
      ip: {:local, socket},
      port: 0,
      startup_log: false,
      # A stopped provider does not wait for a request that hangs.
      thousand_island_options: [shutdown_timeout: 50]
    ]

    ExUnit.Callbacks.start_supervised!(Supervisor.child_spec({Bandit, options}, id: id))
    id
  end

  @doc "Stops a provider and removes its socket, as systemd does."
  def stop(entry, id) do
    :ok = ExUnit.Callbacks.stop_supervised!(id)
    File.rm(entry["socket"])
  end

  def init(answer), do: answer

  def call(conn, answer) do
    {status, body} = answer.(conn)

    conn
    |> put_resp_header("exos-protocol", "exos-provider/1")
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
