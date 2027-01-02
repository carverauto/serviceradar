defmodule ServiceRadar.Inventory.DeviceUidResolver do
  @moduledoc """
  Resolves edge-emitted device identifiers (such as mapper `mac-<12hex>`,
  `ip-<ip>`, `<partition>:<ip>`, or bare IPv4/IPv6 literals) to canonical
  DIRE `sr:<uuid>` `ocsf_devices.uid` values.

  Already-canonical identifiers (`sr:` and `serviceradar:`) and unrecognized
  or synthetic identifiers return immediately without querying the database.
  When no live device matches or the repository is unavailable, the trimmed
  input identifier is returned unchanged.
  """

  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Repo

  require Logger

  @mac_lookup_sql """
  SELECT d.uid
  FROM platform.device_identifiers AS i
  JOIN platform.ocsf_devices AS d
    ON d.uid = i.device_id
  WHERE i.identifier_type = 'mac'
    AND i.identifier_value = $1
    AND d.deleted_at IS NULL
  ORDER BY
    (d.uid LIKE 'sr:%') DESC,
    (d.deleted_reason IS DISTINCT FROM 'merged') DESC,
    i.verified DESC NULLS LAST,
    (i.confidence = 'strong') DESC,
    d.last_seen_time DESC NULLS LAST,
    d.uid ASC
  LIMIT 1
  """

  @mac_fallback_sql """
  SELECT d.uid
  FROM platform.ocsf_devices AS d
  WHERE d.deleted_at IS NULL
    AND d.mac IS NOT NULL
    AND upper(translate(d.mac, ':-.', '')) = $1
  ORDER BY
    (d.uid LIKE 'sr:%') DESC,
    (d.deleted_reason IS DISTINCT FROM 'merged') DESC,
    d.last_seen_time DESC NULLS LAST,
    d.uid ASC
  LIMIT 1
  """

  @ip_lookup_sql """
  SELECT d.uid
  FROM platform.ocsf_devices AS d
  WHERE d.ip = $1
    AND d.deleted_at IS NULL
  ORDER BY
    (d.uid LIKE 'sr:%') DESC,
    (d.deleted_reason IS DISTINCT FROM 'merged') DESC,
    d.last_seen_time DESC NULLS LAST,
    d.uid ASC
  LIMIT 1
  """

  @doc """
  Resolves `device_uid` to a canonical `ocsf_devices.uid` using `opts[:repo]`
  (defaulting to `ServiceRadar.Repo`). Returns the trimmed input unchanged
  when already canonical, unrecognized, not found, or if the repo is
  unavailable.
  """
  @spec resolve(String.t(), keyword()) :: String.t()
  def resolve(device_uid, opts \\ []) when is_binary(device_uid) do
    trimmed = String.trim(device_uid)

    if trimmed == "" or Ids.serviceradar_uuid?(trimmed) or Ids.service_device_id?(trimmed) do
      trimmed
    else
      case parse_mac_id(trimmed) do
        {:ok, mac_hex} ->
          repo = Keyword.get(opts, :repo, Repo)
          resolve_by_mac(repo, mac_hex, trimmed)

        :error ->
          case parse_ip_id(trimmed) do
            {:ok, ip} ->
              repo = Keyword.get(opts, :repo, Repo)
              resolve_by_ip(repo, ip, trimmed)

            :error ->
              trimmed
          end
      end
    end
  end

  defp resolve_by_mac(repo, mac_hex, fallback) do
    case query_uid(repo, @mac_lookup_sql, [mac_hex]) do
      {:ok, uid} ->
        uid

      :not_found ->
        case query_uid(repo, @mac_fallback_sql, [mac_hex]) do
          {:ok, uid} -> uid
          _ -> fallback
        end

      :error ->
        fallback
    end
  end

  defp resolve_by_ip(repo, ip, fallback) do
    case query_uid(repo, @ip_lookup_sql, [ip]) do
      {:ok, uid} -> uid
      _ -> fallback
    end
  end

  defp query_uid(repo, sql, params) do
    if Code.ensure_loaded?(repo) and function_exported?(repo, :query, 2) do
      case repo.query(sql, params) do
        {:ok, %{rows: [[uid | _] | _]}} when is_binary(uid) ->
          case String.trim(uid) do
            "" -> :not_found
            canonical -> {:ok, canonical}
          end

        {:ok, %{rows: []}} ->
          :not_found

        {:ok, _} ->
          :not_found

        {:error, reason} ->
          Logger.debug("device_uid canonical lookup failed", reason: inspect(reason))
          :error
      end
    else
      :error
    end
  rescue
    exception ->
      Logger.debug("device_uid canonical lookup raised", reason: Exception.message(exception))
      :error
  catch
    :exit, reason ->
      Logger.debug("device_uid canonical lookup exited", reason: inspect(reason))
      :error
  end

  defp parse_mac_id(value) do
    case Regex.run(~r/\Amac-(.+)\z/i, value, capture: :all_but_first) do
      [raw_mac] ->
        hex =
          raw_mac
          |> String.replace(~r/[:\-\.]/, "")
          |> String.upcase()

        if byte_size(hex) == 12 and String.match?(hex, ~r/\A[0-9A-F]{12}\z/) do
          {:ok, hex}
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp parse_ip_id(value) do
    cond do
      Regex.match?(~r/\Aip-/i, value) ->
        candidate = value |> String.slice(3..-1//1) |> String.trim()
        if valid_ip?(candidate), do: {:ok, candidate}, else: :error

      valid_ip?(value) ->
        {:ok, value}

      String.contains?(value, ":") ->
        case String.split(value, ":", parts: 2) do
          [partition, candidate] when partition != "" ->
            trimmed = String.trim(candidate)
            if valid_ip?(trimmed), do: {:ok, trimmed}, else: :error

          _ ->
            :error
        end

      true ->
        :error
    end
  end

  defp valid_ip?(value) when is_binary(value) do
    value != "" and match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(value)))
  end
end
