defmodule ExOS.Capability do
  @moduledoc """
  Contract for trusted, host-installed reads and approval-gated destructive operations.
  The implementing module is the private binding. Every descriptor field is public.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.Capability.Schema
  alias ExOS.Providers.{Contract, Writes}

  @type context :: %{
          optional(:scopes) => [String.t()],
          optional(:current?) => (-> boolean()),
          optional(:package) => %{
            executable: Path.t(),
            root: Path.t(),
            version: String.t(),
            generation: String.t(),
            pin: String.t()
          },
          gateway: String.t(),
          principal: String.t(),
          target: String.t(),
          correlation_id: ExOS.UUIDv7.t()
        }
  @type failure ::
          :not_found | :unavailable | :limit_exceeded | :failed | :incomplete | :transfer_limit
  @type descriptor :: %{
          optional(:usage) => String.t(),
          optional(:governed) => true,
          optional(:max_input_bytes) => pos_integer(),
          operation_id: String.t(),
          contract_version: String.t(),
          description: String.t(),
          input_schema: map(),
          result_schema: map(),
          resource_fields: [String.t()],
          namespace_field: String.t() | nil,
          permissions: [String.t()],
          effects: :read_only | :destructive,
          idempotent: boolean(),
          failure_codes: [failure()],
          approval: :none | :required,
          rollback: :not_applicable | :unsupported
        }
  @callback descriptor() :: descriptor()
  @callback execute(context(), map()) :: {:ok, map()} | {:error, failure()}

  @doc "Consume a trusted local stream and confirm admission again before publication."
  @callback execute_stream(context(), map(), Enumerable.t(), (-> boolean())) ::
              {:ok, map()} | {:error, failure()}

  @doc """
  Resolves what a call would do, for the deployment policy to decide on. Only a
  descriptor with `governed: true` has it, and it needs one.

  Return every field of `ExOS.Policy.Request` except the caller's `principal`, `scopes`,
  `required_scopes`, `target` and `operation`, which ExOS fills in. `plan_digest` is
  `"sha256:"` and 64 hex digits, and must change whenever the effect would. Change
  nothing and finish within the dispatch time limit.

  A write also returns the preview that its approver sees, a JSON object with string keys.
  Without one nobody is asked. ExOS checks these fields and passes the others on:

    * `"config"` has the values that are shown, and `"devices"` the options by device.
    * `"restricted"` has the names of all restricted `"config"` keys and `"devices"`.
    * `"omitted"` has the names of what the preview leaves out: a list of `"config"` keys,
      and a list of options for each device under `"devices"`.
  """
  @callback plan(context(), map()) ::
              {:ok, map()} | {:ok, map(), preview :: map()} | {:error, failure()}
  @optional_callbacks execute_stream: 4, plan: 2

  # The same names that a policy can list.
  @namespace ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/

  @doc false
  def valid?(%{usage: text} = descriptor) do
    is_binary(text) and byte_size(text) in 1..2048 and String.valid?(text) and
      String.trim(text) != "" and valid?(Map.delete(descriptor, :usage))
  end

  def valid?(%{governed: governed} = descriptor) do
    governed == true and governed_input?(descriptor) and
      valid?(Map.drop(descriptor, [:governed, :max_input_bytes]))
  end

  def valid?(
        %{
          operation_id: id,
          contract_version: version,
          description: description,
          input_schema: input,
          result_schema: result,
          resource_fields: fields,
          namespace_field: namespace,
          permissions: permissions,
          failure_codes: codes
        } = descriptor
      )
      when map_size(descriptor) == 13 do
    effects?(descriptor) and metadata?(id, version, description) and
      Schema.valid?(input) and Schema.valid?(result, :result) and
      resource_fields?(input, fields) and permissions?(permissions) and
      namespace_field?(namespace, input) and namespace in [nil | fields] and
      unique_list?(
        codes,
        &(&1 in [:not_found, :unavailable, :limit_exceeded, :failed, :incomplete, :transfer_limit])
      )
  end

  def valid?(_), do: false

  # The host allows a governed write per namespace, and the caller chooses the rest of its
  # input. The contract therefore has to name the namespace and limit the size.
  defp governed_input?(%{effects: :destructive} = descriptor) do
    descriptor.resource_fields == [Map.get(descriptor, :namespace_field)] and
      Map.get(descriptor, :max_input_bytes) in 1..1_048_576
  end

  defp governed_input?(descriptor), do: not is_map_key(descriptor, :max_input_bytes)

  @doc """
  Whether a contract may declare this field as its namespace: a string at the top level of
  the input, or `nil` for none. Without a namespace a grant allows a read whatever its
  `namespaces` say. So a contract with the input `project` has to declare that one, and
  cannot escape the limit by leaving it out.
  """
  @spec namespace_field?(term(), map()) :: boolean()
  def namespace_field?(field, schema) do
    case schema["properties"] do
      %{"project" => _} when field != "project" -> false
      _ when is_nil(field) -> true
      %{^field => %{"type" => "string"}} -> true
      _ -> false
    end
  end

  @doc "Whether this can be the name of a namespace."
  @spec namespace?(term()) :: boolean()
  def namespace?(name), do: is_binary(name) and Regex.match?(@namespace, name)

  @doc """
  Whether `input` fits the contract: its schema, the name of its namespace and, if it has
  one, its size limit.
  """
  @spec accepts?(descriptor(), module() | Writes.t(), term()) :: boolean()
  def accepts?(_, %Writes{contract: contract}, input),
    do: Contract.check_input(contract, input) == :ok

  def accepts?(descriptor, _, input), do: accepts?(descriptor, input)

  @doc "The same for a capability of ExOS core."
  @spec accepts?(descriptor(), term()) :: boolean()
  def accepts?(descriptor, input) do
    Schema.accepts?(descriptor.input_schema, input) and
      (descriptor.namespace_field == nil or namespace?(input[descriptor.namespace_field])) and
      case descriptor do
        %{max_input_bytes: max} -> byte_size(CanonicalJSON.encode!(input)) <= max
        _ -> true
      end
  end

  defp effects?(%{
         effects: :read_only,
         idempotent: true,
         approval: :none,
         rollback: :not_applicable
       }),
       do: true

  defp effects?(%{
         effects: :destructive,
         idempotent: false,
         approval: :required,
         rollback: :unsupported,
         resource_fields: [_ | _],
         input_schema: %{"properties" => properties}
       })
       when is_map(properties) do
    Enum.all?(~w(approved approval approval_id), &(not Map.has_key?(properties, &1)))
  end

  defp effects?(_), do: false

  defp resource_fields?(%{"required" => required, "properties" => properties}, fields)
       when length(fields) <= 32 do
    Enum.uniq(fields) == fields and
      Enum.all?(fields, fn field ->
        field in required and properties[field]["type"] == "string"
      end)
  end

  defp resource_fields?(_, _), do: false

  @doc false
  def permissions?(values), do: unique_list?(values, &permission?/1)

  @doc false
  def operation_id?(id) do
    is_binary(id) and byte_size(id) <= 128 and
      Regex.match?(~r/\A[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)+\z/, id)
  end

  defp metadata?(id, version, description)
       when byte_size(version) <= 128 and
              byte_size(description) in 1..1024 do
    operation_id?(id) and
      Regex.match?(~r/\A[A-Za-z0-9._:-]+\z/, version) and
      String.valid?(description) and String.trim(description) != ""
  end

  defp metadata?(_, _, _), do: false

  defp unique_list?(values, check) when length(values) in 1..64,
    do: Enum.uniq(values) == values and Enum.all?(values, check)

  defp unique_list?(_, _), do: false

  defp permission?(value) do
    is_binary(value) and byte_size(value) <= 128 and
      Regex.match?(~r/\A[a-z0-9_-]+(\.[a-z0-9_-]+)*\z/, value)
  end
end
