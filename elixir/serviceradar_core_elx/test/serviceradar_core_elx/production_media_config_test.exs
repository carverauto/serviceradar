defmodule ServiceRadarCoreElx.ProductionMediaConfigTest do
  use ServiceRadarCoreElx.ProductionConfigCase, async: false

  alias ServiceRadar.Automation.Ansible.FileCallbackResponsePolicyProvider
  alias ServiceRadar.WebRTC.RelayMonitor
  alias ServiceRadarCoreElx.CameraRelay.MediaPorts
  alias ServiceRadarRecording.Storage

  test "prod recording event retention defaults to 30 days and reads seconds or days" do
    retention = fn ->
      read_prod_config()[:serviceradar_core][ServiceRadar.Camera.RecordingEventRelay][
        :max_age_seconds
      ]
    end

    variable = "SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_AGE"

    for {value, seconds} <- [
          {nil, 2_592_000},
          {"  ", 2_592_000},
          {"45d", 3_888_000},
          {"7200", 7_200},
          {"9223372036", 9_223_372_036},
          {"106751d", 9_223_286_400}
        ] do
      with_env(variable, value)
      assert retention.() == seconds, "#{variable}=#{inspect(value)}"
    end

    # Malformed, shorter than the stream's two-minute duplicate window, or longer
    # than signed 64-bit nanoseconds hold, all of which JetStream refuses.
    for value <- ["60", "0d", "30days", "-1", "9223372037", "106752d"] do
      with_env(variable, value)
      error = catch_error(read_prod_config())
      assert Exception.message(error) =~ variable
    end
  end

  test "prod config exposes internal callback recovery without the bearer keyring" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "serviceradar-core-elx-callback-runtime-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    envelope_key = :crypto.strong_rand_bytes(32)
    keyring_path = Path.join(tmp_dir, "keyring.json")
    envelope_path = Path.join(tmp_dir, "envelope-key")

    File.write!(
      keyring_path,
      Jason.encode!(%{
        "active_key_id" => "callback-test",
        "keys" => %{"callback-test" => Base.encode64(:crypto.strong_rand_bytes(32))}
      })
    )

    File.write!(envelope_path, Base.encode64(envelope_key))
    File.chmod!(keyring_path, 0o600)
    File.chmod!(envelope_path, 0o600)

    with_env("SERVICERADAR_AUTOMATION_CALLBACK_HMAC_KEYRING_FILE", keyring_path)
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_FILE", envelope_path)
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_ID", "envelope-test")
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ORIGIN", "https://callbacks.example.test")
    with_env("SERVICERADAR_AUTOMATION_CALLBACKS_ENABLED", "false")

    core_config = read_prod_config()[:serviceradar_core]

    assert core_config[:automation_callback_grants] == []
    refute Keyword.has_key?(core_config, :automation_launch_envelope_key)
    refute Keyword.has_key?(core_config, :automation_launch_envelope_key_id)
    refute Keyword.has_key?(core_config, :automation_callback_origin)
  end

  test "prod config loads envelope custody and the non-secret continuation contract when enabled" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "serviceradar-core-elx-callback-policy-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    envelope_key = :crypto.strong_rand_bytes(32)
    envelope_path = Path.join(tmp_dir, "envelope-key")
    policy_path = Path.join(tmp_dir, "response-policy.json")
    File.write!(envelope_path, Base.encode64(envelope_key))
    File.write!(policy_path, Jason.encode!(response_policy_document()))
    File.chmod!(envelope_path, 0o600)
    File.chmod!(policy_path, 0o600)

    with_env("SERVICERADAR_AUTOMATION_CALLBACKS_ENABLED", "true")
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_FILE", envelope_path)
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_ID", "envelope-test")
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_AWX_CREDENTIAL_TYPE_ID", "68")
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_AWX_ORGANIZATION_ID", "3")

    with_env(
      "SERVICERADAR_AUTOMATION_CALLBACK_AWX_INJECTOR_DIGEST",
      String.duplicate("a", 64)
    )

    with_env("SERVICERADAR_AUTOMATION_CALLBACK_RESPONSE_POLICY_FILE", policy_path)

    core_config = read_prod_config()[:serviceradar_core]

    assert core_config[:automation_callback_grants] == []
    assert core_config[:automation_launch_envelope_key] == envelope_key
    assert core_config[:automation_launch_envelope_key_id] == "envelope-test"
    refute Keyword.has_key?(core_config, :automation_callback_origin)

    assert core_config[:automation_callback_awx_credential_contract] == [
             credential_type_id: 68,
             organization_id: 3,
             injector_digest: String.duplicate("a", 64)
           ]

    assert core_config[:automation_callback_response_policy_provider] ==
             FileCallbackResponsePolicyProvider

    assert core_config[FileCallbackResponsePolicyProvider] == [path: policy_path]
  end

  test "prod config bounds the WebRTC media ports only when a range is set" do
    with_env("SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE", nil)
    with_env("SERVICERADAR_WEBRTC_MEDIA_CIDRS", nil)
    assert read_prod_config()[:serviceradar_core_elx][MediaPorts] == [port_range: nil, cidrs: nil]

    with_env("SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE", "20000-20499")
    with_env("SERVICERADAR_WEBRTC_MEDIA_CIDRS", "192.0.2.0/24")

    assert read_prod_config()[:serviceradar_core_elx][MediaPorts] ==
             [port_range: "20000-20499", cidrs: "192.0.2.0/24"]
  end

  test "prod config names the single-hop TURN server only when one is set" do
    with_env("SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST", nil)
    assert read_prod_config()[:serviceradar_core_elx][:webrtc_single_hop_turn_host] == nil

    with_env("SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST", "turn.example.com")
    assert read_prod_config()[:serviceradar_core_elx][:webrtc_single_hop_turn_host] == "turn.example.com"
  end

  test "prod config monitors a TURN relay only when its status address is set" do
    with_env("SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS", nil)
    assert read_prod_config()[:serviceradar_core][RelayMonitor] == [target: nil]

    with_env("SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS", "relays.example.com:9478")

    assert read_prod_config()[:serviceradar_core][RelayMonitor] ==
             [target: %{host: "relays.example.com", port: 9478}]
  end

  describe "camera recording storage identity" do
    setup do
      for name <-
            ~w(SERVICERADAR_CAMERA_RECORDING_STORAGE_ID SERVICERADAR_CAMERA_RECORDING_IDENTITY_FILE SERVICERADAR_CAMERA_RECORDING_MEMBER SERVICERADAR_CAMERA_RECORDING_ENABLED SERVICERADAR_NVR_CLIENT_CONFIG_FILE SERVICERADAR_NVR_CLIENT_TOKEN_FILE) do
        with_env(name, nil)
      end

      :ok
    end

    test "preserves disabled defaults and scalar compatibility" do
      config = read_prod_config()[:serviceradar_core_elx]
      assert config[:camera_recording_storage_id] == nil
      assert config[:camera_recording_enabled] == false
      assert config[:camera_nvr_client_config_file] == nil
      assert config[:camera_nvr_client_token_file] == nil

      scalar = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
      with_env("SERVICERADAR_CAMERA_RECORDING_STORAGE_ID", scalar)
      assert read_prod_config()[:serviceradar_core_elx][:camera_recording_storage_id] == scalar
    end

    test "requires paired absolute paths for NVR client configuration" do
      with_env("SERVICERADAR_NVR_CLIENT_CONFIG_FILE", "/run/serviceradar/nvr-client/config.json")
      with_env("SERVICERADAR_NVR_CLIENT_TOKEN_FILE", "/run/serviceradar/nvr-client/token")
      config = read_prod_config()[:serviceradar_core_elx]
      assert config[:camera_nvr_client_config_file] == "/run/serviceradar/nvr-client/config.json"
      assert config[:camera_nvr_client_token_file] == "/run/serviceradar/nvr-client/token"

      for {cfg, tok, expected} <- [
            {"/run/serviceradar/nvr-client/config.json", nil, "must be configured together"},
            {nil, "/run/serviceradar/nvr-client/token", "must be configured together"},
            {"relative/config.json", "/run/serviceradar/nvr-client/token", "must be absolute paths"},
            {"/run/serviceradar/nvr-client/config.json", "relative/token", "must be absolute paths"}
          ] do
        with_env("SERVICERADAR_NVR_CLIENT_CONFIG_FILE", cfg)
        with_env("SERVICERADAR_NVR_CLIENT_TOKEN_FILE", tok)
        error = catch_error(read_prod_config())
        assert Exception.message(error) =~ expected
      end
    end

    test "selects the installed member without adopting or initializing a volume" do
      root = Path.join(System.tmp_dir!(), "recording-runtime-#{System.unique_integer([:positive, :monotonic])}")
      File.mkdir!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      spool = Path.join(root, "spool")
      File.mkdir!(spool)
      File.chmod!(spool, 0o700)
      path = Path.join(root, "identities.json")
      first = "00000000-0000-4000-8000-000000000011"
      second = "00000000-0000-4000-8000-000000000012"

      File.write!(
        path,
        Jason.encode!(%{"version" => 1, "members" => %{"camera-core-0" => first, "camera-core-1" => second}})
      )

      with_env("SERVICERADAR_CAMERA_RECORDING_IDENTITY_FILE", path)
      with_env("SERVICERADAR_CAMERA_RECORDING_MEMBER", "camera-core-1")
      with_env("SERVICERADAR_CAMERA_RECORDING_SPOOL_ROOT", spool)

      config = read_prod_config()[:serviceradar_core_elx]
      assert config[:camera_recording_storage_id] == second
      assert config[:camera_recording_enabled] == false
      assert File.ls!(spool) == []

      assert {:error, :storage_identity_missing} =
               Storage.open(spool, config[:camera_recording_storage_id])

      # The independently provisioned volume belongs to the other member.
      assert {:ok, _} = Storage.initialize(spool, first)
      marker = File.read!(Path.join(spool, ".storage-id"))

      assert {:error, :storage_identity_mismatch} =
               Storage.open(spool, config[:camera_recording_storage_id])

      assert File.read!(Path.join(spool, ".storage-id")) == marker

      with_env("SERVICERADAR_CAMERA_RECORDING_MEMBER", "camera-core-0")
      matching = read_prod_config()[:serviceradar_core_elx][:camera_recording_storage_id]
      assert matching == first
      assert {:ok, _} = Storage.open(spool, matching)

      with_env("SERVICERADAR_CAMERA_RECORDING_STORAGE_ID", first)
      error = catch_error(read_prod_config())
      assert Exception.message(error) =~ "conflicting_identity_sources"
      assert File.read!(Path.join(spool, ".storage-id")) == marker
    end
  end

  defp response_policy_document do
    %{
      "schema" => "serviceradar.automation.callback_response_policy/v1",
      "policies" => [
        %{
          "enabled" => true,
          "action" => "remote_access.ssh_ca.bundle.read",
          "action_version" => "1.0.0",
          "policy_version" => "ssh-policy-v1",
          "scope" => %{
            "tenant_id" => "platform",
            "controller_id" => "controller-farm01",
            "inventory_id" => 34,
            "job_template_id" => 42,
            "binding_id" => "binding-7",
            "binding_version" => 7,
            "approval_id" => "approval-8",
            "scm_revision" => String.duplicate("b", 40),
            "content_sha256" => String.duplicate("c", 64)
          },
          "review" => %{
            "state" => "approved",
            "reviewed_by_principal_type" => "human",
            "reviewed_by_principal_id" => "reviewer-1",
            "reviewed_at" => "2026-07-13T01:00:00.000000Z",
            "expires_at" => "2026-07-13T03:00:00.000000Z"
          },
          "signer_key_id" => "ca-main",
          "ca_keys" => [ca_key()],
          "targets" => [
            %{
              "state" => "ready",
              "target_identity" => %{
                "controller_id" => "controller-farm01",
                "inventory_id" => 34,
                "awx_host_id" => 100,
                "canonical_device_uid" => "device:linux-01"
              },
              "ca_key_ids" => ["ca-main"],
              "accounts" => [
                %{
                  "name" => "mfreeman",
                  "principals" => ["srp_v1_0123456789abcdefghijklmnop"]
                }
              ],
              "transaction" => %{}
            }
          ]
        }
      ]
    }
  end

  defp ca_key do
    type = "ssh-ed25519"
    key_bytes = :binary.copy(<<7>>, 32)
    blob = <<byte_size(type)::32, type::binary, byte_size(key_bytes)::32, key_bytes::binary>>

    %{
      "id" => "ca-main",
      "public_key" => type <> " " <> Base.encode64(blob),
      "fingerprint" => "SHA256:" <> Base.encode64(:crypto.hash(:sha256, blob), padding: false)
    }
  end
end
