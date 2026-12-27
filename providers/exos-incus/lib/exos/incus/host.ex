defmodule ExOS.Incus.Host do
  @moduledoc """
  What `opsmaru_incus` asks its host during one request.

  ExOS decided on the request already. The caller term holds the client for the
  request and the restricted settings that ExOS admitted. There are no image remotes
  yet, so only images in the host's own store can be used.
  """
  @behaviour Opsmaru.Incus.Operations.Host

  @impl true
  def binding(%{client: client}, _operation), do: {:ok, client}

  @impl true
  def authorize(_caller, _operation, _input), do: :ok

  @impl true
  def allow_restricted?(%{restricted: admitted}, _operation, items), do: items -- admitted == []
end
