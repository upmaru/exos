defmodule ExOS.Providers.ClientTest do
  use ExUnit.Case, async: true

  alias ExOS.ProviderFixture
  alias ExOS.Providers.{Binding, Client, Contract, Schema}

  @ok "HTTP/1.1 200 OK\r\nexos-protocol: exos-provider/1\r\n"

  setup do
    {:ok, socket: Path.join(ProviderFixture.directory(), "http.sock")}
  end

  # Accepts one connection, reads the request and answers with raw bytes. Every further
  # connection is reported, so a test sees a request that was sent again.
  defp script(socket, answer, after_answer \\ :close) do
    test = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {:local, socket}, exit_on_close: false])

    start_supervised!(
      {Task,
       fn ->
         {:ok, client} = :gen_tcp.accept(listener)
         send(test, {:request, read_request(client, "")})
         :gen_tcp.send(client, answer)
         if after_answer == :close, do: :gen_tcp.close(client)
         {:ok, _} = :gen_tcp.accept(listener)
         send(test, :sent_again)
       end}
    )
  end

  defp read_request(client, bytes) do
    with [head, body] <- String.split(bytes, "\r\n\r\n", parts: 2),
         [_, length] = Regex.run(~r/content-length: (\d+)/, head),
         true <- byte_size(body) >= String.to_integer(length) do
      {head, body}
    else
      _ ->
        {:ok, more} = :gen_tcp.recv(client, 0, 1_000)
        read_request(client, bytes <> more)
    end
  end

  defp answer(body, headers \\ ""),
    do: @ok <> headers <> "content-length: #{byte_size(body)}\r\n\r\n" <> body

  test "a request carries the envelope of the protocol", %{socket: socket} do
    script(socket, answer(~s({"provider":"exos-test"})))
    before = System.system_time(:millisecond)
    assert {:ok, %{"provider" => "exos-test"}} = Client.manifest(socket, 1_000)

    assert_received {:request, {head, ""}}
    assert ["GET /provider/manifest HTTP/1.1" | headers] = String.split(head, "\r\n")
    headers = Map.new(headers, &(&1 |> String.split(": ", parts: 2) |> List.to_tuple()))
    assert headers["exos-protocol"] == "exos-provider/1"
    assert headers["exos-request-id"] =~ ~r/\A[A-Za-z0-9._:-]{1,128}\z/
    assert String.to_integer(headers["exos-deadline"]) in (before + 1_000)..(before + 2_000)
  end

  test "without a listener nothing was sent", %{socket: socket} do
    assert {:error, :not_sent} = Client.manifest(socket, 200)
  end

  test "a lost answer is reported and the request is not sent again", %{socket: socket} do
    for {answer, after_answer} <- [
          {"", :close},
          {"", :wait},
          {@ok, :close},
          {@ok <> "content-length: 10\r\n\r\n{", :close},
          {@ok <> "content-length: 10\r\n\r\n{", :wait}
        ] do
      script(socket, answer, after_answer)
      assert {:error, :no_answer} = Client.manifest(socket, 200)
      assert_received {:request, _}
      refute_receive :sent_again, 50
      stop_supervised!(Task)
      File.rm!(socket)
    end
  end

  test "the time limit counts for the whole answer, not for each part", %{socket: socket} do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {:local, socket}])

    start_supervised!(
      {Task,
       fn ->
         {:ok, client} = :gen_tcp.accept(listener)
         :gen_tcp.send(client, @ok)

         for n <- 1..50 do
           Process.sleep(50)
           :gen_tcp.send(client, "x-#{n}: 1\r\n")
         end
       end}
    )

    {micros, result} = :timer.tc(fn -> Client.manifest(socket, 300) end)
    assert result == {:error, :no_answer}
    assert micros < 1_500_000
  end

  test "what is not an answer of the protocol is refused", %{socket: socket} do
    body = ~s({"a":1})

    for bytes <- [
          "nonsense\r\n\r\n",
          "HTTP/1.1 200 OK\r\ncontent-length: 7\r\n\r\n" <> body,
          "HTTP/1.1 200 OK\r\nexos-protocol: exos-provider/2\r\ncontent-length: 7\r\n\r\n" <> body,
          @ok <> "\r\n" <> body,
          answer(body, "content-length: 7\r\n"),
          answer(body, "transfer-encoding: chunked\r\n"),
          answer(body, "x: 1\r\nx: 2\r\n"),
          answer(body, Enum.map_join(1..100, &"x-#{&1}: 1\r\n")),
          answer(body, "x: " <> String.duplicate("a", 10_000) <> "\r\n"),
          @ok <> "content-length: -1\r\n\r\n",
          @ok <> "content-length: 0\r\n\r\n",
          # Larger than a manifest may be. None of it is read.
          @ok <> "content-length: 1048577\r\n\r\n",
          answer("[1]"),
          answer("{"),
          String.replace(answer(body), "200 OK", "500 Error"),
          String.replace(answer(~s({"error":{"kind":1}})), "200 OK", "500 Error")
        ] do
      script(socket, bytes)
      assert {bytes, {:error, :invalid_answer}} == {bytes, Client.manifest(socket, 1_000)}
      stop_supervised!(Task)
      File.rm!(socket)
    end
  end

  describe "a read" do
    setup %{socket: socket} do
      {:ok, input} = Schema.compile(%{"type" => "object"})
      {:ok, result} = Schema.compile(%{"type" => ["object", "string"]})

      contract = %Contract{
        operation_id: "thing_get",
        contract_version: "2",
        summary: "",
        description: "",
        permissions: ["thing.use"],
        effects: :read_only,
        destructive: false,
        max_result_bytes: 262_144,
        input_schema: %{},
        result_schema: %{},
        namespace_field: nil,
        input: input,
        result: result
      }

      binding = %Binding{
        provider: "exos-test",
        version: "1.2.3",
        target: "host-1",
        generation: "7",
        socket: socket,
        cassette: %{name: "exos_test", digest: ""},
        guard: "g",
        contracts: %{"thing_get" => contract}
      }

      {:ok, binding: binding, contract: contract}
    end

    test "names the binding and the contract, and returns the result", c do
      script(c.socket, answer(~s({"result":{"name":"one"}})))
      assert {:ok, %{"name" => "one"}} = Client.read(c.binding, c.contract, %{"n" => 1}, 1_000)
      assert_received {:request, {"POST /provider/reads HTTP/1.1" <> _, body}}

      assert Jason.decode!(body) == %{
               "provider" => "exos-test",
               "target" => "host-1",
               "generation" => "7",
               "operation_id" => "thing_get",
               "contract_version" => "2",
               "input" => %{"n" => 1}
             }
    end

    test "may be as large as its contract says, and not one byte more", c do
      # Two of the bytes are the quotes.
      exact = String.duplicate("a", 262_142)
      script(c.socket, answer(Jason.encode!(%{"result" => exact})))
      assert {:ok, ^exact} = Client.read(c.binding, c.contract, %{}, 2_000)
      stop_supervised!(Task)
      File.rm!(c.socket)

      script(c.socket, answer(Jason.encode!(%{"result" => exact <> "a"})))
      assert {:error, :invalid_answer} = Client.read(c.binding, c.contract, %{}, 2_000)
    end

    test "returns the provider's refusal", c do
      error = %{"kind" => "read_refused", "message" => "no", "refusal" => "not_found"}
      ProviderFixture.serve(c.socket, fn _ -> {422, %{"error" => error}} end)
      assert {:error, {:refused, ^error}} = Client.read(c.binding, c.contract, %{}, 1_000)
    end

    test "is not what submits, and a submission after its deadline is not sent", c do
      contract = Map.put(c.contract, :effects, :planned)
      script(c.socket, answer(~s({"receipt":{"stage":"claimed"}})))
      submit = &Client.submit(c.binding, contract, %{"plan" => %{}}, "sha256:1", &1)
      now = System.system_time(:millisecond)
      assert {:error, :not_sent} = submit.(now)
      refute_received {:request, _}

      assert {:ok, %{"stage" => "claimed"}} = submit.(now + 2_000)
      assert_received {:request, {"POST /provider/submissions HTTP/1.1" <> head, _}}
      assert head =~ "exos-deadline: #{now + 2_000}\r\n"
      assert head =~ "exos-plan-digest: sha256:1\r\n"
    end

    test "is refused for an operation that needs a plan", c do
      contract = Map.put(c.contract, :effects, :planned)
      assert_raise FunctionClauseError, fn -> Client.read(c.binding, contract, %{}, 1_000) end
    end

    test "fails if the result does not fit the contract", c do
      ProviderFixture.serve(c.socket, fn _ -> {200, %{"result" => 1}} end)
      assert {:error, :failed} = Client.read(c.binding, c.contract, %{}, 1_000)
    end

    test "refuses an answer with anything beside the result", c do
      ProviderFixture.serve(c.socket, fn _ -> {200, %{"result" => %{}, "more" => 2}} end)
      assert {:error, :invalid_answer} = Client.read(c.binding, c.contract, %{}, 1_000)
    end
  end
end
