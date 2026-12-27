defmodule ExOS.Policy.UnavailableError do
  @moduledoc "The deployment policy cannot be read, so nobody knows what it grants."
  defexception message: "the deployment policy cannot be read"
end
