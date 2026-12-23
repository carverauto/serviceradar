defmodule ServiceRadar.Camera.LiveBudgetSettings do
  @moduledoc """
  The deployment-wide limit on live camera sessions one user may hold at once.

  `ServiceRadar.Camera.LiveBudget` enforces it. A deployment that never saved
  the setting has no row and uses `default_limit/0`.
  """

  use Ash.Resource,
    domain: ServiceRadar.Camera,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @default_limit 16
  @max_limit 256
  @view_check {ActorHasPermission, permission: "settings.recording.view"}
  @manage_check {ActorHasPermission, permission: "settings.recording.manage"}
  @operate_check {ActorHasPermission, permission: "settings.recording.operate"}

  postgres do
    table "camera_live_budget_settings"
    schema "platform"
    repo ServiceRadar.Repo

    check_constraints do
      check_constraint :per_viewer_live_limit, "camera_live_budget_limit_valid",
        check: "per_viewer_live_limit BETWEEN 1 AND 256",
        message: "must be between 1 and 256"
    end
  end

  code_interface do
    define :get_settings, action: :get_singleton, not_found_error?: false
    define :save_settings, action: :save
  end

  actions do
    defaults [:read]

    read :get_singleton do
      description "The saved live budget, if any"
      get? true
      filter expr(key == "default")
    end

    create :save do
      description "Create or replace the live budget"
      accept [:per_viewer_live_limit]
      upsert? true
      upsert_fields [:per_viewer_live_limit, :updated_at]
      change set_attribute(:key, "default")
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @view_check
      authorize_if @manage_check
      authorize_if @operate_check
    end

    action_with_permission(:save, @manage_check)
  end

  attributes do
    attribute :key, :string do
      allow_nil? false
      default "default"
      primary_key? true
      public? false
    end

    attribute :per_viewer_live_limit, :integer do
      allow_nil? false
      default @default_limit
      public? true
      constraints min: 1, max: @max_limit
      description "Most live camera sessions one user may hold across all their tabs"
    end

    timestamps()
  end

  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @spec max_limit() :: pos_integer()
  def max_limit, do: @max_limit
end
