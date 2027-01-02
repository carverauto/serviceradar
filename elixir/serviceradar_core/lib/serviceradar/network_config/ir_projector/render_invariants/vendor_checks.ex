defmodule ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.VendorChecks do
  @moduledoc """
  Vendor-specific render-safety invariants:
  - `R100`: rejects ambiguous multi-VRF `ssh`/`https-server` mutations on Aruba AOS-CX.
  - FortiOS NTP edit-ID preservation and duplicate/missing rejection.
  - Palo Alto PAN-OS two-slot NTP cap and unmodeled `ntp-server-address` guard.
  """

  alias ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.Structure

  @spec check_aruba_vrf_ambiguity(String.t(), map(), map()) ::
          :ok | {:error, {:unsupported_render_paths, [String.t()]}}
  def check_aruba_vrf_ambiguity("aruba_aoscx", desired_ir, observed_ir)
      when map_size(observed_ir) > 0 do
    des_svcs = Map.get(desired_ir, "services") || %{}
    obs_svcs = Map.get(observed_ir, "services") || %{}
    unmodeled = Map.get(observed_ir, "unmodeled_stanzas") || []

    ambiguous =
      Enum.find(["ssh", "https_server"], fn svc ->
        Map.has_key?(des_svcs, svc) and
          Structure.strip_line_spans(Map.get(des_svcs, svc)) !=
            Structure.strip_line_spans(Map.get(obs_svcs, svc)) and
          aruba_vrf_conflict?(svc, unmodeled)
      end)

    if ambiguous, do: {:error, {:unsupported_render_paths, ["services.#{ambiguous}"]}}, else: :ok
  end

  def check_aruba_vrf_ambiguity(_vendor, _desired_ir, _observed_ir), do: :ok

  @spec check_fortios_ntp_edit_ids(String.t(), map(), map()) ::
          :ok | {:error, {:unsupported_render_paths, [String.t()]}}
  def check_fortios_ntp_edit_ids("fortinet_fortios", desired_ir, observed_ir) do
    case get_in(desired_ir, ["services", "ntp", "servers"]) do
      des_srvs when is_list(des_srvs) ->
        obs_srvs = get_in(observed_ir, ["services", "ntp", "servers"]) || []
        unmodeled = Map.get(observed_ir, "unmodeled_stanzas") || []

        if fortios_ntp_edit_ids_valid?(des_srvs, obs_srvs, unmodeled),
          do: :ok,
          else: {:error, {:unsupported_render_paths, ["services.ntp.servers"]}}

      _ ->
        :ok
    end
  end

  def check_fortios_ntp_edit_ids(_vendor, _desired_ir, _observed_ir), do: :ok

  @spec check_panos_ntp_slots(String.t(), map(), map()) ::
          :ok | {:error, {:unsupported_render_paths, [String.t()]}}
  def check_panos_ntp_slots("paloalto_panos", desired_ir, observed_ir) do
    case get_in(desired_ir, ["services", "ntp", "servers"]) do
      des_srvs when is_list(des_srvs) ->
        unmodeled = Map.get(observed_ir, "unmodeled_stanzas") || []

        has_unmodeled_ntp_addr? =
          Enum.any?(unmodeled, fn
            %{"tag" => "ntp-server-address"} -> true
            _ -> false
          end)

        if length(des_srvs) > 2 or has_unmodeled_ntp_addr?,
          do: {:error, {:unsupported_render_paths, ["services.ntp.servers"]}},
          else: :ok

      _ ->
        :ok
    end
  end

  def check_panos_ntp_slots(_vendor, _desired_ir, _observed_ir), do: :ok

  defp aruba_vrf_conflict?(svc, unmodeled) do
    {bare, prefix} =
      if svc == "ssh",
        do: {"ssh server", "ssh server vrf "},
        else: {"https-server", "https-server vrf "}

    vrfs =
      unmodeled
      |> Enum.flat_map(fn
        %{"raw" => raw} when is_binary(raw) ->
          trimmed = String.trim(raw)

          cond do
            trimmed == bare ->
              ["mgmt"]

            String.starts_with?(trimmed, prefix) ->
              [trimmed |> String.trim_leading(prefix) |> String.trim()]

            true ->
              []
          end

        _ ->
          []
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    length(vrfs) > 1
  end

  defp fortios_ntp_edit_ids_valid?(des_srvs, obs_srvs, unmodeled) do
    dup_des? = length(des_srvs) != length(Enum.uniq(des_srvs))
    dup_obs? = length(obs_srvs) != length(Enum.uniq(obs_srvs))

    if dup_des? or dup_obs? do
      false
    else
      case parse_fortios_ntp_unmodeled(unmodeled) do
        {:ok, srv_to_id} ->
          des_set = MapSet.new(des_srvs)

          Enum.all?(obs_srvs, &Map.has_key?(srv_to_id, &1)) and
            Enum.all?(Map.keys(srv_to_id), &MapSet.member?(des_set, &1))

        :error ->
          false
      end
    end
  end

  defp parse_fortios_ntp_unmodeled(unmodeled) when is_list(unmodeled) do
    unmodeled
    |> Enum.reduce_while({:ok, %{}, MapSet.new()}, fn
      %{
        "path" => ["config system ntp", "config ntpserver", "edit " <> id_raw | _],
        "tag" => tag,
        "raw" => raw
      },
      {:ok, srv_to_id, used_ids}
      when is_binary(id_raw) and is_binary(raw) ->
        parse_fortios_ntp_stanza(String.trim(id_raw), tag, raw, srv_to_id, used_ids)

      %{"path" => ["config system ntp", "config ntpserver", "edit " <> _ | _]}, _acc ->
        {:halt, :error}

      _other, acc ->
        {:cont, acc}
    end)
    |> case do
      {:ok, srv_to_id, _used_ids} -> {:ok, srv_to_id}
      :error -> :error
    end
  end

  defp parse_fortios_ntp_unmodeled(_), do: {:ok, %{}}

  defp parse_fortios_ntp_stanza(id_str, tag, raw, srv_to_id, used_ids) do
    if Regex.match?(~r/\A[1-9][0-9]{0,8}\z/, id_str) do
      edit_id = String.to_integer(id_str)
      trimmed = String.trim(raw)

      if tag == "set" and Regex.match?(~r/\Aset\s+server(?:\s|\z)/i, trimmed) do
        case Regex.run(~r/\Aset\s+server\s+(.+)\z/i, trimmed) do
          [_, val] ->
            srv = val |> String.trim() |> String.trim("\"") |> String.trim("'")

            if srv == "" or Map.has_key?(srv_to_id, srv) or MapSet.member?(used_ids, edit_id) do
              {:halt, :error}
            else
              {:cont, {:ok, Map.put(srv_to_id, srv, edit_id), MapSet.put(used_ids, edit_id)}}
            end

          _ ->
            {:halt, :error}
        end
      else
        {:cont, {:ok, srv_to_id, used_ids}}
      end
    else
      {:halt, :error}
    end
  end
end
