defmodule ExOS.TestProvider.Routed do
  @moduledoc """
  Stands in for a workload protocol: answers with the request that arrived.

  Each request also adds a line to `requests` in the state directory, so that a test
  can count what reached the provider. An image load only adds the length and the SHA-256
  of its body to `loaded`.
  """
  @behaviour :cowboy_handler

  @impl true
  def init(req, state) do
    target = "#{:cowboy_req.path(req)}?#{:cowboy_req.qs(req)}"
    line = "#{:cowboy_req.method(req)} #{:cowboy_req.host(req)} #{target}\n"
    File.write!(Path.join(state, "requests"), line, [:append])
    {:ok, answer(:cowboy_req.path(req), req, target, state), state}
  end

  defp answer("/v1.47/images/load", req, _, state) do
    {body, req} = body(req, "")
    digest = Base.encode16(:crypto.hash(:sha256, body), case: :lower)
    File.write!(Path.join(state, "loaded"), "#{byte_size(body)} #{digest}\n", [:append])
    :cowboy_req.reply(200, req)
  end

  defp answer(path, req, target, _), do: answer(path, req, target)

  # An event stream that goes quiet after its first event.
  defp answer("/events", req, _) do
    req = first_event(req)
    Process.sleep(30_000)
    req
  end

  # The same, but the provider fails instead.
  defp answer("/broken", req, _) do
    first_event(req)
    exit(:broken)
  end

  defp answer(_, req, target) do
    {body, req} = body(req, "")

    received = %{
      method: :cowboy_req.method(req),
      target: target,
      headers: :cowboy_req.headers(req),
      body: body
    }

    headers = %{"content-type" => "application/json", "x-provider" => "answered"}
    :cowboy_req.reply(200, headers, Jason.encode!(received), req)
  end

  defp body(req, read) do
    case :cowboy_req.read_body(req) do
      {:ok, rest, req} -> {read <> rest, req}
      {:more, part, req} -> body(req, read <> part)
    end
  end

  defp first_event(req) do
    req = :cowboy_req.stream_reply(200, %{}, req)
    :ok = :cowboy_req.stream_body("first\n", :nofin, req)
    req
  end
end
