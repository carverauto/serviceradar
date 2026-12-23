defmodule ServiceRadarWebNGWeb.Api do
  @moduledoc false

  use Boundary,
    deps: [ServiceRadarWebNGWeb, ServiceRadarWebNGWeb.Auth, ServiceRadarWebNGWeb.Channels],
    exports: :all
end
