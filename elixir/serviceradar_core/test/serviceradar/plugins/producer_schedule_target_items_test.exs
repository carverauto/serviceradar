defmodule ServiceRadar.Plugins.ProducerScheduleTargetItemsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.ConfigSchema
  alias ServiceRadar.Plugins.Manifest
  alias ServiceRadar.Plugins.ProducerScheduleDispatcher
  alias ServiceRadar.TestSupport.PagedSRQLRunner

  @devices [
    %{
      "uid" => "sr:00000000-0000-4000-8000-000000000001",
      "hostname" => "host01.example.com",
      "switch_port_attachment" => %{
        "switch_hostname" => "switch01.example.com",
        "port" => "gi1/0/7"
      },
      "metadata" => %{"armis_access_switch" => "switch01.example.com:gi1/0/7"}
    },
    %{
      "uid" => "sr:00000000-0000-4000-8000-000000000002",
      "hostname" => "host02.example.com"
    },
    %{"uid" => "sr:00000000-0000-4000-8000-000000000003"}
  ]

  defp schedule(params, target_input) do
    %{contract: %{"target_input" => target_input}, params: params}
  end

  @target_input %{
    "entity" => "devices",
    "query_param" => "target_query",
    "fields_param" => "target_fields",
    "max_items" => 2
  }

  test "schedules without target_input carry no target items" do
    assert {:ok, nil} =
             ProducerScheduleDispatcher.resolve_target_items(%{contract: %{}, params: %{}},
               runner: PagedSRQLRunner.serving(@devices)
             )
  end

  test "resolves the configured query and projects the requested fields" do
    params = %{
      "target_query" => "in:devices switch_port_attachment.switch_hostname:%",
      "target_fields" => ["switch_port_attachment", "metadata.armis_access_switch"]
    }

    assert {:ok, targets} =
             ProducerScheduleDispatcher.resolve_target_items(schedule(params, @target_input),
               runner: PagedSRQLRunner.serving(@devices)
             )

    assert PagedSRQLRunner.queries() == [
             "in:devices switch_port_attachment.switch_hostname:% sort:uid:asc"
           ]

    assert targets["entity"] == "devices"
    assert targets["total"] == 3
    assert targets["truncated"] == true
    assert [first, second] = targets["items"]

    assert first["uid"] == "sr:00000000-0000-4000-8000-000000000001"
    assert first["fields"]["switch_port_attachment"]["port"] == "gi1/0/7"
    assert first["fields"]["metadata.armis_access_switch"] == "switch01.example.com:gi1/0/7"
    refute Map.has_key?(second, "fields")
  end

  # The reported total is the whole match: SRQL answers a request with no limit
  # with 100 rows, so a one-page read reported at most 100 and never flagged
  # the delivered items as truncated.
  test "reports the total of a selection larger than one SRQL page" do
    devices = Enum.map(1..1_200, &%{"uid" => "sr:device:#{&1}"})
    target_input = Map.put(@target_input, "max_items", 500)

    assert {:ok, targets} =
             ProducerScheduleDispatcher.resolve_target_items(
               schedule(%{"target_query" => "in:devices"}, target_input),
               runner: PagedSRQLRunner.serving(devices)
             )

    assert targets["total"] == 1_200
    assert targets["truncated"] == true
    assert length(targets["items"]) == 500
  end

  test "a missing target query is an error, not an empty run" do
    assert {:error, :missing_target_query} =
             ProducerScheduleDispatcher.resolve_target_items(schedule(%{}, @target_input),
               runner: PagedSRQLRunner.serving(@devices)
             )
  end

  test "an invalid projected field is rejected" do
    params = %{"target_query" => "in:devices", "target_fields" => ["metadata"]}

    assert {:error, [message]} =
             ProducerScheduleDispatcher.resolve_target_items(schedule(params, @target_input),
               runner: PagedSRQLRunner.serving(@devices)
             )

    assert message =~ "invalid input field"
  end

  test "opentext-nom config.sync projects default NA identity fields and delivers up to 1000 items" do
    plugin_root = Path.expand("../../../../../go/cmd/wasm-plugins/opentext-nom", __DIR__)

    {:ok, manifest} =
      plugin_root |> Path.join("plugin.yaml") |> File.read!() |> Manifest.from_yaml()

    sync_contract =
      Enum.find(manifest.producer_schedules, &(&1["schedule_id"] == "opentext-nom.config.sync"))

    assert sync_contract["timeout_seconds"] >= 3_600
    assert sync_contract["target_input"]["max_items"] == 1_000

    devices =
      Enum.map(1..250, fn idx ->
        metadata = %{
          "integration_id" => "opentext-nom:v1:nom-lab:device:#{idx}",
          "os_name" => "Arista EOS",
          "os_version" => "4.30.1F",
          "source_metadata" => %{"instance_id" => "nom-lab", "driver_name" => "Arista EOS"}
        }

        metadata =
          if idx == 2 do
            Map.put(metadata, "external_revision_ids", %{
              "running" => "stale-from-device-metadata"
            })
          else
            metadata
          end

        %{
          "uid" =>
            "sr:00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(idx), 12, "0")}",
          "vendor" => "Arista",
          "model" => "DCS-7050SX3",
          "metadata" => metadata
        }
      end)

    first_uid = "sr:00000000-0000-4000-8000-000000000001"
    second_uid = "sr:00000000-0000-4000-8000-000000000002"
    test_pid = self()

    minimal_params = %{
      "instance_id" => "nom-lab",
      "api_url" => "https://na.example.net/nom/api/automation/v1/wrapper",
      "target_query" => "in:devices"
    }

    assert {:ok, targets} =
             ProducerScheduleDispatcher.resolve_target_items(
               %{contract: sync_contract, params: minimal_params},
               runner: PagedSRQLRunner.serving(devices),
               ncm_watermark_loader: fn uids ->
                 send(test_pid, {:watermark_uids, uids})

                 %{
                   first_uid => %{
                     "running" => %{"external_revision_id" => "2001", "secrets_masked" => true},
                     "startup" => %{"external_revision_id" => "3001", "secrets_masked" => false}
                   }
                 }
               end
             )

    assert_received {:watermark_uids, queried_uids}
    assert length(queried_uids) == 250
    assert first_uid in queried_uids
    assert second_uid in queried_uids

    assert targets["total"] == 250
    assert targets["truncated"] == false
    assert length(targets["items"]) == 250
    [first, second | _] = targets["items"]
    assert first["fields"]["metadata.integration_id"] == "opentext-nom:v1:nom-lab:device:1"
    assert first["fields"]["metadata.os_name"] == "Arista EOS"
    assert first["fields"]["metadata.source_metadata"]["driver_name"] == "Arista EOS"

    assert first["fields"]["metadata.external_revision_ids"] == %{
             "running" => %{"external_revision_id" => "2001", "secrets_masked" => true},
             "startup" => %{"external_revision_id" => "3001", "secrets_masked" => false}
           }

    refute Map.has_key?(second["fields"], "metadata.external_revision_ids")

    retrieve_contract =
      Enum.find(
        manifest.producer_schedules,
        &(&1["schedule_id"] == "opentext-nom.config.retrieve")
      )

    config_schema =
      plugin_root |> Path.join("config.schema.json") |> File.read!() |> Jason.decode!()

    for params <- [
          %{
            "instance_id" => "nom-lab",
            "api_url" => "https://na.example.net/nom/api/automation/v1/wrapper",
            "device_id" => "1001",
            "device_uid" => "sr:host01.example.com",
            "driver_name" => "Cisco IOS-XE",
            "vendor" => "Cisco",
            "model" => "C9300-48P",
            "os" => "IOS-XE 17.9"
          },
          %{
            "instance_id" => "nom-lab",
            "api_url" => "https://na.example.net/nom/api/automation/v1/wrapper",
            "devices" => [
              %{
                "device_id" => "1001",
                "device_uid" => "sr:host01.example.com",
                "driver_name" => "Arista EOS",
                "vendor" => "Arista",
                "model" => "DCS-7050SX3",
                "os" => "EOS 4.30"
              }
            ]
          }
        ] do
      assert :ok == ConfigSchema.validate_params(retrieve_contract["settings_schema"], params)
      assert :ok == ConfigSchema.validate_params(config_schema, params)
    end
  end

  test "ncm watermark loader is invoked only with delivered truncated UIDs" do
    devices = Enum.map(1..4, &%{"uid" => "sr:device:#{&1}"})
    test_pid = self()

    target_input = Map.put(@target_input, "max_items", 2)

    params = %{
      "target_query" => "in:devices",
      "target_fields" => ["metadata.external_revision_ids"]
    }

    assert {:ok, targets} =
             ProducerScheduleDispatcher.resolve_target_items(schedule(params, target_input),
               runner: PagedSRQLRunner.serving(devices),
               ncm_watermark_loader: fn uids ->
                 send(test_pid, {:watermark_uids, uids})

                 %{
                   "sr:device:1" => %{
                     "running" => %{"external_revision_id" => "901", "secrets_masked" => true}
                   }
                 }
               end
             )

    assert_received {:watermark_uids, ["sr:device:1", "sr:device:2"]}
    assert targets["total"] == 4
    assert targets["truncated"] == true
    assert [first, second] = targets["items"]

    assert first["fields"]["metadata.external_revision_ids"] == %{
             "running" => %{"external_revision_id" => "901", "secrets_masked" => true}
           }

    refute Map.has_key?(second, "fields")
  end

  test "whitespace-padded metadata.external_revision_ids field replaces stale device metadata" do
    devices = [
      %{
        "uid" => "sr:device:1",
        "metadata" => %{
          "external_revision_ids" => %{
            "running" => %{"external_revision_id" => "stale-1", "secrets_masked" => false}
          }
        }
      },
      %{
        "uid" => "sr:device:2",
        "metadata" => %{
          "external_revision_ids" => %{
            "running" => %{"external_revision_id" => "stale-2", "secrets_masked" => false}
          }
        }
      }
    ]

    params = %{
      "target_query" => "in:devices",
      "target_fields" => [" metadata.external_revision_ids "]
    }

    assert {:ok, targets} =
             ProducerScheduleDispatcher.resolve_target_items(schedule(params, @target_input),
               runner: PagedSRQLRunner.serving(devices),
               ncm_watermark_loader: fn _uids ->
                 %{
                   "sr:device:1" => %{
                     "running" => %{"external_revision_id" => "fresh-1", "secrets_masked" => true}
                   }
                 }
               end
             )

    assert [first, second] = targets["items"]

    assert first["fields"]["metadata.external_revision_ids"] == %{
             "running" => %{"external_revision_id" => "fresh-1", "secrets_masked" => true}
           }

    refute Map.has_key?(second, "fields")
  end
end
