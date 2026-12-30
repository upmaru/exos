# Run with mix run --no-start bench/catalog.exs. No release database or listener.
{:ok, _} = Application.ensure_all_started(:tama_dex)

defmodule CatalogComparison do
  alias ExOS.Catalog.Document

  @families [
    {"package.install", "Install a pinned package", "Use git as the package name.", "profile"},
    {"git.clone", "Clone a repository", "Select a fresh destination.", "workspace"},
    {"process.observe", "Observe process state", "Inspect the worker's uptime.", "process"},
    {"workspace.list", "List directory entries", "Choose the starting directory.", "workspace"},
    {"host.inspect", "Inspect memory and CPU", "Check host pressure.", "host"},
    {"service.restart", "Restart a service", "Review the service plan.", "service"},
    {"profile.rollback", "Roll back the profile", "Choose a previous generation.", "profile"},
    {"journal.read", "Read journal events", "Filter by correlation ID.", "target"}
  ]
  @queries [
    "package.install",
    "install git",
    "clone repository",
    "observe process",
    "directory",
    "inspect",
    "profile",
    "missing"
  ]

  def run do
    docs = for family <- @families, n <- 0..31, do: descriptor(family, n)
    true = Enum.all?(docs, &ExOS.Capability.valid?/1)
    visible = docs |> Enum.take_every(2) |> Enum.map(& &1.operation_id)
    document = Document.build(docs)
    dir = Path.join(System.tmp_dir!(), "exos-bench-" <> ExOS.UUIDv7.generate())
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)

    try do
      # Warm profile validation and native code before comparing fresh indexes.
      {:ok, warmup} = TamaDEX.Index.start_link(path: :memory)
      {:ok, _} = TamaDEX.load(warmup, document, cassette: "exos")
      GenServer.stop(warmup)
      memory = compare(:memory, document, visible)
      ^memory = compare(Path.join(dir, "dex.sqlite3"), document, visible)
      IO.puts("Both indexes returned identical ordered IDs for all queries.")
    after
      File.rm_rf!(dir)
    end
  end

  defp descriptor({base, description, usage, resource}, n) do
    id = if n == 0, do: base, else: "#{base}_#{n}"
    destructive = base in ["package.install", "service.restart", "profile.rollback", "git.clone"]

    %{
      operation_id: id,
      contract_version: "1",
      description: description,
      usage: usage,
      resource_fields: [resource],
      namespace_field: nil,
      permissions: [base],
      failure_codes: [:failed],
      effects: if(destructive, do: :destructive, else: :read_only),
      idempotent: not destructive,
      approval: if(destructive, do: :required, else: :none),
      rollback: if(destructive, do: :unsupported, else: :not_applicable),
      input_schema: schema([resource, "name"]),
      result_schema: schema(["status"])
    }
  end

  defp schema(fields) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => fields,
      "properties" => Map.new(fields, &{&1, %{"type" => "string", "maxLength" => 128}})
    }
  end

  defp compare(path, document, visible) do
    {:ok, index} = TamaDEX.Index.start_link(path: path)

    try do
      {load, {:ok, _}} = :timer.tc(fn -> TamaDEX.load(index, document, cassette: "exos") end)

      search = fn
        "package.install" = query ->
          {:ok, hit} = TamaDEX.describe(index, "exos", query, scopes: visible)
          [hit.operation_id]

        query ->
          {:ok, page} =
            TamaDEX.search(index, query, scopes: visible, limit: 6, include_schemas: false)

          Enum.map(page.results, & &1.operation_id)
      end

      first = Enum.map(@queries, search)
      [["package.install" | _] | _] = first
      true = Enum.all?(Enum.drop(first, -1), &(&1 != []))
      [] = List.last(first)
      true = Enum.all?(List.flatten(first), &(&1 in visible))
      times = for _ <- 1..20, query <- @queries, do: elem(:timer.tc(search, [query]), 0)
      sorted = Enum.sort(times)

      IO.inspect(%{
        storage: if(path == :memory, do: :memory, else: :file),
        load_us: load,
        median_us: Enum.at(sorted, 79),
        p95_us: Enum.at(sorted, 151)
      })

      first
    after
      GenServer.stop(index)
    end
  end
end

CatalogComparison.run()
