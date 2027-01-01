defmodule ServiceRadar.NetworkConfig.EnvelopeKey do
  @moduledoc """
  Derives per-assignment, epoch-rotated 32-byte AES-256-GCM envelope keys for
  `serviceradar-ncm-chasm` record-return secret sealing and Configure RPC delivery.

  Keys are derived in memory via HMAC-SHA256 from the deployment's Vault key
  material and never persisted in `addon_assignments.params` JSONB. Delivering
  both the current and previous epoch keys over Configure RPC lets in-flight
  commands unseal across epoch boundaries without interrupting rollouts.
  """

  @rotation_seconds 86_400

  @spec rotation_seconds() :: pos_integer()
  def rotation_seconds, do: @rotation_seconds

  @spec epoch_for(integer()) :: integer()
  def epoch_for(unix_seconds \\ System.system_time(:second)) when is_integer(unix_seconds) do
    div(unix_seconds, @rotation_seconds)
  end

  @spec current_key_b64(String.t(), String.t(), integer()) :: String.t()
  def current_key_b64(agent_id, assignment_id, unix_seconds \\ System.system_time(:second))
      when is_binary(agent_id) and is_binary(assignment_id) and is_integer(unix_seconds) do
    derive_key_b64(agent_id, assignment_id, epoch_for(unix_seconds))
  end

  @spec active_keys_b64(String.t(), String.t(), integer()) :: {String.t(), String.t()}
  def active_keys_b64(agent_id, assignment_id, unix_seconds \\ System.system_time(:second))
      when is_binary(agent_id) and is_binary(assignment_id) and is_integer(unix_seconds) do
    epoch = epoch_for(unix_seconds)

    {derive_key_b64(agent_id, assignment_id, epoch),
     derive_key_b64(agent_id, assignment_id, epoch - 1)}
  end

  @spec derive_key_b64(String.t(), String.t(), integer()) :: String.t()
  def derive_key_b64(agent_id, assignment_id, epoch)
      when is_binary(agent_id) and is_binary(assignment_id) and is_integer(epoch) do
    info = "ncm-envelope:v1:#{String.trim(agent_id)}:#{String.trim(assignment_id)}:#{epoch}"

    :hmac
    |> :crypto.mac(:sha256, master_key_bytes(), info)
    |> Base.encode64()
  end

  @spec configure_params(String.t(), String.t(), map(), integer()) :: map()
  def configure_params(
        agent_id,
        assignment_id,
        params,
        unix_seconds \\ System.system_time(:second)
      )
      when is_binary(agent_id) and is_binary(assignment_id) and is_map(params) do
    case non_blank(Map.get(params, "envelope_key_b64")) do
      nil ->
        {current, previous} = active_keys_b64(agent_id, assignment_id, unix_seconds)

        params
        |> Map.put("envelope_key_b64", current)
        |> Map.put("previous_envelope_key_b64", previous)

      _explicit ->
        params
    end
  end

  defp master_key_bytes do
    resolve_env_key!()
  end

  defp resolve_env_key! do
    key_b64 =
      non_blank(System.get_env("CLOAK_KEY")) ||
        read_key_file(System.get_env("CLOAK_KEY_FILE")) ||
        non_blank(Application.get_env(:serviceradar_core, :cloak_key)) ||
        dev_fallback_key!()

    case Base.decode64(key_b64) do
      {:ok, key} when byte_size(key) == 32 -> key
      _ -> raise "Invalid CLOAK_KEY for NCM envelope key derivation"
    end
  end

  defp read_key_file(path) when is_binary(path) and path != "" do
    case File.read(path) do
      {:ok, contents} -> non_blank(contents)
      _ -> nil
    end
  end

  defp read_key_file(_), do: nil

  defp dev_fallback_key! do
    if Application.get_env(:serviceradar_core, :env, :prod) in [:dev, :test] do
      :sha256
      |> :crypto.hash("serviceradar_dev_key_do_not_use_in_prod")
      |> Base.encode64()
    else
      raise "CLOAK_KEY is required to derive NCM envelope keys in production"
    end
  end

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil
end
