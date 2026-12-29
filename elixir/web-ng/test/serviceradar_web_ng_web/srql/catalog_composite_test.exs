defmodule ServiceRadarWebNGWeb.SRQL.CatalogCompositeTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  defp devices(entities), do: Enum.find(entities, &(&1.id == "devices"))

  defp check(slug, verdicts) do
    %{slug: slug, name: slug, verdicts: verdicts}
  end

  describe "with_composite_checks/2" do
    test "caches scoped catalogs per scope key within TTL and refreshes after clear_cache/0" do
      Catalog.init_cache()
      Catalog.clear_cache()
      on_exit(fn -> Catalog.clear_cache() end)

      counter = :counters.new(1, [])
      scope_a = Scope.for_user(%{id: "user-a", email: "a@example.test", role: :viewer})
      scope_b = Scope.for_user(%{id: "user-b", email: "b@example.test", role: :admin})

      builder = fn tag ->
        fn ->
          :counters.add(counter, 1, 1)
          %{"version" => "#{tag}-#{:counters.get(counter, 1)}"}
        end
      end

      assert %{"version" => "a-1"} = Catalog.fetch_cached_scope_catalog(scope_a, 60_000, builder.("a"))
      assert %{"version" => "a-1"} = Catalog.fetch_cached_scope_catalog(scope_a, 60_000, builder.("a"))
      assert :counters.get(counter, 1) == 1

      # Distinct scopes never share a cached catalog entry.
      assert %{"version" => "b-2"} = Catalog.fetch_cached_scope_catalog(scope_b, 60_000, builder.("b"))
      assert :counters.get(counter, 1) == 2

      Catalog.clear_cache()
      assert %{"version" => "a-3"} = Catalog.fetch_cached_scope_catalog(scope_a, 60_000, builder.("a"))
      assert :counters.get(counter, 1) == 3
    end

    test "is a no-op with no checks" do
      entities = Catalog.entities()
      assert Catalog.with_composite_checks(entities, []) == entities
    end

    test "adds a verdict and a status field per check" do
      entities =
        Catalog.with_composite_checks(Catalog.entities(), [
          check("pci-isolation", ["isolated_verified", "not_isolated"])
        ])

      fields = devices(entities).filter_fields

      assert "composite.pci-isolation" in fields
      assert "composite.pci-isolation.status" in fields
    end

    test "offers the check's authored verdicts as completions" do
      entities =
        Catalog.with_composite_checks(Catalog.entities(), [
          check("pci-isolation", ["isolated_verified", "not_isolated"])
        ])

      known = devices(entities).known_values

      assert known["composite.pci-isolation"] == ["isolated_verified", "not_isolated"]
      assert known["composite.pci-isolation.status"] == ["healthy", "degraded", "down", "unknown"]
    end

    test "preserves the existing device fields and completions" do
      entities =
        Catalog.with_composite_checks(Catalog.entities(), [check("a", ["x"])])

      device = devices(entities)

      assert "hostname" in device.filter_fields
      assert "discovery_sources" in device.filter_fields
      assert device.known_values["discovery_sources"]
    end

    test "does not touch other entities" do
      before = Catalog.entities()
      after_inject = Catalog.with_composite_checks(before, [check("a", ["x"])])

      for id <- ["agents", "composite_results", "capacity_forecasts"] do
        assert Enum.find(before, &(&1.id == id)) == Enum.find(after_inject, &(&1.id == id)),
               "#{id} should be untouched"
      end
    end

    test "handles several checks" do
      entities =
        Catalog.with_composite_checks(Catalog.entities(), [
          check("alpha", ["a1"]),
          check("beta", ["b1", "b2"])
        ])

      fields = devices(entities).filter_fields

      assert "composite.alpha" in fields
      assert "composite.beta" in fields
      assert devices(entities).known_values["composite.beta"] == ["b1", "b2"]
    end

    test "a check with no authored verdicts still gets a field" do
      entities = Catalog.with_composite_checks(Catalog.entities(), [check("empty", [])])

      assert "composite.empty" in devices(entities).filter_fields
      assert devices(entities).known_values["composite.empty"] == []
    end

    test "changes the catalog version so clients do not serve a stale ETag" do
      # The version is a content hash, so injected fields must change it --
      # otherwise a client caches a catalog without the new check for the full
      # five-minute max-age.
      base = Catalog.structured_from_entities(Catalog.entities())

      enriched =
        Catalog.entities()
        |> Catalog.with_composite_checks([check("pci-isolation", ["x"])])
        |> Catalog.structured_from_entities()

      refute base["version"] == enriched["version"]
    end
  end

  describe "the composite_results entity" do
    test "is registered with its filter fields" do
      entity = Enum.find(Catalog.entities(), &(&1.id == "composite_results"))

      assert entity
      # The builder route now exists, so the catalog points at it rather than at
      # the parent Networks page it fell back to before plan 3 landed.
      assert entity.route == "/settings/networks/composite-checks"
      assert "check" in entity.filter_fields
      assert "verdict" in entity.filter_fields
      assert "status" in entity.filter_fields
      assert "device_uid" in entity.filter_fields
    end

    test "offers the fixed status enum but not verdicts" do
      entity = Enum.find(Catalog.entities(), &(&1.id == "composite_results"))

      assert entity.known_values["status"] == ["healthy", "degraded", "down", "unknown"]
      # Verdicts are operator-defined per check, so a static list would be wrong.
      refute Map.has_key?(entity.known_values, "verdict")
    end
  end

  describe "with_declarative_checks/2 and declarative_check_results" do
    test "adds declarative.<slug> and declarative.<slug>.status fields to devices" do
      entities =
        Catalog.with_declarative_checks(Catalog.entities(), [
          check("edge-tls-expiry", ["cert_valid", "cert_expiring_soon", "cert_expired"])
        ])

      dev = devices(entities)
      assert "declarative.edge-tls-expiry" in dev.filter_fields
      assert "declarative.edge-tls-expiry.status" in dev.filter_fields

      assert dev.known_values["declarative.edge-tls-expiry"] == [
               "cert_valid",
               "cert_expiring_soon",
               "cert_expired"
             ]

      assert dev.known_values["declarative.edge-tls-expiry.status"] == [
               "healthy",
               "degraded",
               "down",
               "unknown"
             ]
    end

    test "extracts verdicts from alert_output verdict_map and decision_table rules" do
      mapped_check = %{
        slug: "storage-cap",
        nodes: [
          %{
            "id" => "out_1",
            "kind" => "alert_output",
            "config" => %{
              "verdict_map" => %{
                "healthy" => "within_cap",
                "degraded" => "approaching_cap",
                "down" => "cap_exceeded",
                "unknown" => "unconfigured"
              }
            }
          }
        ]
      }

      assert Catalog.declarative_check_verdicts(mapped_check) == [
               "approaching_cap",
               "cap_exceeded",
               "unconfigured",
               "within_cap"
             ]

      table_check = %{
        slug: "multi-vantage",
        nodes: [
          %{
            "id" => "dt_1",
            "kind" => "decision_table",
            "config" => %{
              "rules" => [
                %{"match" => %{"a" => "healthy"}, "verdict" => "reachable_verified"},
                %{"match" => %{"a" => "*"}, "verdict" => "unreachable"}
              ]
            }
          },
          %{"id" => "out_1", "kind" => "alert_output", "config" => %{}}
        ]
      }

      assert Catalog.declarative_check_verdicts(table_check) == [
               "reachable_verified",
               "unreachable"
             ]
    end

    test "registers declarative_check_results entity and aliases" do
      entity = Enum.find(Catalog.entities(), &(&1.id == "declarative_check_results"))

      assert %{
               id: "declarative_check_results",
               route: "/services/checks",
               default_sort_field: "evaluated_at"
             } = entity

      for field <- [
            "check_slug",
            "slug",
            "check_id",
            "target_key",
            "device_uid",
            "verdict",
            "status",
            "state",
            "evaluated_at",
            "changed_at"
          ] do
        assert field in entity.filter_fields
      end

      assert entity.known_values["status"] == ["healthy", "degraded", "down", "unknown"]
      assert entity.known_values["state"] == ["draft", "enabled", "disabled"]
      assert "status" in entity.stats_fields
      assert "verdict" in entity.stats_fields
      assert "check_slug" in entity.stats_fields
      assert Catalog.entity("declarative_results").id == "declarative_check_results"
      assert Catalog.entity("declarative_results").route == "/services/checks"
      assert Catalog.entity("declarative_verdicts").id == "declarative_check_results"
      assert Catalog.entity("declarative_verdicts").route == "/services/checks"
    end
  end

  describe "flows entity catalog registration" do
    test "includes proto in flows and attributed_flows filter and numeric fields" do
      flows = Enum.find(Catalog.entities(), &(&1.id == "flows"))
      assert flows
      assert "proto" in flows.filter_fields
      assert "proto" in flows.filter_fields_downsample

      attributed = Enum.find(Catalog.entities(), &(&1.id == "attributed_flows"))
      assert attributed
      assert "proto" in attributed.filter_fields
      assert "proto" in attributed.numeric_fields
    end
  end

  describe "events entity catalog registration" do
    test "includes device_uid and identity aliases in events filter fields" do
      events = Enum.find(Catalog.entities(), &(&1.id == "events"))
      assert events
      assert "device_uid" in events.filter_fields
      assert "device_id" in events.filter_fields
      assert "uid" in events.filter_fields
      assert "source_device_uid" in events.filter_fields
    end
  end

  describe "capacity_forecasts entity catalog registration" do
    test "exposes forecasted_at and all supported filter and sort fields in structured catalog" do
      structured = Catalog.structured_from_entities(Catalog.entities())
      entity = structured["entities"]["capacity_forecasts"]
      assert entity

      all_fields = entity["fields"] |> Map.values() |> List.flatten() |> MapSet.new()

      for field <- ~w(
            forecasted_at timestamp horizon_ends_at projected_exhaustion_at
            resource_key resource_type resource_id resource_label
            metric_class metric_name model status skip_reason
            horizon_seconds sample_count current_value projected_value
            confidence exhaustion_threshold has_exhaustion
          ) do
        assert MapSet.member?(all_fields, field), "expected #{field} in capacity_forecasts catalog"
      end

      assert "forecasted_at" in entity["fields"]["timestamp"]
      assert "projected_exhaustion_at" in entity["fields"]["timestamp"]
      assert "horizon_seconds" in entity["fields"]["numeric"]
      assert "projected_value" in entity["fields"]["numeric"]
      assert "has_exhaustion" in entity["fields"]["boolean"]
      refute "device_id" in entity["fields"]["filter"]
      refute "device_uid" in entity["fields"]["filter"]
    end
  end
end
