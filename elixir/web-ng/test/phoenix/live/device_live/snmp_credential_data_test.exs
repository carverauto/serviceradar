defmodule ServiceRadarWebNGWeb.DeviceLive.SNMPCredentialDataTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.DeviceLive.SNMPCredentialData

  @moduletag :db_free

  test "only the fields of the device form are saved" do
    v3 = %{
      "version" => "v3",
      "username" => "example-reader",
      "security_level" => "auth_priv",
      "auth_protocol" => "sha",
      "auth_password" => "example-auth",
      "priv_protocol" => "aes",
      "priv_password" => "example-priv"
    }

    for form <- [%{"version" => "v2c", "community" => "example-community"}, v3], editing <- [true, false] do
      submitted = Map.merge(form, %{"credential_secret_id" => "example", "device_id" => "example"})
      assert SNMPCredentialData.normalize_params(submitted, editing) == form
    end
  end
end
