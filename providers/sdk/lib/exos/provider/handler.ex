defmodule ExOS.Provider.Handler do
  @moduledoc """
  What a provider implements for the operations in its cassette.

  Every callback runs in its own process, which is killed at the request's
  deadline. Inputs were validated against the operation's contract. Results are
  validated against it afterwards.

  A *native reference* is a small map that attributes work to this step in the
  backend, such as `%{"operation_id" => id}`.
  """
  alias ExOS.Provider.Context

  @type operation :: String.t()
  @type native_ref :: %{String.t() => String.t()}
  @type refusal :: %{kind: String.t(), message: String.t()}

  @doc """
  Resolves input to an exact plan with read requests only.

  `effects` describes the plan in the terms that ExOS policy is written in.
  """
  @callback prepare(operation(), input :: map(), Context.t()) ::
              {:ok, %{plan: map(), digest: String.t(), effects: map()}} | {:error, refusal()}

  @doc "The digest of a plan. It must not depend on anything but the plan."
  @callback digest(operation(), plan :: map()) :: String.t()

  @doc """
  Submits a plan. The SDK calls this at most once for a step, whatever happens.

  Return `:not_submitted` only when the backend certainly took no effect. Prefer
  returning `:accepted` with a reference as soon as there is one over waiting for the
  end: `lookup/3` observes the rest, also after a restart.
  """
  @callback submit(operation(), plan :: map(), digest :: String.t(), Context.t()) ::
              {:completed, native_ref() | nil, result :: map()}
              | {:accepted, native_ref()}
              | {:not_submitted, refusal()}
              | {:indeterminate, native_ref() | nil}

  @doc """
  Observes submitted work by its reference, with read requests only.

  `:unknown` means that the backend answered and cannot attribute anything to the
  reference. When the backend cannot be asked, return `:unavailable`.
  """
  @callback lookup(operation(), native_ref(), Context.t()) ::
              {:completed, result :: map()} | :running | :unknown | :unavailable
end
