defmodule ServiceRadarWebNGWeb.PasskeyComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.PasskeyComponents

  @moduletag :db_free

  test "sign-in starts hidden until the browser can verify support at the configured origin" do
    html = render_component(&PasskeyComponents.sign_in/1, origin: "https://monitor.example.org:9443")
    assert html =~ ~s(data-origin="https://monitor.example.org:9443")
    assert html =~ ~s(data-url="/auth/passkeys/options")
    assert html =~ ~s(data-login)
    assert html =~ "hidden"
    assert html =~ ~s(role="status")
    refute html =~ "password"
  end

  test "enrollment asks for the local password outside of LiveView event handling" do
    html = render_component(&PasskeyComponents.profile/1, timezone: "America/Chicago")
    assert html =~ ~s(data-timezone="America/Chicago")
    assert html =~ ~s(data-url="/api/v1/user/passkeys")
    assert html =~ ~s(phx-update="ignore")
    assert html =~ ~s(autocomplete="current-password")
    assert html =~ ~s(type="password")
    assert html =~ ~s(href="/settings/mobile-devices")
    assert html =~ "Rename"
    assert html =~ "Remove"
    refute html =~ "phx-submit"
    refute html =~ "phx-change"
  end

  test "policy and user recovery use separate management endpoints" do
    html = render_component(&PasskeyComponents.policy/1)
    assert html =~ ~s(data-url="/api/v1/auth/passkey-policy")
    assert html =~ "disabled"
    refute html =~ "checked"

    user = Ecto.UUID.generate()
    html = render_component(&PasskeyComponents.admin_clear/1, user_id: user)
    assert html =~ ~s(data-url="/api/v1/users/#{user}/passkeys")
    assert html =~ ~s(id="clear-passkeys-#{user}")
    assert html =~ "Remove all passkeys"
  end
end
