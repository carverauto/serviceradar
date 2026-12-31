defmodule ServiceRadarWebNGWeb.PasskeyAuthenticator do
  @moduledoc """
  Creates synthetic WebAuthn JSON with a fresh in-memory ES256 key.
  Exercises the server's real verifier without a physical authenticator.
  """

  @origin "https://monitor.example.org:8443"

  def new do
    {<<4, x::binary-size(32), y::binary-size(32)>>, private} = :crypto.generate_key(:ecdh, :secp256r1)
    %{id: :crypto.strong_rand_bytes(32), x: x, y: y, private: private}
  end

  def registration(key, options, opts \\ []) do
    client = client_data(options, "webauthn.create", opts)

    # A CBOR EC2 public key (P-256, ES256), then the attested credential
    # data and the "none" attestation object specified by WebAuthn.
    cose = <<0xA5, 1, 2, 3, 0x26, 0x20, 1, 0x21, 0x58, 32, key.x::binary, 0x22, 0x58, 32, key.y::binary>>
    auth = auth_data(options["rp"]["id"], Keyword.get(opts, :flags, 0x45), 0)
    data = <<auth::binary, 0::128, 32::16, key.id::binary, cose::binary>>

    object =
      <<0xA3, 0x63, "fmt", 0x64, "none", 0x67, "attStmt", 0xA0, 0x68, "authData", 0x58, byte_size(data), data::binary>>

    credential(key, %{"clientDataJSON" => encode(client), "attestationObject" => encode(object)})
  end

  def assertion(key, options, handle, opts \\ []) do
    client = client_data(options, "webauthn.get", opts)
    rp = Keyword.get(opts, :rp_id, options["rpId"])
    auth = auth_data(rp, Keyword.get(opts, :flags, 0x05), Keyword.get(opts, :counter, 0))
    message = auth <> :crypto.hash(:sha256, client)
    signature = :crypto.sign(:ecdsa, :sha256, message, [key.private, :secp256r1])

    credential(key, %{
      "clientDataJSON" => encode(client),
      "userHandle" => handle,
      "authenticatorData" => encode(auth),
      "signature" => encode(signature)
    })
  end

  defp client_data(options, type, opts) do
    Jason.encode!(%{
      "type" => type,
      "challenge" => options["challenge"],
      "origin" => Keyword.get(opts, :origin, @origin),
      "crossOrigin" => false
    })
  end

  defp auth_data(rp, flags, counter), do: <<:crypto.hash(:sha256, rp)::binary, flags, counter::32>>

  defp credential(key, response) do
    id = encode(key.id)
    %{"id" => id, "rawId" => id, "type" => "public-key", "clientExtensionResults" => %{}, "response" => response}
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
end
