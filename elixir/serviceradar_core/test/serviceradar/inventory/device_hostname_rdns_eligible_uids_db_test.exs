defmodule ServiceRadar.Inventory.DeviceHostnameRdnsEligibleUidsDbTest do
  @moduledoc """
  The pre-filter SQL has to keep every device `candidate?/4` would accept.

  The due/not-due table below is the job rule, written out per fixture: an IP
  and a missing or IP-shaped hostname, unless overwrite is on, and outside the
  retry window unless the retry is ignored. A timestamp `DateTime.from_iso8601/1`
  cannot parse counts as never looked up. The SQL may keep a device the rule
  rejects. It may not drop one the rule accepts.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Inventory.DeviceHostnameRdns
  alias ServiceRadar.Inventory.Sync.AttributeStrength
  alias ServiceRadar.Inventory.Sync.RankedAttributeWrite
  alias ServiceRadar.Repo

  @moduletag :integration

  @now ~U[2026-08-13 12:00:00Z]
  @variants [
    {:plain, %{overwrite_existing: false, retry_after_minutes: 1_440}, []},
    {:overwrite, %{overwrite_existing: true, retry_after_minutes: 1_440}, []},
    {:ignore_retry, %{overwrite_existing: false, retry_after_minutes: 1_440},
     [ignore_retry?: true]}
  ]

  test "the pre-filter keeps every device the job rule and candidate?/4 accept" do
    partition = "rdns-elig-#{System.unique_integer([:positive])}"
    fixtures = Enum.map(fixture_specs(), &insert_fixture!(partition, &1))

    for {variant, settings, opts} <- @variants do
      assert {:ok, uids} = DeviceHostnameRdns.eligible_device_uids(settings, @now, opts)
      returned = MapSet.new(uids)

      for fixture <- fixtures do
        due? = fixture.due[variant]

        accepted? =
          DeviceHostnameRdns.candidate?(fixture.device, settings, @now, opts)

        assert accepted? == due?,
               "#{fixture.label} #{variant}: candidate? is #{accepted?}, the rule says #{due?}"

        if due? do
          assert MapSet.member?(returned, fixture.uid),
                 "#{fixture.label} is due for #{variant} but the pre-filter dropped #{fixture.uid}"
        end

        if fixture.label == :ip_literal_name_strong_provenance and variant != :overwrite do
          refute MapSet.member?(returned, fixture.uid),
                 "#{fixture.label} #{variant}: pre-filter must skip IP-literal name with strength >= 3"
        end
      end
    end
  end

  test "RankedAttributeWrite.write_status rejects and leaves soft-deleted tombstones untouched" do
    partition = "rdns-tomb-#{System.unique_integer([:positive])}"
    uid = "sr:rdns-tomb-#{System.unique_integer([:positive])}"

    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices
        (uid, ip, hostname, name, attribute_provenance, metadata, partition, type_id,
         first_seen_time, last_seen_time, deleted_at, deleted_reason, deleted_by)
      VALUES ($1, '192.0.2.45', NULL, '192.0.2.45', '{}'::jsonb, '{}'::jsonb, $2, 0,
              now(), now(), now(), 'stale', 'test')
      """,
      [uid, partition]
    )

    assert {:ok, :rejected} =
             RankedAttributeWrite.write_status(
               uid,
               %{hostname: "tomb.example.com", name: "tomb.example.com"},
               %{"name" => AttributeStrength.tag("name", :observed, "rdns")}
             )

    assert %{rows: [[nil, "192.0.2.45", %{}]]} =
             Repo.query!(
               """
               SELECT hostname, name, attribute_provenance
               FROM platform.ocsf_devices
               WHERE uid = $1
               """,
               [uid]
             )
  end

  defp insert_fixture!(partition, spec) do
    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices
        (uid, ip, hostname, name, attribute_provenance, metadata, partition, type_id, first_seen_time, last_seen_time)
      VALUES ($1, $2, $3, $4, $5::jsonb, $6::jsonb, $7, 0, $8, $8)
      """,
      [
        spec.uid,
        spec.ip,
        spec.hostname,
        spec.name,
        Jason.encode!(spec.attribute_provenance),
        Jason.encode!(spec.metadata),
        partition,
        ~N[2026-08-13 12:00:00]
      ]
    )

    Map.put(spec, :device, %{
      ip: spec.ip,
      hostname: spec.hostname,
      name: spec.name,
      attribute_provenance: spec.attribute_provenance,
      metadata: spec.metadata
    })
  end

  defp fixture_specs do
    n = System.unique_integer([:positive])
    always = [plain: true, overwrite: true, ignore_retry: true]
    never = [plain: false, overwrite: false, ignore_retry: false]
    retry_only = [plain: false, overwrite: false, ignore_retry: true]

    [
      spec(n, :missing_hostname, "192.0.2.1", nil, %{}, always),
      spec(n, :blank_hostname, "192.0.2.2", "", %{}, always),
      spec(n, :whitespace_hostname, "192.0.2.3", "   ", %{}, always),
      spec(n, :same_ipv4, "192.0.2.4", "192.0.2.4", %{}, always),
      spec(n, :other_ipv4, "192.0.2.5", "198.51.100.8", %{}, always),
      spec(n, :ipv6_hostname, "192.0.2.6", "2001:db8::6", %{}, always),
      spec(n, :cidr_hostname, "192.0.2.7", "192.0.2.99/32", %{}, always),
      spec(n, :zone_hostname, "192.0.2.8", "fe80::1%eth0", %{}, always),
      spec(n, :hex_hostname, "192.0.2.9", "0x7f000001", %{}, always),
      spec(n, :padded_hostname, "192.0.2.10", "  192.0.2.10  ", %{}, always),
      spec(n, :padded_ip, "  192.0.2.11  ", nil, %{}, always),
      spec(n, :cidr_ip, "192.0.2.12/32", nil, %{}, always),
      spec(n, :mixed_case_ipv6, "2001:db8::21", "2001:DB8::21", %{}, always),
      spec(n, :old_lookup, "192.0.2.14", nil, looked_up("2026-08-01T00:00:00Z"), always),
      spec(n, :cutoff_lookup, "192.0.2.15", nil, looked_up("2026-08-12T12:00:00Z"), always),
      spec(
        n,
        :just_inside_window,
        "192.0.2.16",
        nil,
        looked_up("2026-08-12T12:00:01Z"),
        retry_only
      ),
      spec(n, :malformed_lookup, "192.0.2.17", nil, looked_up("not-a-time"), always),
      spec(
        n,
        :minus_zero_lookup,
        "192.0.2.18",
        nil,
        looked_up("2026-08-13T11:30:00-00:00"),
        always
      ),
      spec(
        n,
        :space_separated_old,
        "192.0.2.19",
        nil,
        looked_up("2026-08-01 00:00:00Z"),
        always
      ),
      spec(
        n,
        :space_separated_recent,
        "192.0.2.20",
        nil,
        looked_up("2026-08-13 11:30:00Z"),
        retry_only
      ),
      spec(
        n,
        :offset_old,
        "192.0.2.21",
        nil,
        looked_up("2026-08-01T00:00:00+00:00"),
        always
      ),
      spec(
        n,
        :fractional_old,
        "192.0.2.22",
        nil,
        looked_up("2026-08-01T00:00:00.500000Z"),
        always
      ),
      spec(
        n,
        :fractional_recent,
        "192.0.2.23",
        nil,
        looked_up("2026-08-13T11:30:00.123456Z"),
        retry_only
      ),
      spec(n, :real_hostname, "192.0.2.24", "router.example.com", %{},
        plain: false,
        overwrite: true,
        ignore_retry: false
      ),
      spec(n, :recent_lookup, "192.0.2.25", nil, looked_up("2026-08-13T11:30:00Z"), retry_only),
      spec(
        n,
        :ip_literal_name_real_hostname,
        "192.0.2.26",
        "router-a.example.com",
        %{},
        always,
        name: "192.0.2.26"
      ),
      spec(
        n,
        :ip_literal_name_strong_provenance,
        "192.0.2.27",
        "router-b.example.com",
        %{},
        [plain: false, overwrite: true, ignore_retry: false],
        name: "192.0.2.27",
        attribute_provenance: %{"name" => %{"source" => "mapper", "strength" => 4}}
      ),
      spec(
        n,
        :nil_name_real_hostname,
        "192.0.2.28",
        "router-c.example.com",
        %{},
        [plain: false, overwrite: true, ignore_retry: false],
        name: nil
      ),
      spec(
        n,
        :zone_cidr_ip_matching_hostname,
        "2001:db8::29%eth0/64",
        "2001:db8::29",
        %{},
        always
      ),
      spec(n, :no_ip, nil, nil, %{}, never),
      spec(n, :blank_ip, "   ", nil, %{}, never)
    ]
  end

  defp spec(n, label, ip, hostname, metadata, due, opts \\ []) do
    %{
      uid: "sr:rdns-elig-#{n}-#{label}",
      label: label,
      ip: ip,
      hostname: hostname,
      name: Keyword.get(opts, :name),
      attribute_provenance: Keyword.get(opts, :attribute_provenance, %{}),
      metadata: metadata,
      due: Map.new(due)
    }
  end

  defp looked_up(value), do: %{"rdns" => %{"looked_up_at" => value}}
end
