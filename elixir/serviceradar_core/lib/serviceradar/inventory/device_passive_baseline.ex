defmodule ServiceRadar.Inventory.DevicePassiveBaseline do
  @moduledoc """
  Per-device passive visibility baseline state used by passive change detection.

  Keyed by `(partition_id, device_uid)` with bounded `observed_protocols` (max 128),
  last-seen passive fingerprint values (`JA4`, `HASSH`, passive OS family/name),
  warmup tracking (`seeded_at`, `warmup_until`), and per-change-kind cooldown timestamps.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Inventory.DpiProtocolCatalog
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @max_observed_protocols 128
  @devices_view_check {ActorHasPermission, permission: "devices.view"}

  @writable_fields [
    :observed_protocols,
    :last_ja4,
    :last_hassh,
    :last_passive_os_family,
    :last_passive_os_name,
    :seeded_at,
    :warmup_until,
    :cooldowns,
    :last_seen_at
  ]

  postgres do
    table "device_passive_baselines"
    repo ServiceRadar.Repo
    schema "platform"
  end

  actions do
    defaults [:read]

    read :get_by_key do
      description "Fetch a passive visibility baseline by partition and device UID"

      argument :partition_id, :string do
        allow_nil? false
      end

      argument :device_uid, :string do
        allow_nil? false
      end

      get? true
      filter expr(partition_id == ^arg(:partition_id) and device_uid == ^arg(:device_uid))
    end

    create :seed do
      description "Silently seed or refresh a device passive visibility baseline"
      accept [:partition_id, :device_uid | @writable_fields]

      upsert? true
      upsert_identity :primary_key
      upsert_fields @writable_fields

      change &normalize_protocols/2
    end

    update :update_state do
      description "Update observed passive visibility baseline state and cooldowns"
      accept @writable_fields

      require_atomic? false
      change &normalize_protocols/2
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@devices_view_check)
  end

  attributes do
    attribute :partition_id, :string do
      primary_key? true
      allow_nil? false
      public? true
      default "default"
      description "Deployment partition identifier"
    end

    attribute :device_uid, :string do
      primary_key? true
      allow_nil? false
      public? true
      description "Canonical device UID"
    end

    attribute :observed_protocols, {:array, :string} do
      allow_nil? false
      public? true
      default []
      description "Normalized DPI protocol keys observed on this device (capped at 128)"
    end

    attribute :last_ja4, :string do
      allow_nil? true
      public? true
      description "Last observed TLS JA4 fingerprint"
    end

    attribute :last_hassh, :string do
      allow_nil? true
      public? true
      description "Last observed SSH HASSH fingerprint"
    end

    attribute :last_passive_os_family, :string do
      allow_nil? true
      public? true
      description "Last observed passive OS family"
    end

    attribute :last_passive_os_name, :string do
      allow_nil? true
      public? true
      description "Last observed passive OS name"
    end

    attribute :seeded_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "Timestamp when the baseline was initially seeded"
    end

    attribute :warmup_until, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "Timestamp after which passive change events may be emitted"
    end

    attribute :cooldowns, :map do
      allow_nil? false
      public? true
      default %{}
      description "Per-change-kind ISO8601 cooldown timestamps"
    end

    attribute :last_seen_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "Timestamp of the most recent passive observation applied to this baseline"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :primary_key, [:partition_id, :device_uid]
  end

  @doc "Maximum number of protocol keys retained in `observed_protocols`."
  @spec max_observed_protocols() :: pos_integer()
  def max_observed_protocols, do: @max_observed_protocols

  @doc "Normalizes, deduplicates, sorts, and caps protocol keys at #{@max_observed_protocols}."
  @spec normalize_observed_protocols(term()) :: [String.t()]
  def normalize_observed_protocols(protocols) when is_list(protocols) do
    protocols
    |> Enum.flat_map(fn raw ->
      case DpiProtocolCatalog.normalize_key(raw) do
        {:ok, key} -> [key]
        :error -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@max_observed_protocols)
  end

  def normalize_observed_protocols(_protocols), do: []

  defp normalize_protocols(changeset, _context) do
    protocols =
      changeset
      |> Ash.Changeset.get_attribute(:observed_protocols)
      |> normalize_observed_protocols()

    Ash.Changeset.change_attribute(changeset, :observed_protocols, protocols)
  end
end
