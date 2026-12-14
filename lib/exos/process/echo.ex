defmodule ExOS.Process.Echo do
  @moduledoc """
  Opt-in foreground invocation of a pinned echo binary with two literal operands.
  Register only after reviewing the specific build and provisioning both grants.
  """

  use ExOS.Process.Program,
    operation: "process.echo",
    executable: "echo",
    argv: [literal: "first", literal: "second"]
end
