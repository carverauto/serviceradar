defmodule ServiceRadarWebNGWeb.Api.WebhookEndpointControllerTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias ServiceRadar.Webhooks.Edge
  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Webhooks
  alias ServiceRadarWebNGWeb.Api.WebhookEndpointController

  @moduletag :db_free

  @manage "settings.webhooks.manage"
  @keys "settings.credentials.manage"

  defp scope(permissions),
    do: %Scope{user: %{id: "user-1", email: "operator@example.com"}, permissions: MapSet.new(permissions)}

  defp request(scope) do
    :get
    |> conn("/api/admin/webhook-endpoints")
    |> Plug.Conn.assign(:current_scope, scope)
  end

  test "the API refuses unauthenticated and unauthorized callers before any read" do
    assert {:error, :unauthorized} = WebhookEndpointController.index(request(nil), %{})
    assert {:error, :forbidden} = WebhookEndpointController.index(request(scope([])), %{})

    assert {:error, :forbidden} =
             WebhookEndpointController.index(request(scope(["settings.webhooks.deliveries.view"])), %{})
  end

  test "creating an endpoint needs both endpoint and credential management" do
    for permissions <- [["settings.webhooks.view"], [@manage], [@keys]] do
      assert {:error, :forbidden} =
               WebhookEndpointController.create(request(scope(permissions)), %{"name" => "synthetic"})
    end
  end

  test "mutations and history check their own permission" do
    endpoint = %Endpoint{
      id: "00000000-0000-4000-8000-000000000031",
      credential_id: "00000000-0000-4000-8000-000000000032"
    }

    viewer = scope(["settings.webhooks.view"])
    manager = scope([@manage])

    assert {:error, :forbidden} = Webhooks.update_endpoint(viewer, endpoint, %{"enabled" => false})
    assert {:error, :forbidden} = Webhooks.delete_endpoint(viewer, endpoint)
    assert {:error, :forbidden} = Webhooks.rotate(manager, endpoint, "00000000-0000-4000-8000-000000000033")
    assert {:error, :forbidden} = Webhooks.finish_rotation(manager, endpoint)
    assert {:error, :forbidden} = Webhooks.list_receipts(scope([@manage, @keys]), endpoint)
  end

  test "shared validation rejects malformed settings from any client" do
    endpoint = %Endpoint{id: "00000000-0000-4000-8000-000000000031"}
    manager = scope([@manage, @keys])

    assert {:error, {:invalid, _}} = Webhooks.update_endpoint(manager, endpoint, %{"cidrs" => "192.0.2.0/abc"})
    assert {:error, {:invalid, _}} = Webhooks.update_endpoint(manager, endpoint, %{"cidrs" => [42]})
    assert {:error, {:invalid, _}} = Webhooks.create_endpoint(manager, %{"name" => "x", "cidrs" => "not-a-cidr"})
  end

  # The agent receiver decodes prefixes with Go's netip.ParsePrefix, which
  # refuses signs, leading zeros and zones, so a saved spelling it cannot read
  # would stop every route on the assignment.
  test "source CIDRs must be canonical prefixes both receivers read alike" do
    endpoint = %Endpoint{id: "00000000-0000-4000-8000-000000000031", cidrs: ["192.0.2.0/24"]}
    manager = scope([@manage, @keys])

    for cidr <- [
          "192.0.2.0/+24",
          "192.0.2.0/024",
          "192.000.2.0/24",
          "192.0.2.0/0",
          "192.0.2.0/33",
          "fe80::1%eth0/64",
          "::ffff:192.0.2.0/120",
          "192.0.2.0"
        ] do
      assert {:error, {:invalid, _}} = Webhooks.update_endpoint(manager, endpoint, %{"cidrs" => [cidr]}), cidr

      assert {:error, {:invalid, _}} =
               Webhooks.update_endpoint(manager, endpoint, %{"cidrs" => ["198.51.100.0/24", cidr]}),
             cidr
    end

    for cidr <- ["192.0.2.0/24", "198.51.100.7/32", "2001:db8::/32", "2001:db8::1/128"] do
      assert Edge.prefix?(cidr), cidr
    end
  end

  test "enabled and external origin are validated before conversion instead of coerced" do
    endpoint = %Endpoint{id: "00000000-0000-4000-8000-000000000031", enabled: true}
    manager = scope([@manage, @keys])

    for value <- [1, 0, "yes", "TRUE", nil, %{}] do
      assert {:error, {:invalid, _}} = Webhooks.update_endpoint(manager, endpoint, %{"enabled" => value})
    end

    for value <- [%{"host" => "hooks.example.com"}, ["https://hooks.example.com"], 443] do
      assert {:error, {:invalid, _}} =
               Webhooks.create_endpoint(manager, %{"name" => "synthetic", "external_base" => value})
    end
  end

  test "a null source restriction is rejected instead of clearing it" do
    endpoint = %Endpoint{id: "00000000-0000-4000-8000-000000000031", organizations: ["example"]}
    manager = scope([@manage, @keys])

    for key <- ~w(organizations repositories cidrs) do
      assert {:error, {:invalid, _}} = Webhooks.update_endpoint(manager, endpoint, %{key => nil})
    end
  end

  test "rejected mutations by id stop at the shared permission check" do
    viewer = scope(["settings.webhooks.view"])
    id = "00000000-0000-4000-8000-000000000031"

    assert {:error, :forbidden} = Webhooks.update_endpoint(viewer, id, %{"enabled" => false})
    assert {:error, :forbidden} = Webhooks.delete_endpoint(viewer, id)
    assert {:error, :forbidden} = Webhooks.rotate(viewer, id, "00000000-0000-4000-8000-000000000033")
    assert {:error, :forbidden} = Webhooks.finish_rotation(viewer, id)
  end
end
