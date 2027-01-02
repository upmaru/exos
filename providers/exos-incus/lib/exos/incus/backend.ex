defmodule ExOS.Incus.Backend do
  @moduledoc """
  The provider's connection to Incus, and the check that its authority there is limited.

  Incus limits a client certificate only if its trust entry is restricted, and a project
  only if that is restricted too. The provider refuses to work without both, so a
  mistake in the setup cannot give agents more than the operator intended.
  """
  alias ExOS.Kit.Context
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Connection, Error, RequestContext}

  # What is kept of the time until the deadline, to record what Incus said.
  @reserve 500

  @type refusal :: %{kind: String.t(), message: String.t()}

  @doc """
  The connection settings. Opens nothing.

  Options are `:url`, an HTTPS origin, `:fingerprint`, the SHA-256 of the server's
  certificate, and the files `:certfile` and `:keyfile` of the client certificate. There
  is no option for the Unix socket, because Incus gives everyone on it full access.
  """
  @spec new!(keyword()) :: Connection.t()
  def new!(opts) do
    Connection.https!(Keyword.fetch!(opts, :url),
      owner: __MODULE__,
      tls: Keyword.take(opts, [:fingerprint, :certfile, :keyfile])
    )
  end

  @doc "A client whose every request ends shortly before the deadline."
  @spec connect(Context.t()) :: {:ok, Incus.t()} | {:error, refusal()}
  def connect(%Context{options: connection, deadline: deadline}) do
    left = deadline - System.system_time(:millisecond) - @reserve

    if left > 0 do
      context =
        Incus.Context.new!(owner: __MODULE__, identity: :provider, ready?: fn -> true end)

      # The context's deadline holds for all requests together.
      Incus.connect(%{connection | timeout: left}, context,
        request_context: RequestContext.new!(timeout: left)
      )
      |> readable()
    else
      refuse("deadline_exceeded", "too little time was left to ask Incus")
    end
  end

  @doc "Whether the certificate is restricted, and covers `project`, which is restricted too."
  @spec authorize(Incus.t(), term()) :: :ok | {:error, refusal()}
  def authorize(client, project) do
    with {:ok, certificate} <- certificate(client),
         :ok <- covered(certificate, project),
         {:ok, data} <- read(client, "GetProject", %{"name" => project}),
         do: restricted_project(data)
  end

  @doc "Whether the certificate is restricted, whatever projects it covers."
  @spec restricted(Incus.t()) :: :ok | {:error, refusal()}
  def restricted(client), do: with({:ok, _} <- certificate(client), do: :ok)

  @doc """
  Reads from Incus. A refusal never repeats what Incus said, because that can hold a part
  of an instance.
  """
  @spec get(Incus.t(), String.t(), map()) :: {:ok, term()} | {:error, refusal()}
  def get(client, method, arguments) do
    case Incus.call(client, method, arguments) do
      {:ok, response} ->
        {:ok, response.metadata}

      {:error, %Error{kind: :native, http_status: 404}} ->
        refuse("not_found", "Incus has no such instance in the project")

      {:error, %Error{kind: :native, http_status: status}} ->
        refuse("native", "Incus answered with status #{status}")

      {:error, %Error{kind: :response_limit}} ->
        refuse("native_too_large", "the answer of Incus is larger than the provider accepts")

      error ->
        readable(error)
    end
  end

  defp certificate(client) do
    with {:ok, fingerprint} <- certificate_user(client.server.raw),
         {:ok, certificate} <- read(client, "GetCertificate", %{"fingerprint" => fingerprint}),
         :ok <- restricted_certificate(certificate),
         do: {:ok, certificate}
  end

  defp certificate_user(%{"auth_user_method" => "tls", "auth_user_name" => fingerprint})
       when is_binary(fingerprint),
       do: {:ok, fingerprint}

  defp certificate_user(_),
    do: refuse("authority_unverified", "Incus does not know the provider by its certificate")

  defp restricted_certificate(%{"type" => "client", "restricted" => true}), do: :ok

  defp restricted_certificate(_),
    do: refuse("unrestricted_credential", "the provider's Incus certificate is not restricted")

  defp covered(%{"projects" => projects}, project) when is_list(projects) do
    if project in projects,
      do: :ok,
      else: refuse("project_not_allowed", "the provider's certificate does not cover the project")
  end

  defp covered(_, _),
    do: refuse("project_not_allowed", "the provider's certificate covers no project")

  # The values that Incus itself takes for true.
  defp restricted_project(%{"config" => %{"restricted" => value}})
       when is_binary(value) do
    if String.downcase(value) in ["true", "1", "yes", "on"],
      do: :ok,
      else: restricted_project(nil)
  end

  defp restricted_project(_),
    do: refuse("unrestricted_project", "the project is not an Incus restricted project")

  defp read(client, method, arguments) do
    with {:ok, response} <- readable(Incus.call(client, method, arguments)),
         do: {:ok, response.metadata.data}
  end

  defp readable({:ok, value}), do: {:ok, value}

  defp readable({:error, %Error{kind: :native, http_status: status}}),
    do: refuse("authority_unverified", "Incus answered with status #{status}")

  defp readable({:error, %Error{kind: kind}}),
    do: refuse("incus_unavailable", "Incus could not be asked (#{kind})")

  defp refuse(kind, message), do: {:error, %{kind: kind, message: message}}
end
