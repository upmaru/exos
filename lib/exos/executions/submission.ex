defmodule ExOS.Executions.Submission do
  @moduledoc "The single-step request accepted by execution API version 1."
  # The nonce and the input stay out of error reports.
  @derive {Inspect, except: [:nonce, :input]}
  defstruct [:dispatch_id, :nonce, :step_id, :operation_id, :contract_version, :input]

  alias ExOS.Nonce

  @type t :: %__MODULE__{}

  @doc """
  Parses a submission. The journal may hold its `nonce` only inside sealed content or
  under a digest.
  """
  def parse(%{"nonce" => nonce} = body) do
    with true <- Nonce.valid?(nonce),
         {:ok, step} <- parse_steps(Map.delete(body, "nonce")) do
      {:ok, %{step | nonce: nonce}}
    else
      _ -> {:error, :invalid_submission}
    end
  end

  def parse(_), do: {:error, :invalid_submission}

  defp parse_steps(
         %{
           "dispatch_id" => dispatch,
           "steps" => [
             %{
               "step_id" => id,
               "operation_id" => operation,
               "contract_version" => version,
               "input" => input
             } = step
           ]
         } = body
       )
       when map_size(body) == 2 and map_size(step) == 4 and is_map(input) do
    if Enum.all?([dispatch, id, operation, version], &identifier?/1) and
         not Map.has_key?(input, "target_id") and not Map.has_key?(input, "idempotency_key") do
      {:ok,
       %__MODULE__{
         dispatch_id: dispatch,
         step_id: id,
         operation_id: operation,
         contract_version: version,
         input: input
       }}
    else
      {:error, :invalid_submission}
    end
  end

  defp parse_steps(_), do: {:error, :invalid_submission}

  defp identifier?(id), do: is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9._:-]{1,128}\z/, id)
end
