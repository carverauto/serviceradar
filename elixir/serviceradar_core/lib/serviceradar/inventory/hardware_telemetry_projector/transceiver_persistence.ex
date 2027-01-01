defmodule ServiceRadar.Inventory.HardwareTelemetryProjector.TransceiverPersistence do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Common
  alias ServiceRadar.Inventory.Transceiver
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

  def persist_transceivers(transceivers, actor) do
    Enum.each(transceivers, fn incoming ->
      Repo.within_savepoint("hw_transceiver_upsert", fn ->
        {merged, synthetic_to_delete} = merge_with_existing_transceiver(incoming, actor)

        case Transceiver
             |> Ash.Changeset.for_create(:upsert, merged, actor: actor)
             |> Ash.create(actor: actor) do
          {:ok, _} ->
            if is_binary(synthetic_to_delete) do
              Repo.delete_all(
                from(t in Transceiver,
                  where: t.device_uid == ^merged.device_uid and t.if_name == ^synthetic_to_delete
                )
              )
            end

            :ok

          other ->
            other
        end
      end)
    end)
  rescue
    error ->
      Logger.debug("transceiver upsert skipped", error: inspect(error))
      :ok
  end

  defp merge_with_existing_transceiver(incoming, actor) do
    {lane_updates, attrs} = Map.pop(incoming, :lane_updates, %{})
    {attrs, existing, synthetic_to_delete} = resolve_existing_transceiver(attrs, actor)

    existing_lanes =
      case existing do
        %Transceiver{lane_readings: %{"lanes" => lanes}} when is_list(lanes) ->
          Map.new(lanes, fn l -> {l["lane"], l} end)

        _ ->
          %{}
      end

    merged_lanes =
      existing_lanes
      |> Map.merge(lane_updates, fn _k, prev, next -> Map.merge(prev, next) end)
      |> Map.values()
      |> Enum.sort_by(& &1["lane"])

    base =
      if existing do
        %{
          device_uid: existing.device_uid,
          if_index: existing.if_index,
          if_name: existing.if_name,
          component_name: existing.component_name,
          form_factor: existing.form_factor,
          vendor: existing.vendor,
          part_number: existing.part_number,
          serial_number: existing.serial_number,
          wavelength_nm: existing.wavelength_nm,
          rx_power_dbm: existing.rx_power_dbm,
          tx_power_dbm: existing.tx_power_dbm,
          bias_ma: existing.bias_ma,
          temp_c: existing.temp_c,
          voltage_v: existing.voltage_v,
          pre_fec_ber: existing.pre_fec_ber,
          post_fec_uncorrectable: existing.post_fec_uncorrectable,
          rx_low_alarm_dbm: existing.rx_low_alarm_dbm,
          rx_low_warn_dbm: existing.rx_low_warn_dbm,
          rx_high_warn_dbm: existing.rx_high_warn_dbm,
          rx_high_alarm_dbm: existing.rx_high_alarm_dbm,
          tx_low_alarm_dbm: existing.tx_low_alarm_dbm,
          tx_low_warn_dbm: existing.tx_low_warn_dbm,
          tx_high_warn_dbm: existing.tx_high_warn_dbm,
          tx_high_alarm_dbm: existing.tx_high_alarm_dbm,
          temp_high_warn_c: existing.temp_high_warn_c,
          temp_high_alarm_c: existing.temp_high_alarm_c,
          source: existing.source
        }
      else
        %{}
      end

    merged =
      base
      |> Map.merge(attrs, fn _k, prev, next -> if is_nil(next), do: prev, else: next end)
      |> Map.put(:lane_readings, %{"lanes" => merged_lanes})

    {merged, synthetic_to_delete}
  end

  defp resolve_existing_transceiver(attrs, actor) do
    if_index = attrs[:if_index]

    cond do
      is_integer(if_index) and Common.synthetic_if_name?(attrs.if_name) ->
        by_idx =
          Transceiver
          |> Ash.Query.filter(device_uid == ^attrs.device_uid and if_index == ^if_index)
          |> Ash.read(actor: actor)
          |> case do
            {:ok, list} when is_list(list) -> list
            _ -> []
          end

        named = Enum.find(by_idx, &(not Common.synthetic_if_name?(&1.if_name)))
        synthetic = Enum.find(by_idx, &(&1.if_name == attrs.if_name))

        case {named, synthetic} do
          {%Transceiver{} = existing, _} ->
            {Map.put(attrs, :if_name, existing.if_name), existing, nil}

          {nil, %Transceiver{} = existing} ->
            {attrs, existing, nil}

          {nil, nil} ->
            {attrs, nil, nil}
        end

      is_integer(if_index) ->
        synthetic_name = "ifindex:#{if_index}"
        exact = read_transceiver_by_name(attrs.device_uid, attrs.if_name, actor)
        synthetic = read_transceiver_by_name(attrs.device_uid, synthetic_name, actor)

        case {exact, synthetic} do
          {%Transceiver{} = cur, %Transceiver{}} -> {attrs, cur, synthetic_name}
          {%Transceiver{} = cur, nil} -> {attrs, cur, nil}
          {nil, %Transceiver{} = syn} -> {attrs, syn, synthetic_name}
          {nil, nil} -> {attrs, nil, nil}
        end

      true ->
        {attrs, read_transceiver_by_name(attrs.device_uid, attrs.if_name, actor), nil}
    end
  end

  defp read_transceiver_by_name(device_uid, if_name, actor) do
    Transceiver
    |> Ash.Query.filter(device_uid == ^device_uid and if_name == ^if_name)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %Transceiver{} = t} -> t
      _ -> nil
    end
  end
end
