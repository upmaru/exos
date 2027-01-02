defmodule ExOS.Kit.Router do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn
  alias ExOS.Kit
  alias ExOS.Kit.{Envelope, Error, Operations, Receipts}

  @max_body 1_048_576

  @impl true
  def init(config), do: config

  @impl true
  def call(conn, config) do
    conn = put_resp_header(conn, "exos-protocol", Kit.protocol())

    case Envelope.read(&get_req_header(conn, &1)) do
      {:ok, envelope} ->
        conn
        |> put_resp_header("exos-request-id", envelope.request_id)
        |> route(conn.method, conn.path_info, envelope, config)

      error ->
        answer(conn, error)
    end
  end

  defp route(conn, "GET", ["provider", "health"], _, _),
    do: answer(conn, {:ok, %{"status" => "ok"}})

  defp route(conn, "GET", ["provider", "manifest"], _, config) do
    live = Map.put(config.binding, "guard", Receipts.guard(config.receipts))
    answer(conn, {:ok, Map.merge(config.bundle.manifest, live)})
  end

  defp route(conn, "GET", ["provider", "receipts", id], envelope, config),
    do: answer(conn, Operations.receipt(config, envelope, id))

  defp route(conn, "POST", ["provider", "plans"], envelope, config),
    do: with_body(conn, envelope, &Operations.plan(config, envelope, &1))

  defp route(conn, "POST", ["provider", "reads"], envelope, config),
    do: with_body(conn, envelope, &Operations.read(config, envelope, &1))

  defp route(conn, "POST", ["provider", "usage"], envelope, config),
    do: with_body(conn, envelope, &Operations.usage(config, envelope, &1))

  defp route(conn, "POST", ["provider", "submissions"], envelope, config),
    do: with_body(conn, envelope, &Operations.submit(config, envelope, &1))

  defp route(conn, _, _, _, _), do: answer(conn, {:error, :not_found})

  defp with_body(conn, envelope, fun) do
    timeout = max(Envelope.remaining(envelope), 1)

    case read_body(conn, length: @max_body, read_length: @max_body, read_timeout: timeout) do
      {:ok, bytes, conn} ->
        answer(conn, decode(bytes, envelope, fun))

      {:more, bytes, conn} when byte_size(bytes) < @max_body ->
        conn |> put_resp_header("connection", "close") |> answer({:error, :deadline_exceeded})

      {:more, _, conn} ->
        conn |> put_resp_header("connection", "close") |> answer({:error, :body_too_large})

      {:error, _} ->
        answer(conn, {:error, :invalid_request})
    end
  end

  # Reading the body can use up the time that the envelope still had.
  defp decode(bytes, envelope, fun) do
    case {Envelope.remaining(envelope), Jason.decode(bytes)} do
      {0, _} -> {:error, :deadline_exceeded}
      {_, {:ok, body}} -> fun.(body)
      _ -> {:error, :invalid_request}
    end
  end

  defp answer(conn, {:ok, body}), do: json(conn, 200, body)
  defp answer(conn, {:error, kind}), do: answer(conn, {:error, kind, %{}})

  defp answer(conn, {:error, kind, details}) do
    {status, body} = Error.render(kind, details)
    json(conn, status, body)
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
