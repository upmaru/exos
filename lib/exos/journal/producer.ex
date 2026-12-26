defmodule ExOS.Journal.Producer do
  @moduledoc """
  A source of output that ExOS can resume after it restarts.

  The producer numbers its chunks from 1. It keeps each one, and returns the same bytes
  for the same ordinal, until `c:release/2` says that ExOS holds it durably. An
  operation whose output cannot be read again after a crash has no producer, and
  `ExOS.Journal.Collector` refuses it.

  `source` names the output to the producer, such as a provider's operation ID. It is
  stored in clear text, so it must be an identifier and never a secret.
  """

  @type source :: String.t()

  @doc """
  The chunk at `ordinal`, waiting for it if necessary. A chunk has at most 64 KiB.

    * `{:end, code}` follows the last chunk, with the outcome code of the operation.
      It answers every ordinal after the last chunk.
    * `{:error, :unavailable}` asks ExOS to try again later.
    * `{:error, :unrecoverable}` says that this chunk and everything after it is lost.
      ExOS records a gap, and the execution ends as indeterminate.
  """
  @callback read(source(), ordinal :: pos_integer()) ::
              {:chunk, binary()} | {:end, String.t()} | {:error, :unavailable | :unrecoverable}

  @doc "Everything through `ordinal` is durable and may be discarded. It can repeat."
  @callback release(source(), ordinal :: pos_integer()) :: :ok
end
