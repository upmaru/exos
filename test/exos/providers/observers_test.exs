defmodule ExOS.Providers.ObserversTest do
  # The provider's side is played by the test, on a real Unix socket.
  use ExOS.DataCase

  import ExUnit.CaptureLog

  alias ExOS.{Admission, Journal, ProviderFixture}
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Entry, Writer}
  alias ExOS.Providers.{EnabledSet, Observation, Observers}

  @id "exos-containers-gateway"
  @label "docker"

  setup do
    {public, private} = keypair()
    seed = seed(public)
    :ok = Keys.put(seed)
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    {:ok, private: private, seed: seed, root: ProviderFixture.directory()}
  end

  # A provider that only serves a native protocol: a label and no operations.
  defp enable(root, overrides \\ %{}) do
    entry = %{"label" => @label, "manifest" => nil, "cassette" => nil}
    ProviderFixture.enable(root, @id, entry: Map.merge(entry, overrides))
  end

  defp observe(root, opts \\ []) do
    defaults = [
      name: Module.concat(__MODULE__, "O#{System.unique_integer([:positive])}"),
      directory: ProviderFixture.enabled(root),
      interval: 50,
      retry: 20,
      timeout: 1_000,
      silence: 5_000
    ]

    opts = Keyword.merge(defaults, opts)
    start_supervised!({Observers, opts}, id: opts[:name])
    opts[:name]
  end

  defp listen(entry) do
    options = [:binary, active: false, backlog: 16, ip: {:local, entry["socket"]}]
    {:ok, listener} = :gen_tcp.listen(0, options)
    listener
  end

  # Core says what the reader key is before it reads anything.
  defp accept(listener) do
    {socket, head} = shake_hands(listener)
    assert %{"type" => "reader_key", "reader" => _} = message(socket)
    {socket, head}
  end

  # Accepts core's connection and answers its handshake as the provider kit does.
  defp shake_hands(listener, change \\ & &1) do
    {:ok, socket} = :gen_tcp.accept(listener, 2_000)
    head = read_head(socket, "")
    [_, key] = Regex.run(~r/sec-websocket-key: (\S+)\r\n/, head)
    accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")

    answer = [
      "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\n",
      "exos-protocol: exos-provider/1\r\n",
      "sec-websocket-accept: #{Base.encode64(accept)}\r\n\r\n"
    ]

    :ok = :gen_tcp.send(socket, answer |> IO.iodata_to_binary() |> change.())
    {socket, head}
  end

  defp read_head(socket, buffer) do
    if String.ends_with?(buffer, "\r\n\r\n") do
      buffer
    else
      {:ok, bytes} = :gen_tcp.recv(socket, 0, 1_000)
      read_head(socket, buffer <> bytes)
    end
  end

  # Spaces after JSON mean nothing. They let every frame have the same form.
  defp report(socket, record) do
    text = Jason.encode!(record) <> String.duplicate(" ", 126)
    :ok = :gen_tcp.send(socket, <<0x81, 126, byte_size(text)::16, text::binary>>)
  end

  # The ID in core's next acknowledgement, or what else happened.
  defp acknowledged(socket, timeout \\ 2_000) do
    with %{} = message <- message(socket, timeout) do
      %{"type" => "acknowledge", "id" => id} = message
      id
    end
  end

  # The next message of core, or what else happened.
  defp message(socket, timeout \\ 2_000) do
    with {:ok, <<0x81, 1::1, length::7>>} <- :gen_tcp.recv(socket, 2, timeout),
         {:ok, length} <- message_length(socket, length),
         {:ok, <<mask::binary-size(4), masked::binary>>} <- :gen_tcp.recv(socket, 4 + length) do
      pad = binary_part(:binary.copy(mask, div(length, 4) + 1), 0, length)
      Jason.decode!(:crypto.exor(masked, pad))
    end
  end

  defp message_length(socket, 126) do
    with {:ok, <<length::16>>} <- :gen_tcp.recv(socket, 2), do: {:ok, length}
  end

  defp message_length(_, length), do: {:ok, length}

  defp admit(%{private: private, seed: seed}) do
    claims = claims(%{"method" => "POST", "host" => "docker.macus.internal", "path" => "/build"})
    {:ok, admitted} = Admission.admit(signed_request(claims, private), seed: seed)
    admitted.journal_sequence
  end

  defp outcome(id, sequence, status \\ 403) do
    %{
      "type" => "outcome",
      "id" => id,
      "sequence" => sequence,
      "status" => status,
      "resource" => nil,
      "ended_at" => 1_800_000_000_000
    }
  end

  defp start(id, start) do
    %{"type" => "start", "id" => id, "start" => start, "started_at" => 1_800_000_000_000}
  end

  defp entries(kind) do
    Repo.all(from e in Entry, where: e.kind == ^kind, order_by: e.sequence)
    |> Enum.map(&Journal.metadata/1)
  end

  test "a provider without operations is observed and its records journaled", context do
    listener = context.root |> enable() |> listen()
    observe(context.root)
    {socket, head} = accept(listener)
    assert head =~ "GET /provider/observe HTTP/1.1\r\n"
    assert head =~ "exos-protocol: exos-provider/1\r\n"
    assert head =~ ~r/exos-deadline: \d+\r\n/

    [refused, interrupted] = [admit(context), admit(context)]
    report(socket, outcome(7, refused))
    assert acknowledged(socket) == 7

    # It is committed before it is acknowledged.
    assert [%{"admission_sequence" => ^refused, "status" => 403, "provider" => @id} = stored] =
             entries("routed_outcome")

    refute Enum.any?(~w(request response resource), &is_map_key(stored, &1))

    # A receipt is only a hint, and needs no acknowledgement.
    receipt = %{"id" => String.duplicate("a", 100), "stage" => "completed"}
    report(socket, %{"type" => "receipt", "receipt" => receipt})
    report(socket, outcome(8, interrupted, nil))
    assert acknowledged(socket) == 8
    assert [_, %{"admission_sequence" => ^interrupted} = stored] = entries("routed_outcome")
    refute is_map_key(stored, "status")
  end

  test "a lost acknowledgement leaves one entry", context do
    listener = context.root |> enable() |> listen()
    observe(context.root)
    sequence = admit(context)

    {socket, _} = accept(listener)
    report(socket, outcome(1, sequence))
    # The connection closes before the provider reads the acknowledgement.
    wait_until(fn -> entries("routed_outcome") != [] end)
    :gen_tcp.close(socket)

    {socket, _} = accept(listener)
    report(socket, outcome(1, sequence))
    assert acknowledged(socket) == 1
    assert [_] = entries("routed_outcome")
  end

  test "each start of a provider is journaled once", context do
    listener = context.root |> enable() |> listen()
    observe(context.root)
    sequence = admit(context)
    {socket, _} = accept(listener)

    for {id, start} <- [
          {1, "first-start-of-it"},
          {2, "first-start-of-it"},
          {3, "second-start-of-it"}
        ] do
      report(socket, start(id, start))
      assert acknowledged(socket) == id
    end

    assert [first, %{"start" => "second-start-of-it"}] = entries("journal")

    assert first == %{
             "event" => "routed_start",
             "provider" => @id,
             "start" => "first-start-of-it",
             "started_at" => 1_800_000_000_000
           }

    # The admission before it has no invented outcome, and a late one still counts.
    assert entries("routed_outcome") == []
    report(socket, outcome(4, sequence))
    assert acknowledged(socket) == 4
    assert [_] = entries("routed_outcome")
  end

  test "a broken record becomes a gap and holds back nothing", context do
    listener = context.root |> enable() |> listen()
    observe(context.root)
    [broken, valid] = [admit(context), admit(context)]
    {socket, _} = accept(listener)

    log =
      capture_log(fn ->
        report(socket, Map.put(outcome(1, broken), "more", "a-secret"))
        report(socket, Map.put(outcome(2, broken), "more", "a-secret"))
        report(socket, %{"type" => "a-secret", "id" => 3})
        report(socket, %{"type" => "a-secret", "id" => 4})
        # The largest ID that core takes.
        report(socket, outcome(9_007_199_254_740_991, valid))

        assert for(_ <- 1..5, do: acknowledged(socket)) ==
                 [1, 2, 3, 4, 9_007_199_254_740_991]
      end)

    gap = %{
      "event" => "routed_gap",
      "provider" => @id,
      "count" => 1,
      "reason" => "invalid_record"
    }

    named = Map.merge(gap, %{"first_sequence" => broken, "last_sequence" => broken})
    assert entries("journal") == [named, gap]
    assert [%{"admission_sequence" => ^valid}] = entries("routed_outcome")
    assert log =~ "Provider #{@id} reported a record that breaks the protocol."
    refute log =~ "a-secret"
  end

  test "a journal that cannot append gets no acknowledgement, and the record again", context do
    listener = context.root |> enable() |> listen()
    observe(context.root)
    sequence = admit(context)
    {socket, _} = accept(listener)

    log =
      capture_log(fn ->
        # The writer is gone, as while it restarts.
        :ok = Supervisor.terminate_child(ExOS.Supervisor, Writer)
        on_exit(fn -> Supervisor.restart_child(ExOS.Supervisor, Writer) end)
        report(socket, outcome(1, sequence))
        assert acknowledged(socket) == {:error, :closed}
        {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Writer)
        assert entries("routed_outcome") == []

        {socket, _} = accept(listener)
        report(socket, outcome(1, sequence))
        assert acknowledged(socket) == 1
      end)

    assert log =~ "Provider #{@id} cannot be observed: :journal_unavailable"
    assert [_] = entries("routed_outcome")
  end

  test "the reader key goes first, and again after each change", context do
    listener = context.root |> enable() |> listen()
    observe(context.root)
    {socket, _} = shake_hands(listener)
    # A record that is there already waits for it.
    report(socket, start(1, "first-start-of-it"))

    %{host_id: host, reader: reader} = context.seed
    key = Base.url_encode64(reader.public_key, padding: false)
    sent = %{"host_id" => host, "key_id" => reader.key_id, "public_key" => key}
    assert message(socket) == %{"type" => "reader_key", "reader" => sent}
    assert acknowledged(socket) == 1

    # The same key again is no change.
    :ok = Keys.put(context.seed)
    {other, _} = ExOS.SealReader.keypair()

    :ok =
      Keys.put(%{context.seed | reader: %{key_id: String.duplicate("a", 64), public_key: other}})

    assert %{"reader" => %{"key_id" => "aaaa" <> _, "public_key" => key}} = message(socket)
    assert Base.url_decode64!(key, padding: false) == other

    :ok = Keys.put(%{context.seed | reader: nil})
    assert message(socket) == %{"type" => "reader_key", "reader" => nil}

    # Without a seed there is still none.
    :ok = Keys.put({:error, :no_seed})
    report(socket, start(2, "first-start-of-it"))
    assert acknowledged(socket) == 2

    # A new connection hears it too.
    :gen_tcp.close(socket)
    {socket, _} = shake_hands(listener)
    assert message(socket) == %{"type" => "reader_key", "reader" => nil}
    :ok = Keys.put(context.seed)
    assert message(socket) == %{"type" => "reader_key", "reader" => sent}
  end

  test "a key that changes back while a record is journaled is sent", context do
    listener = context.root |> enable() |> listen()
    observe(context.root)
    {socket, _} = accept(listener)
    :ok = Keys.put(%{context.seed | reader: nil})
    assert message(socket) == %{"type" => "reader_key", "reader" => nil}

    # The record waits for the writer, and the change comes meanwhile.
    :ok = :sys.suspend(Writer)
    report(socket, start(1, "first-start-of-it"))
    waiting(Writer)
    :ok = Keys.put(context.seed)
    :ok = :sys.resume(Writer)

    assert acknowledged(socket) == 1
    key_id = context.seed.reader.key_id
    assert %{"reader" => %{"key_id" => ^key_id}} = message(socket)
  end

  defp waiting(name) do
    with {_, 0} <- name |> Process.whereis() |> Process.info(:message_queue_len) do
      Process.sleep(1)
      waiting(name)
    end
  end

  test "a restart of either side opens a new connection", context do
    entry = enable(context.root)
    server = observe(context.root)
    # Core runs first and waits for the provider.
    listener = listen(entry)
    {socket, _} = accept(listener)

    :ok = stop_supervised!(server)
    assert :gen_tcp.recv(socket, 0, 1_000) == {:error, :closed}
    observe(context.root)
    {socket, _} = accept(listener)

    :gen_tcp.close(socket)
    :gen_tcp.close(listener)
    File.rm!(entry["socket"])
    listener = listen(entry)
    {socket, _} = accept(listener)
    report(socket, outcome(1, admit(context)))
    assert acknowledged(socket) == 1
  end

  test "a silent connection is given up, and a ping keeps it", context do
    listener = context.root |> enable() |> listen()
    # Far longer than a busy machine holds up the test before its ping.
    silence = 2_000
    observe(context.root, silence: silence)
    {socket, _} = accept(listener)
    Process.sleep(500)

    # Only the time since the ping counts, so the connection outlives its first silence.
    pinged = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.send(socket, <<0x89, 2, "hi">>)
    assert {:ok, <<0x8A, 1::1, 2::7, _::binary-size(6)>>} = :gen_tcp.recv(socket, 8, 1_000)
    assert :gen_tcp.recv(socket, 0, 10_000) == {:error, :closed}
    assert System.monotonic_time(:millisecond) - pinged >= silence
    assert {_, _} = accept(listener)
  end

  test "what is no message of the protocol ends the connection", context do
    entry = enable(context.root)
    {:ok, parsed} = EnabledSet.entry(ProviderFixture.enabled(context.root), @id)
    listener = listen(entry)
    opts = [timeout: 500, silence: 500]
    text = fn text -> <<0x81, byte_size(text), text::binary>> end

    for {bytes, reason} <- [
          {<<0x82, 0>>, :invalid_message},
          {text.("{"), :invalid_message},
          {text.("[]"), :invalid_message},
          {text.(~s({"type":"start"})), :invalid_message},
          {text.(~s({"type":"start","id":"1"})), :invalid_message},
          {text.(~s({"type":"start","id":-1})), :invalid_message},
          {text.(~s({"type":"start","id":9007199254740992})), :invalid_message},
          {text.(~s({"type":"start","id":1#{String.duplicate("0", 90)}})), :invalid_message},
          {<<0x81, 127, 262_145::64>>, :invalid_message},
          {<<0x88, 0>>, :closed},
          {"", :silent}
        ] do
      task = Task.async(fn -> Observation.run(parsed, opts) end)
      {socket, _} = accept(listener)
      :ok = :gen_tcp.send(socket, bytes)
      assert {bytes, Task.await(task)} == {bytes, reason}
    end

    for {change, reason} <- [
          {&String.replace(&1, "101 Switching", "400 Bad"), :invalid_answer},
          {&String.replace(&1, "provider/1", "provider/2"), :invalid_answer},
          {&String.replace(&1, "accept: ", "accept: x"), :invalid_answer},
          {fn _ -> "HTTP/1.1 101 " end, :no_answer}
        ] do
      task = Task.async(fn -> Observation.run(parsed, opts) end)
      shake_hands(listener, change)
      assert Task.await(task) == reason
    end

    :gen_tcp.close(listener)
    assert Observation.run(parsed, opts) == :not_sent
    assert entries("journal") == []
  end

  test "only enabled providers with a label have a connection", context do
    entry = enable(context.root)
    listener = listen(entry)
    observe(context.root)
    {socket, _} = accept(listener)

    # Another label means another host, so the old connection must not go on.
    ProviderFixture.write(context.root, @id, %{entry | "label" => "engine"})
    assert :gen_tcp.recv(socket, 0, 2_000) == {:error, :closed}
    {socket, _} = accept(listener)
    report(socket, outcome(1, admit(context)))
    assert acknowledged(socket) == 1
    assert [%{"reason" => "other_provider"}] = entries("journal")

    log =
      capture_log(fn ->
        ProviderFixture.write(context.root, @id, %{entry | "label" => nil})
        assert :gen_tcp.recv(socket, 0, 2_000) == {:error, :closed}
        assert :gen_tcp.accept(listener, 300) == {:error, :timeout}
      end)

    # Nothing is tried for it, not even in vain.
    refute log =~ "cannot be observed"

    ProviderFixture.write(context.root, @id, entry)
    {socket, _} = accept(listener)
    ProviderFixture.disable(context.root, @id)
    assert :gen_tcp.recv(socket, 0, 2_000) == {:error, :closed}
    assert :gen_tcp.accept(listener, 300) == {:error, :timeout}
  end

  test "a provider that is down is logged once", context do
    enable(context.root)

    log =
      capture_log(fn ->
        observe(context.root)
        Process.sleep(300)
      end)

    assert [_, _] = String.split(log, "Provider #{@id} cannot be observed: :not_sent")
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("it did not happen in time")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end
end
