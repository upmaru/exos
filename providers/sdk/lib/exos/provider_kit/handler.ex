defmodule ExOS.ProviderKit.Handler do
  @moduledoc """
  What a provider implements for the operations in its cassette.

  Every callback runs in its own process, which is killed at the request's
  deadline. Inputs were validated against the operation's contract. Results are
  validated against it afterwards.

  A *native reference* is a small map that attributes work to this step in the
  backend, such as `%{"operation_id" => id}`.
  """
  alias ExOS.ProviderKit.Context

  @type operation :: String.t()
  @type native_ref :: %{String.t() => String.t()}
  @type refusal :: %{kind: String.t(), message: String.t()}
  @type prepared :: %{
          required(:plan) => map(),
          required(:digest) => String.t(),
          required(:effects) => map(),
          optional(:preview) => map()
        }

  @doc """
  Resolves input to an exact plan with read requests only.

  `effects` describes the plan in the terms that ExOS policy is written in.

  `preview` is what a person sees before they approve the plan. ExOS asks nobody to
  approve a plan without one. Leave out every value that may be a password, and name it.
  """
  @callback prepare(operation(), input :: map(), Context.t()) ::
              {:ok, prepared()} | {:error, refusal()}

  @doc "The digest of a plan. It must not depend on anything but the plan."
  @callback digest(operation(), plan :: map()) :: String.t()

  @doc """
  Submits a plan. The SDK calls this at most once for a step, whatever happens.

  Return `:not_submitted` only when the backend certainly took no effect. Prefer
  returning `:accepted` with a reference as soon as there is one over waiting for the
  end: the SDK follows accepted work with `lookup/3`, also after a restart.
  """
  @callback submit(operation(), plan :: map(), digest :: String.t(), Context.t()) ::
              {:completed, native_ref() | nil, result :: map()}
              | {:accepted, native_ref()}
              | {:not_submitted, refusal()}
              | {:indeterminate, native_ref() | nil}

  @doc """
  Observes submitted work by its reference, with read requests only.

  The SDK calls it again and again until the work has ended, and also when ExOS reads the
  receipt, so two calls can run at once. It may wait for the end until the deadline, which
  is short when the SDK follows the work.

  `:unknown` means that the backend answered and cannot attribute anything to the
  reference. When the backend cannot be asked, return `:unavailable`.
  """
  @callback lookup(operation(), native_ref(), Context.t()) ::
              {:completed, result :: map()} | :running | :unknown | :unavailable

  @doc """
  Runs an operation whose contract marks it as read-only, with read requests only.

  ExOS may repeat it. The SDK keeps neither the input nor the result, and the handler
  must not either. A result over the contract's `max_output_bytes` is refused whole, so
  a handler that can shorten one must do so itself and say it in the result.
  """
  @callback read(operation(), input :: map(), Context.t()) ::
              {:ok, result :: map()} | {:error, refusal()}

  # Only a provider with read-only operations needs it.
  @optional_callbacks read: 3
end
