# Runs against the actual flake output, with no activation or writable profile.
alias ExOS.Package
alias ExOS.Package.{Metadata, Plan, Search}

Application.load(:exos)
lock = System.fetch_env!("EXOS_TEST_LOCK") |> File.read!() |> Jason.decode!()
pin = lock["nodes"]["nixpkgs"]["locked"]
system = System.fetch_env!("EXOS_TEST_SYSTEM")

snapshot = %{
  index: File.read!(System.fetch_env!("EXOS_TEST_INDEX")),
  system: system,
  pin: pin,
  generation: "0",
  installed: []
}

Application.put_env(:exos, Package, %{{"vm", "dev"} => snapshot})
context = %{target: "vm"}

{:ok, %{"names" => ["git"], "revision" => rev}} =
  Search.execute(context, %{"profile" => "dev", "query" => "git"})

selection = %{"profile" => "dev", "name" => "git", "revision" => rev}
{:ok, %{"version" => version}} = Metadata.execute(context, selection)
{:ok, plan} = Plan.execute(context, selection)
%{"version" => ^version, "change" => "install", "base_generation" => "0"} = plan
{:ok, ^plan} = Plan.execute(context, selection)
{:error, :not_found} = Plan.execute(context, %{selection | "name" => "missing"})
IO.puts("Verified #{system} git #{version} at #{rev}")
