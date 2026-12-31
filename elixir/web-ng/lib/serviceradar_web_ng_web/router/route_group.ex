defmodule ServiceRadarWebNGWeb.Router.RouteGroup do
  @moduledoc false

  # Expand the Phoenix DSL in the main router, where its aliases, imports
  # and module attributes are available.
  defmacro defroutes(do: block) do
    quote do
      defmacro routes do
        unquote(Macro.escape(block))
      end
    end
  end
end
