defmodule ServiceRadar.Inventory.Device do
  @moduledoc """
  Device resource for network inventory (OCSF v1.7.0 Device object).

  Maps to the `ocsf_devices` table with OCSF-aligned attributes.
  Devices can be discovered by gateways, agents, or external sources.

  ## OCSF Type IDs

  - 0: Unknown
  - 1: Server
  - 2: Desktop
  - 3: Laptop
  - 4: Tablet
  - 5: Mobile
  - 6: Virtual
  - 7: IOT
  - 8: Browser
  - 9: Firewall
  - 10: Switch
  - 11: Hub
  - 12: Router
  - 13: IDS
  - 14: IPS
  - 15: Load Balancer
  - 99: Other
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    notifiers: [ServiceRadar.Inventory.DeviceNotifier],
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    primary_read_warning?: false

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Inventory.Changes.BumpIdentityRevision
  alias ServiceRadar.Inventory.Changes.ForgetIpProvenance
  alias ServiceRadar.Inventory.Changes.ReleaseContestedAddress
  alias ServiceRadar.Inventory.DeviceGroupMembership
  alias ServiceRadar.Inventory.DeviceLocation
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.SourceFacts.Reports, as: SourceFactReports
  alias ServiceRadar.Inventory.Validations.AgentManaged
  alias ServiceRadar.Inventory.Validations.RetainedTombstone
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  require Ash.Query

  # Ash requires `max_page_size` to be a positive integer, so "no ceiling" has to
  # be spelled as a number larger than any real result set. Declaring it is the
  # only way to escape Ash's own default of 250, which silently clamps any larger
  # requested page and then reports the short page as complete.
  #
  # This is NOT a capacity limit and must not be treated as one. If a request ever
  # legitimately approaches it, raise it -- do not add truncation.
  @unbounded_page_size 1_000_000_000

  @devices_view_check {ActorHasPermission, permission: "devices.view"}
  @devices_create_check {ActorHasPermission, permission: "devices.create"}
  @devices_update_check {ActorHasPermission, permission: "devices.update"}
  @devices_groups_assign_check {ActorHasPermission, permission: "devices.groups.assign"}
  @devices_delete_check {ActorHasPermission, permission: "devices.delete"}
  @devices_bulk_delete_check {ActorHasPermission, permission: "devices.bulk_delete"}
  @devices_facts_write_check {ActorHasPermission, permission: "devices.facts.write"}
  @devices_source_facts_write_check {ActorHasPermission, permission: "devices.source_facts.write"}
  @device_create_fields [
    :uid,
    :type_id,
    :type,
    :name,
    :hostname,
    :ip,
    :partition,
    :mac,
    :uid_alt,
    :vendor_name,
    :model,
    :domain,
    :zone,
    :subnet_uid,
    :vlan_uid,
    :region,
    :first_seen_time,
    :last_seen_time,
    :created_time,
    :modified_time,
    :risk_level_id,
    :risk_level,
    :risk_score,
    :is_managed,
    :is_compliant,
    :is_trusted,
    :is_active,
    :os,
    :hw_info,
    :network_interfaces,
    :owner,
    :org,
    :groups,
    :agent_list,
    :gateway_id,
    :agent_id,
    :management_device_id,
    :discovery_sources,
    :tags,
    :is_available,
    :availability_source_agent_id,
    :availability_source_profile_id,
    :metadata,
    :attribute_provenance
  ]
  @device_update_fields [
    :type_id,
    :type,
    :name,
    :hostname,
    :ip,
    :ip_source,
    :ip_seen_at,
    :mac,
    :gateway_id,
    :agent_id,
    :management_device_id,
    :vendor_name,
    :model,
    :domain,
    :zone,
    :risk_level_id,
    :risk_level,
    :risk_score,
    :is_managed,
    :is_compliant,
    :is_trusted,
    :is_active,
    :os,
    :hw_info,
    :network_interfaces,
    :owner,
    :org,
    :groups,
    :agent_list,
    :discovery_sources,
    :is_available,
    :availability_source_agent_id,
    :availability_source_profile_id,
    :tags,
    :metadata,
    :last_seen_time
  ]
  # No name, hostname, type or type_id: an agent check-in's hostname and type are
  # corroboration, not identity (fix-device-attribute-source-precedence, design
  # decision 13), so the check-in actions cannot write them. :gateway_restore also
  # takes a hostname and name with their provenance, for the agent-link
  # remediation that restores a device whose identity was purged (it has no name
  # left to overwrite); the remediation records them at the check-in tier.
  @gateway_sync_fields [
    :agent_id,
    :management_device_id,
    :ip,
    :ip_source,
    :ip_seen_at,
    :is_available,
    :is_managed,
    :is_trusted,
    :discovery_sources,
    :last_seen_time,
    :identity_observed_at,
    :metadata
  ]
  @gateway_restore_fields @gateway_sync_fields ++ [:hostname, :name, :attribute_provenance]
  @availability_fields [:is_available]
  @availability_source_fields [:availability_source_agent_id, :availability_source_profile_id]
  # The grace pass releases the address in the same statement as the delete.
  @soft_delete_fields [:deleted_reason, :deleted_by, :ip]

  # A person deleted the device, from its page or in bulk. Only operator actions write these.
  @operator_delete_reasons ["ui_delete", "bulk_delete"]

  # Tombstones that evidence never revives: an operator deletion, a record soft-deleted
  # because its source retired its ids, or a released seed. Only an operator restore brings
  # one back, or the return of a retired source id for the last two (changes
  # `keep-operator-deletions` D1, and `add-source-id-succession` D5 and D8).
  @retained_reasons ["source_retired", "seed_released" | @operator_delete_reasons]

  postgres do
    table "ocsf_devices"
    repo ServiceRadar.Repo
    schema "platform"

    # ocsf_devices_unique_active_ip_idx is unique on (partition, ip) for live
    # rows with a non-blank address (migrations 20260213201000 and
    # 20260825120000), and the same IP may exist in more than one partition.
    # Declaring it here (rather than as an identity, which would attribute
    # violations to the composite key's first field) adds
    # `unique_constraint(:ip, name: ...)` to every changeset, so a Postgres
    # uniqueness raise surfaces as an `ip` "has already been taken" error
    # instead of Ash.Error.Unknown wrapping Ecto.ConstraintError.
    unique_index_names [{[:ip], "ocsf_devices_unique_active_ip_idx"}]
  end

  json_api do
    type "device"

    routes do
      base "/devices"

      get :by_uid
      index :inventory
    end
  end

  code_interface do
    define :get_by_uid, action: :by_uid, args: [:uid, :include_deleted]
    define :get_by_ip, action: :by_ip, args: [:ip, :include_deleted]
    define :get_by_mac, action: :by_mac, args: [:mac, :include_deleted]
    define :soft_delete, action: :soft_delete, args: [:deleted_reason, :deleted_by]
    define :restore, action: :restore
    define :bump_identity_revision, action: :bump_identity_revision
    define :mark_active, action: :mark_active
    define :mark_inactive, action: :mark_inactive
    define :mark_managed, action: :mark_managed
    define :mark_unmanaged, action: :mark_unmanaged
    define :bulk_soft_delete, action: :bulk_soft_delete, args: [:device_uids, :deleted_reason]
  end

  actions do
    read :read do
      primary? true

      argument :include_deleted, :boolean do
        # Optional for API callers (defaults to false).
        # AshJsonApi treats allow_nil?: false action arguments as required query params.
        allow_nil? true
        default false
      end

      filter expr(is_nil(deleted_at) or ^arg(:include_deleted))

      # `max_page_size` is declared ONLY to defeat Ash's own default of 250. It is
      # not a policy ceiling, and it must not become one: nothing in this system
      # caps how much of the inventory a caller may read.
      #
      # Ash's `max_page_size` defaults to 250 when an action omits it
      # (`Ash.Resource.Actions.Read`), and any larger requested page is clamped
      # down by a bare `Enum.min/1` -- no error, no log. Ash then computes `more?`
      # by splitting on the *requested* limit rather than the clamped one, so the
      # short page reports itself COMPLETE. That is the whole defect, and it makes
      # every finite ceiling a trap: a caller asking above it is silently told it
      # received everything. Raising the ceiling only moves that trap to a larger
      # number, where it fires more rarely and on the biggest installations.
      #
      # So the ceiling is removed rather than retuned. A caller asking for a page of
      # any size now gets it, with a truthful `more?`, and reads the rest by
      # following the cursor. `default_limit` below is the page size used when a
      # caller expresses no preference -- a DEFAULT, not a limit on what may be
      # requested. `Ash.stream!/2` remains the right tool for internal callers that
      # need every row, since it pages for them.
      pagination keyset?: true, default_limit: 250, max_page_size: @unbounded_page_size
      prepare build(sort: [uid: :asc])
    end

    read :inventory do
      description """
      The device inventory as operators see it: live records, without those marked
      `source_retired` (source_retired_at set) unless include_retired is passed.
      include_deleted returns every record, marked or deleted.

      A marked record is live, and :read still returns it: identity resolution, the
      deduplication review queue, bulk actions and every update's atomic re-read must
      keep seeing it. Only the listing and counting surfaces read through this action.
      """

      argument :include_deleted, :boolean do
        allow_nil? true
        default false
      end

      argument :include_retired, :boolean do
        allow_nil? true
        default false
      end

      filter expr(
               (is_nil(deleted_at) or ^arg(:include_deleted)) and
                 (is_nil(source_retired_at) or ^arg(:include_retired) or ^arg(:include_deleted))
             )

      # Same paging as :read; see the max_page_size note there.
      pagination keyset?: true, default_limit: 250, max_page_size: @unbounded_page_size
      prepare build(sort: [uid: :asc])
    end

    read :by_uid do
      argument :uid, :string, allow_nil?: false

      argument :include_deleted, :boolean do
        allow_nil? true
        default false
      end

      get? true
      filter expr(uid == ^arg(:uid) and (is_nil(deleted_at) or ^arg(:include_deleted)))
    end

    read :by_ip do
      argument :ip, :string, allow_nil?: false

      argument :partition, :string do
        allow_nil? true
      end

      argument :include_deleted, :boolean do
        allow_nil? true
        default false
      end

      filter expr(
               ip == ^arg(:ip) and (is_nil(deleted_at) or ^arg(:include_deleted)) and
                 (is_nil(^arg(:partition)) or ^arg(:partition) == "" or
                    partition == ^arg(:partition))
             )
    end

    read :by_mac do
      argument :mac, :string, allow_nil?: false

      argument :include_deleted, :boolean do
        allow_nil? true
        default false
      end

      filter expr(mac == ^arg(:mac) and (is_nil(deleted_at) or ^arg(:include_deleted)))
    end

    read :by_gateway do
      argument :gateway_id, :string, allow_nil?: false

      argument :include_deleted, :boolean do
        allow_nil? true
        default false
      end

      filter expr(
               gateway_id == ^arg(:gateway_id) and (is_nil(deleted_at) or ^arg(:include_deleted))
             )
    end

    read :available do
      description """
      Devices whose is_available boolean is true. That boolean is the last decided
      value; unknown is availability_state.
      """

      filter expr(is_available == true and is_nil(deleted_at))
    end

    read :recently_seen do
      description "Devices seen in the last hour"
      filter expr(last_seen_time > ago(1, :hour) and is_nil(deleted_at))
    end

    create :create do
      accept @device_create_fields

      change fn changeset, _context ->
        now = DateTime.utc_now()

        changeset
        |> Ash.Changeset.change_new_attribute(:first_seen_time, now)
        |> Ash.Changeset.change_new_attribute(:last_seen_time, now)
        |> Ash.Changeset.change_new_attribute(:created_time, now)
        |> Ash.Changeset.change_new_attribute(:is_managed, true)
        |> Ash.Changeset.change_new_attribute(:is_active, true)
      end
    end

    update :update do
      accept @device_update_fields

      change set_attribute(:modified_time, &DateTime.utc_now/0)
      change ForgetIpProvenance
      change ServiceRadar.Inventory.Changes.ScheduleEgressProjection
      validate AgentManaged
    end

    update :gateway_sync do
      description """
      Agent check-in on a live device. It never clears a tombstone: a check-in that
      reaches a soft-deleted device restores it through :gateway_restore, and one that
      reaches a merged-away device follows the merge instead (AgentGatewaySync).
      """

      accept @gateway_sync_fields

      change set_attribute(:modified_time, &DateTime.utc_now/0)
      change ForgetIpProvenance
    end

    update :gateway_restore do
      description """
      Agent check-in on a soft-deleted device: writes the check-in fields and restores
      the device in one statement, so the new address and the revival land together.
      A restore, with :restore's identity_revision bump; the trg_ocsf_devices_revival_audit
      trigger records the tombstone it clears. Never used on a merged-away device
      (deleted_reason "merged"): AgentGatewaySync follows the merge instead. Refuses a
      retained tombstone (see retained_reasons/0): a check-in is evidence, and evidence
      never revives one. A check-in that reports no address keeps the stored one only while
      no other live device holds it (ReleaseContestedAddress).
      """

      accept @gateway_restore_fields

      validate RetainedTombstone

      change set_attribute(:deleted_at, nil)
      change set_attribute(:deleted_by, nil)
      change set_attribute(:deleted_reason, nil)
      change set_attribute(:modified_time, &DateTime.utc_now/0)
      change ReleaseContestedAddress
      change ForgetIpProvenance
      change BumpIdentityRevision
    end

    action :assign_to_group, :map do
      description """
      Add devices to, and remove them from, device groups. Bulk: every listed device
      gains every group in add_group_ids and loses every group in remove_group_ids.
      Authorized only by the fleet-wide devices.groups.assign permission, never by a
      device group grant, so a scoped writer cannot change which groups it covers.
      Returns %{added: count, removed: count}.
      """

      argument :device_uids, {:array, :string} do
        allow_nil? false
        constraints min_length: 1
      end

      argument :add_group_ids, {:array, :uuid}, allow_nil?: false, default: []
      argument :remove_group_ids, {:array, :uuid}, allow_nil?: false, default: []

      run ServiceRadar.Inventory.DeviceGroups.Assignment
    end

    update :touch do
      description "Update last_seen_time without other changes"
      change set_attribute(:last_seen_time, &DateTime.utc_now/0)
    end

    update :bump_identity_revision do
      description "Record that this device's identity changed (merge, unmerge, split, alias or identifier reassignment, soft delete, restore)"

      # Accepts nothing on purpose. The revision is the only thing this action
      # moves, and it moves by expression so concurrent transitions cannot lose a
      # bump. Anything that also needs to write attributes should do that in its
      # own action and call this one as well.
      accept []
      require_atomic? true

      change BumpIdentityRevision
    end

    update :set_availability do
      accept @availability_fields
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :set_availability_source do
      accept @availability_source_fields
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :merge_metadata do
      description """
      Merge a patch into metadata in the database, leaving every key the patch does
      not name untouched.

      Use this instead of reading metadata, Map.put-ing into it and writing the
      whole map back: that loses whatever another writer committed in between,
      silently. See ServiceRadar.Inventory.Changes.MergeDeviceMetadata.
      """

      accept []
      require_atomic? true

      argument :metadata_patch, :map, allow_nil?: false

      change ServiceRadar.Inventory.Changes.MergeDeviceMetadata
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :update_location do
      description """
      Persist operator-managed geographic coordinates in metadata (trigger-synced
      to platform.ocsf_devices.location) atomically without clobbering unrelated
      metadata keys.
      """

      accept []
      require_atomic? true

      argument :latitude, :term, allow_nil?: false
      argument :longitude, :term, allow_nil?: false
      argument :site_code, :string, allow_nil?: true
      argument :site_name, :string, allow_nil?: true
      argument :location_pinned, :boolean, allow_nil?: false, default: true

      change DeviceLocation.UpdateChange
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :clear_location do
      description """
      Remove geographic coordinate keys from metadata atomically so the trigger
      clears platform.ocsf_devices.location while preserving site metadata.
      """

      accept []
      require_atomic? true

      change DeviceLocation.ClearChange
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :write_facts do
      description """
      Merge externally supplied scalar facts into metadata with server-stamped
      provenance. Phase-1 ingress for external validation tools such as
      OpenText Network Automation.
      """

      accept []

      argument :facts, :map, allow_nil?: false

      change ServiceRadar.Inventory.Changes.MergeDeviceFacts
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :remove_facts do
      description """
      Remove one or more fact keys from metadata, along with their provenance
      entries. Only keys the caller itself wrote (matching provenance source)
      may be removed. Reserved keys fail validation. Removing a valid fact
      key without provenance is a no-op.
      """

      accept []

      argument :keys, {:array, :string}, allow_nil?: false

      change ServiceRadar.Inventory.Changes.RemoveDeviceFacts
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    action :report_source_fact, :map do
      description """
      Record a platform inventory fact (`switch_port_attachment` or `vlan_uid`)
      that an external system reported for this device, under the caller's own
      source label and instance, and reconcile the device's canonical value.
      See `ServiceRadar.Inventory.SourceFacts.Reports`.
      """

      argument :device_uid, :string, allow_nil?: false
      argument :fact_key, :string, allow_nil?: false
      argument :source, :string, allow_nil?: false
      argument :value, :term, allow_nil?: false

      run fn input, context ->
        SourceFactReports.report(input.arguments, Map.get(context, :actor))
      end
    end

    action :retract_source_fact, :map do
      description """
      Withdraw a platform inventory fact the caller reported for this device under
      its own source label and instance, and reconcile the device's canonical
      value.
      """

      argument :device_uid, :string, allow_nil?: false
      argument :fact_key, :string, allow_nil?: false
      argument :source, :string, allow_nil?: false

      run fn input, context ->
        SourceFactReports.retract(input.arguments, Map.get(context, :actor))
      end
    end

    update :soft_delete do
      accept @soft_delete_fields

      change set_attribute(:deleted_at, &DateTime.utc_now/0)
      change set_attribute(:modified_time, &DateTime.utc_now/0)

      # A soft delete is an identity transition: the uid stops naming a live
      # thing. This is also what covers the merge source, since
      # MergeEngine.tombstone_merged_device/2 tombstones through this action.
      change BumpIdentityRevision
    end

    update :restore do
      # A caller may set the restored record's address in the same audited transition. One
      # that does not keeps the tombstone's stored address only while no other live device of
      # the partition holds it (ReleaseContestedAddress); the unique active-IP index would
      # otherwise refuse the restore.
      accept [:ip]

      # Evidence-driven restores (sweep, mapper) leave this false and are refused a
      # retained tombstone (see retained_reasons/0). An operator restore, an unmerge or
      # the return of a retired source id passes true.
      argument :allow_retained, :boolean do
        allow_nil? true
        default false
      end

      validate RetainedTombstone

      change set_attribute(:deleted_at, nil)
      change set_attribute(:deleted_by, nil)
      change set_attribute(:deleted_reason, nil)
      change set_attribute(:modified_time, &DateTime.utc_now/0)
      change ReleaseContestedAddress

      # The mirror of :soft_delete -- the uid names a live thing again. Covers the
      # unmerge from-device, which MergeEngine.recreate_device/3 restores through
      # this action.
      change BumpIdentityRevision
    end

    update :mark_active do
      description "Return a device to active service"

      change set_attribute(:is_active, true)
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :mark_inactive do
      description "Mark a device out of service without deleting it"

      change set_attribute(:is_active, false)
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :mark_managed do
      description "Mark a device as managed"

      change set_attribute(:is_managed, true)
      change set_attribute(:modified_time, &DateTime.utc_now/0)
    end

    update :mark_unmanaged do
      description "Mark a device as unmanaged"

      change set_attribute(:is_managed, false)
      change set_attribute(:modified_time, &DateTime.utc_now/0)
      validate AgentManaged
    end

    action :bulk_soft_delete do
      argument :device_uids, {:array, :string}, allow_nil?: false
      argument :deleted_reason, :string

      run fn input, context ->
        actor = Map.get(context, :actor)
        device_uids = input.arguments.device_uids || []
        deleted_reason = input.arguments.deleted_reason
        deleted_by = actor_identifier(actor)

        query =
          __MODULE__
          |> Ash.Query.for_read(:read, %{include_deleted: true})
          # A merged-away record keeps its reason, which redirects to the survivor.
          |> Ash.Query.filter(
            uid in ^device_uids and
              (is_nil(deleted_at) or is_nil(deleted_reason) or deleted_reason != "merged")
          )

        result =
          Ash.bulk_update(
            query,
            :soft_delete,
            %{
              deleted_reason: deleted_reason,
              deleted_by: deleted_by
            },
            actor: actor,
            return_errors?: true,
            return_records?: false
          )

        # A bulk update sends no notifications, so readers of current device state
        # are hinted here, once the soft deletes commit.
        NotificationQueue.after_commit(fn -> DevicePubSub.broadcast_invalidated(device_uids) end)

        case result do
          %Ash.BulkResult{status: :success} ->
            :ok

          %Ash.BulkResult{status: :partial_success, errors: errors} ->
            {:error, List.first(errors) || :partial_failure}

          %Ash.BulkResult{status: :error, errors: errors} ->
            {:error, List.first(errors) || :bulk_delete_failed}

          other ->
            {:error, other}
        end
      end
    end

    destroy :destroy do
      description """
      Hard-delete a device row. Inventory devices receive a permanent fleet ordinal on
      insert, and the ordinal foreign key plus the delete-protection trigger reject
      this action for those rows. It remains for internal service-component records
      that never receive an ordinal. It is not a JSON:API action and it is not a way
      to remove protected inventory.
      """
    end

    # Identity reconciliation actions

    action :resolve_identity do
      description "Resolve device identity from identifiers (MAC, Armis ID, etc.)"
      argument :device_update, :map, allow_nil?: false
      returns :string

      run fn input, _context ->
        update = input.arguments.device_update
        IdentityReconciler.resolve_device_id(update)
      end
    end

    action :register_identifiers do
      description "Register strong identifiers for a device"
      argument :device_id, :string, allow_nil?: false
      argument :identifiers, :map, allow_nil?: false

      run fn input, context ->
        device_id = input.arguments.device_id
        ids = input.arguments.identifiers
        actor = Map.get(context, :actor)

        IdentityReconciler.register_identifiers(device_id, ids, actor: actor)
      end
    end
  end

  policies do
    import ServiceRadar.Policies

    # System actors can perform all operations (schema isolation via search_path)
    system_bypass()

    # Read access: authenticated users (schema isolation via search_path)
    read_with_permission(@devices_view_check)

    # Create devices: operators/admins (schema isolation via search_path)
    action_type_with_permission(:create, @devices_create_check)

    # Every update-type action needs fleet-wide devices.update, except the ordinary
    # :update, which carries its own policy below. :soft_delete, :restore and
    # :gateway_restore are update-type actions too and stay fleet-wide only.
    policy action_type(:update) do
      authorize_if action(:update)
      authorize_if @devices_update_check
    end

    # The ordinary :update is the one action a device group grant can authorize:
    # fleet-wide devices.update first, then any of the device's groups (or an
    # ancestor of one) granted devices.update. The scoped branch is a filter, so a
    # bulk :update touches only granted rows.
    policy action(:update) do
      authorize_if @devices_update_check
      authorize_if granted_device_group("devices.update")
    end

    # Membership is what scoped grants read, so changing it needs its own
    # fleet-wide permission that no grant can confer.
    action_with_permission(:assign_to_group, @devices_groups_assign_check)

    # Destroy devices: operators/admins (schema isolation via search_path)
    action_type_with_permission(:destroy, @devices_delete_check)

    action_with_permission(:bulk_soft_delete, @devices_bulk_delete_check)

    # Fact writes and retracts share their own permission rather than riding on
    # devices.update: an external validation tool should be able to set or remove
    # a boolean without also being able to rename, retag, or reassign the device.
    action_with_permission(:write_facts, @devices_facts_write_check)
    action_with_permission(:remove_facts, @devices_facts_write_check)

    # Source facts get their own permission too: a reported switch port can become
    # the device's canonical attachment, which a scalar validation fact cannot.
    action_with_permission(
      [:report_source_fact, :retract_source_fact],
      @devices_source_facts_write_check
    )
  end

  attributes do
    # OCSF Core Identity - uid is the primary key
    attribute :uid, :string do
      allow_nil? false
      primary_key? true
      public? true
      description "Unique device identifier"
    end

    attribute :type_id, :integer do
      default 0
      public? true
      description "OCSF device type ID"
    end

    attribute :type, :string do
      public? true
      description "OCSF device type name"
    end

    attribute :name, :string do
      public? true
      description "Device display name"
    end

    attribute :hostname, :string do
      public? true
      description "Device hostname"
    end

    attribute :ip, :string do
      public? true
      description "Primary IP address"
    end

    attribute :ip_source, :string do
      public? true

      description """
      The source that recorded the primary `ip`. An equal-strength address replaces the
      primary only when the stored one is absent from this source's sightings
      (`Sync.DeviceWrites`). Null on rows written before the source was recorded.
      """
    end

    attribute :ip_seen_at, :utc_datetime_usec do
      public? true

      description """
      When the source that recorded the primary `ip` (`ip_source`) last sighted it. A
      primary its source has not sighted within the primary sighting window counts as
      absent from that source's sightings.
      """
    end

    attribute :partition, :string do
      allow_nil? false
      default "default"
      public? true
      description "Network partition. The same IP may exist in more than one partition."
    end

    attribute :mac, :string do
      public? true
      description "Primary MAC address"
    end

    # OCSF Extended Identity
    attribute :uid_alt, :string do
      public? true
      description "Alternative unique identifier"
    end

    attribute :vendor_name, :string do
      public? true
      description "Device vendor/manufacturer"
    end

    attribute :model, :string do
      public? true
      description "Device model"
    end

    attribute :domain, :string do
      public? true
      description "Network domain"
    end

    attribute :zone, :string do
      public? true
      description "Network zone"
    end

    attribute :subnet_uid, :string do
      public? true
      description "Subnet identifier"
    end

    attribute :vlan_uid, :string do
      public? true
      description "VLAN identifier"
    end

    attribute :switch_port_attachment, :map do
      public? true
      description "Canonical access-switch attachment promoted from source facts"
    end

    attribute :region, :string do
      public? true
      description "Geographic region"
    end

    # OCSF Temporal
    attribute :first_seen_time, :utc_datetime do
      public? true
      description "When device was first discovered"
    end

    attribute :last_seen_time, :utc_datetime do
      public? true
      description "When device was last seen"
    end

    attribute :created_time, :utc_datetime do
      public? true
      description "Record creation time"
    end

    attribute :modified_time, :utc_datetime do
      public? true
      description "Record modification time"
    end

    # OCSF Risk and Compliance
    attribute :risk_level_id, :integer do
      public? true
      description "OCSF risk level ID (0-4)"
    end

    attribute :risk_level, :string do
      public? true
      description "Risk level name"
    end

    attribute :risk_score, :integer do
      public? true
      description "Numeric risk score"
    end

    attribute :is_managed, :boolean do
      default false
      public? true
      description "Whether device is managed"
    end

    attribute :is_compliant, :boolean do
      public? true
      description "Compliance status"
    end

    attribute :is_trusted, :boolean do
      default false
      public? true
      description "Trust status"
    end

    attribute :is_active, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether device is currently in service"
    end

    attribute :identity_revision, :integer do
      allow_nil? false
      default 1

      # Deliberately NOT public. Every consumer of the fence is internal -- ingest
      # pipelines, Oban jobs, gateway sync -- and no external API client pins a
      # revision. Publishing it would put an internal concurrency mechanism into
      # the REST contract, which should be a deliberate decision rather than a
      # side effect of adding the column.
      public? false

      description """
      Monotonic counter bumped on every identity transition, so in-flight work can
      pin it at resolution time and detect that its identity decision went stale.
      Deliberately absent from every accept list: it moves only through
      :bump_identity_revision.
      """
    end

    # OCSF Nested Objects (JSONB)
    attribute :os, :map do
      default %{}
      public? true

      description "Operating system info (OCSF OS object), including passive_fingerprint evidence"
    end

    attribute :hw_info, :map do
      default %{}
      public? true
      description "Hardware info (OCSF Hardware Info object)"
    end

    attribute :network_interfaces, {:array, :map} do
      default []
      public? true
      description "Network interfaces (OCSF Network Interface objects)"
    end

    attribute :owner, :map do
      default %{}
      public? true
      description "Device owner (OCSF User object)"
    end

    attribute :org, :map do
      default %{}
      public? true
      description "Organization (OCSF Organization object)"
    end

    attribute :groups, {:array, :map} do
      default []
      public? true
      description "Device groups (OCSF Group objects)"
    end

    attribute :agent_list, {:array, :map} do
      default []
      public? true
      description "Associated agents (OCSF Agent objects)"
    end

    # ServiceRadar-specific fields
    attribute :gateway_id, :string do
      public? true
      description "Gateway that discovered this device"
    end

    attribute :agent_id, :string do
      public? true
      description "Agent reporting this device"
    end

    attribute :management_device_id, :string do
      public? true

      description "UID of the device used to reach this device for management (e.g. SNMP polling)"
    end

    attribute :discovery_sources, {:array, :string} do
      default []
      public? true
      description "List of discovery source types"
    end

    attribute :deleted_at, :utc_datetime_usec do
      public? true
      description "Soft delete tombstone timestamp"
    end

    attribute :deleted_by, :string do
      public? true
      description "Actor identifier that deleted the device"
    end

    attribute :identity_purged_at, :utc_datetime_usec do
      description "When mutable inventory was purged while retaining its permanent identity"
    end

    attribute :deleted_reason, :string do
      public? true
      description "Optional reason for device deletion"
    end

    # Written only by SourceRetirement and the database; deliberately absent from every
    # accept list.
    attribute :source_retired_at, :utc_datetime_usec do
      public? true

      description """
      When the record was marked source_retired: live, but holding only source ids its
      source has retired. Hidden from :inventory until the mark clears or the grace pass
      soft-deletes the record. The database clears it when the record gains an agent or
      source-authoritative identifier, and on soft delete.
      """
    end

    attribute :identity_observed_at, :utc_datetime_usec do
      public? true

      description """
      The last observation that carried a strong identifier as the device's own report (a
      source sync carrying a current source id, an agent check-in, a discovery poll of the
      device). Sweeps and address-only sightings never advance it. Null counts as older
      than any value.
      """
    end

    attribute :tags, :map do
      default %{}
      public? true
      description "User-defined tags (key/value map)"
    end

    attribute :attribute_provenance, :map do
      default %{}
      allow_nil? false
      public? true

      description """
      Source and evidence strength of each single-valued attribute group (name,
      vendor, type, integration_type, management_device_id), written by the ranked
      writes in ServiceRadar.Inventory.Sync.AttributeStrength. A group without a
      tag has no recorded strength.
      """
    end

    attribute :is_available, :boolean do
      default true
      public? true

      description "Last decided availability as a boolean. It is the projection of availability_state and keeps its last decided value while the state is unknown; read availability_state to tell unknown apart."
    end

    attribute :availability_source_agent_id, :string do
      public? true

      description "Agent whose sweep results drive canonical device availability. Required for All-agents sweep groups; nil lets an assigned group's scanner write the bit."
    end

    attribute :availability_source_profile_id, :uuid do
      public? true

      description "Availability source profile that assigned the canonical source; nil means manual override or legacy fallback"
    end

    # Merged availability (add-merged-device-availability). The resolver is their only
    # writer; no action accepts them.
    attribute :availability_state, :atom do
      allow_nil? false
      default :unknown
      writable? false
      public? true
      constraints one_of: [:available, :unavailable, :unknown]

      description "Canonical availability: available, unavailable or unknown (no fresh evidence from any source)."
    end

    attribute :availability_decided_by, :map do
      writable? false
      public? true

      description "Provenance of availability_state: source_kind, source_instance, reporter_agent_id, authority_class, rule and the previous decided state."
    end

    attribute :availability_changed_at, :utc_datetime_usec do
      writable? false
      public? true
      description "When availability_state last changed."
    end

    attribute :availability_conflict, :boolean do
      allow_nil? false
      default false
      writable? false
      public? true

      description "Whether fresh evidence outside the deciding source, such as a lower-ranked class or a pinned-out agent, disagrees with availability_state."
    end

    attribute :availability_agents, :map do
      writable? false
      public? true

      description "Per-agent summary: up, down, stale and total non-control agents, plus blocked_verified, policy_violation and inconclusive_control negative-control counts."
    end

    attribute :availability_last_resolved_at, :utc_datetime_usec do
      writable? false
      public? true

      description "When this device was last evaluated by the availability resolver. Updated on every resolution pass regardless of whether the state changed."
    end

    attribute :metadata, :map do
      default %{}
      public? true
      description "Additional metadata, including protocol-specific passive_fingerprint evidence"
    end

    attribute :uptime_seconds, :integer do
      public? true
      description "Most recently observed device uptime in seconds"
    end

    attribute :last_reboot_at, :utc_datetime do
      public? true
      description "Derived timestamp of the device's last reboot from uptime_seconds"
    end
  end

  relationships do
    has_many :interfaces, ServiceRadar.Inventory.Interface do
      source_attribute :uid
      destination_attribute :device_id
      public? true
      description "Network interfaces discovered on this device"
    end

    has_many :identifiers, ServiceRadar.Inventory.DeviceIdentifier do
      source_attribute :uid
      destination_attribute :device_id
      public? true
      description "Device identifiers for identity reconciliation"
    end

    has_many :agent_availability, ServiceRadar.Inventory.DeviceAgentAvailability do
      source_attribute :uid
      destination_attribute :device_uid
      public? true
      description "Latest availability reported by each agent for this device"
    end

    has_many :snmp_facts, ServiceRadar.Inventory.DeviceSNMPFact do
      source_attribute :uid
      destination_attribute :device_uid
    end

    has_many :risk_contributions, ServiceRadar.Inventory.DeviceRiskContribution do
      source_attribute :uid
      destination_attribute :device_uid
      public? true
      description "Source-specific risk contributions used to derive inventory-visible risk"
    end

    has_many :bumblebee_postures, ServiceRadar.Inventory.BumblebeeDevicePosture do
      source_attribute :uid
      destination_attribute :device_uid
      public? true

      description "Bumblebee developer endpoint exposure posture for agents associated with this device"
    end

    has_many :bumblebee_findings, ServiceRadar.Inventory.BumblebeeFinding do
      source_attribute :uid
      destination_attribute :device_uid
      public? true
      description "Bumblebee exposure findings associated with this device"
    end

    has_many :endpoint_inventory_packages, ServiceRadar.Inventory.EndpointInventoryPackage do
      source_attribute :uid
      destination_attribute :device_uid
      public? true
      description "Current and historical endpoint software package rows linked to this device"
    end

    belongs_to :availability_source_profile, ServiceRadar.Inventory.AvailabilitySourceProfile do
      source_attribute :availability_source_profile_id
      destination_attribute :id
      define_attribute? false
      allow_nil? true
      public? true
      description "Profile that assigned the canonical availability source"
    end

    has_many :group_memberships, DeviceGroupMembership do
      source_attribute :uid
      destination_attribute :device_uid
      description "Memberships in device groups; read by scoped authorization"
    end

    many_to_many :device_groups, ServiceRadar.Inventory.DeviceGroup do
      through DeviceGroupMembership
      source_attribute :uid
      source_attribute_on_join_resource :device_uid
      destination_attribute_on_join_resource :device_group_id
      description "Device groups this device belongs to (any number)"
    end
  end

  calculations do
    calculate :type_name,
              :string,
              expr(
                cond do
                  not is_nil(type) -> type
                  type_id == 0 -> "Unknown"
                  type_id == 1 -> "Server"
                  type_id == 2 -> "Desktop"
                  type_id == 3 -> "Laptop"
                  type_id == 4 -> "Tablet"
                  type_id == 5 -> "Mobile"
                  type_id == 6 -> "Virtual"
                  type_id == 7 -> "IOT"
                  type_id == 8 -> "Browser"
                  type_id == 9 -> "Firewall"
                  type_id == 10 -> "Switch"
                  type_id == 11 -> "Hub"
                  type_id == 12 -> "Router"
                  type_id == 13 -> "IDS"
                  type_id == 14 -> "IPS"
                  type_id == 15 -> "Load Balancer"
                  type_id == 99 -> "Other"
                  true -> "Unknown"
                end
              )

    calculate :display_name,
              :string,
              expr(
                cond do
                  not is_nil(name) -> name
                  not is_nil(hostname) -> hostname
                  not is_nil(ip) -> ip
                  true -> uid
                end
              )

    calculate :is_stale,
              :boolean,
              expr(is_nil(last_seen_time) or last_seen_time < ago(24, :hour))

    calculate :device_role,
              :string,
              expr(fragment("?->>'device_role'", metadata))

    calculate :status_color,
              :string,
              expr(
                cond do
                  is_available == true and last_seen_time > ago(5, :minute) -> "green"
                  is_available == true and last_seen_time > ago(1, :hour) -> "yellow"
                  true -> "red"
                end
              )

    calculate :location, :map, {DeviceLocation.Calculation, field: :location}, public?: true
    calculate :latitude, :float, {DeviceLocation.Calculation, field: :latitude}, public?: true
    calculate :longitude, :float, {DeviceLocation.Calculation, field: :longitude}, public?: true
    calculate :site_code, :string, {DeviceLocation.Calculation, field: :site_code}, public?: true
    calculate :site_name, :string, {DeviceLocation.Calculation, field: :site_name}, public?: true

    calculate :location_source, :string, {DeviceLocation.Calculation, field: :location_source},
      public?: true

    calculate :location_pinned, :boolean, {DeviceLocation.Calculation, field: :location_pinned},
      public?: true
  end

  @doc """
  Deletion reasons that mark a retained tombstone: evidence (a sweep, a check-in, an
  address or MAC match) never revives one. Only an operator restore, an unmerge or the
  return of a retired source id does, through `:restore` with `allow_retained: true`. An
  operator deletion (`operator_delete_reasons/0`) does not end with the return of a source id.
  """
  @spec retained_reasons() :: [String.t()]
  def retained_reasons, do: @retained_reasons

  @spec retained_reason?(term()) :: boolean()
  def retained_reason?(reason), do: reason in @retained_reasons

  @doc "Whether `device` is a tombstone with a retained reason (see `retained_reasons/0`)."
  @spec retained_tombstone?(term()) :: boolean()
  def retained_tombstone?(%{deleted_at: %DateTime{}, deleted_reason: reason}),
    do: retained_reason?(reason)

  def retained_tombstone?(_device), do: false

  @doc """
  Deletion reasons only an operator's action writes. Such a deletion is a decision: it
  outlives the retention purge, and its source ids and address get no other record.
  """
  @spec operator_delete_reasons() :: [String.t()]
  def operator_delete_reasons, do: @operator_delete_reasons

  @doc "Whether `device` is a tombstone an operator made (see `operator_delete_reasons/0`)."
  @spec operator_deleted?(term()) :: boolean()
  def operator_deleted?(%{deleted_at: %DateTime{}, deleted_reason: reason}),
    do: reason in @operator_delete_reasons

  def operator_deleted?(_device), do: false

  @doc """
  The order in which the holders of one address decide address-only evidence: live rows
  first, then the most recently deleted, then uid. As an Ecto `order_by` on `ocsf_devices`.
  """
  @spec address_holder_order() :: keyword(atom())
  def address_holder_order, do: [desc_nulls_first: :deleted_at, asc: :uid]

  @doc "A sort key for loaded holders in `address_holder_order/0`'s order; lower comes first."
  @spec address_holder_key(map()) :: {0 | 1, integer(), term()}
  def address_holder_key(%{deleted_at: nil, uid: uid}), do: {0, 0, uid}

  def address_holder_key(%{deleted_at: %DateTime{} = deleted_at, uid: uid}),
    do: {1, -DateTime.to_unix(deleted_at, :microsecond), uid}

  def address_holder_key(%{deleted_at: %NaiveDateTime{} = deleted_at} = holder),
    do: address_holder_key(%{holder | deleted_at: DateTime.from_naive!(deleted_at, "Etc/UTC")})

  defp actor_identifier(nil), do: nil

  defp actor_identifier(actor) when is_map(actor) do
    Map.get(actor, :id) ||
      Map.get(actor, "id") ||
      Map.get(actor, :email) ||
      Map.get(actor, "email")
  end

  defp actor_identifier(_actor), do: nil

  identities do
    identity :unique_uid, [:uid]
    # MAC uniqueness is optional - skipping unique index
    # identity :unique_mac, [:mac], where: expr(not is_nil(mac))
  end
end
