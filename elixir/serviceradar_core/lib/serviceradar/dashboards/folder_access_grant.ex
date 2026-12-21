defmodule ServiceRadar.Dashboards.FolderAccessGrant do
  @moduledoc """
  A user or group grant on a dashboard folder, inherited by every folder below.

  Same subject vocabulary as `DashboardAccessGrant` and
  `DashboardInstanceAccessGrant`; the grant-matching walk is
  `platform.dashboard_folders_granted_to/2`, read through
  `ServiceRadar.Dashboards.Checks.FolderGrant`. A grant reaches shared
  dashboards and shared/public folders only, and stops at a private folder.
  """

  use Ash.Resource,
    domain: ServiceRadar.Dashboards,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshPaperTrail.Resource],
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Dashboards.Checks.ActorCanEditFolderChild
  alias ServiceRadar.Dashboards.Checks.ActorCanEditFolderTarget
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_all_check {ActorHasPermission, permission: "analytics.dashboards.view_all"}
  @share_check {ActorHasPermission, permission: "analytics.dashboards.share"}
  @edit_check {ActorHasPermission, permission: "analytics.dashboards.edit"}

  postgres do
    table "dashboard_folder_access_grants"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_wheres_to_sql unique_user_grant:
                             "subject_type = 'user' AND subject_user_id IS NOT NULL",
                           unique_group_grant:
                             "subject_type = 'group' AND subject_group_id IS NOT NULL"

    identity_index_names unique_user_grant: "dashboard_folder_access_grants_unique_user_idx",
                         unique_group_grant: "dashboard_folder_access_grants_unique_group_idx"

    references do
      reference :folder, on_delete: :delete
      reference :subject_user, on_delete: :delete
      reference :subject_group, on_delete: :delete
      reference :granted_by, on_delete: :nilify
    end
  end

  paper_trail do
    primary_key_type :uuid
    table_name "dashboard_folder_access_grant_versions"
    mixin {ServiceRadar.Dashboards.PaperTrailMixin, :mixin, []}
    change_tracking_mode :changes_only
    store_action_name? true
    store_action_inputs? true
    reference_source? false
    create_version_on_destroy? true
    ignore_attributes [:inserted_at, :updated_at]
  end

  actions do
    defaults [:read]

    read :for_folder do
      argument :folder_id, :uuid, allow_nil?: false
      filter expr(folder_id == ^arg(:folder_id))
    end

    create :create do
      description "Grant a user access to a folder and everything below it."
      accept [:folder_id, :subject_user_id, :access, :granted_by_id, :metadata]
      change set_attribute(:subject_type, :user)
      validate present(:subject_user_id)
      upsert? true
      upsert_identity :unique_user_grant
      upsert_fields [:access, :granted_by_id, :metadata, :updated_at]
    end

    create :create_group do
      description "Grant a user group access to a folder and everything below it."
      accept [:folder_id, :subject_group_id, :access, :granted_by_id, :metadata]
      change set_attribute(:subject_type, :group)
      validate present(:subject_group_id)
      upsert? true
      upsert_identity :unique_group_grant
      upsert_fields [:access, :granted_by_id, :metadata, :updated_at]
    end

    update :update do
      accept [:access, :metadata]
    end

    destroy :destroy do
      primary? true
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @view_all_check
      authorize_if @share_check
      authorize_if ActorCanEditFolderChild
    end

    policy action([:create, :create_group]) do
      forbid_unless @share_check
      authorize_if {ActorCanEditFolderTarget, field: :folder_id}
    end

    policy action([:update, :destroy]) do
      forbid_unless @share_check
      authorize_if @edit_check
      authorize_if ActorCanEditFolderChild
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :folder_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :subject_type, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:user, :group]
    end

    attribute :subject_user_id, :uuid do
      public? true
    end

    attribute :subject_group_id, :uuid do
      public? true
    end

    attribute :access, :atom do
      allow_nil? false
      public? true
      default :view
      constraints one_of: [:view, :edit]
    end

    attribute :granted_by_id, :uuid do
      public? true
    end

    attribute :metadata, :map do
      allow_nil? false
      public? true
      default %{}
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :folder, ServiceRadar.Dashboards.Folder do
      allow_nil? false
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :folder_id
    end

    belongs_to :subject_user, User do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :subject_user_id
    end

    belongs_to :subject_group, ServiceRadar.Identity.UserGroup do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :subject_group_id
    end

    belongs_to :granted_by, User do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :granted_by_id
    end
  end

  identities do
    identity :unique_user_grant, [:folder_id, :subject_user_id],
      where: expr(subject_type == :user and not is_nil(subject_user_id))

    identity :unique_group_grant, [:folder_id, :subject_group_id],
      where: expr(subject_type == :group and not is_nil(subject_group_id))
  end
end
