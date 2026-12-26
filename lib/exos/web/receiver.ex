defmodule ExOS.Web.Receiver do
  @moduledoc """
  Checks a context request on the second hop from the router. Derive identity
  from the admitted assertion, never from the forwarded identity headers.
  """
  @behaviour Plug

  import Plug.Conn, except: [read_body: 2]

  alias ExOS.Admission
  alias ExOS.Admission.Error
  alias ExOS.Assertion
  alias ExOS.Web.AdmissionController

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: method} = conn, _opts) when method in ["POST", "PUT"] do
    with {:ok, admitted} <- delivery(conn),
         {:ok, verified, bytes} <- inline(conn, admitted) do
      assign(verified, :admitted, %{admitted | body: bytes})
    else
      {:error, error} -> conn |> AdmissionController.refused(error) |> halt()
    end
  end

  def call(%{method: "GET"} = conn, _opts) do
    with {:ok, admitted} <- delivery(conn),
         :ok <- empty_body(conn, admitted) do
      assign(conn, :admitted, admitted)
    else
      {:error, error} -> conn |> AdmissionController.refused(error) |> halt()
    end
  end

  def call(conn, _opts) do
    conn |> AdmissionController.refused(Error.new(:forwarded_request_invalid)) |> halt()
  end

  # Plug.Parsers must decode the exact verified bytes. A second adapter
  # read would return an empty body.
  def read_body(%{private: %{verified_body: bytes}} = conn, _) do
    {:ok, bytes, %{conn | private: Map.delete(conn.private, :verified_body)}}
  end

  def read_body(_conn, _opts), do: {:error, :unverified_body}

  defp inline(conn, admitted) do
    with %{length: length, sha256: digest} <- admitted.assertion.body,
         [] <- get_req_header(conn, "transfer-encoding"),
         [size] <- get_req_header(conn, "content-length"),
         true <- size == Integer.to_string(length),
         {:ok, bytes, updated} <- Plug.Conn.read_body(conn, length: length + 1),
         true <- byte_size(bytes) == length,
         ^digest <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) do
      {:ok, put_private(updated, :verified_body, bytes), bytes}
    else
      _ -> {:error, Admission.body_failure(admitted)}
    end
  end

  def upgrade(conn) do
    with {:ok, admitted} <- delivery(conn),
         :ok <- empty_body(conn, admitted) do
      {:ok, admitted.assertion}
    end
  end

  defp empty_body(conn, admitted) do
    if admitted.assertion.body == %{length: 0, sha256: Assertion.empty_sha256()} and
         get_req_header(conn, "content-length") in [[], ["0"]] and
         get_req_header(conn, "transfer-encoding") == [] do
      :ok
    else
      {:error, Admission.body_failure(admitted)}
    end
  end

  defp delivery(conn) do
    with [value] when byte_size(value) <= 19 <- get_req_header(conn, "exos-journal-sequence"),
         {sequence, ""} when sequence in 1..9_223_372_036_854_775_807 <- Integer.parse(value),
         true <- value == Integer.to_string(sequence),
         [signed] <- get_req_header(conn, "exos-assertion") do
      request = %Admission.Request{
        method: conn.method,
        host: List.first(get_req_header(conn, "host"), conn.host),
        uri:
          conn.request_path <> if(conn.query_string == "", do: "", else: "?" <> conn.query_string),
        headers: conn.req_headers,
        assertion: signed
      }

      Admission.deliver(request, sequence)
    else
      _ -> {:error, Error.new(:forwarded_request_invalid)}
    end
  end
end
