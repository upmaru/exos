defmodule ExOS.Admission do
  @moduledoc """
  Admits a request that the router forwards through `forward_auth`.

  The checks run in the order the `gateway-assertions` capability fixes: keys,
  forwarded headers, envelope, key and signature, audience, clock, freshness, request
  binding, target, route and scope, a streamed body, the reader key if a provider request
  changes something, and finally the replay claim together with the `routed_request`
  journal entry. After the signature verifies, the gateway is authenticated and refusals
  are journaled as `refusal` entries (best effort, without bodies), at most once per
  gateway, assertion ID and code, so replaying one captured assertion cannot grow the
  journal without bound. Earlier refusals are not journaled, so an unauthenticated peer
  cannot fill the journal.

  Metadata is readable, so for a request that no ExOS context serves it leaves out what
  can hold a secret:

    * **The query.** Incus and Docker put operation secrets, image secrets and build
      arguments there. If the request changes something, the `routed_request` entry has the
      request target as sealed content. A provider request changes something unless its
      method is `GET`, `HEAD` or `OPTIONS`. Core does not know the providers' routes.
    * **The digest of a body of at most 64 KiB**, which would confirm a guess at it. The
      entry has the length.

  `assertion_sha256` still binds the complete request, and does not confirm a guess
  because it covers the signature.

  Without a reader key a provider request that changes something is refused, because its
  query and bodies could not be recorded. Its assertion stays unused.

  A streamed body is refused with `body_integrity` unless `:streamed_bodies` is set. The
  host sets it if one of its providers takes uploads, and the others refuse them
  themselves. A context never takes one. If a provider may get one, the answer has the
  public key that verified the assertion, because only the provider sees the end record.
  A key that is withdrawn here is therefore withdrawn for every provider.
  """

  alias ExOS.Admission.{Error, Routes}
  alias ExOS.{Assertion, Journal}
  alias ExOS.Assertion.Headers
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal.{Content, Namespace, Routed, Writer}

  # The largest body of a refused or a provider request that is kept. No operation contract
  # bounds either.
  @max_body Routed.max_body()

  defmodule Request do
    @moduledoc "What `forward_auth` delivers: the assertion, the forwarded request line and the original headers."
    defstruct [:assertion, :method, :host, :uri, headers: []]

    @type t :: %__MODULE__{
            assertion: String.t() | nil,
            method: String.t() | nil,
            host: String.t() | nil,
            uri: String.t() | nil,
            headers: [{String.t(), String.t()}]
          }
  end

  defmodule Admitted do
    @moduledoc """
    A successful admission and the sequence of its journal entry. `gateway_key` is the raw
    public key of the assertion, for a streamed body only. `body` is the exact signed body,
    on the second hop.
    """
    @derive {Inspect, except: [:body]}
    defstruct [:assertion, :route, :journal_sequence, :join_key, :gateway_key, :body]

    @type t :: %__MODULE__{
            assertion: ExOS.Assertion.t(),
            route: ExOS.Admission.Routes.route(),
            journal_sequence: pos_integer(),
            join_key: binary() | nil,
            gateway_key: binary() | nil,
            body: binary() | nil
          }
  end

  @doc """
  Admits a request. Options: `:now` (Unix ms), `:seed` (instead of `ExOS.Gateway.Keys`),
  `:streamed_bodies` (instead of the configured value) and the journal writer options
  `:writer`, `:start_within` and `:timeout`.
  """
  @spec admit(Request.t(), keyword()) :: {:ok, Admitted.t()} | {:error, Error.t()}
  def admit(%Request{} = request, opts \\ []) do
    verify(request, :http, opts)
  end

  @doc "Matches a forwarded context request to its one-use admission record."
  def deliver(%Request{} = request, sequence) do
    verify(request, {:delivery, sequence}, [])
  end

  @doc """
  Journals a context's refusal of a request it had already admitted, with the
  signed body sealed in a `request` entry before it. A body over 64 KiB, or any
  body on a host without a reader key, is left out and the refusal still recorded.

  Each delivery is accepted once, so one assertion adds at most one refusal here.
  Like the refusals of admission itself, the caller refuses even if this fails.

  `evidence` says which policy refused and why, as in the entry of any other decision.
  `namespace` is what the context found out about it (`ExOS.Capability.Namespace`).
  """
  @spec refused(Admitted.t(), atom(), map(), ExOS.Capability.Namespace.t() | :not_checked) :: :ok
  def refused(%Admitted{} = admitted, code, evidence \\ %{}, namespace \\ :not_checked) do
    %{assertion: a, journal_sequence: sequence, body: body} = admitted
    namespace = if namespace == :not_checked, do: namespace(a, admitted.route), else: namespace

    attrs =
      a
      |> Map.take([:gateway, :principal, :target])
      |> Map.put(:metadata, %{"admission_sequence" => sequence})
      |> Namespace.put(namespace)

    metadata = Map.merge(evidence, request_metadata(a, admitted.route))
    metadata = metadata |> Map.merge(attrs.metadata) |> Map.put("code", Atom.to_string(code))
    refusal = Map.merge(attrs, %{kind: "refusal", metadata: metadata})

    record = fn content ->
      submitted = Map.merge(attrs, %{kind: "request", content: content})
      Writer.run(fn -> append_refusal(content && submitted, refusal) end)
    end

    if is_binary(body) and byte_size(body) in 1..@max_body do
      with {:error, :reader_key_unavailable} <- Content.with_sealed(body, record),
           do: record.(nil)
    else
      record.(nil)
    end

    :ok
  end

  defp append_refusal(submitted, refusal) do
    now = System.os_time(:millisecond)

    with {:ok, _} <-
           if(submitted, do: Journal.append_in_transaction(submitted, now), else: {:ok, nil}),
         do: Journal.append_in_transaction(refusal, now)
  end

  @doc "Records a receiver refusal without keeping the submitted body."
  def body_failure(%Admitted{assertion: assertion, route: route}) do
    now = System.os_time(:millisecond)
    journal_refusal(Error.new(:body_integrity), assertion, route, now, [])
  end

  @doc "Admits a signed join or renewal on an already admitted socket."
  def join(%Assertion{} = upgrade, topic, cursor, signed) do
    path = "/" <> topic <> if(is_nil(cursor), do: "", else: "?after=#{cursor}")
    request = %Request{assertion: signed, method: "JOIN", host: upgrade.host, uri: path}

    with {:ok, seed} <- seed([]),
         {:ok, admitted} <- verify(request, {:join, upgrade, topic}, seed: seed) do
      a = admitted.assertion
      {:ok, key} = Seed.key(seed, a.gateway, a.key_id)
      {:ok, %{admitted | join_key: key.public_key}}
    end
  end

  @doc "Checks the admitted join against the current seed, including same-ID key replacement."
  def current_join?(%Admitted{assertion: a, join_key: public_key}, topic) do
    with {:ok, seed} <- Keys.current(),
         {:ok, %{public_key: ^public_key} = key} <- Seed.key(seed, a.gateway, a.key_id),
         :ok <- audience(a, seed),
         :ok <- target(a, seed),
         {:ok, _} <- Routes.join(topic, a, seed.domain) do
      Seed.Key.valid_at?(key, a.issued_at)
    else
      _ -> false
    end
  end

  defp verify(request, mode, opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)
    config = Application.get_env(:exos, __MODULE__, [])
    skew = Keyword.get(config, :skew_ms, 30_000)
    max_lifetime = Keyword.get(config, :max_lifetime_ms, 300_000)
    streamed? = Keyword.get(Keyword.merge(config, opts), :streamed_bodies, false)

    with {:ok, seed} <- seed(opts),
         :ok <- forwarded(request),
         {:ok, unverified} <- wrap(Assertion.decode(request.assertion)),
         {:ok, assertion} <- wrap(Assertion.verify(unverified, seed)) do
      context = %{
        seed: seed,
        now: now,
        skew: skew,
        max_lifetime: max_lifetime,
        streamed?: streamed?,
        opts: opts
      }

      case authenticated(assertion, request, mode, context) do
        {:ok, admitted} ->
          {:ok, admitted}

        {:error, error} ->
          {:error, journal_refusal(error, assertion, claimed_route(assertion, seed), now, opts)}
      end
    end
  end

  defp authenticated(%Assertion{principal: "system:exos"}, _, _, _), do: mismatch("principal")

  defp authenticated(assertion, request, mode, context) do
    with :ok <- audience(assertion, context.seed),
         :ok <- clock(context),
         :ok <- freshness(assertion, context),
         :ok <- binding(assertion, request),
         :ok <- target(assertion, context.seed),
         {:ok, route} <- route(assertion, context.seed, mode, context.streamed?) do
      finish(assertion, route, mode, context)
    end
  end

  defp seed(opts) do
    case Keyword.fetch(opts, :seed) do
      {:ok, %Seed{} = seed} ->
        {:ok, seed}

      _ ->
        case Keys.current() do
          {:ok, seed} -> {:ok, seed}
          {:error, _} -> {:error, Error.new(:keys_unavailable)}
        end
    end
  end

  defp forwarded(%Request{method: method, host: host, uri: uri}) do
    if Enum.all?([method, host, uri], &(is_binary(&1) and &1 != "")),
      do: :ok,
      else: {:error, Error.new(:forwarded_request_invalid)}
  end

  defp audience(%Assertion{audience: audience}, %Seed{host_id: audience}), do: :ok
  defp audience(_, _), do: {:error, Error.new(:wrong_audience)}

  defp clock(%{now: now, skew: skew}) do
    case Journal.latest_recorded_at() do
      {:ok, nil} -> :ok
      {:ok, latest} when now >= latest - skew -> :ok
      {:ok, _} -> {:error, Error.new(:clock_unreliable)}
      {:error, :journal_unavailable} -> {:error, Error.new(:journal_unavailable)}
    end
  end

  defp freshness(%Assertion{issued_at: issued_at, deadline: deadline}, context) do
    %{now: now, skew: skew, max_lifetime: max_lifetime} = context

    cond do
      deadline <= issued_at or deadline - issued_at > max_lifetime ->
        {:error, Error.new(:assertion_lifetime_invalid)}

      issued_at > now + skew ->
        {:error, Error.new(:assertion_not_yet_valid)}

      now > deadline + skew ->
        {:error, Error.new(:assertion_expired)}

      true ->
        :ok
    end
  end

  defp binding(assertion, request) do
    cond do
      assertion.method != request.method -> mismatch("method")
      assertion.host != String.downcase(request.host) -> mismatch("host")
      assertion.path != request.uri -> mismatch("path")
      assertion.headers_sha256 != Headers.sha256(request.headers) -> mismatch("headers")
      true -> :ok
    end
  end

  defp mismatch(field), do: {:error, Error.new(:request_mismatch, field: field)}

  defp target(%Assertion{target: target}, %Seed{targets: targets}) do
    if target in targets, do: :ok, else: {:error, Error.new(:wrong_target)}
  end

  defp route(assertion, seed, {:join, upgrade, topic}, _) do
    cond do
      assertion.gateway != upgrade.gateway ->
        mismatch("gateway")

      assertion.principal != upgrade.principal ->
        mismatch("principal")

      assertion.target != upgrade.target ->
        {:error, Error.new(:wrong_target)}

      assertion.generation != upgrade.generation ->
        mismatch("generation")

      assertion.body != %{length: 0, sha256: Assertion.empty_sha256()} ->
        mismatch("body")

      assertion.deadline <= System.os_time(:millisecond) ->
        {:error, Error.new(:assertion_expired)}

      true ->
        Routes.join(topic, assertion, seed.domain) |> wrap()
    end
  end

  # JOIN is reserved for channel frames. It is never a forwarded HTTP method.
  defp route(%Assertion{method: "JOIN"}, _, _, _), do: mismatch("method")

  defp route(assertion, seed, _, streamed?) do
    with {:ok, route} <- wrap(Routes.classify(assertion.host, assertion.path, seed.domain)),
         :ok <- scope(route, assertion.scopes),
         :ok <- receivable(assertion.body, route, streamed?),
         do: {:ok, route}
  end

  # The route that a refused request named, or nil.
  defp claimed_route(assertion, seed) do
    case Routes.classify(assertion.host, assertion.path, seed.domain) do
      {:ok, route} -> route
      _ -> nil
    end
  end

  defp scope({:context, _}, _), do: :ok

  defp scope({:provider, _, scope}, scopes) do
    if scope in scopes, do: :ok, else: {:error, Error.new(:scope_missing, scope: scope)}
  end

  defp receivable(:streamed, {:provider, _, _}, true), do: :ok
  defp receivable(:streamed, _, _), do: {:error, Error.new(:body_integrity)}
  defp receivable(_, _, _), do: :ok

  defp finish(assertion, {:context, _} = route, {:delivery, sequence}, _) do
    case Journal.take_delivery(assertion, sequence) do
      :ok -> {:ok, %Admitted{assertion: assertion, route: route, journal_sequence: sequence}}
      {:error, reason} -> {:error, Error.new(reason)}
    end
  end

  defp finish(_, _, {:delivery, _}, _), do: {:error, Error.new(:host_not_routed)}

  defp finish(assertion, route, _, %{seed: seed, now: now, skew: skew, opts: opts}) do
    opts = Keyword.put(journal_opts(opts, now), :skew_ms, skew)
    metadata = routed_metadata(assertion, route)

    admitted =
      if changes?(assertion, route) do
        Content.with_sealed(query_target(assertion.path), fn content ->
          Journal.admit(assertion, metadata, [content: content, reader_key: :required] ++ opts)
        end)
      else
        Journal.admit(assertion, metadata, opts)
      end

    case admitted do
      {:ok, journal_entry} ->
        {:ok,
         %Admitted{
           assertion: assertion,
           route: route,
           journal_sequence: journal_entry.sequence,
           gateway_key: gateway_key(assertion, seed)
         }}

      {:error, reason} ->
        {:error, Error.new(reason)}
    end
  end

  # Before the body of a request is read, nobody knows which namespace it is about. The same
  # holds for good for what goes to a provider that serves its own API. Any other request is
  # about none.
  defp namespace(_, {:provider, _, _}), do: :unknown
  defp namespace(%{method: "POST"}, {:context, "executions"}), do: :unknown
  defp namespace(_, _), do: nil

  defp gateway_key(%Assertion{body: :streamed} = assertion, seed) do
    {:ok, key} = Seed.key(seed, assertion.gateway, assertion.key_id)
    key.public_key
  end

  defp gateway_key(_, _), do: nil

  defp changes?(assertion, {:provider, _, _}), do: Routed.changes?(assertion.method)
  defp changes?(_, {:context, _}), do: false

  # The request target if it has a query. Metadata has the path of any other.
  defp query_target(path), do: if(String.contains?(path, "?"), do: path)

  defp routed_metadata(assertion, route) do
    assertion
    |> request_metadata(route)
    |> Map.merge(%{
      "scopes" => assertion.scopes,
      "route" => route_name(route),
      "body" => body_metadata(assertion.body, route)
    })
    |> put_present("tls_client_sha256", assertion.tls_client_sha256)
    |> put_present("api_version", assertion.api_version)
    |> put_present("generation", assertion.generation)
    |> marked(namespace(assertion, route))
  end

  defp marked(metadata, namespace),
    do: Namespace.put(%{metadata: metadata}, namespace).metadata

  # Refusals after authentication are journaled without bodies, once per gateway,
  # assertion ID and code. The refusal is returned even if this append fails: refusing
  # is already the safe outcome.
  defp journal_refusal(%Error{} = error, assertion, route, now, opts) do
    metadata =
      assertion
      |> request_metadata(route)
      |> Map.put("code", Atom.to_string(error.code))
      |> put_present("field", error.field)
      |> put_present("scope", error.scope)
      |> marked(namespace(assertion, route))

    # A clock behind the journal would append out of order, and a journal that cannot
    # append cannot record its own failure.
    unless error.code in [:journal_unavailable, :clock_unreliable] do
      Journal.refuse(
        %{
          target: assertion.target,
          principal: assertion.principal,
          gateway: assertion.gateway,
          metadata: metadata
        },
        journal_opts(opts, now)
      )
    end

    error
  end

  defp journal_opts(opts, now),
    do: opts |> Keyword.take([:writer, :start_within, :timeout]) |> Keyword.put(:now, now)

  defp request_metadata(assertion, route) do
    {path, omitted} = recorded_path(assertion.path, route)

    %{
      "assertion_id" => assertion.id,
      "assertion_sha256" => assertion.sha256,
      "key_id" => assertion.key_id,
      "method" => assertion.method,
      "host" => assertion.host,
      "path" => path
    }
    |> put_present("query_omitted", omitted)
  end

  defp recorded_path(path, {:context, _}), do: {path, nil}

  defp recorded_path(path, _) do
    case String.split(path, "?", parts: 2) do
      [path, _] -> {path, true}
      [path] -> {path, nil}
    end
  end

  defp route_name({:provider, label, _scope}), do: label
  defp route_name({:context, context}), do: "context:" <> context

  defp body_metadata(:streamed, _), do: %{"streamed" => true}

  defp body_metadata(%{length: length}, {:provider, _, _}) when length <= @max_body,
    do: %{"length" => length}

  defp body_metadata(%{length: length, sha256: sha256}, _),
    do: %{"length" => length, "sha256" => sha256}

  defp wrap({:ok, _} = ok), do: ok
  defp wrap({:error, code}), do: {:error, Error.new(code)}

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
