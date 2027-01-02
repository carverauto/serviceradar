defmodule ServiceRadar.NetworkConfig.PluginIngestor do
  @moduledoc """
  Ingests staged Wasm NCM configuration plugin results into
  `ServiceRadar.NetworkConfig.Ingest`.

  Supports the provider-neutral `serviceradar.ncm_config_batch.v1` contract
  (`labels.kind == "ncm_config_batch"` and
  `labels.schema == "serviceradar.ncm_config_batch.v1"`) alongside the separate
  legacy OpenText NOM `running_config` decoder. Configuration bodies are always
  read from staged datasvc artifacts (never inline in `details`), verified
  against SHA-256 and UTF-8, stamped with host-attested `source`
  (`"wasm:<plugin_id>"` from `PluginResultProvenanceV1.plugin_id`) and
  `transport_used: "external_ncm"`, and checked for cut-over supersession.
  """

  @behaviour ServiceRadar.Observability.PluginResultHandler

  alias ServiceRadar.NetworkConfig.Ingest
  alias ServiceRadar.NetworkConfig.PluginIngestor.Artifacts
  alias ServiceRadar.NetworkConfig.PluginIngestor.Capabilities
  alias ServiceRadar.NetworkConfig.PluginIngestor.DeviceLookup
  alias ServiceRadar.NetworkConfig.PluginIngestor.SupersedeCheck
  alias ServiceRadar.Observability.PluginResultHandlerOutcome

  require Logger

  @batch_schema "serviceradar.ncm_config_batch.v1"
  @allowed_formats ~w(cli_text yang_json_ietf yang_json yang_xml)

  @refused_reasons [
    :missing_running_config,
    :running_config_result_incomplete,
    :running_config_artifact_agent_unknown,
    :running_config_artifact_key_invalid,
    :running_config_artifact_key_not_owned,
    :running_config_artifact_assignment_not_owned,
    :running_config_artifact_not_found,
    :running_config_artifact_hash_mismatch,
    :running_config_artifact_not_utf8,
    :ncm_config_device_not_found,
    :ncm_config_device_ambiguous,
    :ncm_config_capability_missing,
    :ncm_config_inline_body_forbidden,
    :invalid_ncm_config_kind
  ]

  @impl true
  def settled_reasons, do: []

  @impl true
  def refused_reasons, do: @refused_reasons

  @doc "Strips forbidden inline config bodies from supported NCM payloads before status persistence."
  @spec sanitize_payload(term()) :: term()
  def sanitize_payload(payload), do: Capabilities.sanitize_payload(payload, &supports?(&1, %{}))

  @impl true
  @spec supports?(map() | list(), map()) :: boolean()
  def supports?(payload, status \\ %{})

  def supports?(payload, status) when is_list(payload),
    do: Enum.any?(payload, &supports?(&1, status))

  def supports?(payload, _status) when is_map(payload),
    do: batch_payload?(payload) or legacy_kind?(payload)

  def supports?(_payload, _status), do: false

  @impl true
  @spec ingest(map() | list(), map(), keyword()) :: PluginResultHandlerOutcome.t()
  def ingest(payload, _status, opts \\ [])

  def ingest(payload, status, opts) when is_map(payload) or is_list(payload) do
    raw_result =
      try do
        ingest_payload(payload, status, opts)
      rescue
        error ->
          Logger.error("Staged running-config ingest failed: #{inspect(error.__struct__)}")
          {:error, :running_config_ingest_failed}
      catch
        kind, _reason ->
          Logger.error("Staged running-config ingest caught #{inspect(kind)}")
          {:error, :running_config_ingest_failed}
      end

    result = classify_ingest_result(raw_result, payload, status)

    if Keyword.get(opts, :defer_artifact_cleanup, false) do
      result
    else
      case discard_artifacts(payload, status, opts) do
        :ok -> result
        {:error, _reason} = error -> error
      end
    end
  end

  @doc "Deletes all owned NCM config artifacts, even when result validation fails."
  @spec discard_artifacts(map() | list(), map(), keyword()) :: :ok | {:error, term()}
  def discard_artifacts(payload, status, opts \\ []) do
    payload
    |> List.wrap()
    |> Enum.filter(&supports?(&1, status))
    |> Enum.flat_map(&decode_entries/1)
    |> Enum.map(fn {mode, entry} ->
      {artifact_object_key(entry), assignment_id(entry), expected_artifact_key(mode, entry)}
    end)
    |> Enum.reject(fn {key, _assignment, _expected} -> is_nil(key) end)
    |> Artifacts.delete_all(status, opts)
  end

  @doc """
  Extracts the device/lookup, host-attested source, NCM metadata, and artifact
  reference from a config result entry. The returned map never contains the body.
  """
  @spec extract(map(), map()) :: {:ok, map()} | {:error, term()}
  def extract(payload, status \\ %{}) when is_map(payload) do
    mode = if legacy_kind?(payload), do: :legacy, else: :canonical
    extract_entry(payload, status, mode)
  end

  @doc """
  Fetches the staged configuration artifact for an extracted reference,
  verifying ownership, kind binding, SHA-256 digest, and UTF-8 validity.
  """
  @spec fetch_body(map(), map(), keyword()) :: {:ok, binary()} | {:error, term()}
  defdelegate fetch_body(ref, status, opts \\ []), to: Artifacts

  defp extract_entry(payload, status, mode) when is_map(payload) do
    details = details_map(payload)

    if Capabilities.inline_body_present?(details) do
      {:error, :ncm_config_inline_body_forbidden}
    else
      device_uid = extract_device_uid(payload, mode)
      device_lookup = normalize_device_lookup(Map.get(details, "device_lookup"))
      object_key = artifact_object_key(payload)
      sha256 = artifact_sha256(payload)
      has_identity? = not blank?(device_uid) or (mode == :canonical and is_map(device_lookup))

      with {:ok, config_kind} <- parse_config_kind(details, mode),
           true <- has_identity? and not blank?(object_key) and not blank?(sha256) do
        {:ok,
         %{
           contract_mode: mode,
           device_uid: string_or_nil(device_uid),
           device_lookup: if(mode == :canonical, do: device_lookup),
           source: attested_source(status),
           transport_used: "external_ncm",
           config_kind: config_kind,
           config_format: parse_config_format(details),
           vendor_syntax: string_or_nil(Map.get(details, "vendor_syntax")),
           retrieved_at: parse_retrieved_at(Map.get(details, "retrieved_at")),
           external_revision_id: string_or_nil(Map.get(details, "external_revision_id")),
           secrets_masked: parse_secrets_masked(details, mode),
           includes_implicit_defaults: Map.get(details, "includes_implicit_defaults") == true,
           yang_models: list_or_empty(Map.get(details, "yang_models")),
           scope_paths: list_or_empty(Map.get(details, "scope_paths")),
           object_key: object_key,
           assignment_id: assignment_id(payload),
           sha256: sha256
         }}
      else
        false -> {:error, :missing_running_config}
        {:error, _reason} = error -> error
      end
    end
  end

  defp classify_ingest_result(:ok, _payload, _status), do: :ok

  defp classify_ingest_result({:error, reason}, payload, status)
       when reason in @refused_reasons do
    {:refused, reason, refusal_metadata(payload, status)}
  end

  defp classify_ingest_result({:error, _reason} = error, _payload, _status), do: error

  defp refusal_metadata(payload, status) when is_map(payload) do
    mode = if legacy_kind?(payload), do: :legacy, else: :canonical

    %{
      agent_id: Artifacts.status_agent_id(status),
      assignment_id: assignment_id(payload),
      device_uid: string_or_nil(extract_device_uid(payload, mode)),
      object_key: artifact_object_key(payload)
    }
  end

  defp refusal_metadata(_payload, status) do
    %{agent_id: Artifacts.status_agent_id(status)}
  end

  defp ingest_payload(payload, status, opts) when is_list(payload) do
    payload
    |> Enum.filter(&supports?(&1, status))
    |> reduce_entry_results(&ingest_payload(&1, status, opts))
  end

  defp ingest_payload(payload, status, opts) do
    details = details_map(payload)

    cond do
      Capabilities.inline_body_present?(details) ->
        {:error, :ncm_config_inline_body_forbidden}

      details["complete"] == false ->
        {:error, :running_config_result_incomplete}

      batch_payload?(payload) ->
        with :ok <- Capabilities.verify_canonical(status, opts) do
          payload
          |> canonical_entries()
          |> reduce_entry_results(&ingest_entry(&1, status, opts))
        end

      true ->
        with :ok <- Capabilities.verify_legacy_identity(status) do
          payload
          |> legacy_entries()
          |> reduce_entry_results(&ingest_entry(&1, status, opts))
        end
    end
  end

  defp reduce_entry_results(entries, ingest_fun) do
    Enum.reduce_while(entries, :ok, fn entry, acc ->
      case ingest_fun.(entry) do
        :ok -> {:cont, acc}
        {:error, reason} when reason in @refused_reasons -> {:cont, first_refusal(acc, reason)}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp first_refusal(:ok, reason), do: {:error, reason}
  defp first_refusal(refusal, _reason), do: refusal

  defp ingest_entry({mode, entry_payload}, status, opts) do
    with {:ok, ref} <- extract_entry(entry_payload, status, mode),
         :ok <-
           Artifacts.authorize_object_key(
             ref.object_key,
             ref.assignment_id,
             status,
             {ref.contract_mode, ref.config_kind}
           ),
         {:ok, device_uid} <- DeviceLookup.resolve(ref, opts),
         {:ok, body} <- Artifacts.fetch_body(ref, status, opts),
         {:ok, superseded?} <-
           SupersedeCheck.superseded?(device_uid, ref.config_kind, ref.source, opts) do
      if superseded? do
        :ok
      else
        submit_revision(ref, device_uid, body, status, opts)
      end
    end
  end

  defp submit_revision(ref, device_uid, body, status, opts) do
    capture_metadata =
      %{
        "includes_implicit_defaults" => ref.includes_implicit_defaults,
        "secrets_masked" => ref.secrets_masked
      }
      |> maybe_put_string("external_revision_id", ref.external_revision_id)
      |> maybe_put_string("plugin_id", Capabilities.provenance_plugin_id(status))

    attrs =
      ref
      |> Map.take([
        :source,
        :transport_used,
        :config_kind,
        :config_format,
        :vendor_syntax,
        :retrieved_at,
        :external_revision_id,
        :secrets_masked,
        :yang_models,
        :scope_paths
      ])
      |> Map.put(:device_uid, device_uid)
      |> Map.put(:return_id, canonical_return_id(ref, device_uid))
      |> Map.put(:metadata, capture_metadata)
      |> Map.put(:body, body)
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    submitter = Keyword.get(opts, :submitter, &Ingest.submit/2)

    case submitter.(attrs, Keyword.take(opts, [:actor, :parser, :projector])) do
      {:ok, _status, _revision} -> :ok
      {:ok, _status, _revision, _facts} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp canonical_return_id(%{contract_mode: :canonical} = ref, device_uid) do
    raw = "#{ref.object_key}:#{device_uid}:#{ref.config_kind}:#{ref.sha256}"
    digest = :sha256 |> :crypto.hash(raw) |> Base.encode16(case: :lower) |> binary_part(0, 32)
    "wasm-ncm-#{digest}"
  end

  defp canonical_return_id(_ref, _device_uid), do: nil

  defp attested_source(status) do
    case Capabilities.provenance_plugin_id(status) do
      plugin_id when is_binary(plugin_id) -> "wasm:" <> plugin_id
      nil -> "opentext-nom"
    end
  end

  defp decode_entries(payload) do
    if batch_payload?(payload), do: canonical_entries(payload), else: legacy_entries(payload)
  end

  defp canonical_entries(payload) do
    details = details_map(payload)
    labels = scoped_batch_labels(labels_map(payload))
    details_schema = Map.get(details, "schema")
    schema_ok? = is_nil(details_schema) or details_schema == @batch_schema

    case {schema_ok?, Map.fetch(details, "entries")} do
      {true, {:ok, entries}} when is_list(entries) ->
        Enum.map(entries, fn
          entry when is_map(entry) ->
            {:canonical, %{"labels" => labels, "details" => entry}}

          _invalid ->
            {:canonical, %{"labels" => labels, "details" => %{}}}
        end)

      _invalid ->
        [{:canonical, %{"labels" => labels, "details" => %{}}}]
    end
  end

  defp legacy_entries(payload) do
    details = details_map(payload)
    labels = labels_map(payload)

    case Map.fetch(details, "running_configs") do
      {:ok, entries} when is_list(entries) and entries != [] ->
        scoped = scoped_batch_labels(labels)

        Enum.map(entries, fn
          entry when is_map(entry) ->
            {:legacy,
             %{"labels" => Map.put(scoped, "kind", "running_config"), "details" => entry}}

          _invalid ->
            {:legacy, %{"labels" => Map.put(scoped, "kind", "running_config"), "details" => %{}}}
        end)

      {:ok, _invalid} ->
        [{:legacy, %{"labels" => scoped_batch_labels(labels), "details" => %{}}}]

      :error ->
        [{:legacy, payload}]
    end
  end

  defp scoped_batch_labels(labels) do
    case Map.get(labels, "assignment_id") || Map.get(labels, :assignment_id) do
      id when is_binary(id) and id != "" -> %{"assignment_id" => id}
      _ -> %{}
    end
  end

  defp expected_artifact_key(:canonical, entry) do
    case parse_config_kind(details_map(entry), :canonical) do
      {:ok, kind} -> {:canonical, kind}
      {:error, _} -> {:canonical, nil}
    end
  end

  defp expected_artifact_key(:legacy, _entry), do: {:legacy, :running}

  defp batch_payload?(payload) do
    labels = labels_map(payload)

    label_value(labels, "kind") == "ncm_config_batch" and
      label_value(labels, "schema") == @batch_schema
  end

  defp legacy_kind?(payload) do
    not batch_payload?(payload) and
      (label_value(labels_map(payload), "kind") == "running_config" or
         Map.get(details_map(payload), "kind") == "running_config")
  end

  defp label_value(labels, "kind"), do: Map.get(labels, "kind") || Map.get(labels, :kind)
  defp label_value(labels, "schema"), do: Map.get(labels, "schema") || Map.get(labels, :schema)

  defp parse_config_kind(details, :canonical) do
    case Map.get(details, "config_kind") do
      kind when kind in ["running", :running] -> {:ok, :running}
      kind when kind in ["startup", :startup] -> {:ok, :startup}
      kind when kind in ["scoped_gnmi", :scoped_gnmi] -> {:ok, :scoped_gnmi}
      _other -> {:error, :invalid_ncm_config_kind}
    end
  end

  defp parse_config_kind(details, :legacy) do
    case Map.get(details, "config_kind") do
      kind when kind in [nil, "", "running", :running] -> {:ok, :running}
      _other -> {:error, :invalid_ncm_config_kind}
    end
  end

  defp parse_secrets_masked(details, :legacy), do: Map.get(details, "secrets_masked") != false
  defp parse_secrets_masked(details, :canonical), do: Map.get(details, "secrets_masked") == true

  defp parse_config_format(details) do
    case Map.get(details, "config_format") do
      fmt when fmt in @allowed_formats -> fmt
      _ -> "cli_text"
    end
  end

  defp parse_retrieved_at(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_retrieved_at(%DateTime{} = dt), do: dt
  defp parse_retrieved_at(_value), do: nil

  defp normalize_device_lookup(map) when is_map(map) and map_size(map) > 0, do: map
  defp normalize_device_lookup(_other), do: nil
  defp list_or_empty(list) when is_list(list), do: list
  defp list_or_empty(_other), do: []

  defp assignment_id(payload) do
    labels = labels_map(payload)
    string_or_nil(Map.get(labels, "assignment_id") || Map.get(labels, :assignment_id))
  end

  defp extract_device_uid(payload, :canonical),
    do: payload |> details_map() |> Map.get("device_uid")

  defp extract_device_uid(payload, :legacy) do
    details = details_map(payload)
    labels = labels_map(payload)

    Map.get(details, "device_uid") || Map.get(labels, "device_uid") ||
      Map.get(labels, :device_uid) || Map.get(payload, "device_uid")
  end

  defp labels_map(payload) do
    case Map.get(payload, "labels") || Map.get(payload, :labels) do
      labels when is_map(labels) -> labels
      _ -> %{}
    end
  end

  defp artifact_object_key(payload),
    do: payload |> artifact_meta() |> Map.get("object_key") |> string_or_nil()

  defp artifact_sha256(payload) do
    payload |> details_map() |> Map.get("content_hash") |> string_or_nil() ||
      payload |> artifact_meta() |> Map.get("sha256") |> string_or_nil()
  end

  defp artifact_meta(payload) do
    case Map.get(details_map(payload), "artifact") do
      artifact when is_map(artifact) -> artifact
      _ -> %{}
    end
  end

  defp details_map(payload) do
    case Map.get(payload, "details") || Map.get(payload, :details) do
      details when is_map(details) -> details
      details when is_binary(details) -> decode_details_json(details)
      _ -> %{}
    end
  end

  defp decode_details_json(details) do
    case Jason.decode(details) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp maybe_put_string(map, _key, nil), do: map
  defp maybe_put_string(map, key, val), do: Map.put(map, key, val)
  defp blank?(value), do: value in [nil, ""]

  defp string_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp string_or_nil(_value), do: nil
end
