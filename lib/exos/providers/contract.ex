defmodule ExOS.Providers.Contract do
  @moduledoc """
  What a provider says about one of its operations, from its verified cassette.

  These rules differ from those of ExOS's own capabilities (`ExOS.Capability`):

    * The operation ID has no dot. Those with a dot belong to ExOS, so a provider can
      never take the place of a capability of ExOS.
    * The schemas are full JSON Schemas, within the limits of `ExOS.Providers.Schema`.
    * A read declares its largest result, up to 256 KiB.
  """
  alias ExOS.Capability
  alias ExOS.Providers.Schema

  @max_read 262_144

  # For every input, and for the result of an operation that declares no size.
  @max_value 65_536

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
         input: input,
         result: result
       }}
    else
      _ -> {:error, {:invalid_contract, operation.operation_id}}
    end
  end

  @doc "Checks the size of an input, then whether it fits the contract."
  @spec check_input(t(), term()) :: :ok | {:error, :invalid_input}
  def check_input(contract, input) do
    if Schema.accepts?(contract.input, input, @max_value),
      do: :ok,
      else: {:error, :invalid_input}
  end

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
end
