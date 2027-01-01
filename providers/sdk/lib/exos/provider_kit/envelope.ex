defmodule ExOS.ProviderKit.Envelope do
  @moduledoc """
  The headers that every provider request carries, checked before any work.

    * `exos-protocol` - `exos-provider/1`.
    * `exos-request-id` - names the request in logs and in its answer.
    * `exos-deadline` - Unix time in milliseconds. Core and provider share a clock,
      so an absolute time also counts what the request spent on the way.
    * `exos-plan-digest` - the admitted digest, on a submission.
  """
  alias ExOS.ProviderKit

  @enforce_keys [:request_id, :deadline]
  defstruct [:request_id, :deadline, :plan_digest]

  @type t :: %__MODULE__{
          request_id: String.t(),
          deadline: integer(),
          plan_digest: String.t() | nil
        }

  # Nothing in the protocol waits for the backend's end, so longer is a mistake.
  @longest_ms :timer.minutes(5)

  @doc "The furthest deadline a provider accepts, in milliseconds from now."
  def longest, do: @longest_ms

  @doc "Reads the envelope through `header`, which returns a header's values."
  @spec read((String.t() -> [String.t()]), integer()) ::
          {:ok, t()} | {:error, atom()} | {:error, atom(), map()}
  def read(header, now \\ System.system_time(:millisecond)) do
    with :ok <- protocol(header.("exos-protocol")),
         {:ok, id} <- request_id(header.("exos-request-id")),
         {:ok, deadline} <- deadline(header.("exos-deadline"), now),
         {:ok, digest} <- digest(header.("exos-plan-digest")) do
      {:ok, %__MODULE__{request_id: id, deadline: deadline, plan_digest: digest}}
    end
  end

  @doc "Milliseconds left until the deadline, never negative."
  @spec remaining(t()) :: non_neg_integer()
  def remaining(%__MODULE__{deadline: deadline}),
    do: max(deadline - System.system_time(:millisecond), 0)

  defp protocol([version]) do
    if version == ProviderKit.protocol(), do: :ok, else: unsupported()
  end

  defp protocol(_), do: unsupported()

  defp unsupported,
    do: {:error, :unsupported_protocol, %{"supported" => [ProviderKit.protocol()]}}

  defp request_id([id]) do
    if ProviderKit.identifier?(id), do: {:ok, id}, else: {:error, :invalid_request_id}
  end

  defp request_id(_), do: {:error, :invalid_request_id}

  defp deadline([], _), do: {:error, :missing_deadline}

  defp deadline([value], now) do
    case Integer.parse(value) do
      {deadline, ""} when deadline > now + @longest_ms -> {:error, :invalid_deadline}
      {deadline, ""} when deadline > now -> {:ok, deadline}
      {_, ""} -> {:error, :deadline_exceeded}
      _ -> {:error, :invalid_deadline}
    end
  end

  defp deadline(_, _), do: {:error, :invalid_deadline}

  defp digest([]), do: {:ok, nil}

  defp digest([digest]) do
    if ProviderKit.digest?(digest), do: {:ok, digest}, else: {:error, :plan_not_admitted}
  end

  defp digest(_), do: {:error, :plan_not_admitted}
end
