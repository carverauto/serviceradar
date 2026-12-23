defmodule ServiceRadar.Camera.RecordingRuleQuery do
  @moduledoc """
  Checks the query of a camera recording rule.

  A rule may filter only on what a camera is and where it belongs. The allowed
  fields are listed, so a field added to `in:cameras` later cannot be used in a
  rule until someone decides that it may switch recording on or off.
  """

  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLTargetQuery

  # Every name SRQL accepts for: camera ID, device, name, vendor, vendor camera
  # ID, sensor kind, agent, gateway, model, region and group.
  @allowed_fields ~w(
    id camera_source_id
    device_uid device_id uid
    display_name name
    vendor
    vendor_camera_id camera_id
    sensor_kind
    assigned_agent_id agent_id
    assigned_gateway_id gateway_id
    model region group
  )

  @state_fields ~w(
    availability availability_status availability_reason status
    lifecycle_state missing_since
    retired_at retired_reason include_retired include_deleted
    last_event_type last_event_at last_activity_at
    viewable relay_eligible has_viewable_profile
  )

  @result_fields ~w(
    recording_state recording_source recording_rule
    retention_days retention_source retention_rule
  )

  @doc """
  Validates `query` and returns it with its entity made explicit, or a message
  that names what the rule may not use.
  """
  @spec validate(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def validate(query) when is_binary(query) do
    with {:ok, normalized} <-
           SRQLTargetQuery.validate(query, default_target: :cameras, entity: :cameras),
         {:ok, ast} <- SRQLAst.parse(normalized),
         :ok <- refuse_time(ast),
         :ok <- refuse_sort(ast),
         :ok <- check_fields(ast) do
      {:ok, normalized}
    end
  end

  defp refuse_time(%{"time_filter" => nil}), do: :ok

  defp refuse_time(_ast) do
    {:error,
     "time cannot be used in a recording rule: a camera would leave the rule as time passes."}
  end

  # The rule's cameras are read in ID order, so that none is skipped between pages.
  defp refuse_sort(%{"order" => []}), do: :ok

  defp refuse_sort(_ast) do
    {:error, "sort cannot be used in a recording rule: a rule picks every matching camera."}
  end

  defp check_fields(%{"filters" => filters}) do
    Enum.find_value(filters, :ok, fn %{"field" => field} ->
      if not allowed?(field), do: {:error, refusal(field)}
    end)
  end

  defp allowed?("tags." <> key), do: key != ""
  defp allowed?(field), do: field in @allowed_fields

  defp refusal(field) when field in @state_fields do
    "#{field} cannot be used in a recording rule: recording must not stop when a " <>
      "camera goes offline or its state changes."
  end

  defp refusal(field) when field in @result_fields do
    "#{field} cannot be used in a recording rule: the rule would depend on its own result."
  end

  defp refusal(field) do
    "#{field} cannot be used in a recording rule. Filter on id, device_uid, name, " <>
      "vendor, vendor_camera_id, sensor_kind, agent_id, gateway_id, model, region, " <>
      "group or tags.<key>."
  end
end
