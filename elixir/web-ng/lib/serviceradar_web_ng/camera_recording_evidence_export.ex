defmodule ServiceRadarWebNG.CameraRecordingEvidenceExport do
  @moduledoc """
  Capability-gated evidence bundle export client over NATS RPC.

  Probes `integrity.rpc.evidence.capabilities.v1` before exposing export
  actions, enforces RBAC and camera authorization on the requested hold,
  appends an `:evidence_exported` `RecordingAccessAudit` row before invoking
  `integrity.rpc.evidence.bundle.v1`, and validates the returned HTTPS download
  response fail-closed.
  """

  alias ServiceRadar.Camera.RecordingAccessAudit
  alias ServiceRadar.NATS.Connection
  alias ServiceRadarWebNG.CameraRecordingEvidence

  @capabilities_subject "integrity.rpc.evidence.capabilities.v1"
  @capabilities_schema "integrity.evidence.capabilities.v1"
  @bundle_subject "integrity.rpc.evidence.bundle.v1"
  @bundle_schema "integrity.evidence.bundle.v1"
  @export_capability "evidence_bundle_export"
  @max_reply_bytes 16_384
  @probe_timeout_ms 1_500
  @export_timeout_ms 30_000

  @type capability_result :: %{
          export_available?: boolean(),
          paired?: boolean(),
          readiness_state: String.t(),
          anchoring: map() | nil
        }

  @type bundle_result :: %{
          hold_id: String.t(),
          hold_ref: String.t() | nil,
          download_url: String.t(),
          filename: String.t(),
          expires_at: String.t() | nil,
          manifest_sha256: String.t() | nil,
          export_statement_digest: String.t() | nil,
          export_receipt_leaf_index: integer() | nil,
          missing_facility_attestation_blocks: [String.t()],
          rebuilt_from_hold_package: boolean()
        }

  @doc """
  Returns true only when both recording evidence and opt-in bundle export are enabled.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    CameraRecordingEvidence.enabled?() and
      Application.get_env(:serviceradar_web_ng, :recording_evidence_export_enabled, false) == true
  end

  @doc """
  Probes the evidence provider's capabilities over `_INBOX.integrity-export.*`.

  Fails closed on timeout, malformed JSON, oversized replies, or unpaired/non-ready providers.
  """
  @spec probe_capabilities(keyword()) :: {:ok, capability_result()} | {:error, term()}
  def probe_capabilities(opts \\ []) do
    request_fn = Keyword.get(opts, :request, &nats_request/3)
    timeout_ms = Keyword.get(opts, :timeout_ms, @probe_timeout_ms)

    with {:ok, raw} when is_binary(raw) and byte_size(raw) <= @max_reply_bytes <-
           request_fn.(@capabilities_subject, "{}", timeout_ms),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(raw),
         {:ok, result} <- parse_capabilities(decoded) do
      {:ok, result}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_capabilities_response}
    end
  end

  @doc """
  Audits and requests an evidence bundle for an accepted recording hold.

  An `:evidence_exported` `RecordingAccessAudit` row is written before any NATS
  RPC is sent. If auditing fails, the export request is refused.
  """
  @spec export_bundle(map(), [String.t()], String.t(), keyword()) ::
          {:ok, bundle_result()} | {:error, term()}
  def export_bundle(hold, authorized_camera_source_ids, actor_id, opts \\ []) do
    request_fn = Keyword.get(opts, :request, &nats_request/3)
    audit_fn = Keyword.get(opts, :record_audit, &default_record_audit/2)
    scope = Keyword.get(opts, :scope)
    timeout_ms = Keyword.get(opts, :timeout_ms, @export_timeout_ms)

    with {:ok, validated} <- validate_export_request(hold, authorized_camera_source_ids, actor_id),
         :ok <- record_export_audit(audit_fn, validated, scope),
         payload =
           Jason.encode!(%{
             hold_id: validated.hold_id,
             authorized_camera_source_ids: validated.authorized_camera_source_ids,
             actor_id: validated.actor_id
           }),
         {:ok, raw} when is_binary(raw) and byte_size(raw) <= @max_reply_bytes <-
           request_fn.(@bundle_subject, payload, timeout_ms),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(raw) do
      parse_bundle_response(decoded, validated.hold_id)
    else
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_export_response}
    end
  end

  @doc """
  Formats an export error tuple into an operator-safe message.
  """
  @spec format_error(term()) :: String.t()
  def format_error({code, message}) when is_binary(code) and is_binary(message) and message != "" do
    "Evidence export failed (#{code}): #{message}"
  end

  def format_error(:invalid_hold_state), do: "Only accepted recording holds can be exported."
  def format_error(:unauthorized_camera), do: "You are not authorized to export footage for this camera."
  def format_error(:audit_failed), do: "Could not record the required export audit entry; export cancelled."
  def format_error(:timeout), do: "Evidence export timed out waiting for the provider."
  def format_error(:disconnected), do: "Evidence export provider is currently unreachable."
  def format_error(_reason), do: "Evidence export failed. Verify the evidence provider is paired and ready."

  defp parse_capabilities(
         %{
           "schema" => @capabilities_schema,
           "capabilities" => capabilities,
           "paired" => paired,
           "readiness_state" => readiness_state
         } = decoded
       )
       when is_list(capabilities) and is_boolean(paired) and is_binary(readiness_state) do
    export_available? =
      paired and readiness_state == "ready" and @export_capability in capabilities

    anchoring =
      case Map.get(decoded, "anchoring") do
        map when is_map(map) -> map
        _ -> nil
      end

    {:ok,
     %{
       export_available?: export_available?,
       paired?: paired,
       readiness_state: readiness_state,
       anchoring: anchoring
     }}
  end

  defp parse_capabilities(_other), do: {:error, :invalid_capabilities_response}

  defp validate_export_request(%{state: :accepted} = hold, authorized_ids, actor_id)
       when is_list(authorized_ids) and is_binary(actor_id) do
    hold_id = Map.get(hold, :id)
    camera_source_id = Map.get(hold, :camera_source_id)
    start_us = Map.get(hold, :start_us)
    end_us = Map.get(hold, :end_us)
    actor = String.trim(actor_id)

    authorized =
      authorized_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    cond do
      not (is_binary(hold_id) and hold_id != "" and is_binary(camera_source_id) and camera_source_id != "") ->
        {:error, :invalid_request}

      not (is_integer(start_us) and is_integer(end_us) and end_us > start_us) ->
        {:error, :invalid_request}

      actor == "" ->
        {:error, :invalid_actor}

      camera_source_id not in authorized ->
        {:error, :unauthorized_camera}

      true ->
        {:ok,
         %{
           hold_id: hold_id,
           camera_source_id: camera_source_id,
           start_us: start_us,
           end_us: end_us,
           kind: Map.get(hold, :kind),
           authorized_camera_source_ids: authorized,
           actor_id: actor
         }}
    end
  end

  defp validate_export_request(%{state: state}, _authorized, _actor_id) when state != :accepted,
    do: {:error, :invalid_hold_state}

  defp validate_export_request(_hold, _authorized, _actor_id), do: {:error, :invalid_request}

  defp record_export_audit(audit_fn, validated, scope) do
    attrs = %{
      event_kind: :evidence_exported,
      recording_hold_id: validated.hold_id,
      camera_source_id: validated.camera_source_id,
      actor_id: validated.actor_id,
      window_start_us: validated.start_us,
      window_end_us: validated.end_us,
      details: %{
        "hold_kind" => to_string(validated.kind || "export"),
        "camera_count" => length(validated.authorized_camera_source_ids)
      }
    }

    case audit_fn.(attrs, scope) do
      {:ok, _audit} -> :ok
      :ok -> :ok
      {:error, _reason} -> {:error, :audit_failed}
      _ -> {:error, :audit_failed}
    end
  end

  defp default_record_audit(attrs, _scope), do: RecordingAccessAudit.record(attrs)

  defp parse_bundle_response(
         %{
           "schema" => @bundle_schema,
           "ok" => true,
           "hold_id" => hold_id,
           "download_url" => download_url,
           "filename" => filename
         } = decoded,
         expected_hold_id
       )
       when is_binary(hold_id) and hold_id == expected_hold_id and is_binary(download_url) and is_binary(filename) and
              filename != "" do
    if valid_https_url?(download_url) do
      missing_blocks =
        decoded
        |> Map.get("missing_facility_attestation_blocks", [])
        |> case do
          list when is_list(list) -> Enum.filter(list, &is_binary/1)
          _ -> []
        end

      {:ok,
       %{
         hold_id: hold_id,
         hold_ref: optional_string(decoded, "hold_ref"),
         download_url: download_url,
         filename: filename,
         expires_at: optional_string(decoded, "expires_at"),
         manifest_sha256: optional_string(decoded, "manifest_sha256"),
         export_statement_digest: optional_string(decoded, "export_statement_digest"),
         export_receipt_leaf_index: optional_integer(decoded, "export_receipt_leaf_index"),
         missing_facility_attestation_blocks: missing_blocks,
         rebuilt_from_hold_package: Map.get(decoded, "rebuilt_from_hold_package") == true
       }}
    else
      {:error, :invalid_download_url}
    end
  end

  defp parse_bundle_response(%{"schema" => @bundle_schema, "ok" => false, "error" => code} = decoded, _expected_hold_id)
       when is_binary(code) and code != "" do
    message = optional_string(decoded, "message") || code
    {:error, {code, message}}
  end

  defp parse_bundle_response(_other, _expected_hold_id), do: {:error, :invalid_export_response}

  defp valid_https_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> true
      _ -> false
    end
  end

  defp optional_string(map, key) do
    case Map.get(map, key) do
      val when is_binary(val) and val != "" -> val
      _ -> nil
    end
  end

  defp optional_integer(map, key) do
    case Map.get(map, key) do
      val when is_integer(val) -> val
      _ -> nil
    end
  end

  defp nats_request(subject, body, timeout_ms) do
    # Dedicated reply prefix matching webNg.recordingEvidence.exportEnabled NATS grants.
    reply =
      "_INBOX.integrity-export." <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    with {:ok, conn} <- Connection.get(),
         {:ok, sid} <- Gnat.sub(conn, self(), reply) do
      try do
        with :ok <- Gnat.pub(conn, subject, body, reply_to: reply) do
          receive do
            {:msg, %{topic: ^reply, body: data}} -> {:ok, data}
          after
            timeout_ms -> {:error, :timeout}
          end
        end
      after
        Gnat.unsub(conn, sid)
      end
    end
  catch
    :exit, _ -> {:error, :disconnected}
  end
end
