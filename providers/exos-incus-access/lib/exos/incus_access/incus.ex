defmodule ExOS.IncusAccess.Incus do
  @moduledoc """
  Every request that this program can make to Incus. It has the rights of an administrator
  there, so there is no other way to it than these functions, and none of them changes a
  setting, a project or an instance.

  A request that fails or has an unexpected answer is `incus_unavailable`, with the status or
  the kind of the failure for the log. The text of Incus is left out, because it can quote a
  request.
  A change is never sent twice. Whoever gets an error has to look at Incus again.

  `done` is called with the name of each request after it, so that a test can stop there.
  """

  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Connection, Context, Error}

  @enforce_keys [:client, :done, :address, :fingerprint]
  defstruct @enforce_keys

  @typedoc """
  `address` is where Incus is set to listen, or an empty string. `fingerprint` is that of
  the certificate which it serves there.
  """
  @type t :: %__MODULE__{
          client: Incus.t(),
          done: (String.t() -> term()),
          address: String.t(),
          fingerprint: String.t()
        }
  @typedoc "A certificate as Incus returns it, with all of its fields."
  @type entry :: %{String.t() => term()}
  @type unavailable :: {:error, {:incus_unavailable, String.t()}}

  @certificates "/1.0/certificates"

  @doc "Asks Incus on its Unix socket who it is."
  @spec connect(Path.t(), (String.t() -> term())) :: {:ok, t()} | unavailable()
  def connect(socket, done) do
    connection = Connection.unix!(socket, owner: __MODULE__)

    context =
      Context.new!(owner: __MODULE__, identity: "exos-incus-access", ready?: fn -> true end)

    with {:ok, client} <- connection |> Incus.connect(context) |> known("connect"),
         {:ok, address, fingerprint} <- server(client.server.raw) do
      done.("ask Incus who it is")

      {:ok, %__MODULE__{client: client, done: done, address: address, fingerprint: fingerprint}}
    end
  end

  # Whoever is not trusted gets only a part of this.
  defp server(
         %{"auth" => "trusted", "environment" => %{"certificate_fingerprint" => print}} = raw
       )
       when is_binary(print),
       do: {:ok, get_in(raw, ["config", "core.https_address"]) || "", print}

  defp server(_), do: unexpected("connect")

  @doc "All entries, those of others too."
  @spec certificates(t()) :: {:ok, [entry()]} | unavailable()
  def certificates(incus) do
    with {:ok, %{metadata: entries}} <- request(incus, "GET", @certificates <> "?recursion=1") do
      if is_list(entries) and Enum.all?(entries, &entry?/1),
        do: {:ok, entries},
        else: unexpected("GET")
    end
  end

  @doc "One entry, with the ETag for `update/4`."
  @spec certificate(t(), String.t()) ::
          {:ok, entry(), String.t()} | {:error, :changed} | unavailable()
  def certificate(incus, fingerprint) do
    case request(incus, "GET", path(fingerprint)) do
      {:ok, %{metadata: %{"fingerprint" => ^fingerprint} = entry, etag: etag}} ->
        if entry?(entry), do: {:ok, entry, etag}, else: unexpected("GET")

      {:ok, _} ->
        unexpected("GET")

      {:refused, 404} ->
        {:error, :changed}

      error ->
        unavailable(error)
    end
  end

  @doc "Adds a restricted client certificate without a project."
  @spec add(t(), String.t(), String.t()) :: :ok | unavailable()
  def add(incus, name, certificate) do
    body = %{
      "name" => name,
      "type" => "client",
      "restricted" => true,
      "projects" => [],
      "description" => "ExOS",
      "certificate" => certificate
    }

    with {:ok, _} <- incus |> request("POST", @certificates, body: body) |> unavailable(), do: :ok
  end

  @doc "Changes fields of the entry that `certificate/2` returned, unless it changed since."
  @spec update(t(), entry(), map(), String.t()) :: :ok | {:error, :changed} | unavailable()
  def update(incus, entry, changes, etag) do
    body = entry |> Map.take(~w(name type restricted projects description certificate))

    case request(incus, "PUT", path(entry["fingerprint"]),
           body: Map.merge(body, changes),
           etag: etag
         ) do
      {:ok, _} -> :ok
      {:refused, status} when status in [404, 412] -> {:error, :changed}
      error -> unavailable(error)
    end
  end

  @doc "Removes the entry with exactly this fingerprint. It may be gone already."
  @spec delete(t(), String.t()) :: :ok | unavailable()
  def delete(incus, fingerprint) do
    case request(incus, "DELETE", path(fingerprint)) do
      {:ok, _} -> :ok
      {:refused, 404} -> :ok
      error -> unavailable(error)
    end
  end

  @doc "Whether a project exists and is restricted."
  @spec project(t(), String.t()) :: :restricted | :unrestricted | :missing | unavailable()
  def project(incus, name) do
    case request(incus, "GET", "/1.0/projects/" <> URI.encode(name, &URI.char_unreserved?/1)) do
      {:ok, %{metadata: %{"name" => ^name} = project}} -> restricted(project["config"])
      {:ok, _} -> unexpected("GET")
      {:refused, 404} -> :missing
      error -> unavailable(error)
    end
  end

  # The values that Incus itself takes for true.
  defp restricted(%{"restricted" => value}) when is_binary(value),
    do: if(String.downcase(value) in ~w(true 1 yes on), do: :restricted, else: :unrestricted)

  defp restricted(_), do: :unrestricted

  # Incus takes the beginning of a fingerprint too, and so another entry than the one meant.
  defp path(<<fingerprint::binary-size(64)>>), do: "#{@certificates}/#{fingerprint}"

  defp entry?(%{"fingerprint" => <<_::binary-size(64)>>, "name" => name} = entry),
    do: is_binary(name) and (is_nil(entry["projects"]) or is_list(entry["projects"]))

  defp entry?(_), do: false

  defp request(incus, method, path, options \\ []) do
    result = incus.client |> Incus.raw_query(method, path, options) |> known(method)
    incus.done.("#{method} #{path}")
    result
  end

  defp known({:error, %Error{kind: :native, http_status: status}}, _)
       when status in [404, 412],
       do: {:refused, status}

  defp known({:error, %Error{} = error}, method) do
    {:error, {:incus_unavailable, "#{method}: #{error.http_status || error.kind}"}}
  end

  defp known(result, _), do: result

  defp unavailable({:refused, status}), do: {:error, {:incus_unavailable, "#{status}"}}
  defp unavailable(result), do: result

  defp unexpected(method), do: {:error, {:incus_unavailable, "#{method}: unexpected answer"}}
end
