defmodule ServiceRadarWebNGWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, components, channels, and so on.

  This can be used in your application as:

      use ServiceRadarWebNGWeb, :controller
      use ServiceRadarWebNGWeb, :html

  The definitions below will be executed for every controller,
  component, etc, so keep them short and clean, focused
  on imports, uses and aliases.

  Do NOT define functions inside the quoted expressions
  below. Instead, define additional modules and import
  those modules here.
  """

  use Boundary,
    deps: [
      ServiceRadar,
      ServiceRadarWebNG,
      ServiceRadarWebNG.Accounts,
      ServiceRadarWebNG.AdminApi,
      ServiceRadarWebNG.AlertActions,
      ServiceRadarWebNG.Audit,
      ServiceRadarWebNG.Auth,
      ServiceRadarWebNG.Catalog,
      ServiceRadarWebNG.Collectors,
      ServiceRadarWebNG.Dashboards,
      ServiceRadarWebNG.DeviceGroups,
      ServiceRadarWebNG.Devices.BulkDeviceImporter,
      ServiceRadarWebNG.Devices.BulkDeviceImportWorker,
      ServiceRadarWebNG.Devices.DeletedStillSeen,
      ServiceRadarWebNG.Edge,
      ServiceRadarWebNG.Gnmi,
      ServiceRadarWebNG.Homepage,
      ServiceRadarWebNG.HostHealth,
      ServiceRadarWebNG.Mcp,
      ServiceRadarWebNG.OAuth,
      ServiceRadarWebNG.Plugins,
      ServiceRadarWebNG.RBAC,
      ServiceRadarWebNG.SRQL,
      ServiceRadarWebNG.SRQL.EntityAccess,
      ServiceRadarWebNG.Topology
    ],
    exports: :all

  def static_paths, do: ~w(assets fonts images favicon.ico robots.txt)

  def router do
    quote do
      use Phoenix.Router, helpers: false

      import Phoenix.Controller
      import Phoenix.LiveView.Router

      # Import common connection and controller functions to use in pipelines
      import Plug.Conn
    end
  end

  def channel do
    quote do
      use Phoenix.Channel
    end
  end

  def controller do
    quote do
      use Phoenix.Controller, formats: [:html, :json]
      use Gettext, backend: ServiceRadarWebNGWeb.Gettext

      import Plug.Conn

      unquote(verified_routes())
    end
  end

  def live_view do
    quote do
      use Phoenix.LiveView

      unquote(html_helpers())
    end
  end

  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  def html do
    quote do
      use Phoenix.Component

      # Import convenience functions from controllers
      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      # Include general helpers for rendering HTML
      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      # Translation
      use Gettext, backend: ServiceRadarWebNGWeb.Gettext

      # HTML escaping functionality
      import Phoenix.HTML
      # Core UI components
      import ServiceRadarWebNGWeb.CoreComponents

      import ServiceRadarWebNGWeb.Observability.DetailStreamComponents,
        only: [detail_stream_pane: 1, stream_severity_chip: 1]

      import ServiceRadarWebNGWeb.ObservabilityComponents
      import ServiceRadarWebNGWeb.QueryBuilderComponents
      import ServiceRadarWebNGWeb.ReactComponents
      import ServiceRadarWebNGWeb.SRQLComponents
      import ServiceRadarWebNGWeb.UIComponents

      # Common modules used in templates
      alias Phoenix.LiveView.JS
      alias ServiceRadarWebNG.RBAC
      alias ServiceRadarWebNGWeb.Layouts

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: ServiceRadarWebNGWeb.Endpoint,
        router: ServiceRadarWebNGWeb.Router,
        statics: ServiceRadarWebNGWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/live_view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
