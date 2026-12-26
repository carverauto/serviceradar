defmodule ServiceRadarWebNGWeb.NorthboundCallbackBody do
  @moduledoc """
  The northbound action callback, shared by body parsing and raw-body retention.

  The provider signs the exact bytes, so the request that gets the callback's
  size limit must also keep them. Match decoded path segments, as Phoenix does.
  """

  def callback?(%{method: "POST", path_info: path_info}) do
    match?(["api", "northbound", "action-callbacks", _job_id], Enum.map(path_info, &URI.decode/1))
  end

  def callback?(_conn), do: false
end
