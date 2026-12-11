defmodule ServiceRadar.Edge.AddonRecordsStreamTest do
  # The stream shape is design D3 of add-addon-media-digest-and-record-relay: ADDON_RECORDS is
  # core-owned, with file storage, a 7-day default max_age and a finite max_bytes. A fake
  # JetStream API stands in for the broker; it records every request it answers.
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.AddonRecordsStream

  @seven_days_ns 7 * 24 * 60 * 60 * 1_000_000_000

  # Answers STREAM.INFO from `info` (nil = absent) and every other request with `reply`.
  defp fake_jetstream(info, reply \\ fn _subject -> {:ok, %{"did_create" => true}} end) do
    test_pid = self()

    fn subject, payload ->
      request = if payload == "", do: nil, else: Jason.decode!(payload)
      send(test_pid, {:jetstream, subject, request})

      cond do
        String.contains?(subject, ".STREAM.INFO.") and is_nil(info) ->
          {:ok, %{"error" => %{"code" => 404, "description" => "stream not found"}}}

        String.contains?(subject, ".STREAM.INFO.") ->
          {:ok, %{"config" => info, "state" => %{"bytes" => 0}}}

        true ->
          reply.(subject)
      end
    end
  end

  test "an absent stream is created with the designed shape on addons.records.>" do
    assert :ok = AddonRecordsStream.ensure(api_request: fake_jetstream(nil))

    assert_received {:jetstream, "$JS.API.STREAM.CREATE.ADDON_RECORDS", created}

    assert %{
             "name" => "ADDON_RECORDS",
             "subjects" => ["addons.records.>"],
             "storage" => "file",
             "retention" => "limits",
             "discard" => "old",
             "max_age" => @seven_days_ns,
             "max_bytes" => 1_073_741_824,
             "num_replicas" => 3
           } = created
  end

  test "a single-node server gets the stream with one replica" do
    refuse_replicas = fn subject ->
      if subject == "$JS.API.STREAM.CREATE.ADDON_RECORDS" and Process.get(:refused) == nil do
        Process.put(:refused, true)

        {:ok,
         %{
           "error" => %{
             "err_code" => 10_074,
             "description" => "replicas > 1 not supported in non-clustered mode"
           }
         }}
      else
        {:ok, %{"did_create" => true}}
      end
    end

    assert :ok = AddonRecordsStream.ensure(api_request: fake_jetstream(nil, refuse_replicas))

    assert_received {:jetstream, "$JS.API.STREAM.CREATE.ADDON_RECORDS", %{"num_replicas" => 3}}
    assert_received {:jetstream, "$JS.API.STREAM.CREATE.ADDON_RECORDS", %{"num_replicas" => 1}}
  end

  test "an existing stream is reconciled to the configured size and age without losing replicas" do
    existing = %{
      "name" => "ADDON_RECORDS",
      "subjects" => ["addons.records.>"],
      "storage" => "file",
      "retention" => "limits",
      "discard" => "old",
      "max_age" => @seven_days_ns,
      "max_bytes" => 268_435_456,
      "num_replicas" => 5
    }

    assert :ok =
             AddonRecordsStream.ensure(
               api_request: fake_jetstream(existing),
               max_bytes: 2_147_483_648,
               max_age_seconds: 86_400
             )

    assert_received {:jetstream, "$JS.API.STREAM.UPDATE.ADDON_RECORDS", updated}

    assert %{"max_bytes" => 2_147_483_648, "max_age" => 86_400_000_000_000, "num_replicas" => 5} =
             updated
  end

  test "a stream of that name capturing other subjects is a conflict, not a success" do
    foreign = %{
      "name" => "ADDON_RECORDS",
      "subjects" => ["something.else.>"],
      "num_replicas" => 1
    }

    assert {:error, {:stream_config_conflict, _description}} =
             AddonRecordsStream.ensure(api_request: fake_jetstream(foreign))

    refute_received {:jetstream, "$JS.API.STREAM.UPDATE.ADDON_RECORDS", _update}
  end
end
