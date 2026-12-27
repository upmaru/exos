defmodule ExOS.Executions.Execution.Event do
  @moduledoc false
  # Eventful needs this schema to build a transition. It is never stored.
  use Eventful,
    parent: {:resource, ExOS.Executions.Execution},
    actor: {:actor, ExOS.Lifecycle.Actor}

  handle(:executions, using: ExOS.Executions.Execution.Executions)
end
