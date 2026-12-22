defmodule ExOS.GatewayFixtures do
  @moduledoc "Generated ML-DSA-65 gateway keys, seeds and signed assertions for tests."

  alias ExOS.Admission.Request
  alias ExOS.Assertion
  alias ExOS.Assertion.Headers
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal.Content
  alias ExOS.{Repo, SealReader}
  alias Teals.MLDSA65

  @host_id "exos-vz-1"
  @domain "macus.internal"

  def host_id, do: @host_id

  @doc "A fresh ML-DSA-65 public key and opaque signing handle."
  def keypair do
    {:ok, signing_key, _der} = MLDSA65.generate_key()
    {:ok, public} = MLDSA65.public_key(signing_key)
    {public, signing_key}
  end

  @doc "A seed document trusting `gateways`, a list of `{gateway_id, [{key_id, public_key, extra}]}`."
  def seed_document(gateways, overrides \\ %{}) do
    %{
      "version" => 1,
      "host_id" => @host_id,
      "domain" => @domain,
      "targets" => [@host_id],
      "gateways" =>
        Enum.map(gateways, fn {id, keys} ->
          %{
            "id" => id,
            "keys" =>
              Enum.map(keys, fn {key_id, public, extra} ->
                Map.merge(
                  %{
                    "key_id" => key_id,
                    "public_key" => Base.url_encode64(public, padding: false)
                  },
                  extra
                )
              end)
          }
        end)
    }
    |> Map.merge(overrides)
  end

  @doc "A seed trusting one gateway `macus` with key `k1`, with the shared test reader key."
  def seed(public) do
    {reader, _} = reader()

    {:ok, seed} =
      Seed.parse(
        seed_document([{"macus", [{"k1", public, %{}}]}], %{
          "reader" => SealReader.document(reader)
        })
      )

    seed
  end

  @doc "The same seed without a reader key."
  def seed_without_reader(public), do: %{seed(public) | reader: nil}

  @doc "The test run's reader key pair, `{public, private}`."
  def reader do
    with nil <- :persistent_term.get({__MODULE__, :reader}, nil) do
      pair = SealReader.keypair()
      :persistent_term.put({__MODULE__, :reader}, pair)
      pair
    end
  end

  @doc "Provisions a seed with a reader key for tests that have no gateway of their own."
  def provision_reader do
    {public, _} = keypair()
    :ok = Keys.put(seed(public))
    ExUnit.Callbacks.on_exit(fn -> Keys.put({:error, :no_seed}) end)
  end

  @doc "Opens an entry's sealed content with the test reader key."
  def open_content(entry) do
    content = Repo.get_by!(Content, journal_sequence: entry.sequence)
    {_, private} = reader()
    SealReader.open(private, Content.context(@host_id, content.id), content.sealed)
  end

  @doc "A fresh request body nonce."
  def nonce, do: assertion_id()

  @doc "A unique assertion ID."
  def assertion_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  def now, do: System.os_time(:millisecond)

  @doc "Claims for an owner's `docker ps`, with overrides."
  def claims(overrides \\ %{}) do
    now = now()

    %{
      "gateway" => "macus",
      "key_id" => "k1",
      "id" => assertion_id(),
      "audience" => @host_id,
      "issued_at" => now,
      "deadline" => now + 60_000,
      "principal" => "owner",
      "scopes" => ["docker.engine", "incus.native"],
      "target" => @host_id,
      "method" => "GET",
      "host" => "docker.macus.internal",
      "path" => "/containers/json",
      "headers_sha256" => Headers.sha256([]),
      "body" => %{"length" => 0, "sha256" => Assertion.empty_sha256()}
    }
    |> Map.merge(overrides)
  end

  @doc "The forwarded request a router would send for these claims."
  def request(claims, header, headers \\ []) do
    %Request{
      assertion: header,
      method: claims["method"],
      host: claims["host"],
      uri: claims["path"],
      headers: headers
    }
  end

  @doc "Signs claims and builds their forwarded request."
  def signed_request(claims, private, headers \\ []) do
    request(claims, Assertion.sign(claims, private), headers)
  end
end
