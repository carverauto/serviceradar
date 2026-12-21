defmodule ServiceRadar.Dashboards.Folder do
  @moduledoc """
  A folder in the dashboard catalog (add-camera-walls-and-dashboard-catalog, D3).

  Folders nest to any depth and hold authored dashboards and package instances
  alike. A folder's `variables` are inherited by everything under it, nearer
  folders winning (D4). Its grants (`FolderAccessGrant`) reach shared dashboards
  in it and in every descendant folder; private dashboards are never reached.

  Visibility of the folder itself: `:private` folders are the owner's alone and
  stop grant inheritance, `:shared` folders are listed to grant holders, and
  `:public` folders are listed to everyone. Listing a folder never exposes the
  dashboards in it, which keep their own access rules.
  """

  use Ash.Resource,
    domain: ServiceRadar.Dashboards,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshPaperTrail.Resource],
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.AshContext
  alias ServiceRadar.Dashboards.Checks.ActorCanAccessFolder
  alias ServiceRadar.Dashboards.Checks.ActorCanEditFolder
  alias ServiceRadar.Dashboards.Checks.ActorCanEditFolderTarget
  alias ServiceRadar.Dashboards.FolderTree
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_all_check {ActorHasPermission, permission: "analytics.dashboards.view_all"}
  @packages_view_all_check {ActorHasPermission, permission: "dashboards.packages.view_all"}
  @create_check {ActorHasPermission, permission: "analytics.dashboards.create"}
  @edit_check {ActorHasPermission, permission: "analytics.dashboards.edit"}
  @delete_check {ActorHasPermission, permission: "analytics.dashboards.delete"}

  @slug_pattern ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/

  postgres do
    table "dashboard_folders"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_wheres_to_sql unique_child_slug: "parent_id IS NOT NULL",
                           unique_root_slug: "parent_id IS NULL"

    identity_index_names unique_child_slug: "dashboard_folders_parent_slug_idx",
                         unique_root_slug: "dashboard_folders_root_slug_idx"

    references do
      reference :parent, on_delete: :restrict
      reference :owner, on_delete: :nilify
    end
  end

  paper_trail do
    primary_key_type :uuid
    table_name "dashboard_folder_versions"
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

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    create :create do
      accept [:parent_id, :name, :slug, :position, :variables, :visibility]
      change &put_owner/2
      change &put_slug/2
      validate &validate_slug/2
    end

    update :update do
      description "Rename a folder or change its variables or visibility."
      accept [:name, :variables, :visibility]
      require_atomic? false
    end

    update :move do
      description "File the folder under another parent, or at the root (nil)."
      accept [:parent_id]
      require_atomic? false
      validate &validate_not_into_own_subtree/2
    end

    update :reposition do
      accept [:position]
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      validate &validate_empty/2
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @view_all_check
      authorize_if @packages_view_all_check
      authorize_if ActorCanAccessFolder
    end

    policy action(:create) do
      forbid_unless @create_check
      authorize_if {ActorCanEditFolderTarget, field: :parent_id}
    end

    policy action([:update, :reposition]) do
      authorize_if @edit_check
      authorize_if ActorCanEditFolder
    end

    policy action(:move) do
      forbid_unless {ActorCanEditFolderTarget, field: :parent_id}
      authorize_if @edit_check
      authorize_if ActorCanEditFolder
    end

    policy action_type(:destroy) do
      authorize_if @delete_check
      authorize_if expr(owner_id == ^actor(:id))
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :parent_id, :uuid do
      public? true
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 200
    end

    attribute :slug, :string do
      allow_nil? false
      public? true
      description "Stable key among siblings, used to match folders on import."
      constraints max_length: 120
    end

    attribute :position, :integer do
      allow_nil? false
      public? true
      default 0
    end

    attribute :variables, :map do
      allow_nil? false
      public? true
      default %{}
      description "Variable values inherited by every dashboard and folder below."
    end

    attribute :visibility, :atom do
      allow_nil? false
      public? true
      default :shared
      constraints one_of: [:private, :shared, :public]
    end

    attribute :owner_id, :uuid do
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :parent, __MODULE__ do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :parent_id
    end

    belongs_to :owner, ServiceRadar.Identity.User do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :owner_id
    end

    has_many :children, __MODULE__ do
      destination_attribute :parent_id
    end

    has_many :access_grants, ServiceRadar.Dashboards.FolderAccessGrant do
      destination_attribute :folder_id
    end
  end

  identities do
    identity :unique_child_slug, [:parent_id, :slug], where: expr(not is_nil(parent_id))
    identity :unique_root_slug, [:slug], where: expr(is_nil(parent_id))
  end

  @doc "The slug a folder named `name` gets when none is given."
  @spec slugify(String.t()) :: String.t()
  def slugify(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, 120)
    |> case do
      "" -> "folder"
      slug -> String.trim_trailing(slug, "-")
    end
  end

  defp put_owner(changeset, context) do
    with %{id: actor_id} <- AshContext.actor(context),
         {:ok, owner_id} <- Ecto.UUID.cast(actor_id) do
      Ash.Changeset.force_change_attribute(changeset, :owner_id, owner_id)
    else
      _ -> changeset
    end
  end

  defp put_slug(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :slug) do
      slug when is_binary(slug) and slug != "" ->
        changeset

      _ ->
        case Ash.Changeset.get_attribute(changeset, :name) do
          name when is_binary(name) ->
            Ash.Changeset.force_change_attribute(changeset, :slug, slugify(name))

          _ ->
            changeset
        end
    end
  end

  defp validate_slug(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :slug) do
      slug when is_binary(slug) ->
        if Regex.match?(@slug_pattern, slug),
          do: :ok,
          else:
            {:error,
             field: :slug, message: "must be lowercase letters, numbers and single dashes"}

      _ ->
        :ok
    end
  end

  defp validate_not_into_own_subtree(changeset, _context) do
    parent_id = Ash.Changeset.get_attribute(changeset, :parent_id)

    cond do
      is_nil(parent_id) ->
        :ok

      to_string(parent_id) == to_string(changeset.data.id) ->
        {:error, field: :parent_id, message: "cannot be the folder itself"}

      FolderTree.ancestor_or_self?(changeset.data.id, parent_id) ->
        {:error, field: :parent_id, message: "cannot be inside the folder being moved"}

      true ->
        :ok
    end
  end

  defp validate_empty(changeset, _context) do
    if FolderTree.empty?(changeset.data.id) do
      :ok
    else
      {:error,
       field: :id, message: "folder still holds folders or dashboards (archived dashboards count)"}
    end
  end
end
