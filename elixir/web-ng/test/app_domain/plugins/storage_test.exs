defmodule ServiceRadarWebNG.Plugins.StorageTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Gnat.Jetstream.API.Object
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadarWebNG.Plugins.Storage
  alias ServiceRadarWebNG.PluginStorageTestClient

  @moduletag :db_free

  @gib 1_073_741_824

  setup do
    original = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    tmp = Path.join(System.tmp_dir!(), "sr-plugin-storage-#{System.unique_integer([:positive])}")

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :filesystem,
      base_path: tmp,
      signing_secret: "test-secret"
    )

    on_exit(fn ->
      File.rm_rf(tmp)

      if is_nil(original) do
        Application.delete_env(:serviceradar_web_ng, :plugin_storage)
      else
        Application.put_env(:serviceradar_web_ng, :plugin_storage, original)
      end
    end)

    {:ok, base_path: tmp}
  end

  test "sign_token/verify_token round trip" do
    {:ok, {token, _expires_at}} =
      Storage.sign_token(:download, "pkg-1", "plugins/http/1.0.0/pkg-1.wasm", 60)

    assert {:ok, %{id: "pkg-1", key: "plugins/http/1.0.0/pkg-1.wasm"}} =
             Storage.verify_token(:download, token)
  end

  test "verify_token rejects tampered token" do
    {:ok, {token, _expires_at}} =
      Storage.sign_token(:download, "pkg-1", "plugins/http/1.0.0/pkg-1.wasm", 60)

    [payload, sig] = String.split(token, ".", parts: 2)
    tampered = payload <> "." <> sig <> "A"

    assert {:error, :invalid_token} = Storage.verify_token(:download, tampered)
  end

  test "sign_token and verify_token refuse a missing or blank signing secret" do
    payload =
      Jason.encode!(%{
        "id" => "pkg-1",
        "key" => "plugins/http/1.0.0/pkg-1.wasm",
        "exp" => DateTime.to_unix(DateTime.utc_now()) + 60,
        "act" => "upload"
      })

    token = fn secret ->
      Base.url_encode64(payload, padding: false) <>
        "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, secret, payload), padding: false)
    end

    # The payload is valid: it verifies when signed with the configured secret.
    assert {:ok, %{id: "pkg-1"}} = Storage.verify_token(:upload, token.("test-secret"))

    for secret <- [nil, "", "   "] do
      put_storage_config(signing_secret: secret)

      assert {:error, :invalid_token} = Storage.verify_token(:upload, token.(""))

      assert {:error, :signing_secret_not_configured} =
               Storage.sign_token(:upload, "pkg-1", "plugins/http/1.0.0/pkg-1.wasm", 60)
    end
  end

  test "upload_url/download_url return queryless endpoints" do
    assert Storage.upload_url("pkg-1") =~ "/api/plugin-packages/pkg-1/blob"
    refute Storage.upload_url("pkg-1") =~ "?token="

    assert Storage.download_url("pkg-1") =~ "/api/plugin-packages/pkg-1/blob/download"
    refute Storage.download_url("pkg-1") =~ "?token="
  end

  test "filesystem backend configuration is normalized to JetStream" do
    package = %PluginPackage{id: "pkg-1", plugin_id: "http-check", version: "1.0.0"}
    key = Storage.object_key_for(package)

    assert Storage.backend() == :jetstream
    assert {:error, :unsupported_backend} = Storage.blob_path(key)
  end

  @tag :jetstream_retirement
  test "loads the integrated Gnat JetStream object-store API" do
    assert Code.ensure_loaded?(Object)
    assert Code.ensure_loaded?(Gnat.Jetstream.API.Stream)
    assert function_exported?(Object, :put, 4)
    assert function_exported?(Object, :get, 4)
    assert function_exported?(Gnat.Jetstream.API.Stream, :info, 2)
  end

  test "JetStream client stores and fetches plugin blobs without filesystem paths" do
    store_name = :"sr_plugin_storage_test_#{System.unique_integer([:positive])}"
    {:ok, _store} = PluginStorageTestClient.start_link(store_name)

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: PluginStorageTestClient,
      test_store: store_name,
      signing_secret: "test-secret"
    )

    package = %PluginPackage{id: "pkg-1", plugin_id: "http-check", version: "1.0.0"}
    key = Storage.object_key_for(package)

    assert :ok = Storage.put_blob(key, "wasm payload")
    assert Storage.blob_exists?(key)
    assert {:ok, {:binary, "wasm payload"}} = Storage.fetch_blob(key)
    assert {:error, :unsupported_backend} = Storage.blob_path(key)
  end

  describe "replacing a stored object" do
    setup do
      store_name = :"sr_plugin_storage_test_#{System.unique_integer([:positive])}"
      {:ok, _store} = PluginStorageTestClient.start_link(store_name)
      put_storage_config(jetstream_client: PluginStorageTestClient, test_store: store_name)

      key = "plugins/http-check/1.0.0/pkg-1.wasm"
      original = :binary.copy("o", 300_000)
      assert :ok = Storage.put_blob(key, original)
      assert [original_chunk_id] = PluginStorageTestClient.chunk_ids()

      %{key: key, original: original, original_chunk_id: original_chunk_id}
    end

    test "a chunk that cannot be published leaves the previous object readable", ctx do
      PluginStorageTestClient.fail_next_chunk(2, :chunk_rejected)

      assert {:error, :chunk_rejected} = Storage.put_blob(ctx.key, :binary.copy("n", 300_000))

      assert {:ok, {:binary, original}} = Storage.fetch_blob(ctx.key)
      assert original == ctx.original
      assert PluginStorageTestClient.chunk_ids() == [ctx.original_chunk_id]
    end

    test "metadata describes all three chunks including the short final chunk", ctx do
      assert %{chunks: 3, size: 300_000, digest: digest} = PluginStorageTestClient.metadata(ctx.key)
      assert Base.encode16(digest, case: :lower) == "be3712ade55e2bff0f2e2b718234bf55719090e749ece2746725cde2322bb960"
      assert {:ok, {:binary, payload}} = Storage.fetch_blob(ctx.key)
      assert payload == ctx.original
    end

    test "a chunk the stream refuses leaves the previous object readable", ctx do
      PluginStorageTestClient.reject_next_chunk(2)

      assert {:error, {:jetstream, _error}} = Storage.put_blob(ctx.key, :binary.copy("n", 300_000))

      assert_original_only(ctx)
    end

    test "metadata the stream refuses leaves the previous object readable", ctx do
      PluginStorageTestClient.reject_next_put()

      assert {:error, {:jetstream, _error}} = Storage.put_blob(ctx.key, "replacement payload")

      assert_original_only(ctx)
    end

    test "no response on a first write removes the attempted chunks", ctx do
      PluginStorageTestClient.fail_next_put(:no_responders)
      assert {:error, :no_responders} = Storage.put_blob(ctx.key <> ".new", "payload")
      assert PluginStorageTestClient.chunk_ids() == [ctx.original_chunk_id]
    end

    test "metadata stored before its answer was lost completes the replacement", ctx do
      PluginStorageTestClient.lose_next_put_reply()

      assert :ok = Storage.put_blob(ctx.key, "replacement payload")

      assert {:ok, {:binary, "replacement payload"}} = Storage.fetch_blob(ctx.key)
      assert [new_chunk_id] = PluginStorageTestClient.chunk_ids()
      assert new_chunk_id != ctx.original_chunk_id
    end

    test "metadata that lands after the timeout makes the object read as incomplete, never as the new bytes", ctx do
      PluginStorageTestClient.delay_next_put()
      assert {:error, :timeout} = Storage.put_blob(ctx.key, "replacement payload")
      assert {:ok, {:binary, original}} = Storage.fetch_blob(ctx.key)
      assert original == ctx.original

      PluginStorageTestClient.finish_delayed_put()

      assert {:error, :object_incomplete} = Storage.fetch_blob(ctx.key)
      assert %{chunks: 1, size: 19} = PluginStorageTestClient.metadata(ctx.key)
      assert {:error, :object_incomplete} = Storage.fetch_verified_blob(ctx.key, Storage.sha256("replacement payload"))
    end

    test "metadata that never lands after the timeout leaves the previous object whole", ctx do
      PluginStorageTestClient.delay_next_put()
      assert {:error, :timeout} = Storage.put_blob(ctx.key, "replacement payload")

      assert_original_only(ctx)
    end

    test "an unknown metadata outcome that cannot be checked removes only the attempt's chunks", ctx do
      PluginStorageTestClient.fail_next_put(:timeout)
      PluginStorageTestClient.fail_info_after_put(:info_unavailable)

      assert {:error, :timeout} = Storage.put_blob(ctx.key, "replacement payload")

      assert_original_only(ctx)
    end

    test "an unknown metadata outcome whose chunks cannot be removed is logged as an error", ctx do
      PluginStorageTestClient.delay_next_put()
      PluginStorageTestClient.fail_next_purge(:purge_unavailable)

      log =
        capture_log([level: :error], fn ->
          assert {:error, :timeout} = Storage.put_blob(ctx.key, "replacement payload")
        end)

      assert log =~ "import the package again name=#{ctx.key}"
      assert {:ok, {:binary, original}} = Storage.fetch_blob(ctx.key)
      assert original == ctx.original
    end

    test "a connection exit while a chunk is published removes the attempt's chunks", ctx do
      PluginStorageTestClient.exit_next_chunk(2)

      assert {:error, {:exit, _reason}} = Storage.put_blob(ctx.key, :binary.copy("n", 300_000))

      assert_original_only(ctx)
    end

    test "a connection exit while the metadata is published removes the attempt's chunks", ctx do
      PluginStorageTestClient.exit_next_put()

      assert {:error, {:exit, _reason}} = Storage.put_blob(ctx.key, "replacement payload")

      assert_original_only(ctx)
    end

    test "a connection exit while the write is settled removes the attempt's chunks", ctx do
      PluginStorageTestClient.delay_next_put()
      PluginStorageTestClient.fail_info_after_put(:exit)

      assert {:error, :timeout} = Storage.put_blob(ctx.key, "replacement payload")

      assert_original_only(ctx)
    end

    test "a completed replacement reads the new bytes and drops the previous chunks", ctx do
      assert :ok = Storage.put_blob(ctx.key, "replacement payload")

      assert {:ok, {:binary, "replacement payload"}} = Storage.fetch_blob(ctx.key)
      assert [new_chunk_id] = PluginStorageTestClient.chunk_ids()
      assert new_chunk_id != ctx.original_chunk_id
    end
  end

  test "fetch_verified_blob returns only bytes that match the recorded hash" do
    store_name = :"sr_plugin_storage_test_#{System.unique_integer([:positive])}"
    {:ok, _store} = PluginStorageTestClient.start_link(store_name)

    put_storage_config(jetstream_client: PluginStorageTestClient, test_store: store_name)

    key = "plugins/http-check/1.0.0/pkg-1.wasm"
    # SHA-256 of "wasm payload"
    recorded = "728e40e5dd4816d4fc6a7cbee711821c16ac268e93560b9d6d1f6e0c715f1192"
    assert :ok = Storage.put_blob(key, "wasm payload")

    assert {:ok, {:binary, "wasm payload"}} = Storage.fetch_verified_blob(key, recorded)
    # A dashboard manifest may declare its hash in upper case.
    recorded_upper = String.upcase(recorded)
    assert {:ok, {:binary, "wasm payload"}} = Storage.fetch_verified_blob(key, recorded_upper)

    assert {:error, :hash_missing} = Storage.fetch_verified_blob(key, nil)
    assert {:error, :hash_missing} = Storage.fetch_verified_blob(key, "")

    assert :ok = Storage.put_blob(key, "other payload")
    assert {:error, :hash_mismatch} = Storage.fetch_verified_blob(key, recorded)
  end

  test "blob_path does not expose filesystem paths" do
    assert {:error, :unsupported_backend} = Storage.blob_path("../escape")
  end

  describe "reconcile_bucket/1" do
    # Database-free: runs in the Bazel `:db_free` unit tier.
    @describetag :db_free

    setup do
      bucket = "plugins_test_#{System.unique_integer([:positive])}"
      {:ok, bucket: bucket, stream: "OBJ_#{bucket}"}
    end

    test "creates an absent bucket with the 2 GiB default cap and configured replicas",
         %{bucket: bucket, stream: stream} do
      put_storage_config(jetstream_bucket: bucket, jetstream_replicas: 3)

      assert {:ok, :create} = Storage.reconcile_bucket(fake_jetstream(:absent))

      create_subject = "$JS.API.STREAM.CREATE.#{stream}"
      assert_received {:js, ^create_subject, payload}
      created = Jason.decode!(payload)
      assert created["max_bytes"] == 2 * @gib
      assert created["discard"] == "new"
      assert created["num_replicas"] == 3
    end

    test "caps an existing unlimited bucket whose data fits", %{bucket: bucket, stream: stream} do
      put_storage_config(jetstream_bucket: bucket)

      assert {:ok, {:update, max_bytes}} = Storage.reconcile_bucket(fake_jetstream({-1, @gib}))
      assert max_bytes == 2 * @gib

      update_subject = "$JS.API.STREAM.UPDATE.#{stream}"
      assert_received {:js, ^update_subject, payload}
      assert Jason.decode!(payload)["max_bytes"] == 2 * @gib
    end

    test "leaves a bucket holding more than the configured cap unchanged and logs it",
         %{bucket: bucket} do
      put_storage_config(jetstream_bucket: bucket, jetstream_max_bucket_size: @gib)

      log =
        capture_log(fn ->
          assert {:ok, {:hold, :stored_exceeds_cap}} =
                   Storage.reconcile_bucket(fake_jetstream({4 * @gib, 3 * @gib}))
        end)

      assert log =~ "configured=#{@gib} stored=#{3 * @gib} current=#{4 * @gib}"
      refute_received {:js, "$JS.API.STREAM.UPDATE." <> _, _}
    end
  end

  defp assert_original_only(ctx) do
    assert {:ok, {:binary, original}} = Storage.fetch_blob(ctx.key)
    assert original == ctx.original
    assert PluginStorageTestClient.chunk_ids() == [ctx.original_chunk_id]
  end

  defp put_storage_config(opts) do
    Application.put_env(
      :serviceradar_web_ng,
      :plugin_storage,
      Keyword.merge([backend: :jetstream, signing_secret: "test-secret"], opts)
    )
  end

  defp fake_jetstream(bucket_state) do
    test = self()

    fn subject, payload ->
      send(test, {:js, subject, payload})

      case {String.starts_with?(subject, "$JS.API.STREAM.INFO."), bucket_state} do
        {true, :absent} ->
          {:error, %{"code" => 404, "err_code" => 10_059, "description" => "stream not found"}}

        {true, {max_bytes, stored}} ->
          stream = String.replace_prefix(subject, "$JS.API.STREAM.INFO.", "")
          config = %{"name" => stream, "discard" => "new", "max_bytes" => max_bytes}
          {:ok, %{"config" => config, "state" => %{"bytes" => stored}}}

        {false, _state} ->
          {:ok, %{"did_create" => true}}
      end
    end
  end
end
