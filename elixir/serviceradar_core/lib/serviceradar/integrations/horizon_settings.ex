defmodule ServiceRadar.Integrations.HorizonSettings do
  @moduledoc """
  Deployment-level Horizon integration settings (singleton).

  Stores the Horizon API base URL, encrypted API keys (or reusable credential
  secret references), collector feed mode preset, and last connection test
  status so operators can configure Horizon directly under
  `Settings -> Integrations -> Horizon`.
  """

  use Ash.Resource,
    domain: ServiceRadar.Integrations,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshCloak]

  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Integrations.Changes.SetHorizonSecrets
  alias ServiceRadar.Integrations.PublicHttpsUrl
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @manage_check {ActorHasPermission, permission: "settings.integrations.manage"}
  @default_api_base_url "https://api.horizon.serviceradar.cloud"
  @feed_modes ~w(proxy_only accountability_only full_feed)

  @fields [
    :enabled,
    :api_base_url,
    :feed_mode,
    :api_key_secret_id,
    :watchlist_api_key_secret_id
  ]

  @test_result_fields [
    :last_tested_at,
    :last_test_status,
    :last_test_message
  ]

  postgres do
    table "horizon_integrations"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    references do
      reference :api_key_secret, on_delete: :restrict
      reference :watchlist_api_key_secret, on_delete: :restrict
    end
  end

  cloak do
    vault(ServiceRadar.Vault)
    attributes([:api_key, :watchlist_api_key])
    decrypt_by_default([:api_key, :watchlist_api_key])
  end

  code_interface do
    define :get_settings, action: :get_singleton
    define :create, action: :create
    define :update_settings, action: :update
    define :record_test_result, action: :record_test_result
  end

  actions do
    defaults [:read]

    read :get_singleton do
      get? true

      prepare fn query, _ ->
        query
        |> Ash.Query.limit(1)
        |> Ash.Query.load([:api_key_present, :watchlist_api_key_present])
      end
    end

    create :create do
      accept @fields
      argument :api_key, :string, sensitive?: true
      argument :watchlist_api_key, :string, sensitive?: true
      argument :clear_api_key, :boolean, default: false
      argument :clear_watchlist_api_key, :boolean, default: false
      change SetHorizonSecrets
      validate &validate_api_base_url/2
      validate one_of(:feed_mode, @feed_modes)
    end

    update :update do
      require_atomic? false
      accept @fields
      argument :api_key, :string, sensitive?: true
      argument :watchlist_api_key, :string, sensitive?: true
      argument :clear_api_key, :boolean, default: false
      argument :clear_watchlist_api_key, :boolean, default: false
      change SetHorizonSecrets
      validate &validate_api_base_url/2
      validate one_of(:feed_mode, @feed_modes)
    end

    update :record_test_result do
      require_atomic? false
      accept @test_result_fields
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @manage_check
    end

    action_type_with_permission([:create, :update], @manage_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :enabled, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :api_base_url, :string do
      allow_nil? false
      default @default_api_base_url
      public? true
    end

    attribute :api_key, :string do
      public? false
      sensitive? true
    end

    attribute :watchlist_api_key, :string do
      public? false
      sensitive? true
    end

    attribute :api_key_secret_id, :uuid do
      public? true
    end

    attribute :watchlist_api_key_secret_id, :uuid do
      public? true
    end

    attribute :feed_mode, :string do
      allow_nil? false
      default "accountability_only"
      public? true
    end

    attribute :last_tested_at, :utc_datetime_usec do
      public? true
    end

    attribute :last_test_status, :string do
      public? true
    end

    attribute :last_test_message, :string do
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :api_key_secret, NetworkCredentialSecret do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :api_key_secret_id
    end

    belongs_to :watchlist_api_key_secret, NetworkCredentialSecret do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :watchlist_api_key_secret_id
    end
  end

  calculations do
    calculate :api_key_present, :boolean, fn records, _opts ->
      Enum.map(records, fn record ->
        present_ciphertext?(record, :encrypted_api_key) or present_uuid?(record.api_key_secret_id)
      end)
    end

    calculate :watchlist_api_key_present, :boolean, fn records, _opts ->
      Enum.map(records, fn record ->
        present_ciphertext?(record, :encrypted_watchlist_api_key) or
          present_uuid?(record.watchlist_api_key_secret_id)
      end)
    end
  end

  @spec default_api_base_url() :: String.t()
  def default_api_base_url, do: @default_api_base_url

  @spec feed_modes() :: [String.t()]
  def feed_modes, do: @feed_modes

  @doc """
  Validates a Horizon API base URL for storage in operator settings.

  Enforces `https://`, valid hostname, no userinfo/query/fragment/control
  characters, and rejects localhost, metadata, loopback, link-local, RFC1918
  private, CGNAT, ULA, multicast, and reserved literal IPs.
  """
  @spec valid_api_base_url?(term()) :: boolean()
  defdelegate valid_api_base_url?(url), to: PublicHttpsUrl, as: :valid?

  defp validate_api_base_url(changeset, _context) do
    url = Ash.Changeset.get_attribute(changeset, :api_base_url)

    if valid_api_base_url?(url) do
      :ok
    else
      {:error,
       field: :api_base_url,
       message:
         "must be a valid https:// URL without userinfo, query, fragment, localhost, or private IP addresses"}
    end
  end

  defp present_ciphertext?(record, field) do
    case Map.get(record, field) do
      value when is_binary(value) -> byte_size(value) > 0
      _ -> false
    end
  end

  defp present_uuid?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_uuid?(_), do: false
end
