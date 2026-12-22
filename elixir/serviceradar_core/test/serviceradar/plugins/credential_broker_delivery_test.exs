defmodule ServiceRadar.Plugins.CredentialBrokerDeliveryTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.RequestBodyPolicy
  alias ServiceRadar.Plugins.CredentialBrokerDelivery

  @secret_id "018f3f56-1111-7222-8333-123456789abc"
  @secret_ref "credentialref:network-credential-secret:" <> @secret_id

  defp grant_payload(expires_at, extras \\ %{}) do
    Map.merge(
      %{
        "schema" => "serviceradar.edge_credential_broker_grant.v1",
        "grant_id" => "grant-old",
        "grant_type" => "proxmox_api_token",
        "credential_secret_ref" => @secret_ref,
        "consumer" => %{
          "kind" => "plugin",
          "id" => "proxmox-inventory",
          "purpose" => "inventory_enrichment"
        },
        "target" => %{"agent_id" => "agent-sr-test-pve04"},
        "resolution_location" => "agent",
        "inject" => %{
          "type" => "http_header",
          "name" => "Authorization",
          "scheme" => "PVEAPIToken"
        },
        "allow" => %{"methods" => ["GET"], "paths" => ["/api2/json/nodes"]},
        "ttl_seconds" => 300,
        "expires_at" => DateTime.to_iso8601(expires_at)
      },
      extras
    )
  end

  defp issuer_returning(grant_holder \\ nil) do
    parent = self()

    fn attrs, _actor ->
      issued =
        attrs
        |> CredentialBrokerGrant.issue_attrs()
        |> Map.put(:id, "grant-new")
        |> Map.put(:status, :issued)

      send(parent, {:issued, attrs, issued})
      if grant_holder, do: send(grant_holder, {:issued, issued})
      {:ok, issued}
    end
  end

  defp refuse_loader, do: fn _grant_id, _actor -> {:error, :not_found} end

  test "params without a broker payload pass through untouched" do
    params = %{"api_token_secret_ref" => @secret_ref, "timeout_ms" => 1000}

    assert {^params, nil} = CredentialBrokerDelivery.refresh_embedded_grant(params)
  end

  test "expired embedded grant payload is re-minted before delivery" do
    expired = DateTime.shift(DateTime.utc_now(), hour: -1)

    params = %{
      "credential_broker" => grant_payload(expired, %{"auth_method" => "proxmox_api_token"}),
      "api_token_secret_ref" => @secret_ref
    }

    {refreshed, grant} =
      CredentialBrokerDelivery.refresh_embedded_grant(params,
        grant_issuer: issuer_returning(),
        grant_loader: refuse_loader()
      )

    assert_receive {:issued, attrs, _issued}
    assert attrs.secret_id == @secret_id
    assert attrs.secret_ref == @secret_ref
    assert attrs.consumer_kind == :plugin
    assert attrs.consumer_id == "proxmox-inventory"
    assert attrs.purpose == "inventory_enrichment"
    assert attrs.agent_id == "agent-sr-test-pve04"
    assert attrs.resolution_location == :agent
    assert attrs.allowed_methods == ["GET"]
    assert attrs.allowed_paths == ["/api2/json/nodes"]
    assert attrs.ttl_seconds == 300

    assert grant.id == "grant-new"

    delivered = refreshed["credential_broker"]
    assert delivered["grant_id"] == "grant-new"
    # never embed expired material: the re-minted expiry must be in the future
    assert {:ok, delivered_expiry, _offset} = DateTime.from_iso8601(delivered["expires_at"])
    assert DateTime.after?(delivered_expiry, DateTime.utc_now())
    # caller extras on the stored payload survive the re-mint
    assert delivered["auth_method"] == "proxmox_api_token"
    # untouched sibling fields stay
    assert refreshed["api_token_secret_ref"] == @secret_ref
  end

  test "fresh embedded grant is reused without re-minting" do
    future = DateTime.shift(DateTime.utc_now(), minute: 10)
    payload = grant_payload(future)

    loaded_grant = %{
      id: "grant-old",
      status: :issued,
      secret_id: @secret_id,
      secret_ref: @secret_ref,
      agent_id: "agent-sr-test-pve04",
      resolution_location: :agent,
      expires_at: future
    }

    params = %{"credential_broker" => payload, "api_token_secret_ref" => @secret_ref}

    {refreshed, grant} =
      CredentialBrokerDelivery.refresh_embedded_grant(params,
        grant_issuer: fn _attrs, _actor -> flunk("must not re-mint a fresh grant") end,
        grant_loader: fn "grant-old", _actor -> {:ok, loaded_grant} end
      )

    assert refreshed["credential_broker"] == payload
    assert grant.id == "grant-old"
  end

  test "re-minting preserves scheme and request-body restrictions" do
    expired = DateTime.shift(DateTime.utc_now(), minute: -10)

    request_body = %{
      "mode" => "bound_bytes",
      "sha256" => String.duplicate("a", 64),
      "source" => RequestBodyPolicy.bound_body_source(),
      "content_type" => "application/json",
      "max_bytes" => 1024,
      "max_mutations" => 1
    }

    payload =
      grant_payload(expired, %{
        "allow" => %{
          "schemes" => ["https"],
          "methods" => ["POST"],
          "paths" => ["=/api/v1/actions"],
          "hosts" => ["api.example.test"],
          "ports" => [443],
          "request_body" => request_body
        }
      })

    {_refreshed, _grant} =
      CredentialBrokerDelivery.refresh_embedded_grant(%{"credential_broker" => payload},
        grant_issuer: issuer_returning(),
        grant_loader: refuse_loader()
      )

    assert_receive {:issued, attrs, _issued}
    assert attrs.allowed_schemes == ["https"]
    assert attrs.allowed_methods == ["POST"]
    assert attrs.allowed_hosts == ["api.example.test"]
    assert attrs.allowed_ports == [443]
    assert attrs.request_body_policy == request_body
  end

  test "fresh payload whose persisted grant is missing or inactive is re-minted" do
    future = DateTime.shift(DateTime.utc_now(), minute: 10)
    params = %{"credential_broker" => grant_payload(future)}

    {refreshed, grant} =
      CredentialBrokerDelivery.refresh_embedded_grant(params,
        grant_issuer: issuer_returning(),
        grant_loader: fn "grant-old", _actor ->
          {:ok, %{id: "grant-old", status: :revoked, expires_at: future}}
        end
      )

    assert grant.id == "grant-new"
    assert refreshed["credential_broker"]["grant_id"] == "grant-new"
  end

  test "broker payload nested under a plugin-inputs template is refreshed in place" do
    expired = DateTime.shift(DateTime.utc_now(), second: -10)

    params = %{
      "schema" => "serviceradar.plugin_inputs.v1",
      "agent_id" => "agent-sr-test-pve04",
      "inputs" => [],
      "template" => %{
        "credential_broker" => grant_payload(expired),
        "api_token_secret_ref" => @secret_ref
      }
    }

    {refreshed, grant} =
      CredentialBrokerDelivery.refresh_embedded_grant(params,
        grant_issuer: issuer_returning(),
        grant_loader: refuse_loader()
      )

    assert grant.id == "grant-new"
    assert refreshed["template"]["credential_broker"]["grant_id"] == "grant-new"
    assert refreshed["template"]["api_token_secret_ref"] == @secret_ref
    assert refreshed["inputs"] == []
  end

  test "broker payloads nested under controllers are refreshed independently" do
    expired = DateTime.shift(DateTime.utc_now(), second: -10)

    params = %{
      "controllers" => [
        %{
          "controller_id" => "ctrl-1",
          "credential_broker" => grant_payload(expired),
          "api_token_secret_ref" => @secret_ref
        },
        %{
          "controller_id" => "ctrl-2",
          "api_token_secret_ref" => @secret_ref
        }
      ]
    }

    {refreshed, grants} =
      CredentialBrokerDelivery.refresh_controller_grants(params,
        grant_issuer: issuer_returning(),
        grant_loader: refuse_loader()
      )

    assert [{0, %{id: "grant-new"}}] = grants

    assert refreshed["controllers"] |> hd() |> get_in(["credential_broker", "grant_id"]) ==
             "grant-new"

    assert refreshed["controllers"] |> Enum.at(1) |> Map.get("credential_broker") == nil
  end

  test "grant issuer failure leaves params untouched and yields no grant" do
    expired = DateTime.shift(DateTime.utc_now(), second: -10)
    params = %{"credential_broker" => grant_payload(expired)}

    assert {^params, nil} =
             CredentialBrokerDelivery.refresh_embedded_grant(params,
               grant_issuer: fn _attrs, _actor -> {:error, :broker_down} end,
               grant_loader: refuse_loader()
             )
  end

  test "payload without an expiry is treated as stale and re-minted" do
    payload =
      DateTime.utc_now()
      |> grant_payload()
      |> Map.delete("expires_at")

    {refreshed, grant} =
      CredentialBrokerDelivery.refresh_embedded_grant(%{"credential_broker" => payload},
        grant_issuer: issuer_returning(),
        grant_loader: refuse_loader()
      )

    assert grant.id == "grant-new"
    assert is_binary(refreshed["credential_broker"]["expires_at"])
  end

  test "broker_resolution_opts audits the resolution against the grant scope" do
    grant = %{
      id: "grant-new",
      agent_id: "agent-sr-test-pve04",
      resolution_location: :agent
    }

    opts = CredentialBrokerDelivery.broker_resolution_opts(grant)

    assert opts[:audit?] == true
    assert opts[:agent_id] == "agent-sr-test-pve04"
    assert opts[:resolution_location] == :agent
    assert %{role: :system} = opts[:actor]
  end

  test "refresh_rule_binding_grants refreshes each binding independently and isolates failures" do
    expired = DateTime.shift(DateTime.utc_now(), second: -10)

    params = %{
      "schema" => "serviceradar.plugin_inputs.v1",
      "template" => %{
        "rule_bindings" => %{
          "rule-a" => %{
            "credential_rule_id" => "rule-a",
            "credential_broker" => Map.put(grant_payload(expired), "grant_id", "grant-a-old"),
            "api_token_secret_ref" => @secret_ref
          },
          "rule-b" => %{
            "credential_rule_id" => "rule-b",
            "credential_broker" =>
              expired
              |> grant_payload()
              |> Map.put("grant_id", "grant-b-old")
              |> Map.put("credential_rule_id", "rule-b"),
            "api_token_secret_ref" => @secret_ref
          }
        }
      }
    }

    issuer = fn attrs, _actor ->
      if Map.get(attrs, :credential_rule_id) == "rule-b" do
        {:error, :broker_down}
      else
        {:ok,
         %{
           id: "grant-a-new",
           expires_at: DateTime.shift(DateTime.utc_now(), minute: 5),
           agent_id: attrs.agent_id,
           resolution_location: :control_plane
         }}
      end
    end

    {refreshed, grants} =
      CredentialBrokerDelivery.refresh_rule_binding_grants(params,
        grant_issuer: issuer,
        grant_loader: refuse_loader()
      )

    assert [{"rule-a", %{id: "grant-a-new"}}] = grants

    assert get_in(refreshed, [
             "template",
             "rule_bindings",
             "rule-a",
             "credential_broker",
             "grant_id"
           ]) ==
             "grant-a-new"

    assert get_in(refreshed, [
             "template",
             "rule_bindings",
             "rule-b",
             "credential_broker",
             "grant_id"
           ]) ==
             "grant-b-old"
  end

  test "plugin_assignment_version_projection strips rotating rule_bindings grants and SecretRefs tracks all rule_bindings refs" do
    alias ServiceRadar.AgentConfig.Compiler
    alias ServiceRadar.Edge.AgentConfigGenerator
    alias ServiceRadar.Plugins.SecretRefs

    secret_a = "00000000-0000-0000-0000-0000000000a1"
    secret_b = "00000000-0000-0000-0000-0000000000b2"
    ref_a = SecretRefs.network_credential_ref(secret_a)
    ref_b = SecretRefs.network_credential_ref(secret_b)

    base_params = %{
      "schema" => "serviceradar.plugin_inputs.v1",
      "template" => %{
        "rule_bindings" => %{
          "rule-a" => %{
            "account_label" => "cam-a",
            "api_token_secret_ref" => ref_a,
            "credential_broker" => %{
              "schema" => "serviceradar.edge_credential_broker_grant.v1",
              "grant_id" => "grant-1",
              "expires_at" => "2026-12-22T01:00:00Z"
            }
          },
          "rule-b" => %{
            "account_label" => "cam-b",
            "api_token_secret_ref" => ref_b,
            "credential_broker" => %{
              "schema" => "serviceradar.edge_credential_broker_grant.v1",
              "grant_id" => "grant-2",
              "expires_at" => "2026-12-22T01:00:00Z"
            }
          }
        }
      },
      "inputs" => []
    }

    rotated_params =
      base_params
      |> put_in(
        ["template", "rule_bindings", "rule-a", "credential_broker", "grant_id"],
        "grant-99"
      )
      |> put_in(
        ["template", "rule_bindings", "rule-b", "credential_broker", "expires_at"],
        "2026-12-22T02:00:00Z"
      )

    proj_a = AgentConfigGenerator.plugin_assignment_version_projection(%{params: base_params})
    proj_b = AgentConfigGenerator.plugin_assignment_version_projection(%{params: rotated_params})

    assert Compiler.content_hash(%{plugins: [proj_a]}) ==
             Compiler.content_hash(%{plugins: [proj_b]})

    schema = %{
      "properties" => %{"api_token_secret_ref" => %{"type" => "string", "secretRef" => true}}
    }

    bindings = SecretRefs.network_credential_secret_bindings(schema, base_params)

    assert MapSet.equal?(
             bindings,
             MapSet.new([
               {"template.rule_bindings.rule-a.api_token_secret_ref", secret_a},
               {"template.rule_bindings.rule-b.api_token_secret_ref", secret_b}
             ])
           )
  end
end
