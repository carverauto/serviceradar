defmodule ServiceRadar.NetworkConfig.ReturnDispatcher do
  @moduledoc """
  Publishes addressed `record-return:v1` commands (`<= 64 KiB`) to
  `addons.returns.ncm.v1` in `ADDON_RETURNS` with `Sr-Agent-Id` and
  `Sr-Addon-Instance` headers for `serviceradar-ncm-chasm`.
  """

  alias ServiceRadar.NATS.Connection

  @subject "addons.returns.ncm.v1"
  @max_payload_bytes 65_536

  @spec subject() :: String.t()
  def subject, do: @subject

  @spec max_payload_bytes() :: pos_integer()
  def max_payload_bytes, do: @max_payload_bytes

  @spec dispatch(String.t(), String.t(), map(), keyword()) ::
          :ok | {:error, :payload_too_large | :missing_address | term()}
  def dispatch(agent_id, addon_instance, command, opts \\ [])
      when is_binary(agent_id) and is_binary(addon_instance) and is_map(command) do
    publisher = Keyword.get(opts, :publisher, &default_publish/3)

    if String.trim(agent_id) == "" or String.trim(addon_instance) == "" do
      {:error, :missing_address}
    else
      payload = Jason.encode!(command)

      if byte_size(payload) > @max_payload_bytes do
        {:error, :payload_too_large}
      else
        headers = [
          {"sr-agent-id", String.trim(agent_id)},
          {"sr-addon-instance", String.trim(addon_instance)},
          {"nats-expected-stream", "ADDON_RETURNS"}
        ]

        publisher.(@subject, payload, headers)
      end
    end
  end

  defp default_publish(subject, payload, headers) do
    with {:ok, conn} <- Connection.get() do
      Gnat.pub(conn, subject, payload, headers: headers)
    end
  end
end
