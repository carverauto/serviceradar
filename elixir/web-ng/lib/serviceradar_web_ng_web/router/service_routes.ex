defmodule ServiceRadarWebNGWeb.Router.ServiceRoutes do
  @moduledoc false

  import ServiceRadarWebNGWeb.Router.RouteGroup

  defroutes do
    scope "/", ServiceRadarWebNGWeb do
      get("/health", HealthController, :ready)
      get("/health/live", HealthController, :live)
      get("/health/ready", HealthController, :ready)
      get("/metrics", MetricsController, :index)
    end

    scope "/api/security", ServiceRadarWebNGWeb do
      pipe_through([:csp_report, :rate_limit_api_default])

      post("/csp-report", CspReportController, :create)
    end

    scope "/api/northbound", ServiceRadarWebNGWeb.Api do
      pipe_through([:api, :rate_limit_api_default])

      post("/action-callbacks/:job_id", NorthboundActionCallbackController, :create)
    end

    # Acknowledge / Snooze / Resolve from inside a notification (design D7 Phase 1,
    # task 1.6.3). `ServiceRadar.Notifications.ActionLinks` builds these URLs; the
    # path names neither the alert nor the action, both of which are bound into the
    # token and read back off the persisted row.
    #
    # The GET renders a confirmation interstitial and changes NOTHING. Mail
    # scanners and link previewers fetch every URL in a message before a human sees
    # it, so an acting GET would let a spam filter acknowledge the fleet. Only the
    # POST redeems.
    scope "/api/notifications", ServiceRadarWebNGWeb.Api do
      pipe_through([:notification_action, :rate_limit_notification_action])

      get("/actions/:token", NotificationActionController, :show)
      post("/actions/:token", NotificationActionController, :create)
    end

    # The provider segment is part of the path so each provider gets a distinct URL
    # to register with. RawBodyReader buffers notification callbacks two ways:
    # `buffered?/1` matches the `/api/notifications/callbacks/` prefix on the raw
    # `request_path`, and `NotificationCallbackBody.callback?/1` matches the
    # URI-decoded `path_info` segments (so percent-encoded spellings of the
    # callback path get the same 1 MiB envelope and exact raw-byte retention for
    # signature verification, including the bare callbacks path).
    scope "/api/notifications/callbacks", ServiceRadarWebNGWeb.Api do
      pipe_through([:notification_callback, :rate_limit_notification_callback])

      post("/:provider", NotificationCallbackController, :create)
    end

    scope "/api/webhooks/v1", ServiceRadarWebNGWeb.Api do
      pipe_through(:inbound_webhook)
      post("/:id", InboundWebhookController, :create)
    end

    # Public webhook ingress for external camera stream-metadata integrations.
    # RawBodyReader buffers exact request bytes under `/api/cameras/metadata/webhooks/`
    # and StreamMetadataWebhookBody bounds the envelope to 256 KiB before forwarding
    # over NATS RPC to the configured stream-metadata service for signature verification.
    scope "/api/cameras/metadata/webhooks", ServiceRadarWebNGWeb.Api do
      pipe_through([:stream_metadata_webhook, :rate_limit_stream_metadata_webhook])

      post("/:integration_id", StreamMetadataWebhookController, :create)
    end

    scope "/api/v1/automation", ServiceRadarWebNGWeb.Api do
      pipe_through([:automation_callback, :rate_limit_automation_callback])

      post(
        "/callback-grants/:grant_id/actions/remote_access.ssh_ca.bundle.read",
        AutomationCallbackGrantController,
        :consume_ssh_ca_bundle
      )
    end

    scope "/api/docs", ServiceRadarWebNGWeb.Api do
      pipe_through(:api)

      get("/v1/admin/openapi.json", OpenapiController, :published_admin_v1)
    end

    # JSON:API pipeline for Ash resources (v2 API)
    pipeline :ash_json_api do
      # `application/vnd.api+json` is the JSON:API media type, and MIME maps it to the
      # "json-api" format rather than "json". Accepting only "json" turned away, with 406,
      # every client that asks for the media type the JSON:API spec tells it to use.
      plug(:accepts, ["json", "json-api"])
      plug(SecurityHeaders)
      plug(:fetch_session)
      plug(:skip_csrf_protection_for_bearer_auth)
      plug(:protect_from_forgery)
      plug(:fetch_current_scope_for_user)
      plug(:set_ash_actor)
      # Marks every action reachable through this pipeline as API-originated so
      # AshEvents (`ServiceRadar.Observability.Changes.StampEventSource`) can
      # stamp `metadata["source"] == "api"` -- see that module's moduledoc.
      plug(ApiSourceContext)
      plug(ServiceRadarWebNGWeb.Plugs.ApiErrorHandler)
    end

    scope "/", ServiceRadarWebNGWeb do
      pipe_through(:browser)

      get("/", PageController, :home)
    end

    # FieldSurvey mobile clients authenticate with OAuth/API bearer tokens and
    # stream Arrow IPC frames over WebSockets.
    scope "/v1", ServiceRadarWebNGWeb.Api do
      pipe_through(:api_key_auth)

      get("/field-survey/auth-check", FieldSurveyStreamController, :auth_check)
      get("/field-survey/:session_id/rf-observations", FieldSurveyStreamController, :rf_observations)
      get("/field-survey/:session_id/pose-samples", FieldSurveyStreamController, :pose_samples)
      get("/field-survey/:session_id/spectrum-observations", FieldSurveyStreamController, :spectrum_observations)
      post("/field-survey/:session_id/room-artifacts", FieldSurveyStreamController, :room_artifacts)
    end

    scope "/v1", ServiceRadarWebNGWeb.Api do
      pipe_through(:browser_raw_auth)

      get("/camera-relay-sessions/:id/stream", CameraRelayStreamController, :connect)
      get("/proxmox/console-sessions/:id/stream", ProxmoxConsoleStreamController, :connect)
      get("/remote-access/sessions/:id/stream", RemoteAccessStreamController, :connect)
    end

    scope "/.well-known", ServiceRadarWebNGWeb do
      pipe_through(:api)

      get("/oauth-protected-resource", OAuthMetadataController, :protected_resource)
      get("/oauth-protected-resource/mcp", OAuthMetadataController, :protected_resource)
      get("/oauth-authorization-server", OAuthMetadataController, :authorization_server)
      get("/serviceradar/mobile", Api.MobileController, :discovery)
    end

    scope "/mcp" do
      pipe_through(:mcp)

      forward("/", AshAi.Mcp.Router,
        otp_app: :serviceradar_web_ng,
        tools: Mcp.v1_tools(),
        mcp_resources: Mcp.v1_resources(),
        protocol_version_statement: "2025-03-26",
        mcp_name: "serviceradar",
        tool_argument_transformer: &Mcp.wrap_tool_arguments/3,
        instructions: Mcp.instructions()
      )
    end

    scope "/api", ServiceRadarWebNGWeb.Api do
      pipe_through([:archive_media_api, :rate_limit_api_user])

      get("/cameras/:camera_source_id/recordings/:id/init", CameraRecordingController, :init_object)
      get("/cameras/:camera_source_id/recordings/:id/fragments/:index", CameraRecordingController, :fragment)
      get("/cameras/:camera_source_id/timeline/blocks/:entry_id/init", CameraTimelineController, :init_object)
      get("/cameras/:camera_source_id/timeline/blocks/:entry_id/fragments/:index", CameraTimelineController, :fragment)
      get("/cameras/:camera_source_id/timeline/thumbnails/:kind/:id", CameraTimelineController, :thumbnail)
    end

    scope "/api", ServiceRadarWebNGWeb.Api do
      pipe_through([:archive_media_api, :rate_limit_camera_snapshot])

      get("/cameras/:camera_source_id/snapshot", CameraSnapshotController, :show)
    end

    scope "/api", ServiceRadarWebNGWeb.Api do
      pipe_through([:archive_playlist_api, :rate_limit_api_user])

      get("/cameras/:camera_source_id/recordings/:id/playlist.m3u8", CameraRecordingController, :playlist)
      get("/cameras/:camera_source_id/timeline/playlist.m3u8", CameraTimelineController, :playlist)
    end

    # Other scopes may use custom stacks.
    scope "/api", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_key_auth, :rate_limit_api_user])

      get("/devices/:uid/snmp", DeviceSNMPController, :index)
    end

    scope "/api", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_key_auth, :configuration_api, :rate_limit_api_user, :large_json_body])

      get("/devices/:uid/gnmi/collection", DeviceGnmiController, :show)
      put("/devices/:uid/gnmi/collection", DeviceGnmiController, :update)
      delete("/devices/:uid/gnmi/collection", DeviceGnmiController, :delete)
      put("/devices/:uid/interfaces/:interface_uid/gnmi", DeviceGnmiController, :update_interface)
      post("/devices/:uid/interfaces/gnmi/bulk", DeviceGnmiController, :bulk_update_interfaces)
    end

    scope "/api/v1/ncm", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_key_auth, :rate_limit_api_user, :large_json_body])

      get("/profiles", NcmController, :list_profiles)
      post("/profiles", NcmController, :create_profile)
      patch("/profiles/:id", NcmController, :update_profile)
      get("/revisions", NcmController, :list_revisions)
      get("/revisions/:id", NcmController, :show_revision)
      get("/captures", NcmController, :list_captures)
      get("/stanzas", NcmController, :list_stanzas)
      get("/diff", NcmController, :diff)
      get("/search", NcmController, :search)
      post("/search", NcmController, :search)
      post("/capture", NcmController, :capture)
      get("/scripts", NcmController, :list_scripts)
      post("/scripts", NcmController, :create_script)
      post("/scripts/:id/preview", NcmController, :preview_script)
      get("/capabilities", NcmController, :show_capabilities)
      post("/capabilities", NcmController, :probe_capabilities)
      patch("/capabilities", NcmController, :update_capabilities)
      get("/diagnostics", NcmController, :list_diagnostics)
      post("/diagnostics", NcmController, :create_diagnostic)
      post("/diagnostics/:id/preview", NcmController, :preview_diagnostic)
      get("/executions", NcmController, :list_executions)
      post("/executions", NcmController, :create_execution)
      get("/executions/:id", NcmController, :show_execution)
      post("/executions/:id/approve", NcmController, :approve_execution)
      post("/executions/:id/pause", NcmController, :pause_execution)
      post("/executions/:id/resume", NcmController, :resume_execution)
      post("/executions/:id/cancel", NcmController, :cancel_execution)
      post("/restore", NcmController, :restore)
      get("/compliance/packs", NcmController, :list_compliance_packs)
      post("/compliance/packs", NcmController, :create_compliance_pack)
      get("/compliance/results", NcmController, :list_compliance_results)
      get("/devices/:device_uid/effective-credential", NcmCredentialController, :effective_credential)
      post("/devices/:device_uid/test-access", NcmCredentialController, :test_access)
      post("/devices/:device_uid/credential-override", NcmCredentialController, :create_override)
    end

    scope "/api", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_auth, :rate_limit_api_user, :large_json_body])

      post("/query", QueryController, :execute)
      get("/srql/catalog", SrqlCatalogController, :show)
      get("/addon-fleet", AddonFleetController, :index)
      get("/devices", DeviceController, :index)
      get("/devices/ocsf/export", DeviceController, :ocsf_export)
      get("/devices/deleted-seen", DeletedDeviceController, :index)
      get("/devices/deleted-seen/summary", DeletedDeviceController, :summary)
      get("/devices/:uid", DeviceController, :show)
      get("/devices/:uid/workloads", DeviceWorkloadsController, :index)
      get("/devices/:uid/classification", DeviceClassificationController, :show)
      put("/devices/:uid/classification", DeviceClassificationController, :update)
      post("/devices/:uid/deleted-seen/keep", DeletedDeviceController, :keep)
      post("/devices/:uid/deleted-seen/add-as-new", DeletedDeviceController, :add_as_new)
      post("/devices/:uid/deleted-seen/restore", DeletedDeviceController, :restore)
      patch("/devices/metadata/batch", DeviceController, :batch_update_metadata)
      patch("/devices/:uid/metadata", DeviceController, :update_metadata)
      delete("/devices/:uid/metadata/facts/:key", DeviceController, :delete_metadata)
      put("/devices/:uid/source-facts/:fact_key", DeviceSourceFactController, :update)
      delete("/devices/:uid/source-facts/:fact_key", DeviceSourceFactController, :delete)
      post("/camera-relay-sessions", CameraRelaySessionController, :create)
      get("/camera-relay-sessions/:id", CameraRelaySessionController, :show)
      post("/camera-relay-sessions/:id/close", CameraRelaySessionController, :close)
      post("/camera-relay-sessions/:id/reconcile-close", CameraRelaySessionController, :reconcile_close)

      get(
        "/camera-relay-sessions/:id/close-observations/:command_id",
        CameraRelaySessionController,
        :close_observation
      )

      post("/camera-relay-sessions/:id/reconcile-open", CameraRelaySessionController, :reconcile_open)

      get(
        "/camera-relay-sessions/:id/open-observations/:command_id",
        CameraRelaySessionController,
        :open_observation
      )

      get("/cameras/search", CameraSemanticSearchController, :index)
      get("/cameras/:camera_source_id/recordings", CameraRecordingController, :index)
      get("/cameras/:camera_source_id/recordings/:id", CameraRecordingController, :show)
      get("/cameras/:camera_source_id/timeline", CameraTimelineController, :coverage)
      get("/cameras/:camera_source_id/timeline/clips", CameraTimelineController, :clips)
      get("/cameras/:camera_source_id/timeline/overlays", CameraTimelineController, :overlays)
      post("/proxmox/console-sessions", ProxmoxConsoleSessionController, :create)
      get("/proxmox/console-sessions/:id", ProxmoxConsoleSessionController, :show)
      post("/proxmox/console-sessions/:id/close", ProxmoxConsoleSessionController, :close)
      get("/remote-access/host-keys", RemoteAccessHostKeyController, :index)
      post("/remote-access/host-keys/observations", RemoteAccessHostKeyController, :observe)
      post("/remote-access/host-keys/:id/trust", RemoteAccessHostKeyController, :trust)
      post("/remote-access/host-keys/:id/reject", RemoteAccessHostKeyController, :reject)
      post("/remote-access/host-keys/:id/revoke", RemoteAccessHostKeyController, :revoke)
      post("/remote-access/host-keys/:id/rotate", RemoteAccessHostKeyController, :rotate)
      get("/remote-access/desktop-targets", RemoteAccessDesktopTargetController, :index)
      post("/remote-access/app-sessions", RemoteAccessTargetIntentController, :create_app)
      post("/remote-access/tcp-sessions", RemoteAccessTargetIntentController, :create_tcp)
      post("/remote-access/sessions", RemoteAccessSessionController, :create)
      get("/remote-access/devices/:device_uid/ssh-options", RemoteAccessSessionController, :ssh_options)
      get("/remote-access/sessions/:id", RemoteAccessSessionController, :show)
      post("/remote-access/sessions/:id/close", RemoteAccessSessionController, :close)
      post("/remote-access/sessions/:id/webrtc/session", RemoteDesktopWebRTCController, :create_session)

      post(
        "/remote-access/sessions/:id/webrtc/session/:viewer_session_id/answer",
        RemoteDesktopWebRTCController,
        :submit_answer
      )

      post(
        "/remote-access/sessions/:id/webrtc/session/:viewer_session_id/candidates",
        RemoteDesktopWebRTCController,
        :add_candidate
      )

      get(
        "/remote-access/sessions/:id/webrtc/session/:viewer_session_id",
        RemoteDesktopWebRTCController,
        :show_session
      )

      delete(
        "/remote-access/sessions/:id/webrtc/session/:viewer_session_id",
        RemoteDesktopWebRTCController,
        :close_session
      )

      get("/remote-access/file-transfers", RemoteAccessFileTransferController, :index)
      post("/remote-access/file-transfers", RemoteAccessFileTransferController, :create)
      get("/remote-access/recordings/:id", RemoteAccessRecordingController, :show)
      get("/remote-access/recordings/:id/events", RemoteAccessRecordingController, :events)
      get("/remote-access/recordings/:id/export", RemoteAccessRecordingController, :export)
      delete("/remote-access/recordings/:id", RemoteAccessRecordingController, :delete)
      post("/camera-relay-sessions/:id/webrtc/session", CameraRelayWebRTCController, :create_session)

      post(
        "/camera-relay-sessions/:id/webrtc/session/:viewer_session_id/answer",
        CameraRelayWebRTCController,
        :submit_answer
      )

      post(
        "/camera-relay-sessions/:id/webrtc/session/:viewer_session_id/candidates",
        CameraRelayWebRTCController,
        :add_candidate
      )

      get(
        "/camera-relay-sessions/:id/webrtc/session/:viewer_session_id",
        CameraRelayWebRTCController,
        :show_session
      )

      delete(
        "/camera-relay-sessions/:id/webrtc/session/:viewer_session_id",
        CameraRelayWebRTCController,
        :close_session
      )

      get("/spatial/samples", SpatialController, :index)
      get("/spatial/scene", SpatialController, :scene)
      get("/spatial/room-artifacts", SpatialController, :room_artifacts)
      get("/spatial/room-artifacts/:id/download", SpatialController, :download_room_artifact)
      get("/spatial/field-surveys/:session_id/export", SpatialController, :field_survey_export)
    end
  end
end
