defmodule ServiceRadar.Edge.AddonRecordsStreamTest do
  # The stream shape is design D3 of add-addon-media-digest-and-record-relay: ADDON_RECORDS is
  # core-owned, with file storage, limits retention, discard-old, a fixed 7-day max_age and a
  # finite max_bytes. A fake JetStream API stands in for the broker; it records every request
  # it answers.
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

  defp existing_stream(overrides) do
    Map.merge(
      %{
        "name" => "ADDON_RECORDS",
        "subjects" => ["addons.records.>"],
        "storage" => "file",
        "retention" => "limits",
        "discard" => "old",
        "max_age" => @seven_days_ns,
        "max_bytes" => 1_073_741_824,
        "num_replicas" => 3
      },
      overrides
    )
  end

  test "an existing stream is reconciled to the configured size and 7-day age without losing replicas" do
    existing =
      existing_stream(%{
        "max_age" => 86_400_000_000_000,
        "max_bytes" => 268_435_456,
        "num_replicas" => 5
      })

    assert :ok =
             AddonRecordsStream.ensure(
               api_request: fake_jetstream(existing),
               max_bytes: 2_147_483_648
             )

    assert_received {:jetstream, "$JS.API.STREAM.UPDATE.ADDON_RECORDS", updated}

    assert %{"max_bytes" => 2_147_483_648, "max_age" => @seven_days_ns, "num_replicas" => 5} =
             updated
  end

  test "an existing discard-new stream is reconciled to discard old" do
    existing = existing_stream(%{"discard" => "new"})

    assert :ok = AddonRecordsStream.ensure(api_request: fake_jetstream(existing))

    assert_received {:jetstream, "$JS.API.STREAM.UPDATE.ADDON_RECORDS", %{"discard" => "old"}}
  end

  test "a stream already in the designed shape is left alone" do
    assert :ok = AddonRecordsStream.ensure(api_request: fake_jetstream(existing_stream(%{})))

    refute_received {:jetstream, "$JS.API.STREAM.UPDATE.ADDON_RECORDS", _update}
  end

  for {label, overrides} <- [
        {"captures other subjects", %{"subjects" => ["something.else.>"]}},
        {"captures other subjects as well",
         %{"subjects" => ["addons.records.>", "something.else.>"]}},
        {"uses memory storage", %{"storage" => "memory"}},
        {"uses work-queue retention", %{"retention" => "workqueue"}}
      ] do
    test "a stream of that name that #{label} is a conflict and is not updated" do
      conflicting = existing_stream(unquote(Macro.escape(overrides)))

      assert {:error, {:stream_config_conflict, _description}} =
               AddonRecordsStream.ensure(api_request: fake_jetstream(conflicting))

      refute_received {:jetstream, "$JS.API.STREAM.UPDATE.ADDON_RECORDS", _update}
    end
  end
end
