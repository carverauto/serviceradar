defmodule ServiceRadar.NetworkConfig.PluginIngestor.Artifacts do
  @moduledoc """
  Object-key authorization, fetching, SHA-256/UTF-8 verification, and cleanup
  for staged Wasm NCM configuration artifacts.

  Canonical `serviceradar.ncm_config_batch.v1` entries must reference keys matching
  their exact `config_kind`:

      agent-artifacts/<agent_id>/<assignment_id>/ncm-config/<config_kind>/<32-lower-hex>

  where `<config_kind>` is `running`, `startup`, or `scoped_gnmi`.

  Legacy OpenText NOM `running_config` entries must reference legacy keys:

      agent-artifacts/<agent_id>/<assignment_id>/opentext-nom/running-config/<device>[/<32-lower-hex>]
  """

  alias ServiceRadar.DataService.Client
  alias ServiceRadar.Sync.Client, as: SyncClient

  require Logger

  @artifact_timeout 30_000
  @allowed_config_kinds ~w(running startup scoped_gnmi)

  @type expected_key ::
          {:canonical, atom() | String.t() | nil} | {:legacy, atom() | String.t() | nil}

  @doc """
  Fetches the staged configuration artifact for an extracted reference,
  verifying ownership, expected contract/config_kind binding, SHA-256 digest,
  and UTF-8 validity.
  """
  @spec fetch_body(map(), map(), keyword()) :: {:ok, binary()} | {:error, term()}
  def fetch_body(%{object_key: object_key, sha256: sha256} = ref, status, opts \\ []) do
    fetcher = Keyword.get(opts, :artifact_fetcher, &default_fetch/1)
    expected = {Map.get(ref, :contract_mode, :canonical), Map.get(ref, :config_kind)}

    with :ok <- authorize_object_key(object_key, Map.get(ref, :assignment_id), status, expected),
         {:ok, body} <- normalize_fetch(fetcher.(object_key)) do
      verify_body(body, sha256)
    end
  end

  @doc """
  Verifies that `object_key` belongs to the host-attested agent and assignment
  and matches the expected contract mode and `config_kind`.
  """
  @spec authorize_object_key(String.t(), String.t() | nil, map(), expected_key()) ::
          :ok | {:error, atom()}
  def authorize_object_key(object_key, assignment, status, expected) do
    agent_id = status_agent_id(status)

    cond do
      agent_id in [nil, ""] ->
        {:error, :running_config_artifact_agent_unknown}

      not is_binary(object_key) or String.contains?(object_key, "..") ->
        {:error, :running_config_artifact_key_invalid}

      not String.starts_with?(object_key, "agent-artifacts/#{agent_id}/") ->
        {:error, :running_config_artifact_key_not_owned}

      is_nil(assignment) or
          not String.starts_with?(object_key, "agent-artifacts/#{agent_id}/#{assignment}/") ->
        {:error, :running_config_artifact_assignment_not_owned}

      not authorized_key_shape?(object_key, expected) ->
        {:error, :running_config_artifact_key_invalid}

      true ->
        :ok
    end
  end

  @doc "Deletes every authorized artifact reference in `refs` (`[{key, assignment_id, expected}]`)."
  @spec delete_all([{String.t(), String.t() | nil, expected_key()}], map(), keyword()) ::
          :ok | {:error, :running_config_artifact_cleanup_failed}
  def delete_all(refs, status, opts \\ []) do
    refs
    |> Enum.uniq()
    |> Enum.reduce(:ok, fn {key, assignment, expected}, result ->
      cleanup =
        with :ok <- authorize_object_key(key, assignment, status, expected) do
          delete_artifact(key, opts)
        end

      case cleanup do
        :ok ->
          result

        {:error, _reason} ->
          Logger.warning("Staged running-config cleanup failed")
          {:error, :running_config_artifact_cleanup_failed}
      end
    end)
  end

  @spec status_agent_id(map() | term()) :: String.t() | nil
  def status_agent_id(status) when is_map(status) do
    value = Map.get(status, :agent_id) || Map.get(status, "agent_id")
    if is_binary(value), do: String.trim(value)
  end

  def status_agent_id(_status), do: nil

  defp authorized_key_shape?(key, {:canonical, expected_kind}) do
    expected_str = normalize_expected_kind(expected_kind)

    case String.split(key, "/") do
      ["agent-artifacts", agent, assignment, "ncm-config", kind, attempt] ->
        prefix_segment_valid?(agent, assignment) and
          expected_str in @allowed_config_kinds and
          kind == expected_str and
          hex32?(attempt)

      _ ->
        false
    end
  end

  defp authorized_key_shape?(key, {:legacy, expected_kind}) do
    if normalize_expected_kind(expected_kind) == "running" do
      case String.split(key, "/") do
        ["agent-artifacts", agent, assignment, "opentext-nom", "running-config", device] ->
          prefix_segment_valid?(agent, assignment) and legacy_nom_device?(device)

        ["agent-artifacts", agent, assignment, "opentext-nom", "running-config", device, attempt] ->
          prefix_segment_valid?(agent, assignment) and
            Regex.match?(~r/\A[1-9][0-9]*\z/, device) and
            hex32?(attempt)

        _ ->
          false
      end
    else
      false
    end
  end

  defp authorized_key_shape?(_key, _expected), do: false

  defp normalize_expected_kind(kind) when kind in [:running, :startup, :scoped_gnmi],
    do: Atom.to_string(kind)

  defp normalize_expected_kind(kind) when kind in @allowed_config_kinds, do: kind
  defp normalize_expected_kind(_other), do: nil

  defp prefix_segment_valid?(agent, assignment) do
    Enum.all?([agent, assignment], &Regex.match?(~r/\A[A-Za-z0-9._:-]+\z/, &1))
  end

  defp hex32?(value), do: Regex.match?(~r/\A[0-9a-f]{32}\z/, value)

  defp legacy_nom_device?(device) do
    device not in [".", ".."] and Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, device)
  end

  defp delete_artifact(key, opts) do
    deleter = Keyword.get(opts, :artifact_deleter, &default_delete/1)

    case deleter.(key) do
      :ok -> :ok
      {:ok, _response} -> :ok
      _other -> {:error, :running_config_artifact_cleanup_failed}
    end
  rescue
    _error -> {:error, :running_config_artifact_cleanup_failed}
  catch
    _kind, _reason -> {:error, :running_config_artifact_cleanup_failed}
  end

  defp normalize_fetch({:ok, {_info, data}}) when is_binary(data), do: {:ok, data}
  defp normalize_fetch({:ok, data}) when is_binary(data), do: {:ok, data}
  defp normalize_fetch({:error, :not_found}), do: {:error, :running_config_artifact_not_found}

  defp normalize_fetch({:error, {:not_found, _detail}}),
    do: {:error, :running_config_artifact_not_found}

  defp normalize_fetch({:error, reason}) do
    if artifact_not_found_error?(reason) do
      {:error, :running_config_artifact_not_found}
    else
      {:error, {:running_config_artifact_fetch_failed, reason}}
    end
  end

  defp normalize_fetch(other), do: {:error, {:running_config_artifact_fetch_failed, other}}

  defp artifact_not_found_error?(%{status: 5}), do: true
  defp artifact_not_found_error?(%{code: :not_found}), do: true
  defp artifact_not_found_error?(_reason), do: false

  defp verify_body(body, expected_sha256) do
    actual = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

    cond do
      actual != String.downcase(expected_sha256) ->
        {:error, :running_config_artifact_hash_mismatch}

      not String.valid?(body) ->
        {:error, :running_config_artifact_not_utf8}

      true ->
        {:ok, body}
    end
  end

  defp default_fetch(object_key) do
    Client.with_direct_channel(
      fn channel ->
        SyncClient.download_object(channel, object_key, timeout: @artifact_timeout)
      end,
      timeout: @artifact_timeout,
      connect_timeout_ms: @artifact_timeout
    )
  end

  defp default_delete(object_key) do
    Client.with_direct_channel(
      fn channel -> SyncClient.delete_object(channel, object_key, timeout: @artifact_timeout) end,
      timeout: @artifact_timeout,
      connect_timeout_ms: @artifact_timeout
    )
  end
end
