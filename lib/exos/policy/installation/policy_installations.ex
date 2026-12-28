defmodule ExOS.Policy.Installation.PolicyInstallations do
  @moduledoc "How a policy installation changes state. An ended one never comes back."
  use Eventful.Transition, repo: ExOS.Repo
  @behaviour Eventful.Handler

  alias ExOS.Policy.Installation

  Installation
  |> transition([from: "active", to: "ended", via: "end"], fn changes -> transit(changes) end)
end
