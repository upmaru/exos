defmodule ExOS.Kit.TestHandler do
  @moduledoc """
  A provider with one write and one read. The test gives the answer of each callback, and
  every call to the pretended backend is reported to it, so that it can count them.
  """
  @behaviour ExOS.Kit.Handler
  alias ExOS.Kit.Digest

  @doc "The operation contracts, as a provider keeps them in code."
  def contracts(version \\ "2") do
    object = fn properties, required ->
      %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => required,
        "properties" => Map.new(properties, &{&1, %{"type" => "string", "maxLength" => 64}})
      }
    end

    content = &%{"application/json" => %{"schema" => &1}}

    %{
      "openapi" => "3.1.1",
      "info" => %{"title" => "Test operations", "version" => "1"},
      "x-tama-profile" => "tama-operations/1",
      "x-tama-source" => "test_provider",
      "paths" => %{
        "/operations/thing_create" => %{
          "post" => %{
            "operationId" => "thing_create",
            "summary" => "Create a thing",
            "description" => "Create one thing.",
            "x-tama-scopes" => ["things.write"],
            "x-tama-destructive" => false,
            "x-exos-contract-version" => version,
            "x-exos-namespace" => "name",
            "requestBody" => %{
              "required" => true,
              "content" => content.(object.(["name"], ["name"]))
            },
            "responses" => %{
              "200" => %{
                "description" => "Result",
                "content" => content.(object.(["status"], ["status"]))
              }
            }
          }
        },
        "/operations/thing_get" => %{
          "post" => %{
            "operationId" => "thing_get",
            "summary" => "Get a thing",
            "description" => "Return one thing.",
            "x-tama-scopes" => ["things.read"],
            "x-tama-destructive" => false,
            "x-tama-bounds" => %{"max_output_bytes" => 40},
            "x-exos-contract-version" => version,
            "x-exos-namespace" => "name",
            "x-exos-effects" => "read_only",
            "requestBody" => %{
              "required" => true,
              "content" => content.(object.(["name"], ["name"]))
            },
            "responses" => %{
              "200" => %{
                "description" => "Result",
                "content" => content.(object.(["data"], ["data"]))
              }
            }
          }
        }
      }
    }
  end

  @impl true
  def prepare("thing_create", input, context), do: call(context, :prepare, [input, context])

  @impl true
  def digest("thing_create", plan), do: Digest.of(plan)

  @impl true
  def submit("thing_create", plan, digest, context),
    do: call(context, :submit, [plan, digest, context])

  @impl true
  def lookup("thing_create", ref, context), do: call(context, :lookup, [ref, context])

  @impl true
  def read("thing_get", input, context), do: call(context, :read, [input, context])

  @impl true
  def usage("thing_create", context), do: call(context, :usage, [context])

  defp call(%{options: options} = context, name, args) do
    send(options.observer, {name, args})
    callback = Map.get(options, name, &default(name, &1, &2))
    callback.(hd(args), context)
  end

  defp default(:prepare, input, _) do
    plan = Map.put(input, "resolved", true)
    {:ok, %{plan: plan, digest: Digest.of(plan), effects: %{"creates" => 1}}}
  end

  defp default(:submit, _, _),
    do: {:completed, %{"operation_id" => "op-1"}, %{"status" => "created"}}

  defp default(:lookup, _, _), do: :unavailable
  defp default(:read, _, _), do: {:ok, %{"data" => "stored"}}
  defp default(:usage, _, _), do: {:ok, %{namespaces: %{"one" => %{"instances" => 2}}, free: nil}}
end
