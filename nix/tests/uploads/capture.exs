# Records the bytes Macus's exOS client writes for each upload in
# macus-requests.json. Run it in the Macus checkout, never against a real state:
#
#   cd server && MIX_ENV=test mix run --no-start <this file> <output> <Macus commit>
#
# The signing key lives in a temporary directory and is deleted at the end, so
# only its public half exists afterwards. Bodies are not stored. `body/1` and
# the replaying script build the same bytes, and `wire_sha256` proves it.
#
# Macus refuses streamed bodies by default. `streamed_bodies` is for this check.

alias Macus.Configuration
alias Macus.ExOS.{Client, Key}

[output, commit] = System.argv()

defmodule Capture do
  @chunk 65_536
  @record 3_365

  def body(length) do
    0..div(length, 32)
    |> Enum.map(&:crypto.hash(:sha256, Integer.to_string(&1)))
    |> IO.iodata_to_binary()
    |> binary_part(0, length)
  end

  # Hands the body over in the parts a relay would.
  def reader(<<part::binary-size(@chunk), rest::binary>>) when rest != "",
    do: fn -> {:more, part, reader(rest)} end

  def reader(bytes), do: fn -> {:done, bytes} end

  # Reads one request until its framing ends and answers it.
  def record(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    wire = read(socket, "")
    :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")
    :gen_tcp.close(socket)
    wire
  end

  defp read(socket, wire) do
    if complete?(wire) do
      wire
    else
      {:ok, bytes} = :gen_tcp.recv(socket, 0, 10_000)
      read(socket, wire <> bytes)
    end
  end

  defp complete?(wire) do
    case :binary.split(wire, "\r\n\r\n") do
      [head, rest] ->
        case Regex.run(~r/\r\ncontent-length: (\d+)/, head) do
          [_, length] -> byte_size(rest) == String.to_integer(length)
          nil -> end_record(rest) != nil
        end

      [_] ->
        false
    end
  end

  # The end record, which Macus writes as a chunk of its own before the last one.
  def end_record(rest) do
    with size when size >= 0 <- byte_size(rest) - @record - 12,
         <<_::binary-size(size), "D25\r\n", record::binary-size(@record), "\r\n0\r\n\r\n">> <-
           rest,
         "exos-body-end/1\0" <> _ <- record do
      record
    else
      _ -> nil
    end
  end
end

root = Path.join(System.tmp_dir!(), "mxu-#{System.unique_integer([:positive])}")
File.mkdir_p!(Path.join(root, "server"))
for dir <- [root, Path.join(root, "server")], do: File.chmod!(dir, 0o700)

try do
  {:ok, state} = Configuration.new(root)
  uid = File.lstat!(root).uid
  {:ok, key} = Key.create(state, uid)

  {:ok, client} =
    Client.new(state, uid,
      key: key,
      gateway: "macus",
      audience: "exos-test",
      target: "exos-test",
      domain: "macus.internal",
      streamed_bodies: true
    )

  path = Configuration.exos_socket(state)

  {:ok, listener} =
    :gen_tcp.listen(0, [:binary, ip: {:local, String.to_charlist(path)}, active: false])

  File.chmod!(path, 0o600)
  limit = 4_194_304

  uploads = [
    {"empty", 0, :known},
    {"inline-limit", limit, :known},
    {"over-limit", limit + 1, :known},
    # The same upload under another assertion, for its signature.
    {"over-limit-again", limit + 1, :known},
    {"unknown-length", 300_000, :unknown},
    {"unknown-empty", 0, :unknown}
  ]

  requests =
    for {name, length, kind} <- uploads do
      recorder = Task.async(fn -> Capture.record(listener) end)
      reader = Capture.reader(Capture.body(length))
      body = {:stream, if(kind == :known, do: length), reader}

      {:ok, %{status: 200}} =
        Client.request(client, %{principal: "owner", scopes: ["docker.engine"]}, %{
          api: :docker,
          method: "POST",
          path: "/v1.47/images/load?quiet=1",
          headers: [{"content-type", "application/x-tar"}],
          body: body
        })

      wire = Task.await(recorder)
      [head, rest] = :binary.split(wire, "\r\n\r\n")
      streamed? = kind == :unknown or length > limit
      record = if streamed?, do: Capture.end_record(rest)
      true = streamed? == is_binary(record)

      %{
        name: name,
        body_length: length,
        head: head,
        end_record: record && Base.url_encode64(record, padding: false),
        wire_length: byte_size(wire),
        wire_sha256: Base.encode16(:crypto.hash(:sha256, wire), case: :lower)
      }
    end

  fixture = %{
    description:
      "Requests written by Macus's exOS client, without their bodies. See capture.exs. The signing key was deleted after the capture.",
    macus_commit: commit,
    public_key: Base.url_encode64(key.public_key, padding: false),
    chunk: 65_536,
    requests: requests
  }

  File.write!(output, Jason.encode!(fixture, pretty: true) <> "\n")
after
  File.rm_rf!(root)
end
