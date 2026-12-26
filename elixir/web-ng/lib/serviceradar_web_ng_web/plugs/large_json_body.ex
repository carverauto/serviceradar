defmodule ServiceRadarWebNGWeb.Plugs.LargeJsonBody do
  @moduledoc """
  Parses the JSON body of a route that takes a document over the ordinary cap.

  `Plugs.SafeParsers` runs before routing and leaves these bodies unread. Mount
  this plug after the plugs that authenticate and limit the caller, so that only
  a known caller can have a large document decoded. Every other request passes
  through unchanged.
  """

  @behaviour Plug

  alias ServiceRadarWebNGWeb.Plugs.SafeParsers

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts), do: SafeParsers.parse_deferred(conn)
end
