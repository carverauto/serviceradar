defmodule ServiceRadarWebNG.OAuth.AuthorizationRequestTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.OAuth.AuthorizationRequest

  @moduletag :db_free

  @redirect_uri "com.serviceradar.mobile:/oauth/callback"
  @installation "5d2c1f5e-6f0a-4c55-9d0e-0a1b2c3d4e5f"
  # 43 unpadded base64url characters, the length of a SHA-256 digest (RFC 7636).
  @challenge "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_abcde"

  test "a mobile request carries its installation and device name" do
    assert {:ok, client, request} = AuthorizationRequest.validate(params())
    assert client.id == "serviceradar-mobile"
    assert request["installation_id"] == @installation
    assert request["device_name"] == "Test phone"
    assert request["scope"] == "mobile"
  end

  test "a bad redirect is never redirected to" do
    for uri <- ["https://evil.example/cb", "javascript:alert(1)", nil] do
      assert {:error, :invalid_request, _} = AuthorizationRequest.validate(params(%{"redirect_uri" => uri}))
    end
  end

  test "problems after the redirect check go back to the client" do
    for {change, error} <- [
          {%{"code_challenge_method" => "plain"}, "invalid_request"},
          {%{"code_challenge" => ""}, "invalid_request"},
          {%{"code_challenge" => @challenge <> "="}, "invalid_request"},
          {%{"code_challenge" => String.slice(@challenge, 0, 42)}, "invalid_request"},
          {%{"code_challenge" => @challenge <> "a"}, "invalid_request"},
          {%{"code_challenge" => @challenge <> "\n"}, "invalid_request"},
          {%{"code_challenge" => String.slice(@challenge, 0, 42) <> "+"}, "invalid_request"},
          {%{"code_challenge" => String.slice(@challenge, 0, 42) <> "/"}, "invalid_request"},
          {%{"scope" => "read"}, "invalid_scope"},
          {%{"installation_id" => nil}, "invalid_request"},
          {%{"installation_id" => "not-a-uuid"}, "invalid_request"},
          {%{"device_name" => nil}, "invalid_request"},
          {%{"device_name" => "   "}, "invalid_request"},
          {%{"device_name" => "bad\u0000name"}, "invalid_request"},
          {%{"device_name" => String.duplicate("x", 121)}, "invalid_request"},
          {%{"device_name" => "x" <> String.duplicate("\u0301", 120)}, "invalid_request"}
        ] do
      assert {:error, :redirect, @redirect_uri, ^error, _} = AuthorizationRequest.validate(params(change)),
             "expected #{inspect(change)} to be refused with #{error}"
    end
  end

  defp params(changes \\ %{}) do
    Map.merge(
      %{
        "response_type" => "code",
        "client_id" => "serviceradar-mobile",
        "redirect_uri" => @redirect_uri,
        "code_challenge" => @challenge,
        "code_challenge_method" => "S256",
        "installation_id" => @installation,
        "device_name" => "Test phone",
        "state" => "state-1"
      },
      changes
    )
  end
end
