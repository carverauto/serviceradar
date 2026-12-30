defmodule ServiceRadarWebNGWeb.SRQL.CatalogParityTest do
  @moduledoc """
  Cross-layer parity contract between `rust/srql/src/parser/entity.rs`,
  `ServiceRadarWebNG.SRQL.EntityAccess`, `ServiceRadarWebNGWeb.SRQL.Catalog`,
  and `ServiceRadarWebNGWeb.Router`.
  """
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Api.Access
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNGWeb.Router
  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Page

  @moduletag :db_free

  @provider_entities MapSet.new(["cases", "recommendations"])
  @valid_shapes MapSet.new([:rows, :stats, :downsample])
  @valid_families MapSet.new(~w(
    metric virtualization software_vuln horizon audit_identity security sweep graph generic
  ))

  defp rust_entity_aliases do
    path = Path.expand("../../../../../rust/srql/src/parser/entity.rs", __DIR__)
    source = File.read!(path)

    [_, rest] = String.split(source, "match normalized.as_str() {", parts: 2)
    [arms_section | _] = String.split(rest, "other =>", parts: 2)

    ~r/((?:"[^"]+"\s*\|\s*)*"[^"]+")\s*=>\s*(?:\{\s*)?Ok\(Entity::(\w+)\)/s
    |> Regex.scan(arms_section)
    |> Enum.flat_map(fn [_, alias_expr, _entity_variant] ->
      ~r/"([^"]+)"/
      |> Regex.scan(alias_expr)
      |> Enum.map(fn [_, alias_name] -> alias_name end)
    end)
    |> Enum.uniq()
  end

  test "every Rust SRQL entity alias resolves to a declared catalog entry (except provider entities)" do
    declared_ids = MapSet.new(Catalog.entities(), & &1.id)
    aliases = rust_entity_aliases()
    assert length(aliases) >= 200

    unresolved =
      Enum.reject(aliases, fn alias_name ->
        MapSet.member?(@provider_entities, alias_name) or
          MapSet.member?(declared_ids, Catalog.entity(alias_name).id)
      end)

    assert unresolved == [], "Rust entity aliases missing from Catalog: #{inspect(unresolved)}"
  end

  test "provider entities stay out of static Catalog.structured/0, remain RBAC-gated, and route to /explore" do
    structured_entities = Catalog.structured()["entities"]

    for entity <- @provider_entities do
      refute Map.has_key?(structured_entities, entity)
      assert {:ok, _permission} = EntityAccess.permission_for_entity(entity)
      assert Page.route_target_for_query("in:#{entity} limit:10", "/devices") == {"/explore", %{}}
    end
  end

  test "every Rust SRQL entity alias is recognized by EntityAccess" do
    unknown =
      Enum.filter(rust_entity_aliases(), fn alias_name ->
        EntityAccess.permission_for_entity(alias_name) == :unknown
      end)

    assert unknown == [], "Rust entity aliases missing from EntityAccess: #{inspect(unknown)}"
  end

  test "every declared catalog entry has a valid registered route and presentation metadata" do
    registered_paths = MapSet.new(Router.__routes__(), & &1.path)

    for entry <- Catalog.entities() do
      assert is_binary(entry.route) and String.trim(entry.route) != "",
             "entity #{entry.id} missing route"

      assert MapSet.member?(registered_paths, entry.route),
             "entity #{entry.id} route #{inspect(entry.route)} not found in Router"

      enriched = Catalog.entity(entry.id)
      assert MapSet.member?(@valid_families, enriched.view_family), "#{entry.id}: #{inspect(enriched.view_family)}"
      assert is_binary(enriched.default_visualization) and enriched.default_visualization != ""
      assert is_list(enriched.supported_shapes) and enriched.supported_shapes != []

      assert Enum.all?(enriched.supported_shapes, &MapSet.member?(@valid_shapes, &1)),
             "invalid supported_shapes for #{entry.id}: #{inspect(enriched.supported_shapes)}"
    end
  end

  test "Catalog.structured/0 exposes entity_aliases and extended per-entity metadata" do
    catalog = Catalog.structured()
    entities = catalog["entities"]
    entity_aliases = catalog["entity_aliases"]

    assert is_map(entity_aliases)
    assert entity_aliases["metrics"] == "otel_metrics"
    assert entity_aliases["timeseries"] == "timeseries_metrics"
    assert entity_aliases["vms"] == "virtualization_guests"
    assert entity_aliases["trace_spans"] == "otel_traces"

    for {alias_name, canonical_id} <- entity_aliases do
      assert Map.has_key?(entities, canonical_id),
             "entity_aliases[#{alias_name}] points to unknown entity #{canonical_id}"

      assert alias_name in entities[canonical_id]["aliases"],
             "#{canonical_id}.aliases missing #{alias_name}"
    end

    for {id, meta} <- entities do
      assert is_list(meta["aliases"]), "#{id} missing aliases list"
      assert is_binary(meta["route"]) and meta["route"] != "", "#{id} missing route"
      assert is_binary(meta["view_family"]), "#{id} missing view_family"
      assert is_binary(meta["default_visualization"]), "#{id} missing default_visualization"
      assert is_list(meta["supported_shapes"]) and meta["supported_shapes"] != [], "#{id} missing supported_shapes"
    end
  end

  test "Access.slice_srql_catalog/2 resolves entity aliases cleanly" do
    catalog = Catalog.structured()

    assert {:ok, sliced_metrics} = Access.slice_srql_catalog(catalog, "metrics")
    assert Map.keys(sliced_metrics["entities"]) == ["otel_metrics"]

    assert {:ok, sliced_vms} = Access.slice_srql_catalog(catalog, "vms")
    assert Map.keys(sliced_vms["entities"]) == ["virtualization_guests"]
  end

  test "Page.query_shape/1 and shape-aware routing handle aliases, stats, downsample, and dynamic tag filters" do
    assert Page.query_shape("in:devices limit:10") == :rows
    assert Page.query_shape(~s|in:devices stats:"count() as total by vendor_name"|) == :stats
    assert Page.query_shape("in:logs bucket:5m agg:count") == :downsample
    assert Page.query_shape(~s|in:logs message:"stats:ignored"|) == :rows

    assert Page.route_target_for_query("in:metrics limit:10", "/devices") == {"/observability/metrics", %{}}
    assert Page.route_target_for_query("in:vms limit:10", "/devices") == {"/inventory/virtualization", %{}}
    assert Page.route_target_for_query("in:ceph limit:10", "/devices") == {"/inventory/virtualization", %{}}
    assert Page.route_target_for_query("in:packages limit:10", "/devices") == {"/inventory/software", %{}}
    assert Page.route_target_for_query("in:horizon_outages limit:10", "/devices") == {"/observability/horizon", %{}}
    assert Page.route_target_for_query("in:merge_audit limit:10", "/devices") == {"/devices/identity", %{}}

    assert Page.route_target_for_query(~s|in:virtualization_guests stats:"count() as total by status"|, "/devices") ==
             {"/explore", %{}}

    assert Page.route_target_for_query(
             ~s|in:endpoint_vulnerability_assessments stats:"count() as total by severity"|,
             "/devices"
           ) ==
             {"/explore", %{}}

    assert Page.route_target_for_query("in:horizon_outages bucket:5m agg:count", "/observability/horizon") ==
             {"/explore", %{}}

    assert Page.route_target_for_query(~s|in:devices stats:"count() as total by vendor_name"|, "/devices") ==
             {"/explore", %{}}

    assert Page.route_target_for_query("in:logs bucket:5m agg:count", "/observability/logs") ==
             {"/explore", %{}}

    assert Page.route_target_for_query("in:timeseries_metrics bucket:5m agg:avg", "/devices") ==
             {"/dashboard", %{}}

    assert Page.sanitize_query(~s|in:timeseries_metrics tags.interface:"mgmt0" tags.worker:"core-0" metadata.env:"lab"|) ==
             ~s|in:timeseries_metrics tags.interface:"mgmt0" tags.worker:"core-0" metadata.env:"lab"|
  end
end
