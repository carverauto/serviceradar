defmodule ServiceRadar.Dashboards.AuthoredDashboard do
  @moduledoc """
  User-authored SRQL dashboard definition.

  Authored dashboards are first-class saved dashboards built from panels that
  run bounded SRQL queries and render through web-ng-owned visualization
  components. They are separate from signed dashboard packages.
  """

  use Ash.Resource,
    domain: ServiceRadar.Dashboards,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshPaperTrail.Resource],
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.AshContext
  alias ServiceRadar.Dashboards.Calculations.ResolvedFolderVariables
  alias ServiceRadar.Dashboards.Changes.RequireGroupAccessBoundary
  alias ServiceRadar.Dashboards.Checks.ActorCanEditDashboard
  alias ServiceRadar.Dashboards.Checks.ActorCanEditFolderTarget
  alias ServiceRadar.Dashboards.Preparations.PolicyEditorAudience
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "analytics.view"}
  @view_all_check {ActorHasPermission, permission: "analytics.dashboards.view_all"}
  @create_check {ActorHasPermission, permission: "analytics.dashboards.create"}
  @edit_check {ActorHasPermission, permission: "analytics.dashboards.edit"}
  @delete_check {ActorHasPermission, permission: "analytics.dashboards.delete"}
  @rbac_manage_check {ActorHasPermission, permission: "settings.rbac.manage"}
  @share_check {ActorHasPermission, permission: "analytics.dashboards.share"}
  @folder_target_check {ActorCanEditFolderTarget, field: :folder_id}

  @fields [
    :dashboard_ref,
    :title,
    :description,
    :slug,
    :owner_id,
    :visibility,
    :status,
    :default_time_range,
    :layout,
    :variables,
    :metadata,
    :pack_id,
    :pack_version,
    :managed,
    :template_fingerprint,
    :parameter_overrides,
    :folder_id,
    :folder_template
  ]

  # Provenance is written once, at import, and never through :update: a builder
  # edit must not be able to forge or clear where a definition came from.
  @source_fields [
    :source_type,
    :source_repo_url,
    :source_ref,
    :source_release_tag,
    :source_commit,
    :source_path,
    :content_hash,
    :signature
  ]

  postgres do
    table "authored_dashboards"
    repo ServiceRadar.Repo
    schema "platform"

    identity_wheres_to_sql unique_slug: "slug IS NOT NULL"

    # The table's unique indexes predate the identities and use their own names.
    # Without this mapping a violation surfaces as an unmapped Ecto.ConstraintError
    # rather than a "has already been taken" error on the field.
    identity_index_names unique_slug: "authored_dashboards_slug_idx",
                         unique_dashboard_ref: "authored_dashboards_dashboard_ref_idx"

    migrate? false

    references do
      reference :owner, on_delete: :nilify
      reference :folder, on_delete: :restrict
    end
  end

  paper_trail do
    primary_key_type :uuid
    table_name "authored_dashboard_versions"
    mixin {ServiceRadar.Dashboards.PaperTrailMixin, :mixin_with_audit_actor, []}
    change_tracking_mode :changes_only
    store_action_name? true
    store_action_inputs? true
    reference_source? false
    create_version_on_destroy? true
    ignore_attributes [:inserted_at, :updated_at, :archived_at]
  end

  code_interface do
    define :list, action: :read
    define :get_by_id, action: :by_id, args: [:id]
    define :get_by_ref, action: :by_ref, args: [:dashboard_ref]
    define :get_by_slug, action: :by_slug, args: [:slug]
    define :create_dashboard, action: :create
    define :update_dashboard, action: :update
    define :archive, action: :archive
    define :restore, action: :restore
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_ref do
      argument :dashboard_ref, :integer, allow_nil?: false
      get? true
      filter expr(dashboard_ref == ^arg(:dashboard_ref))
    end

    read :by_slug do
      argument :slug, :string, allow_nil?: false
      get? true
      filter expr(slug == ^arg(:slug))
    end

    read :active do
      filter expr(status != :archived)
    end

    read :policy_editor_audience do
      argument :group_id, :uuid, allow_nil?: false
      pagination keyset?: true, required?: true, default_limit: 50, max_page_size: 50
      prepare {PolicyEditorAudience, source: :authored}
    end

    read :policy_editor_group_access_target do
      argument :id, :uuid, allow_nil?: false
      argument :group_id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
      prepare {PolicyEditorAudience, source: :authored}
    end

    read :local_group_access_target do
      argument :id, :uuid, allow_nil?: false
      argument :group_id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
      prepare {PolicyEditorAudience, source: :authored}
    end

    create :create do
      accept @fields -- [:owner_id]

      change fn changeset, context ->
        case actor_uuid(context) do
          nil -> changeset
          owner_id -> Ash.Changeset.change_attribute(changeset, :owner_id, owner_id)
        end
      end
    end

    create :import do
      description "Create a dashboard from an imported definition, recording where it came from."
      accept (@fields -- [:owner_id]) ++ @source_fields

      change fn changeset, context ->
        case actor_uuid(context) do
          nil -> changeset
          owner_id -> Ash.Changeset.change_attribute(changeset, :owner_id, owner_id)
        end
      end
    end

    update :update do
      accept @fields -- [:owner_id]
    end

    # Sharing a private dashboard as part of adding an access grant to it. The
    # grant would otherwise confer nothing.
    update :set_shared_for_policy_editor do
      accept []
      change set_attribute(:visibility, :shared)
      validate RequireGroupAccessBoundary
    end

    update :set_shared_for_local_group_access do
      accept []
      change set_attribute(:visibility, :shared)
      validate RequireGroupAccessBoundary
    end

    update :archive do
      accept []
      change set_attribute(:status, :archived)
      change set_attribute(:archived_at, &DateTime.utc_now/0)
    end

    update :restore do
      accept []
      change set_attribute(:status, :active)
      change set_attribute(:archived_at, nil)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action([:read, :by_id, :by_ref, :by_slug, :active]) do
      forbid_unless @view_check
      authorize_if @view_all_check
      authorize_if ServiceRadar.Dashboards.Checks.ActorCanAccessDashboard
    end

    policy action([
             :policy_editor_audience,
             :policy_editor_group_access_target,
             :set_shared_for_policy_editor
           ]) do
      forbid_unless @rbac_manage_check
      forbid_unless @share_check
      authorize_if @edit_check
      authorize_if ActorCanEditDashboard
    end

    policy action([:local_group_access_target, :set_shared_for_local_group_access]) do
      forbid_unless @share_check
      authorize_if ActorCanEditDashboard
    end

    policy action([:create, :import]) do
      forbid_unless @folder_target_check
      authorize_if @create_check
    end

    # The edit permission alone does not reach a private dashboard.
    policy action([:update, :restore]) do
      forbid_unless @folder_target_check
      authorize_if ActorCanEditDashboard
      forbid_unless @edit_check
      authorize_if @view_all_check
      authorize_if expr(visibility != :private)
    end

    # On a private dashboard ActorCanEditDashboard matches only the owner.
    policy action([:archive, :destroy]) do
      forbid_unless @delete_check
      authorize_if ActorCanEditDashboard
      authorize_if @view_all_check
      authorize_if expr(visibility != :private)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :dashboard_ref, :integer do
      allow_nil? false
      public? true
      description "Unique 7-digit dashboard reference used in user-facing routes."
      constraints min: 1_000_000, max: 9_999_999
    end

    attribute :title, :string do
      allow_nil? false
      public? true
    end

    attribute :description, :string do
      public? true
    end

    attribute :slug, :string do
      public? true

      description "Optional stable route alias; dashboards are always addressable by numeric reference."
    end

    attribute :owner_id, :uuid do
      public? true
    end

    attribute :visibility, :atom do
      allow_nil? false
      public? true
      default :private
      constraints one_of: [:private, :shared, :public]
    end

    attribute :status, :atom do
      allow_nil? false
      public? true
      default :draft
      constraints one_of: [:draft, :active, :archived]
    end

    attribute :default_time_range, :string do
      allow_nil? false
      public? true
      default "last_1h"
    end

    attribute :layout, :map do
      allow_nil? false
      public? true
      default %{}
    end

    attribute :variables, :map do
      allow_nil? false
      public? true
      default %{}
    end

    attribute :metadata, :map do
      allow_nil? false
      public? true
      default %{}
    end

    attribute :archived_at, :utc_datetime_usec do
      public? true
    end

    attribute :source_type, :atom do
      public? true
      description "Import source; nil for a dashboard authored in the builder."
      constraints one_of: [:upload, :github, :first_party]
    end

    attribute :source_repo_url, :string do
      public? true
    end

    attribute :source_ref, :string do
      public? true
      description "The ref the operator asked for, before resolution to a commit."
    end

    attribute :source_release_tag, :string do
      public? true
    end

    attribute :source_commit, :string do
      public? true
    end

    attribute :source_path, :string do
      public? true
      description "Repository-relative path of the definition file."
    end

    attribute :content_hash, :string do
      public? true
      description "SHA256 of the definition bytes as imported."
    end

    attribute :signature, :map do
      allow_nil? false
      public? true
      default %{}
      description "Commit signature verification recorded at import."
    end

    attribute :pack_id, :string do
      public? true
    end

    attribute :pack_version, :string do
      public? true
    end

    attribute :managed, :boolean do
      allow_nil? false
      public? true
      default false
    end

    attribute :template_fingerprint, :string do
      public? true
    end

    attribute :parameter_overrides, :map do
      allow_nil? false
      public? true
      default %{}
    end

    attribute :folder_id, :uuid do
      public? true
      description "Catalog folder; nil files the dashboard at the root."
    end

    attribute :folder_template, :boolean do
      allow_nil? false
      public? true
      default false

      description "Listed at every folder below its own and rendered there with that folder's variables."
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :owner, ServiceRadar.Identity.User do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :owner_id
    end

    belongs_to :folder, ServiceRadar.Dashboards.Folder do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :folder_id
    end

    has_many :panels, ServiceRadar.Dashboards.DashboardPanel do
      destination_attribute :dashboard_id
    end

    has_many :report_schedules, ServiceRadar.Dashboards.DashboardReportSchedule do
      destination_attribute :dashboard_id
    end

    has_many :report_deliveries, ServiceRadar.Dashboards.DashboardReportDelivery do
      destination_attribute :dashboard_id
    end

    has_many :access_grants, ServiceRadar.Dashboards.DashboardAccessGrant do
      destination_attribute :dashboard_id
    end
  end

  calculations do
    calculate :policy_editor_sort_key, :string, expr(fragment("lower(?)", title))

    calculate :resolved_folder_variables, :map, ResolvedFolderVariables do
      description """
      Variable values inherited from the folder chain the actor may list,
      nearer folders winning.
      `at_folder_id` resolves a folder template at the folder it is opened in;
      callers must check that folder is visible and below the template first.
      """

      argument :at_folder_id, :uuid, allow_nil?: true
    end
  end

  identities do
    identity :unique_dashboard_ref, [:dashboard_ref]
    identity :unique_slug, [:slug], where: expr(not is_nil(slug))
  end

  defp actor_uuid(context) do
    with %{id: actor_id} <- AshContext.actor(context),
         {:ok, uuid} <- Ecto.UUID.cast(actor_id) do
      uuid
    else
      _ -> nil
    end
  end
end
