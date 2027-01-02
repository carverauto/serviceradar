defmodule ServiceRadar.Routing.SnapshotIngestor.Normalize do
  @moduledoc false

  def valid_ip?(ip) when is_binary(ip) do
    trimmed = String.trim(ip)

    trimmed != "" and
      match?({:ok, _}, :inet.parse_address(String.to_charlist(trimmed)))
  end

  def valid_ip?(_), do: false

  def stale_observation?(%DateTime{} = prior, %DateTime{} = incoming) do
    DateTime.before?(incoming, prior)
  end

  def stale_observation?(_, _), do: false

  def publish_opts(opts) do
    Keyword.take(opts, [:publish, :in_transaction?, :enqueue, :after_publish])
  end

  def run_in_tx(repo, fun) do
    if Code.ensure_loaded?(repo) and function_exported?(repo, :transaction, 1) do
      case repo.transaction(fn ->
             case fun.() do
               :ok -> :ok
               {:error, reason} -> repo.rollback(reason)
             end
           end) do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      fun.()
    end
  end

  def normalize_igp_protocol(p) when p in ["isis", "ospf", "ospfv3"], do: p

  def normalize_igp_protocol(p) when is_binary(p),
    do: p |> String.trim() |> String.downcase() |> normalize_igp_protocol_str()

  def normalize_igp_protocol(_), do: nil

  defp normalize_igp_protocol_str(p) when p in ["isis", "ospf", "ospfv3"], do: p
  defp normalize_igp_protocol_str(_), do: nil

  def normalize_l2vpn_type(t) when t in ["vpls", "vpws", "spbm", "vrf"], do: t

  def normalize_l2vpn_type(t) when is_binary(t),
    do: t |> String.trim() |> String.downcase() |> normalize_l2vpn_type_str()

  def normalize_l2vpn_type(_), do: nil

  defp normalize_l2vpn_type_str(t) when t in ["vpls", "vpws", "spbm", "vrf"], do: t
  defp normalize_l2vpn_type_str(_), do: nil

  def normalize_source("gnmi"), do: "gnmi"
  def normalize_source(_), do: "snmp"

  def normalize_state(val) when is_binary(val), do: val |> String.trim() |> String.downcase()
  def normalize_state(_), do: "unknown"

  def parse_timestamp(%DateTime{} = dt), do: dt

  def parse_timestamp(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  def parse_timestamp(_), do: nil

  def get_list(map, key) do
    case get_val(map, key) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  def get_map(map, key) do
    case get_val(map, key) do
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  def maybe_put(map, _key, nil), do: map
  def maybe_put(map, key, val), do: Map.put(map, key, val)

  def get_opt_int(map, key) do
    case get_val(map, key) do
      v when is_integer(v) and v >= 0 -> v
      _ -> nil
    end
  end

  def get_int(map, key, default) do
    case get_val(map, key) do
      v when is_integer(v) and v >= 0 -> v
      _ -> default
    end
  end

  def get_val(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
