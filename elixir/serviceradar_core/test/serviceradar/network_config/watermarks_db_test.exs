defmodule ServiceRadar.NetworkConfig.WatermarksDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Watermarks
  alias ServiceRadar.Plugins.ProducerScheduleDispatcher
  alias ServiceRadar.TestSupport.PagedSRQLRunner

  @moduletag :integration

  defp insert_capture(uid, kind, external_revision_id, captured_at, actor, opts \\ []) do
    secrets_masked = Keyword.get(opts, :secrets_masked, true)
    body = "hostname #{uid}\n! #{kind} #{System.unique_integer([:positive])}\n"
    hash = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

    {:ok, revision} =
      Revision.create(
        %{
          device_uid: uid,
          source: "external_ncm",
          config_kind: kind,
          retrieved_at: captured_at,
          last_verified_at: captured_at,
          content_hash: hash,
          body: body,
          parser_version: "test-v1",
          vendor_syntax: "cisco_ios",
          config_format: "cli_text",
          transport_used: "external_ncm",
          secrets_masked: secrets_masked,
          external_revision_id: external_revision_id
        },
        actor: actor
      )

    {:ok, capture} =
      Capture.create(
        %{
          device_uid: uid,
          config_kind: kind,
          source: if(is_nil(external_revision_id), do: "direct_poll", else: "external_ncm"),
          transport_used: if(is_nil(external_revision_id), do: "ssh", else: "external_ncm"),
          config_format: "cli_text",
          secrets_masked: secrets_masked,
          external_revision_id: external_revision_id,
          revision_id: revision.id,
          captured_at: captured_at,
          changed: true
        },
        actor: actor
      )

    capture
  end

  test "returns latest per-device per-kind watermarks with secrets_masked and clears when newer capture has nil" do
    actor = SystemActor.system(:watermarks_db_test)
    suffix = System.unique_integer([:positive])
    uid_a = "sr:wm-a-#{suffix}.example.net"
    uid_b = "sr:wm-b-#{suffix}.example.net"
    uid_c = "sr:wm-c-#{suffix}.example.net"

    t1 = ~U[2027-01-01 00:01:00.000000Z]
    t2 = ~U[2027-01-01 00:02:00.000000Z]
    t3 = ~U[2027-01-01 00:03:00.000000Z]

    # Device A: running overridden by newer masked capture; startup is unmasked at t1.
    insert_capture(uid_a, :running, "1001", t1, actor, secrets_masked: false)
    insert_capture(uid_a, :running, "  1002  ", t2, actor, secrets_masked: true)
    insert_capture(uid_a, :startup, "2001", t1, actor, secrets_masked: false)

    # Device B: newer direct capture with nil external_revision_id clears older running watermark;
    # blank startup revision is omitted.
    insert_capture(uid_b, :running, "3001", t1, actor, secrets_masked: true)
    insert_capture(uid_b, :running, nil, t3, actor, secrets_masked: false)
    insert_capture(uid_b, :startup, "   ", t2, actor, secrets_masked: true)

    assert Watermarks.latest_external_revision_ids([uid_a, uid_b, uid_c]) == %{
             uid_a => %{
               "running" => %{"external_revision_id" => "1002", "secrets_masked" => true},
               "startup" => %{"external_revision_id" => "2001", "secrets_masked" => false}
             }
           }

    # Verify ProducerScheduleDispatcher projects DB watermarks into target items.
    devices = [
      %{"uid" => uid_a, "metadata" => %{"integration_id" => "opentext-nom:v1:lab:device:1"}},
      %{
        "uid" => uid_b,
        "metadata" => %{
          "integration_id" => "opentext-nom:v1:lab:device:2",
          "external_revision_ids" => %{
            "running" => %{"external_revision_id" => "stale-3001", "secrets_masked" => false}
          }
        }
      },
      %{"uid" => uid_c}
    ]

    schedule = %{
      contract: %{
        "target_input" => %{
          "entity" => "devices",
          "query_param" => "target_query",
          "fields_param" => "target_fields",
          "max_items" => 10
        }
      },
      params: %{
        "target_query" => "in:devices",
        "target_fields" => ["metadata.integration_id", "metadata.external_revision_ids"]
      }
    }

    assert {:ok, targets} =
             ProducerScheduleDispatcher.resolve_target_items(schedule,
               runner: PagedSRQLRunner.serving(devices)
             )

    [item_a, item_b, item_c] = targets["items"]

    assert item_a["fields"]["metadata.external_revision_ids"] == %{
             "running" => %{"external_revision_id" => "1002", "secrets_masked" => true},
             "startup" => %{"external_revision_id" => "2001", "secrets_masked" => false}
           }

    refute Map.has_key?(item_b["fields"], "metadata.external_revision_ids")
    refute Map.has_key?(item_c, "fields")
  end
end
