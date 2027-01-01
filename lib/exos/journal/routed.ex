defmodule ExOS.Journal.Routed do
  @moduledoc """
  Journals what a provider reports about the requests that ExOS admitted and the router
  sent to it, as in `/provider/observe` (`ExOS.ProviderKit.Outcomes`).

  A record names the sequence of an admission. Core accepts one outcome for each
  `routed_request`, or one opening, one closing and one part with each number of an upgraded
  connection, and only from the provider that serves its host. A repeated record stores
  nothing, however its provider numbers it.

    * `routed_outcome` holds the status, the end time, the created resource and a
      description of both bodies. A sealed response body is its content.
    * `request` holds a sealed request body and is written in the same transaction.
    * `routed_stream` holds the opening with the kind of the connection, the closing with the
      bytes of each direction, or a part of a terminal, whose sealed bytes are its content.
    * A `journal` entry with the event `routed_gap` stands for a record that matches no
      admission of this provider, for outcomes that the provider could not keep, or for a
      record that breaks the protocol.
    * A `journal` entry with the event `routed_start` stands for a start of the provider.
      An admission or an opening before it that has no end ended in an unknown way, because
      the provider reports everything from before a start first.

  A body of at most 64 KiB is sealed by the provider, and a larger one is a length and a
  digest. A short one never has a digest, which would confirm a guess at it. The answer to
  a request that changes nothing is only a length. If a body is missing, `omitted` says why.

  A record can only match an admission that the journal still has. `ExOS.Journal.Cut` does
  not wait for an outcome or a closing, because one that a provider lost would then keep
  every later entry forever. What arrives after the cut is a gap.
  """

  import Ecto.Query

  alias ExOS.Crypto.Seal
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.{Journal, Repo, UUIDv7}
  alias ExOS.Journal.{Content, Entry, Writer}

  @max_body 65_536
  @safe_methods ~w(GET HEAD OPTIONS)
  @max_integer 9_007_199_254_740_991
  # A provider keeps at most 1 MiB of each direction, and each part counts 2 KiB of it.
  @max_part 1_024

  @typedoc "A provider and the host label that it serves, such as `docker`."
  @type provider :: %{id: String.t(), label: String.t()}

  @doc "The largest body that is kept, in plain bytes."
  @spec max_body() :: pos_integer()
  def max_body, do: @max_body

  @doc "Whether a provider request changes something. Core does not know the routes."
  @spec changes?(String.t()) :: boolean()
  def changes?(method), do: method not in @safe_methods

  @doc """
  Journals one record. After any `:ok` the provider can forget it: `:recorded`, `:known`
  for a repeated one and `:gap` for one that matches no admission.

  `:invalid_record` means that the provider breaks the protocol. Nothing was stored, and
  sending it again would not help. `refuse/2` journals that instead.
  """
  @spec record(provider(), map()) ::
          {:ok, :recorded | :known | :gap} | {:error, :invalid_record | :journal_unavailable}
  def record(%{id: _, label: _} = provider, record) do
    with {:ok, parsed} <- parse(record),
         {:error, reason} when reason != :invalid_record <-
           Writer.run(fn -> store(parsed, provider, System.os_time(:millisecond)) end),
         do: {:error, :journal_unavailable}
  end

  @doc """
  Journals a gap in place of a record that breaks the protocol, so that the provider can
  forget it. Only its sequence is kept, if it has one.
  """
  @spec refuse(provider(), map()) :: {:ok, :known | :gap} | {:error, :journal_unavailable}
  def refuse(%{id: _, label: _} = provider, record) do
    gap = %{"count" => 1, "reason" => "invalid_record"}
    sequence = record["sequence"]

    gap =
      if sequence?(sequence),
        do: Map.merge(gap, %{"first_sequence" => sequence, "last_sequence" => sequence}),
        else: gap

    with {:error, _} <-
           Writer.run(fn -> gap(provider, gap, System.os_time(:millisecond)) end),
         do: {:error, :journal_unavailable}
  end

  defp store({:gap, gap}, provider, now), do: gap(provider, gap, now)
  defp store({:start, start}, provider, now), do: start(provider, start, now)

  defp store({_, sequence, fields} = record, provider, now) do
    case admission(sequence, provider.label) do
      {:ok, admission} ->
        if known?(sequence, fields["event"], fields["number"]),
          do: {:ok, :known},
          else: append(record, admission, provider, now)

      {:unmatched, reason} ->
        gap = %{"first_sequence" => sequence, "last_sequence" => sequence, "count" => 1}
        gap(provider, Map.put(gap, "reason", reason), now)
    end
  end

  defp admission(sequence, label) do
    with %Entry{kind: "routed_request"} = entry <- Repo.get(Entry, sequence),
         %{"route" => ^label} = metadata <- Journal.metadata(entry) do
      {:ok, {entry, metadata}}
    else
      %{} = metadata when not is_struct(metadata) -> {:unmatched, "other_provider"}
      _ -> {:unmatched, "unknown_admission"}
    end
  end

  # An outcome has no event. It excludes a stream and the other way round. The query
  # matches the partial index journal_routed.
  defp known?(sequence, event, number) do
    stored =
      Repo.all(
        from e in Entry,
          where: fragment("? IN ('routed_outcome', 'routed_stream')", e.kind),
          where: fragment("json_extract(?, '$.admission_sequence')", e.metadata) == ^sequence,
          select: {
            fragment("json_extract(?, '$.event')", e.metadata),
            fragment("json_extract(?, '$.number')", e.metadata)
          }
      )

    if event, do: {nil, nil} in stored or {event, number} in stored, else: stored != []
  end

  defp append({:stream, sequence, fields}, {admission, _}, provider, now) do
    {request, fields} = Map.pop(fields, "request")
    {part, fields} = Map.pop(fields, "part")

    with :ok <- unused(request, part),
         {:ok, request} <- request(request, admission, sequence, now),
         fields = put_body(fields, "request", request),
         attrs = attrs("routed_stream", admission, sequence, provider, fields),
         {:ok, _} <- append_body(attrs, "part", part, now),
         do: {:ok, :recorded}
  end

  defp append({:outcome, sequence, fields}, {admission, %{"method" => method}}, provider, now) do
    {request, fields} = Map.pop(fields, "request")
    {response, fields} = Map.pop(fields, "response")

    with {:ok, response} <- response(response, changes?(method)),
         :ok <- unused(request, response),
         {:ok, request} <- request(request, admission, sequence, now),
         fields = put_body(fields, "request", request),
         attrs = attrs("routed_outcome", admission, sequence, provider, fields),
         {:ok, _} <- append_body(attrs, "response", response, now),
         do: {:ok, :recorded}
  end

  defp attrs(kind, admission, sequence, provider, fields) do
    metadata = Map.merge(fields, %{"admission_sequence" => sequence, "provider" => provider.id})

    admission
    |> Map.take([:gateway, :principal, :target])
    |> Map.merge(%{kind: kind, metadata: metadata})
    |> Journal.Namespace.put(:unknown)
  end

  # Only the admission says whether the size alone is enough.
  defp response(nil, _), do: {:ok, nil}
  defp response({body, _}, false), do: {:ok, {Map.take(body, ["length"]), nil}}
  defp response({_, :only_length}, true), do: {:error, :invalid_record}
  defp response(response, true), do: {:ok, response}

  defp put_body(fields, _, nil), do: fields
  defp put_body(fields, name, body), do: Map.put(fields, name, body)

  # The database refuses a content ID that was used before, but not as a broken record.
  defp unused(one, other) do
    ids = for {_, %Content{id: id}} <- [one, other], do: id

    if ids != Enum.uniq(ids) or Repo.exists?(from c in Content, where: c.id in ^ids),
      do: {:error, :invalid_record},
      else: :ok
  end

  defp request(nil, _, _, _), do: {:ok, nil}
  defp request({body, nil}, _, _, _), do: {:ok, body}

  defp request({body, content}, admission, sequence, now) do
    attrs =
      admission
      |> Map.take([:gateway, :principal, :target])
      |> Map.merge(%{kind: "request", metadata: %{"admission_sequence" => sequence}})
      |> Journal.Namespace.put(:unknown)

    case append_sealed(attrs, content, now) do
      {:ok, _} -> {:ok, body}
      {:omitted, reason} -> {:ok, Map.put(body, "omitted", reason)}
      error -> error
    end
  end

  # The entry has the body as its content.
  defp append_body(attrs, _, nil, now), do: Journal.append_in_transaction(attrs, now)

  defp append_body(attrs, name, {body, nil}, now),
    do: attrs |> put_in([:metadata, name], body) |> Journal.append_in_transaction(now)

  defp append_body(attrs, name, {body, content}, now) do
    case attrs |> put_in([:metadata, name], body) |> append_sealed(content, now) do
      {:omitted, reason} ->
        append_body(attrs, name, {Map.put(body, "omitted", reason), nil}, now)

      result ->
        result
    end
  end

  # The provider has no plain body left to seal again. Without a readable seed the reader
  # key is unknown, not withdrawn, so the provider has to report again.
  defp append_sealed(attrs, content, now) do
    with {:error, :reader_key_changed} <-
           Journal.append_in_transaction(Map.put(attrs, :content, content), now) do
      case Keys.current() do
        {:ok, %Seed{reader: nil}} -> {:omitted, "reader_key_unavailable"}
        {:ok, _} -> {:omitted, "reader_key_changed"}
        _ -> {:error, :journal_unavailable}
      end
    end
  end

  # The names of the sequences differ from `admission_sequence`, which links entries.
  defp gap(provider, gap, now) do
    metadata = Map.merge(gap, %{"event" => "routed_gap", "provider" => provider.id})

    stored =
      Repo.all(
        from e in Entry,
          where: fragment("? = 'journal'", e.kind),
          where: fragment("json_extract(?, '$.event') = 'routed_gap'", e.metadata),
          where: fragment("json_extract(?, '$.provider')", e.metadata) == ^provider.id,
          # IS also finds the gaps without a sequence.
          where:
            fragment(
              "json_extract(?, '$.first_sequence') IS ?",
              e.metadata,
              ^gap["first_sequence"]
            )
      )

    if Enum.any?(stored, &(Journal.metadata(&1) == metadata)) do
      {:ok, :known}
    else
      with {:ok, _} <- Journal.append_in_transaction(Journal.maintenance(metadata), now),
           do: {:ok, :gap}
    end
  end

  defp start(provider, start, now) do
    metadata = Map.merge(start, %{"event" => "routed_start", "provider" => provider.id})

    known? =
      Repo.exists?(
        from e in Entry,
          where: fragment("? = 'journal'", e.kind),
          where: fragment("json_extract(?, '$.event') = 'routed_start'", e.metadata),
          where: fragment("json_extract(?, '$.provider')", e.metadata) == ^provider.id,
          where: fragment("json_extract(?, '$.start')", e.metadata) == ^start["start"]
      )

    if known? do
      {:ok, :known}
    else
      with {:ok, _} <- Journal.append_in_transaction(Journal.maintenance(metadata), now),
           do: {:ok, :recorded}
    end
  end

  # Whoever reads the connection uses the record's own `id` to acknowledge it.
  defp parse(%{"type" => type} = record) do
    case fields(type, Map.drop(record, ["type", "id"])) do
      {:ok, _} = ok -> ok
      _ -> {:error, :invalid_record}
    end
  end

  defp parse(_), do: {:error, :invalid_record}

  defp fields("outcome", %{"sequence" => sequence, "ended_at" => ended_at} = record) do
    with :ok <- only(record, ~w(sequence status resource ended_at request response)),
         true <- sequence?(sequence) and time?(ended_at),
         true <- status?(record["status"]) and resource?(record["resource"]),
         {:ok, request} <- body(record["request"]),
         {:ok, response} <- response_body(record["response"]) do
      fields =
        record
        |> Map.take(~w(status resource ended_at))
        |> Map.merge(%{"request" => request, "response" => response})

      {:ok, {:outcome, sequence, present(fields)}}
    end
  end

  defp fields("stream", %{"event" => "opened", "sequence" => sequence, "at" => at} = record) do
    with :ok <- only(record, ~w(event sequence at kind request)),
         true <- sequence?(sequence) and time?(at),
         true <- record["kind"] in ~w(reports terminal transfer),
         {:ok, request} <- body(record["request"]) do
      fields = record |> Map.take(~w(event at kind)) |> Map.put("request", request)
      {:ok, {:stream, sequence, present(fields)}}
    end
  end

  defp fields("stream", %{"event" => "content", "sequence" => sequence, "at" => at} = record) do
    with :ok <- only(record, ~w(event sequence at number part)),
         true <- sequence?(sequence) and time?(at),
         true <- is_integer(record["number"]) and record["number"] in 1..@max_part,
         {:ok, {%{"length" => length}, _} = part} when length in 1..@max_body <-
           body(record["part"]) do
      {:ok, {:stream, sequence, %{Map.delete(record, "sequence") | "part" => part}}}
    else
      _ -> :error
    end
  end

  defp fields("stream", %{"event" => "closed", "sequence" => sequence, "at" => at} = record) do
    with :ok <- only(record, ~w(event sequence at reason received sent)),
         true <- sequence?(sequence) and time?(at) and reason?(record["reason"]),
         true <- transfer?(record["received"]) and transfer?(record["sent"]),
         do: {:ok, {:stream, sequence, Map.delete(record, "sequence")}}
  end

  defp fields("gap", %{"first_sequence" => first, "last_sequence" => last} = record) do
    with :ok <- only(record, ~w(first_sequence last_sequence count ended_at)),
         true <- sequence?(first) and sequence?(last) and first <= last,
         true <- sequence?(record["count"]) and time?(record["ended_at"]),
         do: {:ok, {:gap, Map.put(record, "reason", "not_kept")}}
  end

  defp fields("start", %{"start" => start, "started_at" => at} = record) do
    with :ok <- only(record, ~w(start started_at)),
         true <- matches?(start, ~r/\A[A-Za-z0-9_-]{16,64}\z/) and time?(at),
         do: {:ok, {:start, record}}
  end

  defp fields(_, _), do: :error

  # What is not known is refused, so that it cannot be lost without notice.
  defp only(map, keys), do: if(Map.keys(map) -- keys == [], do: :ok, else: :error)
  defp present(map), do: Map.reject(map, fn {_, value} -> is_nil(value) end)

  defp sequence?(value), do: is_integer(value) and value in 1..@max_integer
  defp time?(value), do: is_integer(value) and value in 0..@max_integer
  defp status?(value), do: is_nil(value) or (is_integer(value) and value in 100..599)
  defp resource?(value), do: is_nil(value) or matches?(value, ~r/\A[A-Za-z0-9._:-]{1,256}\z/)
  defp reason?(value), do: matches?(value, ~r/\A[a-z_]{1,64}\z/)
  defp digest?(value), do: matches?(value, ~r/\A[0-9a-f]{64}\z/)
  defp matches?(value, pattern), do: is_binary(value) and Regex.match?(pattern, value)

  # The answer to a request that changes nothing needs no more than its length.
  defp response_body(%{"length" => length} = body)
       when map_size(body) == 1 and length in 1..@max_integer//1,
       do: {:ok, {body, :only_length}}

  defp response_body(body), do: body(body)

  # A description of the body and its sealed content, if it was kept.
  defp body(nil), do: {:ok, nil}
  defp body(%{"length" => 0} = body) when map_size(body) == 1, do: {:ok, {body, nil}}

  defp body(%{"length" => length, "sha256" => sha256} = body)
       when map_size(body) == 2 and length in (@max_body + 1)..@max_integer//1,
       do: if(digest?(sha256), do: {:ok, {body, nil}}, else: :error)

  defp body(%{"length" => length, "omitted" => reason} = body)
       when map_size(body) == 2 and length in 1..@max_body and
              reason in ~w(over_limit reader_key_unavailable),
       do: {:ok, {body, nil}}

  defp body(%{"length" => length, "content" => content} = body)
       when map_size(body) == 2 and length in 1..@max_body do
    with %{"id" => id, "key_id" => key_id, "sealed" => sealed} when map_size(content) == 3 <-
           content,
         true <- is_binary(id) and digest?(key_id),
         {:ok, ^id} <- UUIDv7.cast(id),
         {:ok, ^length} <- Seal.plaintext_length(sealed) do
      content = %Content{id: id, sealed: sealed, length: length, key_id: key_id}
      {:ok, {%{"length" => length}, content}}
    else
      _ -> :error
    end
  end

  defp body(_), do: :error

  # The bytes of one direction. A digest of a short transfer would confirm a guess at it.
  defp transfer?(%{"length" => length} = transfer) when map_size(transfer) == 1,
    do: is_integer(length) and length in 0..@max_integer

  # The bytes of a terminal that are in no part, by reason.
  defp transfer?(%{"length" => length, "left_out" => %{} = left_out} = transfer)
       when map_size(transfer) == 2 and map_size(left_out) > 0 do
    counts = Map.values(left_out)

    transfer?(%{"length" => length}) and
      only(left_out, ~w(over_limit reader_key_unavailable not_stored)) == :ok and
      Enum.all?(counts, &(is_integer(&1) and &1 > 0)) and Enum.sum(counts) <= length
  end

  defp transfer?(%{"length" => length, "sha256" => sha256} = transfer)
       when map_size(transfer) == 2 and length in (@max_body + 1)..@max_integer//1,
       do: digest?(sha256)

  defp transfer?(_), do: false
end
