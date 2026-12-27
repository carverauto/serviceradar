defmodule ServiceRadar.Plugins.StorageTokenTest do
  # Mutates the global :plugin_storage application env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.Plugins.StorageToken

  setup do
    original = Application.get_env(:serviceradar_core, :plugin_storage)

    on_exit(fn ->
      if original do
        Application.put_env(:serviceradar_core, :plugin_storage, original)
      else
        Application.delete_env(:serviceradar_core, :plugin_storage)
      end
    end)

    :ok
  end

  # Without a public URL the agent config carries no download URL and the agent
  # can never fetch the Wasm. That has to reach an operator at warning level,
  # not only as a debug line nobody collects.
  test "warns with the artifact when no public URL is configured" do
    Application.put_env(:serviceradar_core, :plugin_storage,
      signing_secret: "test-signing-secret"
    )

    log =
      capture_log([level: :warning], fn ->
        assert StorageToken.download_request("pkg-0001", "plugins/pkg-0001.wasm") == nil
      end)

    assert log =~ "Plugin storage public URL not configured"
    assert log =~ "/artifacts/plugins/pkg-0001/blob/download"
  end

  test "accepts a download token signed with the configured secret" do
    put_signing_secret("test-signing-secret")

    request = StorageToken.download_request("pkg-0001", "plugins/pkg-0001.wasm")

    assert StorageToken.verify_token(:download, request.token) ==
             {:ok, %{id: "pkg-0001", key: "plugins/pkg-0001.wasm"}}
  end

  test "issues and accepts no token while the signing secret is missing or blank" do
    token = download_token_signed_with("")

    for secret <- [nil, "", "   "] do
      put_signing_secret(secret)

      assert StorageToken.verify_token(:download, token) == {:error, :invalid_token}

      capture_log(fn ->
        assert StorageToken.download_request("pkg-0001", "plugins/pkg-0001.wasm") == nil
      end)
    end

    # The same payload is accepted once it carries the configured secret, so the
    # refusals above come from the secret and not from the token's shape.
    put_signing_secret("test-signing-secret")

    signed_token = download_token_signed_with("test-signing-secret")
    assert {:ok, %{id: "pkg-0001"}} = StorageToken.verify_token(:download, signed_token)
  end

  test "the start-up check warns only when the signing secret is missing" do
    put_signing_secret(nil)

    assert capture_log([level: :warning], &StorageToken.warn_if_signing_secret_missing/0) =~
             "PLUGIN_STORAGE_SIGNING_SECRET"

    put_signing_secret("test-signing-secret")

    refute capture_log([level: :warning], &StorageToken.warn_if_signing_secret_missing/0) =~
             "PLUGIN_STORAGE_SIGNING_SECRET"
  end

  defp put_signing_secret(secret) do
    Application.put_env(:serviceradar_core, :plugin_storage,
      public_url: "https://gateway.example.com:50053",
      signing_secret: secret
    )
  end

  defp download_token_signed_with(secret) do
    payload =
      Jason.encode!(%{
        "id" => "pkg-0001",
        "key" => "plugins/pkg-0001.wasm",
        "exp" => DateTime.to_unix(DateTime.utc_now()) + 300,
        "act" => "download"
      })

    signature = :crypto.mac(:hmac, :sha256, secret, payload)

    Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(signature, padding: false)
  end
end
