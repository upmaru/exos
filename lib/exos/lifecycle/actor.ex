defmodule ExOS.Lifecycle.Actor do
  @moduledoc """
  What an Event module of Eventful 3.4 needs as its actor. It is never stored and
  carries nothing. The journal entry of a transition names the principal.
  """
  use Ecto.Schema

  embedded_schema do
  end
end
