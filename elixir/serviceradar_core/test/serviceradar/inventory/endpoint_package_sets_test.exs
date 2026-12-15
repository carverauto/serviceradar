defmodule ServiceRadar.Inventory.EndpointPackageSetsTest do
  use ServiceRadar.DataCase, async: true

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.EndpointInventoryIngestor
  alias ServiceRadar.Inventory.EndpointInventoryRetention
  alias ServiceRadar.Inventory.EndpointPackageSets
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    unique = System.unique_integer([:positive])

    %{
      first: "package-sets-first-#{unique}",
      second: "package-sets-second-#{unique}",
      unique: unique
    }
  end

  test "hosts with the same packages share one set, in any order", context do
    %{first: first, second: second, unique: unique} = context
    packages = [component("alpha-#{unique}", "1.0"), component("beta-#{unique}", "2.0")]

    scan!(first, "one", packages)
    catalog = catalog(unique)
    scan!(second, "one", Enum.reverse(packages))

    assert set_ref(first)
    assert set_ref(first) == set_ref(second)
    assert installed(first) == ["alpha-#{unique}", "beta-#{unique}"]

    # The second host brought nothing new, so the package rows were not written.
    assert catalog(unique) == catalog
  end

  test "a changed package list is another set and leaves the other host's alone", context do
    %{first: first, second: second, unique: unique} = context
    alpha = component("alpha-#{unique}", "1.0")

    scan!(first, "one", [alpha])
    scan!(second, "one", [alpha])
    scan!(first, "two", [alpha, component("beta-#{unique}", "2.0")])

    assert installed(first) == ["alpha-#{unique}", "beta-#{unique}"]
    assert installed(second) == ["alpha-#{unique}"]
  end

  test "a new set updates the description of its known packages and keeps their numbers",
       context do
    %{first: first, unique: unique} = context
    alpha = component("alpha-#{unique}", "1.0")
    scan!(first, "one", [Map.put(alpha, "supplier", %{"name" => "Example One"})])
    [before] = catalog(unique)

    described =
      Map.merge(alpha, %{
        "supplier" => %{"name" => "Example Two"},
        "evidence" => %{"occurrences" => [%{"location" => "/srv/example"}]}
      })

    scan!(first, "two", [described, component("beta-#{unique}", "2.0")])

    assert [%{supplier: "Example Two"} = alpha_row, _beta] = catalog(unique)
    assert before.supplier == "Example One"
    assert alpha_row.ordinal == before.ordinal

    # Where it was found belongs to the host.
    assert alpha_row.evidence == %{"component_type" => "library"}
  end

  test "a scan that failed has no set and a scan that found nothing has the empty one",
       context do
    %{first: first, second: second} = context
    scan!(first, "failed", [], "failed")
    scan!(second, "empty", [])

    assert Repo.one!(
             from(s in "endpoint_inventory_scans",
               where: s.agent_id == ^first,
               select: s.package_set_ref
             ),
             prefix: "platform"
           ) == nil

    assert set_ref(second)
    assert installed(second) == []
  end

  test "builds the set of a scan that was stored without one", context do
    %{first: first, unique: unique} = context

    described =
      "alpha-#{unique}"
      |> component("1.0")
      |> Map.merge(%{
        "supplier" => %{"name" => "Example"},
        "evidence" => %{"occurrences" => [%{"location" => "/srv/example"}]}
      })

    scan!(first, "one", [described, component("beta-#{unique}", "2.0")])
    expected_catalog = catalog(unique)
    expected_set = set_ref(first)
    forget_set!(first, unique)

    assert {:ok, 1} = EndpointPackageSets.build_missing()
    assert set_ref(first) == expected_set
    assert catalog(unique) == expected_catalog
    assert {:ok, 0} = EndpointPackageSets.build_missing()
  end

  test "a scan that is replaced before its set is built is skipped", context do
    %{first: first, unique: unique} = context
    scan!(first, "one", [component("alpha-#{unique}", "1.0")])
    replaced = set_ref(first)
    forget_set!(first, unique)

    Repo.delete_all(from(s in "endpoint_package_sets", where: s.id == ^replaced),
      prefix: "platform"
    )

    [alpha] = catalog(unique)

    replace = fn ->
      scan!(first, "two", [component("beta-#{unique}", "2.0")])
      send(self(), :replaced)
    end

    assert {:ok, 0} = after_scans_selected(replace, &EndpointPackageSets.build_missing/0)
    assert_received :replaced

    assert Repo.all(
             from(s in "endpoint_inventory_scans",
               where: s.agent_id == ^first and not s.current,
               select: {s.scan_id, s.package_set_ref}
             ),
             prefix: "platform"
           ) == [{"one-#{first}", nil}]

    refute Repo.exists?(
             from(s in "endpoint_package_sets", where: ^alpha.ordinal in s.ordinals),
             prefix: "platform"
           )

    assert [^alpha, _beta] = catalog(unique)
    assert installed(first) == ["beta-#{unique}"]
  end

  test "the same package from two origins is two package versions, and neither overwrites the other",
       context do
    %{first: first, second: second, unique: unique} = context
    name = "alpha-#{unique}"

    distribution =
      with_origin(component(name, "1.0"), %{
        "deb_maintainer" => "Example Maintainers <pkg@example.com>",
        "deb_origin" => "Example",
        "apt_source" => "deb.example.org/debian/dists/stable/main"
      })

    vendor =
      with_origin(component(name, "1.0"), %{
        "deb_maintainer" => "Example Maintainers <pkg@example.com>",
        "apt_source" => "apt.vendor.example.com/repo/dists/stable/main"
      })

    scan!(first, "one", [distribution])
    scan!(second, "one", [vendor])

    assert [
             %{origin_apt_source: "apt.vendor.example.com/repo/dists/stable/main"} = from_vendor,
             %{origin_apt_source: "deb.example.org/debian/dists/stable/main"} = from_distribution
           ] = origins(unique)

    assert from_distribution.origin_evidence_version == 1
    assert from_distribution.origin_deb_origin == "Example"
    assert from_vendor.origin_deb_origin == nil
    refute from_vendor.ordinal == from_distribution.ordinal
    refute set_ref(first) == set_ref(second)
    assert set_ordinals(first) == [from_distribution.ordinal]
    assert set_ordinals(second) == [from_vendor.ordinal]
  end

  test "evidence that was collected and is empty is not the missing evidence of an older scanner",
       context do
    %{first: first, second: second, unique: unique} = context
    name = "alpha-#{unique}"

    scan!(first, "one", [with_origin(component(name, "1.0"), %{})])
    scan!(second, "one", [component(name, "1.0")])

    assert [collected, not_collected] = origins(unique)
    assert collected.origin_evidence_version == 1
    assert Enum.all?(origin_fields(collected), &is_nil/1)
    assert not_collected.origin_evidence_version == nil
    refute collected.ordinal == not_collected.ordinal

    # A package without evidence keeps the key it had before origins existed, so
    # the rows of older scanners are found again.
    assert not_collected.coordinate_key == "purl:pkg:deb/debian/#{name}@1.0?arch=amd64"
  end

  # Ingest recomputes the hash by the algorithm the upload declares. The expected
  # hashes are the vectors that the Go producer is tested against.
  test "an upload's hash is checked by the algorithm it declares", context do
    %{first: first, second: second, unique: unique} = context

    for {agent_id, hash_algorithm, file, case_name, declared, mismatch?} <- [
          # An agent without origin evidence, before and after this change.
          {first, "sha256-v1", "package_set_hash_v1.json", "dpkg_epoch_in_version", "sha256-v1",
           false},
          {"#{first}-undeclared", "sha256-v1", "package_set_hash_v1.json",
           "dpkg_epoch_in_version", nil, false},
          {second, "sha256-v2", "package_set_hash_v2.json", "origin_evidence", "sha256-v2",
           false},
          # A hash that declares another algorithm than the one it was made
          # with does not match.
          {"#{second}-mislabelled", "sha256-v2", "package_set_hash_v2.json", "origin_evidence",
           "sha256-v1", true}
        ] do
      %{"hash_algorithm" => ^hash_algorithm, "cases" => cases} = hash_vectors!(file)

      %{"components" => components, "expected_hash" => expected_hash} =
        Enum.find(cases, &(&1["name"] == case_name))

      scan!(
        agent_id,
        "hash-#{unique}",
        components,
        "scanned",
        Map.reject(
          %{"package_set_hash" => expected_hash, "hash_algorithm" => declared},
          fn {_key, value} -> is_nil(value) end
        )
      )

      assert current_scan(agent_id).package_set_hash_mismatch == mismatch?,
             "#{agent_id} declared #{inspect(declared)}"
    end
  end

  test "deleting unused sets returns a database error" do
    assert {:error, %Postgrex.Error{}} = EndpointPackageSets.prune_unused(batch_size: -1)
  end

  test "retention deletes a set once no scan refers to it", context do
    %{first: first, second: second, unique: unique} = context
    scan!(first, "one", [component("alpha-#{unique}", "1.0")])
    scan!(second, "one", [component("beta-#{unique}", "2.0")])
    kept = set_ref(first)
    unused = set_ref(second)

    Repo.delete_all(from(p in "endpoint_inventory_packages", where: p.agent_id == ^second),
      prefix: "platform"
    )

    Repo.delete_all(from(s in "endpoint_inventory_scans", where: s.agent_id == ^second),
      prefix: "platform"
    )

    assert {:ok, %{deleted_package_sets: 0}} = EndpointInventoryRetention.prune(dry_run?: true)
    assert set_exists?(unused)

    assert {:ok, %{deleted_package_sets: deleted}} = EndpointInventoryRetention.prune()
    assert deleted >= 1
    refute set_exists?(unused)
    assert set_exists?(kept)
  end

  defp scan!(agent_id, scan, components, state \\ "scanned", upload \\ %{}) do
    now = DateTime.utc_now()

    assert {:ok, _result} =
             EndpointInventoryIngestor.ingest_report(
               Map.merge(
                 %{
                   "schema_version" => "serviceradar.endpoint_inventory.scan.v1",
                   "agent_id" => agent_id,
                   "scan_id" => "#{scan}-#{agent_id}",
                   "state" => state,
                   "coverage_state" => if(state == "failed", do: "failed", else: "complete"),
                   "last_scan_at" => now,
                   "last_successful_scan_at" => now,
                   "package_count" => length(components),
                   "diagnostics" => [
                     %{
                       "name" => "dpkg",
                       "type" => "package_source",
                       "state" => state,
                       "package_count" => length(components)
                     }
                   ],
                   "sbom" => %{
                     "bomFormat" => "CycloneDX",
                     "specVersion" => "1.6",
                     "version" => 1,
                     "components" => components
                   }
                 },
                 upload
               ),
               actor: SystemActor.system(:endpoint_package_sets_test),
               upload_object: fn _metadata, _data, _opts -> {:ok, %{ok?: true}} end,
               causal_signal_publisher: fn _subject, _payload -> :ok end
             )
  end

  # Runs `run`, and `on_select` once, right after `run` first reads the scans.
  defp after_scans_selected(on_select, run) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:service_radar, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test and metadata.source == "endpoint_inventory_scans" do
          :telemetry.detach(handler)
          on_select.()
        end
      end,
      nil
    )

    try do
      run.()
    after
      :telemetry.detach(handler)
    end
  end

  defp component(name, version) do
    %{
      "type" => "library",
      "name" => name,
      "version" => version,
      "purl" => "pkg:deb/#{name}@#{version}",
      "properties" => [
        %{"name" => "serviceradar:package_manager", "value" => "dpkg"},
        %{"name" => "serviceradar:architecture", "value" => "amd64"}
      ]
    }
  end

  defp with_origin(component, fields) do
    properties =
      Enum.map(Map.put(fields, "evidence_version", "1"), fn {field, value} ->
        %{"name" => "serviceradar:origin_#{field}", "value" => value}
      end)

    Map.update!(component, "properties", &(&1 ++ properties))
  end

  @origin_fields [
    :origin_deb_maintainer,
    :origin_deb_origin,
    :origin_apt_source,
    :origin_apt_origin,
    :origin_apt_label,
    :origin_rpm_vendor,
    :origin_rpm_packager,
    :origin_signing_key_id,
    :origin_signing_key_fingerprint,
    :origin_apk_repository_tag
  ]

  defp origin_fields(row), do: Enum.map(@origin_fields, &Map.fetch!(row, &1))

  # The rows of the test's packages with their origin, the ones with evidence first.
  defp origins(unique) do
    Repo.all(
      from(p in "endpoint_packages",
        where: like(p.name, ^"%-#{unique}"),
        order_by: [asc_nulls_last: p.origin_evidence_version, asc: p.origin_apt_source],
        select: map(p, ^[:ordinal, :coordinate_key, :origin_evidence_version | @origin_fields])
      ),
      prefix: "platform"
    )
  end

  defp set_ordinals(agent_id) do
    Repo.one!(
      from(set in "endpoint_package_sets",
        where: set.id == ^set_ref(agent_id),
        select: set.ordinals
      ),
      prefix: "platform"
    )
  end

  defp current_scan(agent_id) do
    Repo.one!(
      from(s in "endpoint_inventory_scans",
        where: s.agent_id == ^agent_id and s.current,
        select: %{package_set_hash_mismatch: s.package_set_hash_mismatch}
      ),
      prefix: "platform"
    )
  end

  defp hash_vectors!(file) do
    "../../../../../go/pkg/endpointinventory/testdata/#{file}"
    |> Path.expand(__DIR__)
    |> File.read!()
    |> Jason.decode!()
  end

  defp set_ref(agent_id) do
    Repo.one!(
      from(s in "endpoint_inventory_scans",
        where: s.agent_id == ^agent_id and s.current,
        select: s.package_set_ref
      ),
      prefix: "platform"
    )
  end

  defp set_exists?(set_ref) do
    Repo.exists?(from(s in "endpoint_package_sets", where: s.id == ^set_ref), prefix: "platform")
  end

  defp installed(agent_id) do
    Repo.all(
      from(set in "endpoint_package_sets",
        join: p in "endpoint_packages",
        on: p.ordinal in set.ordinals,
        where: set.id == ^set_ref(agent_id),
        order_by: p.name,
        select: p.name
      ),
      prefix: "platform"
    )
  end

  defp catalog(unique) do
    Repo.all(
      from(p in "endpoint_packages",
        where: like(p.name, ^"%-#{unique}"),
        order_by: p.name,
        select:
          map(p, [
            :name,
            :ordinal,
            :purl,
            :supplier,
            :license,
            :source,
            :evidence,
            :component_metadata,
            :updated_at
          ])
      ),
      prefix: "platform"
    )
  end

  # What a release before package sets left behind.
  defp forget_set!(agent_id, unique) do
    Repo.update_all(
      from(s in "endpoint_inventory_scans", where: s.agent_id == ^agent_id),
      [set: [package_set_ref: nil]],
      prefix: "platform"
    )

    Repo.update_all(
      from(p in "endpoint_packages", where: like(p.name, ^"%-#{unique}")),
      [
        set: [
          purl: nil,
          supplier: nil,
          license: nil,
          source: nil,
          evidence: nil,
          component_metadata: nil
        ]
      ],
      prefix: "platform"
    )
  end
end
