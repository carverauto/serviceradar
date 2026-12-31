defmodule ServiceRadarWebNGWeb.Auth.PasskeyVerificationTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Auth.Passkeys.WebAuthn
  alias ServiceRadarWebNGWeb.PasskeyAuthenticator, as: Authenticator

  @moduletag :db_free

  @host "monitor.example.org"
  @origin "https://monitor.example.org:8443"

  setup do
    {:ok, rp} = WebAuthn.relying_party(scheme: "https", host: @host, port: 8443)
    user = %{id: Ecto.UUID.generate(), email: "key@example.com", display_name: "Test account"}
    key = Authenticator.new()
    {:ok, options, expected} = WebAuthn.registration_options(rp, user, [])
    %{rp: rp, user: user, key: key, options: options, challenge: %{expected: expected}}
  end

  test "only a configured HTTPS DNS origin is eligible, including the exact non-default port", %{rp: rp} do
    assert rp.origins == [@origin]
    assert {:ok, %{origins: ["https://monitor.example.org"]}} = WebAuthn.relying_party(scheme: "https", host: @host)

    for host <- ["", "localhost", "192.0.2.25", "2001:db8::a", "example.org/path", "host@monitor.example.org"] do
      assert {:error, :invalid_origin} = WebAuthn.relying_party(scheme: "https", host: host)
    end

    assert {:error, :invalid_origin} = WebAuthn.relying_party(scheme: "http", host: @host)
    assert {:error, :invalid_origin} = WebAuthn.relying_party(scheme: "https", host: @host, port: 0)
  end

  test "registration binds the account and RP and requires discoverability, presence and verification", ctx do
    %{options: options, rp: rp, challenge: challenge, key: key} = ctx

    assert options["authenticatorSelection"] == %{
             "residentKey" => "required",
             "requireResidentKey" => true,
             "userVerification" => "required"
           }

    assert {:ok, stored} = WebAuthn.registration(rp, challenge, Authenticator.registration(key, options))
    assert stored.credential_id == key.id
    assert {:ok, again, _} = WebAuthn.registration_options(rp, ctx.user, [key.id])
    assert again["user"]["id"] == options["user"]["id"]
    assert again["excludeCredentials"] == [%{"type" => "public-key", "id" => Base.url_encode64(key.id, padding: false)}]

    for changes <- [[flags: 0x41], [flags: 0x44], [origin: "https://monitor.example.org"]] do
      response = Authenticator.registration(key, options, changes)
      assert {:error, :denied} = WebAuthn.registration(rp, challenge, response)
    end

    assert {:error, :denied} = WebAuthn.registration(rp, challenge, Authenticator.registration(key, again))
  end

  test "the signed assertion must match the challenge, key, handle, RP, origin, presence and verification", ctx do
    {stored, opts, challenge} = enrolled(ctx, [])
    handle = ctx.options["user"]["id"]
    credential = Authenticator.assertion(ctx.key, opts, handle, counter: 3)

    assert opts["userVerification"] == "required"
    assert opts["allowCredentials"] == []
    assert {:ok, %{sign_count: 3}} = verify(ctx.rp, challenge, stored, credential)

    for changes <- [[flags: 1], [flags: 4], [origin: "https://monitor.example.org"], [rp_id: "other.example.org"]] do
      invalid = Authenticator.assertion(ctx.key, opts, handle, changes)
      assert {:error, :denied} = verify(ctx.rp, challenge, stored, invalid)
    end

    for field <- ["userHandle", "signature", "clientDataJSON", "authenticatorData"] do
      invalid = put_in(credential, ["response", field], "YWJj")
      assert {:error, :denied} = verify(ctx.rp, challenge, stored, invalid)
    end

    {:ok, _options, next} = WebAuthn.authentication_options(ctx.rp)
    assert {:error, :denied} = verify(ctx.rp, %{expected: next}, stored, credential)
    assert {:error, :denied} = verify(ctx.rp, challenge, %{stored | sign_count: 3}, credential)
    assert {:error, :denied} = verify(ctx.rp, challenge, stored, Map.put(credential, "rawId", "AA"))
  end

  test "synced credentials may keep a zero counter and change backup state but not backup eligibility", ctx do
    {stored, opts, challenge} = enrolled(ctx, flags: 0x4D)
    handle = ctx.options["user"]["id"]
    synced = Authenticator.assertion(ctx.key, opts, handle, flags: 0x1D)
    assert {:ok, %{backup_state: true, sign_count: 0}} = verify(ctx.rp, challenge, stored, synced)
    bound = Authenticator.assertion(ctx.key, opts, handle, flags: 0x05)
    assert {:error, :denied} = verify(ctx.rp, challenge, stored, bound)
  end

  defp enrolled(ctx, opts) do
    response = Authenticator.registration(ctx.key, ctx.options, opts)
    {:ok, stored} = WebAuthn.registration(ctx.rp, ctx.challenge, response)
    {:ok, options, expected} = WebAuthn.authentication_options(ctx.rp)
    {stored, options, %{expected: expected}}
  end

  defp verify(rp, challenge, stored, input) do
    with {:ok, assertion} <- WebAuthn.assertion(input), do: WebAuthn.verify(rp, challenge, stored, assertion)
  end
end
