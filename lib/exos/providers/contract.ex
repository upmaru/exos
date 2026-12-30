defmodule ExOS.Providers.Contract do
  @moduledoc """
  What a provider says about one of its operations, from its verified cassette.

  These rules differ from those of ExOS's own capabilities (`ExOS.Capability`):

    * The operation ID has no dot. Those with a dot belong to ExOS, so a provider can
      never take the place of a capability of ExOS.
    * The schemas are full JSON Schemas, within the limits of `ExOS.Providers.Schema`.
    * A read declares its largest result, up to 256 KiB.
    * Every operation declares with `x-exos-namespace` which field of its input is the
      namespace that the policy decides with, or `null` for none. Only a read can have none.
      That of a write cannot have the name of another part of a plan's `effects`.
  """
  alias ExOS.Capability
  alias ExOS.Journal.Namespace
  alias ExOS.Providers.Schema

  @max_read 262_144

  # For every input, and for the result of an operation that declares no size.
  @max_value 65_536

  # The `effects` of a plan have the namespace under its own field, beside these.
  @effect_fields ~w(image instance_type profiles networks config devices limits)

  @enforce_keys [
    :operation_id,
    :contract_version,
    :summary,
    :description,
    :permissions,
    :effects,
    :destructive,
    :max_result_bytes,
    :input_schema,
    :result_schema,
    :namespace_field,
    :input,
    :result
  ]
  defstruct @enforce_keys

  @typedoc """
  `effects` is `:read_only`, or `:planned` for an operation that needs a plan and a
  receipt. Only a read has `max_result_bytes`. `input` and `result` are the compiled
  schemas.
  """
  @type t :: %__MODULE__{
          operation_id: String.t(),
          contract_version: String.t(),
          summary: String.t(),
          description: String.t(),
          permissions: [String.t(), ...],
          effects: :read_only | :planned,
          destructive: boolean(),
          max_result_bytes: pos_integer() | nil,
          input_schema: map(),
          result_schema: map(),
          namespace_field: String.t() | nil,
          input: Schema.t(),
          result: Schema.t()
        }

  @doc "The contract of an operation in a verified cassette."
  @spec new(TamaDEX.Operation.t()) :: {:ok, t()} | {:error, {:invalid_contract, String.t()}}
  def new(operation) do
    version = operation.extensions["x-exos-contract-version"]

    with false <- String.contains?(operation.operation_id, "."),
         true <- is_binary(version) and Regex.match?(~r/\A[A-Za-z0-9._:-]{1,128}\z/, version),
         true <- Capability.permissions?(operation.scopes),
         {:ok, effects, max} <- effects(operation),
         {:ok, namespace} <- namespace(operation, effects),
         {:ok, input} <- Schema.compile(operation.input_schema),
         {:ok, result} <- Schema.compile(operation.success_schema) do
      {:ok,
       %__MODULE__{
         operation_id: operation.operation_id,
         contract_version: version,
         summary: operation.summary,
         description: operation.description,
         permissions: operation.scopes,
         effects: effects,
         destructive: operation.destructive,
         max_result_bytes: max,
         input_schema: operation.input_schema,
         result_schema: operation.success_schema,
         namespace_field: namespace,
         input: input,
         result: result
       }}
    else
      _ -> {:error, {:invalid_contract, operation.operation_id}}
    end
  end

  @doc """
  Checks the name of the namespace and the size of an input, then whether it fits the
  contract. A schema can allow properties that it does not list. So an input `project` that
  the contract does not declare is refused here, because the policy would not see it.
  """
  @spec check_input(t(), term()) :: :ok | {:error, :invalid_input}
  def check_input(contract, input) do
    if namespace?(contract.namespace_field, input) and
         Schema.accepts?(contract.input, input, @max_value),
       do: :ok,
       else: {:error, :invalid_input}
  end

  defp namespace?(field, %{"project" => _}) when field != "project", do: false

  defp namespace?(field, %{} = input) when is_map_key(input, field),
    do: Namespace.name?(input[field])

  defp namespace?(_, _), do: true

  @doc "Checks the size of a result, then whether it fits the contract."
  @spec check_result(t(), term()) :: :ok | {:error, :failed}
  def check_result(contract, result) do
    if Schema.accepts?(contract.result, result, contract.max_result_bytes || @max_value),
      do: :ok,
      else: {:error, :failed}
  end

  # A misspelt mark is an error, not an operation that needs a plan.
  defp effects(%{extensions: %{"x-exos-effects" => effects}} = operation) do
    max = operation.bounds["max_output_bytes"]

    if effects == "read_only" and not operation.destructive and max in 1..@max_read,
      do: {:ok, :read_only, max},
      else: :error
  end

  defp effects(_), do: {:ok, :planned, nil}

  # A missing declaration is an error too, not an operation without a namespace.
  defp namespace(%{extensions: %{"x-exos-namespace" => field}} = operation, effects) do
    if Capability.namespace_field?(field, operation.input_schema) and
         (effects == :read_only or (is_binary(field) and field not in @effect_fields)),
       do: {:ok, field},
       else: :error
  end

  defp namespace(_, _), do: :error
end
