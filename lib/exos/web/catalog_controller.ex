defmodule ExOS.Web.CatalogController do
  @moduledoc "Version negotiation and permission-filtered discovery for admitted gateways."
  use Phoenix.Controller, formats: [:json], log: false

  alias ExOS.{Admission, CanonicalJSON, Catalog, Journal, Nonce}
  alias ExOS.Admission.Error
  alias ExOS.Journal.Content
  alias ExOS.Web.AdmissionController

  def index(conn, _params), do: serve(conn, :list)
  def search(conn, _params), do: serve(conn, :search)

  defp serve(%{assigns: %{admitted: %{assertion: assertion}}} = conn, action) do
    caller = Map.take(assertion, [:gateway, :principal, :target, :scopes])

    cond do
      not is_nil(assertion.generation) or not supported?(action, assertion.api_version) ->
        failure(conn, 400, :unsupported_execution_api)

      assertion.deadline <= System.os_time(:millisecond) ->
        expired(conn)

      action == :list ->
        reply(conn, Catalog.list(caller))

      true ->
        reply(conn, search(conn.assigns.admitted, caller, conn.body_params))
    end
  end

  # An answer is released only once it is recorded.
  defp search(admitted, caller, body) do
    {nonce, body} = Map.pop(body, "nonce")

    with {_, true} <- {:nonce, Nonce.valid?(nonce)},
         {:ok, %{results: results} = response} <- Catalog.search(caller, body),
         {:ok, _} <- record(admitted, body["query"], Enum.map(results, & &1.operation_id)) do
      {:ok, response}
    else
      {:nonce, false} -> {:error, :invalid_search}
      error -> error
    end
  end

  defp record(%{assertion: a, journal_sequence: sequence}, query, operation_ids) do
    attrs =
      a
      |> Map.take([:gateway, :principal, :target])
      |> Map.merge(%{kind: "search", metadata: %{"admission_sequence" => sequence}})

    %{query: query, operation_ids: operation_ids}
    |> CanonicalJSON.encode!()
    |> Content.with_sealed(&Journal.append(Map.put(attrs, :content, &1)))
  end

  defp supported?(:list, nil), do: true
  defp supported?(_, version), do: version == "1"

  defp reply(conn, {:ok, response}) do
    if conn.assigns.admitted.assertion.deadline <= System.os_time(:millisecond) do
      expired(conn)
    else
      conn |> put_resp_header("cache-control", "no-store") |> json(response)
    end
  end

  defp reply(conn, {:error, :invalid_search}), do: failure(conn, 400, :invalid_search)
  defp reply(conn, {:error, :limit_exceeded}), do: failure(conn, 413, :limit_exceeded)
  defp reply(conn, {:error, :catalog_unavailable}), do: failure(conn, 503, :catalog_unavailable)

  defp reply(conn, {:error, code}) do
    if code == :reader_key_unavailable, do: Admission.refused(conn.assigns.admitted, code)
    AdmissionController.refused(conn, Error.new(code))
  end

  defp expired(conn) do
    Admission.refused(conn.assigns.admitted, :assertion_expired)
    AdmissionController.refused(conn, Error.new(:assertion_expired))
  end

  defp failure(conn, status, code) do
    if status != 503, do: Admission.refused(conn.assigns.admitted, code)
    conn |> put_status(status) |> json(%{error: %{code: code, retryable: status == 503}})
  end
end
