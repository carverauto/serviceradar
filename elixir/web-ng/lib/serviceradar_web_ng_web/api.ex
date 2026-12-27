defmodule ServiceRadarWebNGWeb.Api do
  @moduledoc false

  use Boundary,
    deps: [
      ServiceRadarWebNGWeb,
      ServiceRadarWebNGWeb.Auth,
      ServiceRadarWebNGWeb.Channels,
      ServiceRadarWebNGWeb.Settings
    ],
    exports: :all
end
