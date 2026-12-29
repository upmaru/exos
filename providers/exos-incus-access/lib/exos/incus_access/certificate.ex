defmodule ExOS.IncusAccess.Certificate do
  @moduledoc """
  An ECDSA P-384 key and its own client certificate, valid for ten years. Incus takes no
  post-quantum client certificate yet.
  """

  require Record

  @hrl "public_key/include/public_key.hrl"
  for {name, record} <- [
        tbs: :OTPTBSCertificate,
        certificate: :OTPCertificate,
        algorithm: :SignatureAlgorithm,
        validity: :Validity,
        subject_key: :OTPSubjectPublicKeyInfo,
        key_algorithm: :PublicKeyAlgorithm,
        attribute: :AttributeTypeAndValue,
        extension: :Extension,
        constraints: :BasicConstraints,
        private: :ECPrivateKey
      ],
      do: Record.defrecordp(name, record, Record.extract(record, from_lib: @hrl))

  @curve {:namedCurve, {1, 3, 132, 0, 34}}
  @ecdsa_sha384 {1, 2, 840, 10_045, 4, 3, 3}
  @ec_public_key {1, 2, 840, 10_045, 2, 1}
  @common_name {2, 5, 4, 3}
  @basic_constraints {2, 5, 29, 19}
  @key_usage {2, 5, 29, 15}
  @extended_key_usage {2, 5, 29, 37}
  @client_auth {1, 3, 6, 1, 5, 5, 7, 3, 2}

  @test_message "exos-incus-access-pair-test/1"

  @type facts :: %{fingerprint: String.t(), not_before: integer(), not_after: integer()}

  @doc "Makes a pair for the time `now` in milliseconds, both as PEM."
  @spec make(String.t(), integer()) :: {:ok, %{certificate: binary(), key: binary()}} | :error
  def make(name, now) do
    key = :public_key.generate_key(@curve)
    der = :public_key.pkix_sign(unsigned(name, key, now), key)

    {:ok,
     %{
       certificate: :public_key.pem_encode([{:Certificate, der, :not_encrypted}]),
       key: :public_key.pem_encode([:public_key.pem_entry_encode(:ECPrivateKey, key)])
     }}
  rescue
    # The exception could hold the arguments of a call, and so the key.
    _ -> :error
  end

  @doc "What a pair says about itself, if key and certificate belong together. Times are in milliseconds."
  @spec check(binary(), binary()) :: {:ok, facts()} | :error
  def check(certificate_pem, key_pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(certificate_pem)
    [{:ECPrivateKey, _, :not_encrypted} = entry] = :public_key.pem_decode(key_pem)
    private(parameters: @curve) = key = :public_key.pem_entry_decode(entry)

    certificate(tbsCertificate: tbs) = :public_key.pkix_decode_cert(der, :otp)
    tbs(subjectPublicKeyInfo: subject_key(subjectPublicKey: public), validity: validity) = tbs
    validity(notBefore: not_before, notAfter: not_after) = validity

    signature = :public_key.sign(@test_message, :sha384, key)
    true = :public_key.verify(@test_message, :sha384, signature, {public, @curve})

    {:ok,
     %{
       fingerprint: :sha256 |> :crypto.hash(der) |> Base.encode16(case: :lower),
       not_before: milliseconds(not_before),
       not_after: milliseconds(not_after)
     }}
  rescue
    _ -> :error
  end

  defp unsigned(name, key, now) do
    # It is valid from a day before, for a clock that is set back a little.
    made = DateTime.from_unix!(now, :millisecond)
    from = DateTime.shift(made, day: -1)
    until = DateTime.shift(made, year: 10)
    subject = {:rdnSequence, [[attribute(type: @common_name, value: {:utf8String, name})]]}

    tbs(
      version: :v3,
      serialNumber: :binary.decode_unsigned(<<1, :crypto.strong_rand_bytes(15)::binary>>),
      signature: algorithm(algorithm: @ecdsa_sha384),
      issuer: subject,
      validity: validity(notBefore: asn1(from), notAfter: asn1(until)),
      subject: subject,
      subjectPublicKeyInfo:
        subject_key(
          algorithm: key_algorithm(algorithm: @ec_public_key, parameters: @curve),
          subjectPublicKey: {:ECPoint, private(key, :publicKey)}
        ),
      extensions: [
        extension(
          extnID: @basic_constraints,
          critical: true,
          extnValue: constraints(cA: false)
        ),
        extension(extnID: @key_usage, critical: true, extnValue: [:digitalSignature]),
        extension(extnID: @extended_key_usage, extnValue: [@client_auth])
      ]
    )
  end

  # X.509 writes the years up to 2049 with two digits.
  defp asn1(%{year: year} = time) when year < 2050,
    do: {:utcTime, time |> Calendar.strftime("%y%m%d%H%M%SZ") |> to_charlist()}

  defp asn1(time), do: {:generalTime, time |> Calendar.strftime("%Y%m%d%H%M%SZ") |> to_charlist()}

  defp milliseconds({:utcTime, [decade | _] = time}),
    do: milliseconds({:generalTime, if(decade < ?5, do: ~c"20", else: ~c"19") ++ time})

  defp milliseconds({:generalTime, time}) do
    <<date::binary-size(8), time::binary-size(6), "Z">> = to_string(time)
    {:ok, time, 0} = DateTime.from_iso8601("#{date}T#{time}Z", :basic)
    DateTime.to_unix(time, :millisecond)
  end
end
