defmodule ServiceRadarWebNGWeb.StreamMetadataWebhookBody do
  @moduledoc """
  The unsigned request envelope shared by stream-metadata webhook parsing and
  raw-body retention.

  Inbound stream-metadata webhooks accept at most 256 KiB before upstream
  signature or token verification. Matching URI-decoded `path_info` segments
  mirrors Phoenix routing so percent-encoded spellings cannot bypass the cap or
  raw-body buffering.
  """

  @limit 262_144

  @spec limit() :: pos_integer()
  def limit, do: @limit

  @spec webhook?(Plug.Conn.t() | map()) :: boolean()
  def webhook?(%{path_info: path_info}) when is_list(path_info) do
    path_info
    |> Enum.take(4)
    |> Enum.map(&URI.decode/1)
    |> Kernel.==(["api", "cameras", "metadata", "webhooks"])
  end

  def webhook?(_conn), do: false
end
