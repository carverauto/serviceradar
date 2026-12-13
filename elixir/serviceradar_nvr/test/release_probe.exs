alias ServiceRadarNVR.Capacity
alias ServiceRadarNVR.Reads
alias ServiceRadarRecording.Inbox
alias ServiceRadarRecording.Spool
alias ServiceRadarRecording.Storage

{:ok, _} = Application.ensure_all_started(:serviceradar_nvr)
{:error, :bad_name} = :code.lib_dir(:serviceradar_core)
{:error, :bad_name} = :code.lib_dir(:postgrex)
{:error, :bad_name} = :code.lib_dir(:libcluster)

root = System.fetch_env!("SERVICERADAR_NVR_SPOOL_ROOT")
id = System.fetch_env!("NVR_TEST_EXPECTED_STORAGE_ID")
clock = %{clock_epoch: "synthetic-clock", timebase: 90_000, dts_source: :pts_no_reordering, utc_mapping: :unknown}
identity = %{source_id: "synthetic-camera", profile: "recording", recorder_epoch: 1, block_sequence: 0}

case System.fetch_env!("NVR_TEST_MODE") do
  "recovery_ready" ->
    {:ok, _} = Storage.initialize(root, id)
    {:ok, %{used_bytes: 0}} = ServiceRadarNVR.capacity()
    {:ok, []} = ServiceRadarNVR.list_blocks()

  "recovery_closed" ->
    {:ok, _} = Storage.open(root, id)
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.capacity()
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.start_recording(identity, clock)
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.list_blocks()
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.recover_block("missing", identity)
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.prepare_publication("missing", %{})
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.acknowledge_publication("missing", "{}")
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.deliver_publication("missing")

  "recovery_transition" ->
    {:ok, _} = Storage.initialize(root, id)
    {:ok, token, _, _} = Capacity.reserve(String.duplicate("e", 64))
    :ok = Capacity.check(token)
    path = Path.join(System.fetch_env!("TMPDIR"), "recovery.json")
    ready = File.read!(path)
    closed = String.replace(ready, "ready", "closed")
    parent = self()

    read =
      Task.async(fn ->
        Reads.run(fn ->
          send(parent, {:read_started, self()})

          receive do
            :continue -> {:ok, :synthetic_bytes}
          end
        end)
      end)

    reader =
      receive do
        {:read_started, pid} -> pid
      after
        5000 -> raise "read did not start"
      end

    File.write!(path <> ".next", closed)
    File.rename!(path <> ".next", path)
    {:error, :nvr_recovery_closed} = Capacity.check(token)
    {:error, :nvr_recovery_closed} = Capacity.next_block(token, String.duplicate("f", 64))
    send(reader, :continue)
    {:error, :nvr_recovery_closed} = Task.await(read)
    {:error, :nvr_recovery_closed} = Reads.run(fn -> raise "closed read executed" end)
    File.write!(path <> ".next", String.replace(ready, "000000000077", "000000000078"))
    File.rename!(path <> ".next", path)
    {:error, :nvr_recovery_closed} = Capacity.check(token)
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.capacity()

  mode when mode in ["storage_bootstrap", "storage_bootstrap_acknowledgement", "storage_bootstrap_evidence"] ->
    directory = System.fetch_env!("TMPDIR")
    configured = directory |> Path.join("bootstrap-reference.json") |> File.read!() |> Jason.decode!()

    reference = %{
      storage_id: configured["storage_id"],
      binding_id: configured["binding_id"],
      binding_sha256: configured["binding_sha256"]
    }

    operation =
      case mode do
        "storage_bootstrap" ->
          ServiceRadarNVR.bootstrap_storage(root, reference, File.read!(Path.join(directory, "bootstrap-input.json")))

        "storage_bootstrap_acknowledgement" ->
          ServiceRadarNVR.acknowledge_bootstrap(
            root,
            reference,
            File.read!(Path.join(directory, "bootstrap-ack-input.json"))
          )

        "storage_bootstrap_evidence" ->
          ServiceRadarNVR.bootstrap_evidence(root, reference)
      end

    result =
      case operation do
        {:ok, %{storage: storage, preparation_sha256: digest}} ->
          %{result: "installed", storage_id: storage.id, preparation_sha256: digest}

        {:ok, evidence} ->
          Map.put(evidence, :result, "observed")

        {:error, reason} ->
          %{result: "refused", reason: inspect(reason)}
      end

    if match?({:ok, _}, Storage.open(root, id)) and
         Enum.any?(
           [".bootstrap-preparation.json", ".bootstrap-acknowledgement.json"],
           &File.exists?(Path.join(root, &1))
         ) do
      {:error, :nvr_history_bootstrap_incomplete} = ServiceRadarNVR.capacity()
      {:error, :nvr_history_bootstrap_incomplete} = ServiceRadarNVR.list_blocks()
      {:error, :nvr_history_bootstrap_incomplete} = ServiceRadarNVR.start_recording(identity, clock)
    end

    File.write!(Path.join(directory, "bootstrap-result.json"), Jason.encode!(result))

  mode when mode in ["delivery_certificates", "read_certificates"] ->
    # The read listener gets its own server and client chains, so its pin
    # differs from the ingest client's.
    prefix = if mode == "read_certificates", do: "read-", else: ""
    algorithm = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

    certificates =
      :public_key.pkix_test_data(%{
        server_chain: %{root: algorithm, intermediates: [], peer: algorithm ++ [extensions: [san]]},
        client_chain: %{root: algorithm, intermediates: [], peer: algorithm}
      })

    for {name, tls} <- [
          {prefix <> "server", certificates.server_config},
          {prefix <> "client", certificates.client_config}
        ] do
      {type, key} = tls[:key]
      directory = System.fetch_env!("TMPDIR")

      File.write!(
        Path.join(directory, name <> ".pem"),
        :public_key.pem_encode([{:Certificate, tls[:cert], :not_encrypted}])
      )

      File.write!(Path.join(directory, name <> "-key.pem"), :public_key.pem_encode([{type, key, :not_encrypted}]))

      File.write!(
        Path.join(directory, name <> "-ca.pem"),
        :public_key.pem_encode(Enum.map(tls[:cacerts], &{:Certificate, &1, :not_encrypted}))
      )
    end

  "scheduler_watch" ->
    path = Path.join(System.fetch_env!("TMPDIR"), "scheduler-status.json")

    fn ->
      {:ok, status} = ServiceRadarNVR.publication_delivery_status()
      status = Map.update!(status, :last_result, &inspect/1)
      File.write!(path <> ".tmp", Jason.encode!(status))
      File.rename!(path <> ".tmp", path)
      Process.sleep(100)
    end
    |> Stream.repeatedly()
    |> Stream.run()

  "scheduler_restart" ->
    directory = System.fetch_env!("TMPDIR")

    wait = fn condition ->
      true =
        Enum.reduce_while(1..200, false, fn _, _ ->
          if condition.(),
            do: {:halt, true},
            else:
              (
                Process.sleep(50)
                {:cont, false}
              )
        end)
    end

    wait.(fn -> File.exists?(Path.join(directory, "request-started")) end)
    coordinator = Process.whereis(ServiceRadarNVR.PublicationScheduler)
    capacity = Process.whereis(Capacity)
    Process.exit(coordinator, :kill)

    wait.(fn ->
      case ServiceRadarNVR.publication_delivery_status() do
        {:ok, %{last_result: {:error, :nvr_delivery_capacity}, active?: false}} -> true
        _ -> false
      end
    end)

    ^capacity = Process.whereis(Capacity)
    true = Process.whereis(ServiceRadarNVR.PublicationScheduler) != coordinator
    File.write!(Path.join(directory, "scheduler-restarted"), "ready")
    block_id = System.fetch_env!("NVR_TEST_BLOCK_ID")
    wait.(fn -> File.exists?(Path.join([root, block_id, "publication-ack.json"])) end)

    wait.(fn ->
      {:ok, status} = ServiceRadarNVR.publication_delivery_status()
      status.steps >= 2 and status.failures == 0
    end)

  "delivery" ->
    {:error, :nvr_scheduler_unavailable} = ServiceRadarNVR.publication_delivery_status()
    result = ServiceRadarNVR.deliver_publication(System.fetch_env!("NVR_TEST_BLOCK_ID"))

    bytes =
      case result do
        {:ok, bytes} -> bytes
        {:error, reason} -> inspect(reason)
      end

    File.write!(System.fetch_env!("NVR_TEST_MP4") <> ".delivery", bytes)

  "delivery_ca_replacement" ->
    block_id = System.fetch_env!("NVR_TEST_BLOCK_ID")
    {:ok, _} = ServiceRadarNVR.deliver_publication(block_id)
    config = "SERVICERADAR_NVR_PUBLICATION_CONFIG_FILE" |> System.fetch_env!() |> File.read!() |> Jason.decode!()

    %{cert: replacement} =
      :public_key.pkix_test_root_cert(~c"Synthetic Replacement CA", digest: :sha256, key: {:namedCurve, :secp256r1})

    File.write!(config["ca_file"], :public_key.pem_encode([{:Certificate, replacement, :not_encrypted}]))
    {:error, reason} = ServiceRadarNVR.deliver_publication(block_id)
    File.write!(System.fetch_env!("NVR_TEST_MP4") <> ".delivery", "ok " <> inspect(reason))

  "delivery_caller_loss" ->
    block_id = System.fetch_env!("NVR_TEST_BLOCK_ID")
    caller = spawn(fn -> ServiceRadarNVR.deliver_publication(block_id) end)
    marker = Path.join(System.fetch_env!("TMPDIR"), "request-started")

    true =
      Enum.reduce_while(1..500, false, fn _, _ ->
        if File.exists?(marker),
          do: {:halt, true},
          else:
            (
              Process.sleep(10)
              {:cont, false}
            )
      end)

    [task] = Task.Supervisor.children(ServiceRadarNVR.DeliveryTasks)
    monitor = Process.monitor(task)
    # Suspend the actual socket owner to distinguish its absolute lifetime from
    # a receive timeout or its caller's lifetime. No production clock seam.
    true = :erlang.suspend_process(task)
    Process.exit(caller, :kill)
    {:error, :nvr_delivery_capacity} = ServiceRadarNVR.deliver_publication(block_id)
    {:ok, _} = ServiceRadarNVR.publication_intent(block_id)
    {:ok, worker, inbox} = ServiceRadarNVR.start_recording(%{identity | source_id: "synthetic-delivery"}, clock)
    aud = <<0, 0, 0, 1, 9>>
    [<<>> | units] = :binary.split(File.read!(System.fetch_env!("NVR_TEST_H264")), aud, [:global])

    for {payload, index} <- Enum.with_index(units) do
      sequence = index + 1

      :ok =
        Inbox.offer(inbox, %{
          payload: aud <> payload,
          pts: 90_000 + index * 6_000,
          dts: 90_000 + index * 6_000,
          sequence: sequence,
          codec: "h264",
          payload_format: "annexb",
          media_ingest_id: inbox.media_ingest_id
        })

      %{last_sequence: ^sequence} = ServiceRadarNVR.status(worker)
    end

    :ok = Inbox.finish(inbox)

    receive do
      {:nvr_recording, ^worker, {:ok, %{snapshot: snapshot}}} ->
        true = snapshot.sealed?
        File.write!(System.fetch_env!("NVR_TEST_RECEIPT"), snapshot.directory)
    after
      5_000 -> raise "recording stalled behind delivery"
    end

    receive do
      {:DOWN, ^monitor, :process, ^task, {:shutdown, :nvr_delivery_timeout}} -> :ok
    after
      31_000 -> raise "delivery survived its own deadline"
    end

    # Admission is released, and retrying the original intent remains safe.
    {:ok, _} = ServiceRadarNVR.deliver_publication(block_id)

  mode when mode in ["record", "interrupted"] ->
    # Admission must not initialize an unprovisioned volume.
    {:error, :storage_identity_missing} = ServiceRadarNVR.start_recording(identity, clock)
    {:error, :storage_identity_missing} = ServiceRadarNVR.list_blocks()
    {:error, :storage_identity_missing} = ServiceRadarNVR.recover_block("missing", identity)
    false = File.exists?(Path.join(root, ".storage-id"))
    {:ok, _} = Storage.initialize(root, id)
    {:ok, worker, inbox} = ServiceRadarNVR.start_recording(identity, clock)
    {:error, {:already_started, ^worker}} = ServiceRadarNVR.start_recording(identity, clock)
    {:ok, other, _} = ServiceRadarNVR.start_recording(%{identity | source_id: "synthetic-camera-2"}, clock)
    {:error, :max_children} = ServiceRadarNVR.start_recording(%{identity | source_id: "synthetic-camera-3"}, clock)
    :ok = ServiceRadarNVR.stop(other)

    aud = <<0, 0, 0, 1, 9>>
    [<<>> | units] = :binary.split(File.read!(System.fetch_env!("NVR_TEST_H264")), aud, [:global])
    75 = length(units)

    for {payload, index} <- Enum.with_index(units) do
      sequence = index + 1

      :ok =
        Inbox.offer(inbox, %{
          payload: aud <> payload,
          pts: 90_000 + index * 6_000,
          dts: 90_000 + index * 6_000,
          sequence: sequence,
          codec: "h264",
          payload_format: "annexb",
          media_ingest_id: inbox.media_ingest_id
        })

      %{last_sequence: ^sequence} = ServiceRadarNVR.status(worker)
    end

    if mode == "interrupted" do
      # Exit the VM without finishing the inbox or running worker termination.
      IO.puts("NVR_RELEASE_PROBE_OK")
      System.halt(0)
    end

    monitor = Process.monitor(worker)
    :ok = Inbox.finish(inbox)

    receive do
      {:nvr_recording, ^worker, {:ok, %{snapshot: snapshot}}} ->
        true = snapshot.sealed?
        true = snapshot.high_water > 0

        File.write!(
          System.fetch_env!("NVR_TEST_RECEIPT"),
          Jason.encode!(%{
            directory: snapshot.directory,
            identity: snapshot.identity,
            block_bytes: ServiceRadarNVR.capacity() |> elem(1) |> Map.fetch!(:block_bytes)
          })
        )
    after
      10_000 -> raise "missing sealed local receipt"
    end

    receive do
      {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok
    after
      5_000 -> raise "recording worker did not retire"
    end

    {:error, :recording_closed} = Inbox.usable(inbox)

    # Same VM: the released block's retained bytes, not its reservation, are charged.
    {:ok, %{used_bytes: retained, reservations: 0, reserved_bytes: 0, block_bytes: block} = usage} =
      ServiceRadarNVR.capacity()

    true = retained > 0
    70_144 = usage.publication_reserved_bytes
    70_144 = usage.publication_block_bytes
    needed = block + 2 * 70_144
    roomy = %{usage | available_bytes: usage.reserve_bytes + needed}
    :ok = Capacity.admission(%{roomy | max_spool_bytes: retained + needed})
    {:error, :nvr_spool_budget_exhausted} = Capacity.admission(%{roomy | max_spool_bytes: retained + needed - 1})
    {:error, :nvr_spool_budget_exhausted} = Capacity.admission(%{roomy | max_spool_bytes: block})

    # Admitted exactly at the physical boundary, the worker may write its whole
    # block while leaving both blocks' publication records and the physical floor.
    floor = usage.reserve_bytes + 2 * 70_144
    {:error, :nvr_storage_pressure} = Capacity.admission(%{roomy | available_bytes: floor + block - 1})

    for written <- [0, 1, div(block, 2), block] do
      :ok = Capacity.writable(floor + block - written, floor)
    end

    {:error, :nvr_storage_pressure} = Capacity.writable(floor - 1, floor)
    {:error, :nvr_storage_pressure} = Capacity.writable(0, floor)

  "publication_headroom" ->
    {:ok, %{publication_reserved_bytes: 70_144}} = ServiceRadarNVR.capacity()

    {:error, :nvr_spool_budget_exhausted} =
      ServiceRadarNVR.start_recording(%{identity | source_id: "synthetic-next-camera"}, clock)

  "publication_headroom_released" ->
    {:ok, %{publication_reserved_bytes: 4_096}} = ServiceRadarNVR.capacity()
    {:ok, worker, _} = ServiceRadarNVR.start_recording(%{identity | source_id: "synthetic-next-camera"}, clock)
    {:ok, %{publication_reserved_bytes: 74_240}} = ServiceRadarNVR.capacity()
    :ok = ServiceRadarNVR.stop(worker)

  mode
  when mode in [
         "publication_prepare",
         "publication_retry",
         "publication_budget",
         "publication_pressure",
         "publication_error"
       ] ->
    {:ok, [block_id]} = ServiceRadarNVR.list_blocks()

    reference = %{
      operation_id: "00000000-0000-4000-8000-000000000021",
      recording_block_id: "00000000-0000-4000-8000-000000000022",
      descriptor_sha256: System.fetch_env!("NVR_TEST_DESCRIPTOR_SHA256")
    }

    path = Path.join([root, block_id, "publication.json"])

    case mode do
      "publication_prepare" ->
        {:ok, %{used_bytes: before_bytes}} = ServiceRadarNVR.capacity()
        {:error, :enoent} = ServiceRadarNVR.publication_intent(block_id)
        {:error, :invalid_publication_reference} = ServiceRadarNVR.prepare_publication(block_id, %{})

        {:error, :descriptor_digest_mismatch} =
          ServiceRadarNVR.prepare_publication(block_id, %{reference | descriptor_sha256: String.duplicate("0", 64)})

        false = File.exists?(path)

        # Publication of a sealed block is allowed while another recording is active.
        {:ok, worker, _} = ServiceRadarNVR.start_recording(%{identity | block_sequence: 1}, clock)
        {:ok, bytes} = ServiceRadarNVR.prepare_publication(block_id, reference)
        true = Process.alive?(worker)
        monitor = Process.monitor(worker)
        :ok = ServiceRadarNVR.stop(worker)

        receive do
          {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok
        after
          5_000 -> raise "writer did not stop"
        end

        {:ok, ^bytes} = ServiceRadarNVR.prepare_publication(block_id, reference)
        {:ok, ^bytes} = ServiceRadarNVR.prepare_publication(block_id, reference)
        {:ok, ^bytes} = ServiceRadarNVR.publication_intent(block_id)
        ^bytes = File.read!(path)
        {:ok, %{used_bytes: after_bytes, publication_reserved_bytes: 4_608}} = ServiceRadarNVR.capacity()
        true = after_bytes == before_bytes + byte_size(bytes)

        for key <- [:operation_id, :recording_block_id] do
          {:error, :publication_intent_conflict} =
            ServiceRadarNVR.prepare_publication(
              block_id,
              Map.put(reference, key, "00000000-0000-4000-8000-000000000023")
            )

          ^bytes = File.read!(path)
        end

      "publication_retry" ->
        bytes = File.read!(path)
        {:ok, ^bytes} = ServiceRadarNVR.publication_intent(block_id)
        {:ok, ^bytes} = ServiceRadarNVR.prepare_publication(block_id, reference)
        {:ok, descriptor} = ServiceRadarNVR.block_descriptor(block_id)
        %{"descriptor" => document} = Jason.decode!(bytes)
        ^document = Jason.decode!(descriptor)

      "publication_budget" ->
        {:error, :nvr_spool_budget_exhausted} = ServiceRadarNVR.prepare_publication(block_id, reference)
        false = File.exists?(path)

      "publication_pressure" ->
        {:error, :nvr_storage_pressure} = ServiceRadarNVR.prepare_publication(block_id, reference)
        false = File.exists?(path)

      "publication_error" ->
        {:error, _} = ServiceRadarNVR.publication_intent(block_id)
        {:error, _} = ServiceRadarNVR.prepare_publication(block_id, reference)
    end

  mode
  when mode in [
         "publication_ack_store",
         "publication_ack_retry",
         "publication_ack_error",
         "publication_ack_input_error",
         "publication_ack_budget",
         "publication_ack_pressure"
       ] ->
    block_id = System.fetch_env!("NVR_TEST_BLOCK_ID")
    bytes = File.read!(System.fetch_env!("NVR_TEST_ACK"))
    path = Path.join([root, block_id, "publication-ack.json"])

    case mode do
      "publication_ack_store" ->
        {:error, :enoent} = ServiceRadarNVR.publication_acknowledgement(block_id)
        {:ok, %{used_bytes: before_bytes}} = ServiceRadarNVR.capacity()
        {:ok, ^bytes} = ServiceRadarNVR.acknowledge_publication(block_id, bytes)
        {:ok, ^bytes} = ServiceRadarNVR.publication_acknowledgement(block_id)
        {:ok, %{used_bytes: after_bytes, publication_reserved_bytes: 4_096}} = ServiceRadarNVR.capacity()
        true = after_bytes == before_bytes + byte_size(bytes)

      "publication_ack_retry" ->
        {:ok, ^bytes} = ServiceRadarNVR.publication_acknowledgement(block_id)
        {:ok, ^bytes} = ServiceRadarNVR.acknowledge_publication(block_id, bytes)

      "publication_ack_error" ->
        {:error, _} = ServiceRadarNVR.publication_acknowledgement(block_id)
        {:error, _} = ServiceRadarNVR.acknowledge_publication(block_id, bytes)

      "publication_ack_input_error" ->
        {:error, :invalid_publication_acknowledgement} = ServiceRadarNVR.acknowledge_publication(block_id, bytes)

      "publication_ack_budget" ->
        {:error, :nvr_spool_budget_exhausted} = ServiceRadarNVR.acknowledge_publication(block_id, bytes)
        false = File.exists?(path)

      "publication_ack_pressure" ->
        {:error, :nvr_storage_pressure} = ServiceRadarNVR.acknowledge_publication(block_id, bytes)
        false = File.exists?(path)
    end

  "publication_page_setup" ->
    {:ok, [pending, accepted, _unprepared]} = ServiceRadarNVR.list_blocks()

    for {block_id, index} <- Enum.with_index([pending, accepted], 1) do
      {:ok, descriptor} = ServiceRadarNVR.block_descriptor(block_id)

      reference = %{
        operation_id: "00000000-0000-4000-8000-00000000003#{index}",
        recording_block_id: "00000000-0000-4000-8000-00000000004#{index}",
        descriptor_sha256: Base.encode16(:crypto.hash(:sha256, descriptor), case: :lower)
      }

      {:ok, intent} = ServiceRadarNVR.prepare_publication(block_id, reference)

      if block_id == accepted do
        {:ok, ack} = ServiceRadarRecordingMetadata.LocalPublicationAcknowledgement.encode(intent)
        {:ok, ^ack} = ServiceRadarNVR.acknowledge_publication(block_id, ack)
      end
    end

  "publication_page" ->
    {:ok, block_ids} = ServiceRadarNVR.list_blocks()
    [first | _] = block_ids

    {:ok, %{storage_id: ^id, entries: [%{block_id: ^first}], next_cursor: cursor}} =
      ServiceRadarNVR.publication_page()

    %{storage_id: ^id, after_block_id: ^first} = cursor
    File.write!(System.fetch_env!("NVR_TEST_RECEIPT"), Jason.encode!(cursor))

    for limit <- [0, -1, 17, "1", nil] do
      {:error, :invalid_publication_page_limit} = ServiceRadarNVR.publication_page(nil, limit)
    end

    for invalid <- ["../outside", %{}, %{cursor | after_block_id: "../outside"}] do
      {:error, :invalid_publication_cursor} = ServiceRadarNVR.publication_page(invalid)
    end

    {:error, :publication_cursor_storage_mismatch} =
      ServiceRadarNVR.publication_page(%{cursor | storage_id: "00000000-0000-4000-8000-000000000099"})

    walk = fn walk, cursor, entries ->
      {:ok, %{storage_id: ^id, entries: [entry], next_cursor: next}} = ServiceRadarNVR.publication_page(cursor)
      if next, do: walk.(walk, next, [entry | entries]), else: Enum.reverse([entry | entries])
    end

    entries = walk.(walk, nil, [])
    ^block_ids = Enum.map(entries, & &1.block_id)
    {:ok, %{entries: ^entries, next_cursor: nil}} = ServiceRadarNVR.publication_page(nil, 16)
    end_cursor = %{storage_id: id, after_block_id: List.last(block_ids)}
    {:ok, %{entries: [], next_cursor: nil}} = ServiceRadarNVR.publication_page(end_cursor)

    output =
      Enum.map(entries, fn
        %{reason: reason} = entry -> %{entry | reason: inspect(reason)}
        entry -> entry
      end)

    File.write!(System.fetch_env!("NVR_TEST_MP4") <> ".pages.json", Jason.encode!(output))

  "publication_page_resume" ->
    %{"storage_id" => storage_id, "after_block_id" => after_id} =
      Jason.decode!(File.read!(System.fetch_env!("NVR_TEST_RECEIPT")))

    {:ok, [_first | remaining]} = ServiceRadarNVR.list_blocks()

    {:ok, %{entries: entries, next_cursor: nil}} =
      ServiceRadarNVR.publication_page(%{storage_id: storage_id, after_block_id: after_id}, 16)

    ^remaining = Enum.map(entries, & &1.block_id)

  "publication_concurrent" ->
    block_id = System.fetch_env!("NVR_TEST_BLOCK_ID")

    reference = %{
      operation_id: "00000000-0000-4000-8000-000000000021",
      recording_block_id: "00000000-0000-4000-8000-000000000022",
      descriptor_sha256: System.fetch_env!("NVR_TEST_DESCRIPTOR_SHA256")
    }

    parent = self()

    # OTP debug events let the test pause the real task while it waits for its
    # reservation call. No fake filesystem, clock or production injection hook.
    pause = fn operation, hold ->
      hook = fn
        _, {:in, {:"$gen_call", {caller, _}, _}}, _ ->
          if caller in Task.Supervisor.children(ServiceRadarNVR.PublicationTasks) do
            send(parent, {:publication_waiting, caller})

            receive do
              {:publication_paused, ^caller} -> :done
            after
              10_000 -> raise "publication pause handshake failed"
            end
          else
            :waiting
          end

        state, _, _ ->
          state
      end

      :ok = :sys.install(Capacity, {hook, :waiting})
      caller = spawn(fn -> send(parent, {:publication_finished, self(), operation.()}) end)

      receive do
        {:publication_waiting, task} ->
          hold.(task)
          send(Capacity, {:publication_paused, task})
          {caller, task}
      after
        5_000 -> raise "publication did not reach reservation"
      end
    end

    suspend = fn task -> true = :erlang.suspend_process(task) end
    {publisher, task} = pause.(fn -> ServiceRadarNVR.prepare_publication(block_id, reference) end, suspend)
    {:ok, %{publication_operations: 1, publication_write_reserved_bytes: pending}} = ServiceRadarNVR.capacity()
    true = pending > 0
    {:ok, %{publication_reserved_bytes: total}} = ServiceRadarNVR.capacity()
    true = total == 70_144 + pending
    {:error, :nvr_publication_capacity} = ServiceRadarNVR.prepare_publication(block_id, reference)
    {:error, :block_active} = ServiceRadarNVR.recover_block(block_id, identity)
    false = File.exists?(Path.join([root, block_id, "publication.json"]))

    # A stalled metadata write must not block admission, frame checks or rotation.
    {:ok, worker, inbox} = ServiceRadarNVR.start_recording(%{identity | source_id: "synthetic-concurrent"}, clock)
    aud = <<0, 0, 0, 1, 9>>
    [<<>> | units] = :binary.split(File.read!(System.fetch_env!("NVR_TEST_H264")), aud, [:global])
    510 = length(units)

    for {payload, index} <- Enum.with_index(units) do
      sequence = index + 1

      :ok =
        Inbox.offer(inbox, %{
          payload: aud <> payload,
          pts: 90_000 + index * 6_000,
          dts: 90_000 + index * 6_000,
          sequence: sequence,
          codec: "h264",
          payload_format: "annexb",
          media_ingest_id: inbox.media_ingest_id
        })

      %{last_sequence: ^sequence} = ServiceRadarNVR.status(worker)
    end

    %{block_sequence: 1} = ServiceRadarNVR.status(worker)
    {:ok, %{publication_operations: 1, publication_write_reserved_bytes: ^pending}} = ServiceRadarNVR.capacity()
    true = :erlang.resume_process(task)

    intent =
      receive do
        {:publication_finished, ^publisher, {:ok, bytes}} -> bytes
      after
        5_000 -> raise "publication did not finish"
      end

    {:ok, ack} = ServiceRadarRecordingMetadata.LocalPublicationAcknowledgement.encode(intent)
    {:ok, ^ack} = ServiceRadarNVR.acknowledge_publication(block_id, ack)
    {:ok, %{publication_operations: 0, publication_write_reserved_bytes: 0}} = ServiceRadarNVR.capacity()
    # The task's DOWN may reach the observer before the capacity owner.
    wait = fn wait, attempts ->
      if attempts == 0, do: raise("publication capacity did not recover")

      case ServiceRadarNVR.acknowledge_publication(block_id, ack) do
        {:ok, ^ack} ->
          :ok

        {:error, reason} when reason in [:nvr_publication_capacity, :nvr_publication_unavailable] ->
          Process.sleep(10)
          wait.(wait, attempts - 1)

        other ->
          raise "unexpected publication recovery: #{inspect(other)}"
      end
    end

    # A reservation reply delayed past GenServer's default call timeout is
    # bounded by the task deadline, not a shorter internal timer.
    delay = fn _task -> Process.sleep(6_000) end
    {slow_caller, _slow_task} = pause.(fn -> ServiceRadarNVR.acknowledge_publication(block_id, ack) end, delay)

    receive do
      {:publication_finished, ^slow_caller, {:ok, ^ack}} -> :ok
      {:publication_finished, ^slow_caller, other} -> raise "delayed reservation failed: #{inspect(other)}"
    after
      30_000 -> raise "delayed reservation did not finish"
    end

    # Failure of the independent publication supervisor must not retire capture.
    {failed_caller, failed_task} = pause.(fn -> ServiceRadarNVR.acknowledge_publication(block_id, ack) end, suspend)
    task_monitor = Process.monitor(failed_task)
    Process.exit(Process.whereis(ServiceRadarNVR.PublicationTasks), :kill)

    receive do
      {:DOWN, ^task_monitor, :process, ^failed_task, _} -> :ok
    after
      5_000 -> raise "publication supervisor left its task alive"
    end

    receive do
      {:publication_finished, ^failed_caller, {:error, :nvr_publication_unavailable}} -> :ok
    after
      5_000 -> raise "publication failure was not returned"
    end

    %{last_sequence: 510, block_sequence: 1} = ServiceRadarNVR.status(worker)
    :ok = wait.(wait, 100)
    :ok = Inbox.finish(inbox)

    collect = fn collect, paths ->
      receive do
        {:nvr_block_sealed, ^worker, %{snapshot: snapshot}} -> collect.(collect, [snapshot.directory | paths])
        {:nvr_recording, ^worker, {:ok, %{snapshot: snapshot}}} -> Enum.reverse([snapshot.directory | paths])
      after
        5_000 -> raise "concurrent recording failed to seal"
      end
    end

    [_, _, _] = paths = collect.(collect, [])
    File.write!(System.fetch_env!("NVR_TEST_RECEIPT"), Jason.encode!(paths))

    # Caller loss does not remove the task deadline or free its admission slot.
    {orphan, abandoned} = pause.(fn -> ServiceRadarNVR.acknowledge_publication(block_id, ack) end, suspend)
    monitor = Process.monitor(abandoned)
    Process.exit(orphan, :kill)
    {:error, :nvr_publication_capacity} = ServiceRadarNVR.prepare_publication(block_id, reference)

    receive do
      {:DOWN, ^monitor, :process, ^abandoned, {:shutdown, :nvr_publication_timeout}} -> :ok
    after
      32_000 -> raise "abandoned publication survived its deadline"
    end

    :ok = wait.(wait, 100)
    {:ok, ^intent} = ServiceRadarNVR.publication_intent(block_id)
    {:ok, ^ack} = ServiceRadarNVR.publication_acknowledgement(block_id)
    {_caller, retiring_task} = pause.(fn -> ServiceRadarNVR.acknowledge_publication(block_id, ack) end, suspend)
    retiring_monitor = Process.monitor(retiring_task)
    Process.exit(Process.whereis(Capacity), :kill)

    receive do
      {:DOWN, ^retiring_monitor, :process, ^retiring_task, _} -> :ok
    after
      5_000 -> raise "lost capacity accounting left publication work alive"
    end

  "publication_storage_binding" ->
    # Preparation is the first API call in this VM: it must retain the opened
    # handle even on an exact retry, rather than silently reopening replacement.
    block_id = System.fetch_env!("NVR_TEST_BLOCK_ID")

    reference = %{
      operation_id: "00000000-0000-4000-8000-000000000021",
      recording_block_id: "00000000-0000-4000-8000-000000000022",
      descriptor_sha256: System.fetch_env!("NVR_TEST_DESCRIPTOR_SHA256")
    }

    {:ok, _} = ServiceRadarNVR.prepare_publication(block_id, reference)
    marker = Path.join(root, ".storage-id")
    replacement = marker <> ".replacement"
    File.write!(replacement, File.read!(marker))
    File.chmod!(replacement, 0o600)
    File.rename!(replacement, marker)
    {:error, :storage_changed} = ServiceRadarNVR.prepare_publication(block_id, reference)

  "recover" ->
    %{"directory" => directory, "identity" => retained_identity} =
      Jason.decode!(File.read!(System.fetch_env!("NVR_TEST_RECEIPT")))

    # The new process must count retained media before reserving another block.
    # Python configured exactly one full-block budget: it would fit if empty.
    {:error, :nvr_spool_budget_exhausted} =
      ServiceRadarNVR.start_recording(%{identity | block_sequence: 1}, clock)

    {:ok, storage} = Storage.open(root, id)
    {:ok, spool} = Spool.recover(storage, directory, retained_identity)
    snapshot = Spool.snapshot(spool)
    true = snapshot.sealed?
    {:ok, init} = Spool.read_init(snapshot)

    media =
      Enum.map(snapshot.entries, fn entry ->
        {:ok, bytes} = Spool.read_fragment(snapshot, entry["sequence"])
        bytes
      end)

    File.write!(System.fetch_env!("NVR_TEST_MP4"), [init | media])

  mode when mode in ["rotation", "rotation_budget"] ->
    {:ok, _} = Storage.initialize(root, id)
    {:ok, %{block_bytes: block_bytes}} = ServiceRadarNVR.capacity()
    {:ok, worker, inbox} = ServiceRadarNVR.start_recording(identity, clock)
    monitor = Process.monitor(worker)
    aud = <<0, 0, 0, 1, 9>>
    [<<>> | units] = :binary.split(File.read!(System.fetch_env!("NVR_TEST_H264")), aud, [:global])
    510 = length(units)

    pushed =
      Enum.reduce_while(Enum.with_index(units), :ok, fn {payload, index}, :ok ->
        sequence = index + 1

        try do
          :ok =
            Inbox.offer(inbox, %{
              payload: aud <> payload,
              pts: 90_000 + index * 6_000,
              dts: 90_000 + index * 6_000,
              sequence: sequence,
              codec: "h264",
              payload_format: "annexb",
              media_ingest_id: inbox.media_ingest_id
            })

          %{last_sequence: ^sequence} = ServiceRadarNVR.status(worker)
          {:cont, :ok}
        catch
          :exit, _ -> {:halt, :stopped}
        end
      end)

    if mode == "rotation" do
      :ok = pushed
      :ok = Inbox.finish(inbox)
    end

    collect = fn collect, blocks ->
      receive do
        {:nvr_block_sealed, ^worker, %{snapshot: snapshot}} ->
          true = snapshot.sealed?
          collect.(collect, [snapshot | blocks])

        {:nvr_recording, ^worker, {:ok, %{snapshot: snapshot}}} when mode == "rotation" ->
          Enum.reverse([snapshot | blocks])

        {:nvr_recording, ^worker, {:error, :nvr_spool_budget_exhausted}} when mode == "rotation_budget" ->
          Enum.reverse(blocks)
      after
        10_000 -> raise "missing rotation result"
      end
    end

    blocks = collect.(collect, [])
    # Python states the layout its SERVICERADAR_NVR_MAX_BLOCK_FRAGMENTS must produce.
    rotation = Jason.decode!(System.fetch_env!("NVR_TEST_ROTATION_FRAGMENTS"))
    expected_fragments = if mode == "rotation", do: rotation, else: Enum.take(rotation, 1)
    ^expected_fragments = Enum.map(blocks, &length(&1.entries))
    expected_sequences = Enum.with_index(expected_fragments, fn _fragments, sequence -> sequence end)
    ^expected_sequences = Enum.map(blocks, & &1.identity["block_sequence"])
    true = Enum.all?(blocks, & &1.sealed?)
    expected_clock = Jason.decode!(Jason.encode!(clock))
    true = Enum.all?(blocks, &(&1.identity["clock"] == expected_clock))

    for [previous, next] <- blocks |> Enum.flat_map(& &1.entries) |> Enum.chunk_every(2, 1, :discard) do
      true = previous["start_ns"] + previous["duration_ns"] == next["start_ns"]
    end

    receive do
      {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok
    after
      5_000 -> raise "rotating worker did not retire"
    end

    {:error, :recording_closed} = Inbox.usable(inbox)

    {:ok, %{reservations: 0, publication_reserved_bytes: pending}} = ServiceRadarNVR.capacity()
    true = pending == length(blocks) * 70_144

    File.write!(
      System.fetch_env!("NVR_TEST_RECEIPT"),
      Jason.encode!(%{block_bytes: block_bytes, blocks: Enum.map(blocks, &Map.take(&1, [:directory, :identity]))})
    )

  "discover_rotation" ->
    # Restarted discovery has no notification, receipt file or expected identity.
    {:ok, block_ids} = ServiceRadarNVR.list_blocks()
    false = block_ids == []
    {:ok, %{publication_reserved_bytes: pending}} = ServiceRadarNVR.capacity()
    true = pending == length(block_ids) * 70_144
    {:error, :invalid_block_id} = ServiceRadarNVR.sealed_block("../outside")

    blocks =
      Enum.map(block_ids, fn block_id ->
        {:ok, descriptor} = ServiceRadarNVR.block_descriptor(block_id)
        digest = Base.encode16(:crypto.hash(:sha256, descriptor), case: :lower)
        %{id: block_id, descriptor: descriptor, metadata: Jason.decode!(descriptor), digest: digest}
      end)

    for {block, index} <- blocks |> Enum.sort_by(& &1.metadata["identity"]["block_sequence"]) |> Enum.with_index() do
      {:ok, init} = ServiceRadarNVR.read_block(block.id, block.digest, :init)

      media =
        Enum.map(block.metadata["fragments"], fn entry ->
          {:ok, bytes} = ServiceRadarNVR.read_block(block.id, block.digest, {:fragment, entry["sequence"]})
          bytes
        end)

      File.write!(System.fetch_env!("NVR_TEST_MP4") <> ".#{index}", [init | media])
      File.write!(System.fetch_env!("NVR_TEST_MP4") <> ".#{index}.json", block.descriptor)
    end

    [block | _] = blocks
    wrong_digest = String.duplicate("0", 64)

    for selector <- [:init, {:fragment, 0}] do
      {:error, :descriptor_digest_mismatch} = ServiceRadarNVR.read_block(block.id, wrong_digest, selector)

      for invalid <- [nil, <<0::256>>, String.duplicate("0", 63), String.duplicate("A", 64), block.digest <> "\n"] do
        {:error, :invalid_descriptor_digest} = ServiceRadarNVR.read_block(block.id, invalid, selector)
      end
    end

    for selector <- [:media, {:fragment, -1}, {:fragment, "0"}, {:range, 0, 1}, "../outside"] do
      {:error, :invalid_media_selector} = ServiceRadarNVR.read_block(block.id, block.digest, selector)
    end

    {:error, :not_readable} =
      ServiceRadarNVR.read_block(block.id, block.digest, {:fragment, length(block.metadata["fragments"])})

    {:error, :invalid_block_id} = ServiceRadarNVR.read_block("../outside", block.digest, :init)

  "recover_interrupted" ->
    {:ok, [block_id]} = ServiceRadarNVR.list_blocks()
    expected = Map.put(identity, :clock, clock)
    directory = Path.join(root, block_id)
    read_files = fn -> Map.new(File.ls!(directory), &{&1, File.read!(Path.join(directory, &1))}) end
    before = read_files.()

    # A second interrupted block stopped before its first fragment was committed.
    {:ok, storage} = Storage.open(root, id)
    empty = Map.merge(expected, %{source_id: "synthetic-empty", block_sequence: 2})
    {:ok, %{directory: empty_directory}} = Spool.create(storage, empty, "synthetic init")
    empty_id = Path.basename(empty_directory)

    # An opened volume that disappears is unavailable storage, not a missing block.
    File.rename!(root, root <> ".detached")
    {:error, :enoent} = ServiceRadarNVR.recover_block(block_id, expected)
    File.rename!(root <> ".detached", root)

    # A recording into another block goes on throughout.
    other = %{identity | source_id: "synthetic-other", block_sequence: 1}
    {:ok, worker, inbox} = ServiceRadarNVR.start_recording(other, clock)
    {:ok, %{reservations: 1}} = ServiceRadarNVR.capacity()
    {:error, :identity_or_header_mismatch} = ServiceRadarNVR.recover_block(block_id, %{expected | recorder_epoch: 2})
    {:error, :invalid_block_id} = ServiceRadarNVR.recover_block("../outside", expected)
    ^before = read_files.()

    parent = self()

    # Hold the real recovery task at the first file call that matches.
    pause_recovery = fn operation, hold_at? ->
      hook = fn
        _, {:in, {:"$gen_call", {caller, _}, request}}, _ ->
          if hold_at?.(request) and caller in Task.Supervisor.children(ServiceRadarNVR.RecoveryTasks) do
            send(parent, {:recovery_waiting, caller})

            receive do
              {:recovery_paused, ^caller} -> :done
            after
              10_000 -> raise "recovery pause handshake failed"
            end
          else
            :waiting
          end

        state, _, _ ->
          state
      end

      :ok = :sys.install(:file_server_2, {hook, :waiting})
      caller = spawn(fn -> send(parent, {:recovery_finished, self(), operation.()}) end)

      receive do
        {:recovery_waiting, task} ->
          true = :erlang.suspend_process(task)
          send(:file_server_2, {:recovery_paused, task})
          {caller, task}
      after
        5_000 -> raise "recovery did not start"
      end
    end

    recovery_result = fn caller ->
      receive do
        {:recovery_finished, ^caller, result} -> result
      after
        29_000 -> raise "recovery did not finish"
      end
    end

    recover = fn -> ServiceRadarNVR.recover_block(block_id, expected) end
    any_call = fn _request -> true end
    {caller, task} = pause_recovery.(recover, any_call)
    Process.exit(task, :kill)
    {:error, :nvr_recovery_unavailable} = recovery_result.(caller)
    ^before = read_files.()

    aud = <<0, 0, 0, 1, 9>>
    [<<>> | units] = :binary.split(File.read!(System.fetch_env!("NVR_TEST_H264")), aud, [:global])

    offer = fn units ->
      for {payload, index} <- units do
        sequence = index + 1

        :ok =
          Inbox.offer(inbox, %{
            payload: aud <> payload,
            pts: 90_000 + index * 6_000,
            dts: 90_000 + index * 6_000,
            sequence: sequence,
            codec: "h264",
            payload_format: "annexb",
            media_ingest_id: inbox.media_ingest_id
          })

        %{last_sequence: ^sequence} = ServiceRadarNVR.status(worker)
      end
    end

    {first_units, last_units} = units |> Enum.with_index() |> Enum.split(40)

    # Only the removal of the empty block lists its directory.
    listing = &match?({:list_dir, _}, &1)
    {caller, task} = pause_recovery.(fn -> Capacity.finish_block(empty_id, empty) end, listing)
    {:error, :block_active} = Capacity.reserve(empty_id)
    offer.(first_units)
    [other_id] = MapSet.to_list(Capacity.active_blocks())
    true = File.stat!(Path.join([root, other_id, "media.m4s"])).size > 0
    true = File.dir?(empty_directory)
    true = :erlang.resume_process(task)
    {:ok, :discarded} = recovery_result.(caller)
    false = File.exists?(empty_directory)

    {caller, _task} = pause_recovery.(recover, any_call)
    {:error, :block_active} = ServiceRadarNVR.recover_block(block_id, expected)
    {:error, :block_active} = Capacity.reserve(block_id)
    {:error, :nvr_recovery_capacity} = ServiceRadarNVR.recover_block(String.duplicate("0", 64), expected)

    reclaim = %{
      operation_id: "00000000-0000-4000-8000-000000000021",
      expected_descriptor_sha256: String.duplicate("0", 64)
    }

    {:error, :block_active} = Capacity.reclaim_block(block_id, reclaim)
    offer.(last_units)
    :ok = Inbox.finish(inbox)

    receive do
      {:nvr_recording, ^worker, {:ok, %{snapshot: %{sealed?: true, entries: [_ | _]}}}} -> :ok
    after
      5_000 -> raise "recording stalled behind recovery"
    end

    # A recovery that never gets further ends at its own deadline and lets go of the block.
    {:error, :nvr_recovery_unavailable} = recovery_result.(caller)
    ^before = read_files.()
    {:ok, snapshot} = recover.()
    true = snapshot.sealed?
    [_, _] = snapshot.entries
    sealed_files = read_files.()
    {:ok, ^snapshot} = ServiceRadarNVR.recover_block(block_id, expected)
    ^sealed_files = read_files.()
    {:ok, ^snapshot} = ServiceRadarNVR.sealed_block(block_id)

    used = root |> Path.join("*/*") |> Path.wildcard() |> Enum.map(&File.stat!(&1).size) |> Enum.sum()
    {:ok, %{used_bytes: ^used, blocks: 2}} = ServiceRadarNVR.capacity()

  "recover_closed_in_flight" ->
    {:ok, [block_id]} = ServiceRadarNVR.list_blocks()
    expected = Map.put(identity, :clock, clock)
    path = System.fetch_env!("SERVICERADAR_NVR_RECOVERY_STATE_FILE")
    ready = File.read!(path)
    capacity = Process.whereis(Capacity)

    # Close the gate from the file server when Capacity first lists the spool,
    # after its admission check and before the repair or measurement finishes.
    close_during_inventory = fn capacity ->
      hook = fn
        _, {:in, {:"$gen_call", {^capacity, _}, {:list_dir, _}}}, _ ->
          :ok = :prim_file.write_file(path <> ".next", String.replace(ready, "ready", "closed"))
          :ok = :prim_file.rename(path <> ".next", path)
          :done

        state, _, _ ->
          state
      end

      :ok = :sys.install(:file_server_2, {hook, :waiting})
    end

    close_during_inventory.(capacity)
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.recover_block(block_id, expected)
    false = File.read!(path) == ready
    File.write!(path <> ".next", ready)
    File.rename!(path <> ".next", path)
    {:ok, %{sealed?: true}} = ServiceRadarNVR.sealed_block(block_id)

    # Measurement reads the block ledger, which only a new capacity owner builds
    # by listing the spool: replace the owner so the closure lands in that scan.
    monitor = Process.monitor(capacity)
    Process.exit(capacity, :kill)

    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      5000 -> raise "capacity owner survived"
    end

    replacement = fn wait, attempts ->
      case Process.whereis(Capacity) do
        pid when is_pid(pid) ->
          pid

        nil when attempts > 0 ->
          Process.sleep(20)
          wait.(wait, attempts - 1)
      end
    end

    close_during_inventory.(replacement.(replacement, 250))
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.capacity()
    false = File.read!(path) == ready

  mode when mode in ["discover_unresolved", "recover_unresolved"] ->
    {:ok, [block_id]} = ServiceRadarNVR.list_blocks()

    result =
      if mode == "recover_unresolved",
        do: ServiceRadarNVR.recover_block(block_id, Map.put(identity, :clock, clock)),
        else: ServiceRadarNVR.sealed_block(block_id)

    if mode == "discover_unresolved" do
      ^result = ServiceRadarNVR.block_descriptor(block_id)

      for selector <- [:init, {:fragment, 0}] do
        ^result = ServiceRadarNVR.read_block(block_id, String.duplicate("0", 64), selector)
      end
    end

    {:error, reason} = result
    expected = System.fetch_env!("NVR_TEST_RECOVERY_ERROR")
    ^expected = Atom.to_string(reason)

  "capacity" ->
    {:ok, _} = Storage.initialize(root, id)
    parent = self()

    producers =
      for index <- 1..3 do
        spawn(fn ->
          receive do
            :start -> :ok
          end

          result = ServiceRadarNVR.start_recording(%{identity | source_id: "synthetic-camera-#{index}"}, clock)
          send(parent, {:admitted, self(), result})

          receive do
            :stop ->
              case result do
                {:ok, worker, _} -> ServiceRadarNVR.stop(worker)
                _ -> :ok
              end
          end
        end)
      end

    Enum.each(producers, &send(&1, :start))

    results =
      for _ <- producers do
        receive do
          {:admitted, producer, result} -> {producer, result}
        after
          10_000 -> raise "concurrent admission did not return"
        end
      end

    [{_producer, {:ok, worker, inbox}}] = Enum.filter(results, &match?({_, {:ok, _, _}}, &1))
    2 = Enum.count(results, &match?({_, {:error, :nvr_spool_budget_exhausted}}, &1))
    {:ok, %{used_bytes: 0, reserved_bytes: reserved}} = ServiceRadarNVR.capacity()
    true = reserved > 0
    monitor = Process.monitor(worker)

    # Lost accounting must retire its dependents before accepting new work.
    Process.exit(Process.whereis(Capacity), :kill)

    receive do
      {:DOWN, ^monitor, :process, ^worker, _} -> :ok
    after
      5_000 -> raise "capacity restart left an admitted writer alive"
    end

    {:error, _} = Inbox.usable(inbox)
    Enum.each(producers, &send(&1, :stop))

    wait = fn wait, remaining ->
      if remaining == 0, do: raise("replacement reservation manager did not become available")

      result =
        try do
          ServiceRadarNVR.start_recording(identity, clock)
        catch
          :exit, _ -> {:error, :restarting}
        end

      case result do
        {:ok, replacement, _} ->
          replacement

        {:error, _} ->
          Process.sleep(10)
          wait.(wait, remaining - 1)
      end
    end

    replacement = wait.(wait, 100)
    monitor = Process.monitor(replacement)
    Process.exit(replacement, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^replacement, :killed} -> :ok
    after
      5_000 -> raise "writer kill did not finish"
    end

    replacement = wait.(wait, 100)
    :ok = ServiceRadarNVR.stop(replacement)

  "read_admission" ->
    {:ok, _} = Storage.initialize(root, id)
    parent = self()

    # Exercise the read executor's admission/lifetime contract with held work;
    # public discovery/media calls below must compete for these same slots.
    start_read = fn tag ->
      caller =
        spawn(fn ->
          result =
            Reads.run(fn ->
              send(parent, {:read_entered, tag, self()})

              receive do
                :release -> {:ok, tag}
              end
            end)

          send(parent, {:read_result, tag, result})
        end)

      receive do
        {:read_entered, ^tag, task} -> {caller, task}
      after
        5_000 -> raise "read was not admitted"
      end
    end

    await_result = fn tag, expected ->
      receive do
        {:read_result, ^tag, ^expected} -> :ok
      after
        13_000 -> raise "missing read result for #{tag}"
      end
    end

    wait_readable = fn wait, remaining ->
      if remaining == 0, do: raise("read capacity was not released")

      case ServiceRadarNVR.list_blocks() do
        {:ok, []} ->
          :ok

        {:error, _} ->
          Process.sleep(10)
          wait.(wait, remaining - 1)
      end
    end

    held = for tag <- 1..4, do: {tag, start_read.(tag)}
    digest = String.duplicate("0", 64)
    {:error, :nvr_read_capacity} = ServiceRadarNVR.list_blocks()
    {:error, :nvr_read_capacity} = ServiceRadarNVR.block_states([digest])
    {:error, :nvr_read_capacity} = ServiceRadarNVR.block_page(nil, 10)
    {:error, :invalid_block_id} = ServiceRadarNVR.block_states(["not-a-block-id"])
    {:error, :invalid_block_id} = ServiceRadarNVR.block_page("not-a-block-id", 10)
    {:error, :invalid_block_page} = ServiceRadarNVR.block_page(nil, 0)
    {:error, :nvr_read_capacity} = ServiceRadarNVR.publication_page()
    {:error, :nvr_read_capacity} = ServiceRadarNVR.sealed_block(digest)
    {:error, :nvr_read_capacity} = ServiceRadarNVR.block_descriptor(digest)
    {:error, :invalid_block_id} = ServiceRadarNVR.block_descriptor("not-a-block-id")
    {:error, :nvr_read_capacity} = ServiceRadarNVR.read_block(digest, digest, :init)
    {:error, :nvr_read_capacity} = ServiceRadarNVR.read_block(digest, digest, {:fragment, 0})
    {:error, :invalid_descriptor_digest} = ServiceRadarNVR.read_block(digest, nil, :init)
    {:error, :invalid_media_selector} = ServiceRadarNVR.read_block(digest, digest, :media)

    # Saturation does not consume a writer reservation or block its admission.
    {:ok, writer, _} = ServiceRadarNVR.start_recording(identity, clock)
    [{1, {_caller, killed}} | rest] = held
    Process.exit(killed, :kill)
    :ok = await_result.(1, {:error, :nvr_read_unavailable})

    for {tag, {_caller, task}} <- rest do
      send(task, :release)
      :ok = await_result.(tag, {:ok, tag})
    end

    :ok = wait_readable.(wait_readable, 100)

    {_caller, task} = start_read.(:restart)
    task_monitor = Process.monitor(task)
    Process.exit(Process.whereis(ServiceRadarNVR.ReadTasks), :kill)
    :ok = await_result.(:restart, {:error, :nvr_read_unavailable})

    receive do
      {:DOWN, ^task_monitor, :process, ^task, _} -> :ok
    after
      3_000 -> raise "read supervisor restart left old work alive"
    end

    :ok = wait_readable.(wait_readable, 100)
    true = Process.alive?(writer)
    {:ok, %{reservations: 1}} = ServiceRadarNVR.capacity()
    :ok = ServiceRadarNVR.stop(writer)

    {_caller, _task} = start_read.(:deadline)
    {orphan_caller, orphan_task} = start_read.(:orphan)
    orphan_monitor = Process.monitor(orphan_task)
    Process.exit(orphan_caller, :kill)
    :ok = await_result.(:deadline, {:error, :nvr_read_timeout})

    receive do
      {:DOWN, ^orphan_monitor, :process, ^orphan_task, {:shutdown, :nvr_read_timeout}} -> :ok
    after
      3_000 -> raise "caller loss left read work alive beyond its deadline"
    end

    :ok = wait_readable.(wait_readable, 100)

  "lookup_page_guards" ->
    {:ok, _} = Storage.initialize(root, id)
    {:ok, worker, inbox} = ServiceRadarNVR.start_recording(identity, clock)
    aud = <<0, 0, 0, 1, 9>>
    [<<>> | units] = :binary.split(File.read!(System.fetch_env!("NVR_TEST_H264")), aud, [:global])

    for {payload, index} <- Enum.with_index(units) do
      sequence = index + 1

      :ok =
        Inbox.offer(inbox, %{
          payload: aud <> payload,
          pts: 90_000 + index * 6_000,
          dts: 90_000 + index * 6_000,
          sequence: sequence,
          codec: "h264",
          payload_format: "annexb",
          media_ingest_id: inbox.media_ingest_id
        })

      %{last_sequence: ^sequence} = ServiceRadarNVR.status(worker)
    end

    {:ok, [%{block_id: active_id, state: :incomplete, writing: true, bytes: active_bytes, descriptor_sha256: nil}]} =
      ServiceRadarNVR.block_page(nil, 10)

    true = is_integer(active_bytes) and active_bytes > 0

    monitor = Process.monitor(worker)
    :ok = Inbox.finish(inbox)

    receive do
      {:nvr_recording, ^worker, {:ok, %{snapshot: %{sealed?: true}}}} -> :ok
    after
      10_000 -> raise "missing sealed local receipt"
    end

    receive do
      {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok
    after
      5_000 -> raise "recording worker did not retire"
    end

    {:ok, [%{block_id: ^active_id, state: :sealed, writing: false, bytes: sealed_bytes, descriptor_sha256: digest}]} =
      ServiceRadarNVR.block_page(nil, 10)

    true = is_integer(sealed_bytes) and sealed_bytes > 0 and is_binary(digest)

    restart_capacity = fn ->
      previous = Process.whereis(Capacity)
      ref = Process.monitor(previous)
      Process.exit(previous, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        5_000 -> raise "capacity owner survived"
      end

      wait_capacity = fn wait, attempts ->
        case Process.whereis(Capacity) do
          pid when is_pid(pid) ->
            pid

          nil when attempts > 0 ->
            Process.sleep(20)
            wait.(wait, attempts - 1)
        end
      end

      wait_capacity.(wait_capacity, 250)
    end

    gate_path = System.fetch_env!("SERVICERADAR_NVR_RECOVERY_STATE_FILE")
    ready = File.read!(gate_path)
    marker = Path.join(root, ".storage-id")
    marker_bytes = File.read!(marker)
    tmpdir = System.fetch_env!("TMPDIR")

    capacity_for_gate = restart_capacity.()

    gate_hook = fn
      _, {:in, {:"$gen_call", {^capacity_for_gate, _}, {:list_dir, _}}}, _ ->
        :ok = :prim_file.write_file(gate_path <> ".next", String.replace(ready, "ready", "closed"))
        :ok = :prim_file.rename(gate_path <> ".next", gate_path)
        :done

      state, _, _ ->
        state
    end

    :ok = :sys.install(:file_server_2, {gate_hook, :waiting})
    {:error, :nvr_recovery_closed} = ServiceRadarNVR.block_page(nil, 10)
    File.write!(gate_path <> ".next", ready)
    File.rename!(gate_path <> ".next", gate_path)

    capacity_for_swap = restart_capacity.()
    swap_1 = Path.join(tmpdir, "marker-swap-1")
    File.write!(swap_1, marker_bytes)
    File.chmod!(swap_1, 0o600)

    ledger_swap_hook = fn
      _, {:in, {:"$gen_call", {^capacity_for_swap, _}, {:list_dir, _}}}, _ ->
        :ok = :prim_file.rename(swap_1, marker)
        :done

      state, _, _ ->
        state
    end

    :ok = :sys.install(:file_server_2, {ledger_swap_hook, :waiting})
    {:error, :storage_changed} = ServiceRadarNVR.block_page(nil, 10)

    {:ok, [%{block_id: ^active_id, state: :sealed}]} = ServiceRadarNVR.block_page(nil, 10)

    swap_2 = Path.join(tmpdir, "marker-swap-2")
    File.write!(swap_2, marker_bytes)
    File.chmod!(swap_2, 0o600)

    lookup_swap_hook = fn
      _, {:in, {:"$gen_call", {caller, _}, {:list_dir, dir}}}, _ ->
        if caller != capacity_for_swap and Path.basename(to_string(dir)) == active_id do
          :ok = :prim_file.rename(swap_2, marker)
          :done
        else
          :waiting
        end

      state, _, _ ->
        state
    end

    :ok = :sys.install(:file_server_2, {lookup_swap_hook, :waiting})
    {:error, :storage_changed} = ServiceRadarNVR.block_states([active_id, String.duplicate("0", 64)])

  "pressure" ->
    {:ok, _} = Storage.initialize(root, id)
    {:error, :nvr_storage_pressure} = ServiceRadarNVR.start_recording(identity, clock)
    {:ok, %{used_bytes: 0, reserved_bytes: 0}} = ServiceRadarNVR.capacity()

  "inventory" ->
    {:error, :nvr_inventory_unavailable} = ServiceRadarNVR.start_recording(identity, clock)
    {:error, :nvr_inventory_unavailable} = ServiceRadarNVR.capacity()
    {:error, :nvr_inventory_unavailable} = ServiceRadarNVR.list_blocks()

  mode when mode in ["inventory_limit", "discovery_limit"] ->
    # More than one rebuild page: the ledger reports rebuilding, then ready.
    {:error, :nvr_inventory_rebuilding} = ServiceRadarNVR.capacity()
    {:error, :nvr_inventory_rebuilding} = ServiceRadarNVR.start_recording(identity, clock)

    wait_ready = fn wait, attempts ->
      case ServiceRadarNVR.capacity() do
        {:error, :nvr_inventory_rebuilding} when attempts > 0 ->
          Process.sleep(50)
          wait.(wait, attempts - 1)

        result ->
          result
      end
    end

    expected = if mode == "inventory_limit", do: 4096, else: 4097
    {:ok, %{blocks: ^expected, max_blocks: 4096, used_bytes: 0, reserved_bytes: 0}} = wait_ready.(wait_ready, 200)
    # The cap refuses admission only; the volume stays listable past it.
    {:error, :nvr_inventory_limit} = ServiceRadarNVR.start_recording(identity, clock)
    {:ok, blocks} = ServiceRadarNVR.list_blocks()
    ^expected = length(blocks)

  "multipage_rebuild" ->
    wait_rebuild = fn wait, attempts ->
      case ServiceRadarNVR.capacity() do
        {:error, :nvr_inventory_rebuilding} when attempts > 0 ->
          Process.sleep(20)
          wait.(wait, attempts - 1)

        result ->
          result
      end
    end

    entries = root |> File.ls!() |> List.delete(".storage-id")
    2100 = length(entries)

    bad_file = Path.join([root, Enum.at(entries, 1024), "unexpected.txt"])
    File.write!(bad_file, "stray")
    {:error, :nvr_inventory_rebuilding} = ServiceRadarNVR.capacity()
    {:error, :nvr_inventory_unavailable} = wait_rebuild.(wait_rebuild, 200)

    File.rm!(bad_file)
    {:error, :nvr_inventory_rebuilding} = ServiceRadarNVR.capacity()
    {:ok, %{blocks: 2100, used_bytes: 0, reserved_bytes: 0}} = wait_rebuild.(wait_rebuild, 200)

    capacity_pid = Process.whereis(Capacity)
    expected = Map.put(identity, :clock, clock)

    for bad_id <- [".", ".storage-id", "../outside", :not_a_binary, 123] do
      {:error, :invalid_block_id} = ServiceRadarNVR.recover_block(bad_id, expected)
      {:error, :invalid_block_id} = ServiceRadarNVR.prepare_publication(bad_id, %{})
      {:error, :invalid_block_id} = ServiceRadarNVR.acknowledge_publication(bad_id, "{}")
      {:error, :invalid_block_id} = Capacity.record_archive_receipt(bad_id, "{}")
    end

    ^capacity_pid = Process.whereis(Capacity)
    {:ok, %{blocks: 2100, used_bytes: 0}} = ServiceRadarNVR.capacity()

    settled_block = hd(entries)
    trigger_block = Enum.at(entries, 1000)
    parent = self()

    writer =
      spawn(fn ->
        {:ok, _token, _, _} = Capacity.reserve(settled_block)
        send(parent, :writer_reserved)

        receive do
          :exit -> :ok
        end
      end)

    receive do
      :writer_reserved -> :ok
    after
      5_000 -> raise "writer failed to reserve block"
    end

    trigger_file = Path.join([root, trigger_block, "unexpected.txt"])
    File.write!(trigger_file, "stray")
    {:error, _} = ServiceRadarNVR.prepare_publication(trigger_block, %{})
    File.rm!(trigger_file)

    hook = fn
      :waiting, {:in, :rebuild_page}, _ ->
        send(parent, :rebuild_paused)

        receive do
          :resume_rebuild -> :done
        after
          10_000 -> raise "rebuild pause handshake failed"
        end

      state, _, _ ->
        state
    end

    :ok = :sys.install(Capacity, {hook, :waiting})
    {:error, :nvr_inventory_rebuilding} = ServiceRadarNVR.capacity()

    receive do
      :rebuild_paused -> :ok
    after
      5_000 -> raise "rebuild did not reach second page"
    end

    File.write!(Path.join([root, settled_block, "journal"]), :binary.copy(<<0>>, 128))
    writer_monitor = Process.monitor(writer)
    send(writer, :exit)

    receive do
      {:DOWN, ^writer_monitor, :process, ^writer, :normal} -> :ok
    after
      5_000 -> raise "writer did not exit"
    end

    send(Capacity, :resume_rebuild)
    {:ok, %{blocks: 2100, used_bytes: 128, reservations: 0}} = wait_rebuild.(wait_rebuild, 200)

  "archive_retained" ->
    # Restarted inventory accepts the receipt, charges its actual bytes and
    # releases only its allowance; the publication allowances remain.
    block_id = System.fetch_env!("NVR_TEST_BLOCK_ID")
    directory = Path.join(root, block_id)
    {:ok, [^block_id]} = ServiceRadarNVR.list_blocks()
    {:ok, _snapshot} = ServiceRadarNVR.sealed_block(block_id)
    true = File.regular?(Path.join(directory, "archive-receipt.json"))

    retained =
      Enum.reduce(File.ls!(directory), 0, fn name, total -> total + File.stat!(Path.join(directory, name)).size end)

    {:ok, %{used_bytes: ^retained, publication_reserved_bytes: 66_048}} = ServiceRadarNVR.capacity()
    {:ok, descriptor} = ServiceRadarNVR.block_descriptor(block_id)
    File.write!(System.fetch_env!("NVR_TEST_MP4") <> ".json", descriptor)

  "lifecycle" ->
    {:ok, _} = Storage.initialize(root, id)
    {:ok, worker, inbox} = ServiceRadarNVR.start_recording(identity, clock)
    monitor = Process.monitor(worker)

    receive do
      {:nvr_recording, ^worker, {:error, :lease_expired}} -> :ok
    after
      5_000 -> raise "deadline failed to retire idle recording"
    end

    receive do
      {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok
    after
      5_000 -> raise "expired worker remained alive"
    end

    {:error, _} = Inbox.usable(inbox)
    parent = self()

    producer =
      spawn(fn ->
        {:ok, worker, inbox} = ServiceRadarNVR.start_recording(identity, clock)
        send(parent, {:started, worker, inbox})

        receive do
          :exit -> :ok
        end
      end)

    receive do
      {:started, worker, inbox} ->
        monitor = Process.monitor(worker)
        {:error, :not_recording_producer} = Inbox.finish(inbox)
        send(producer, :exit)

        receive do
          {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok
        after
          5_000 -> raise "producer death did not retire recording"
        end

        {:error, _} = Inbox.usable(inbox)
    after
      5_000 -> raise "replacement could not acquire released slot"
    end
end

IO.puts("NVR_RELEASE_PROBE_OK")
