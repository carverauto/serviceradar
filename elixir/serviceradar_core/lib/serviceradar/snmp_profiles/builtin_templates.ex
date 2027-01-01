defmodule ServiceRadar.SNMPProfiles.BuiltinTemplates do
  @moduledoc """
  Built-in OID templates for common SNMP monitoring scenarios.

  The catalog is organized by vendor:

  - **Standard** - MIB-II / IF-MIB OIDs that work across SNMP devices
  - **Synology** - DSM health, storage, performance and optional services
  - **Cisco** - Cisco-specific enterprise OIDs
  - **Juniper** - Juniper Networks enterprise OIDs
  - **Arista** - Arista Networks enterprise OIDs

  ## Seeded templates

  The Standard and Synology templates are product data. `seed/1` writes them into
  `platform.snmp_oid_templates` with `is_builtin: true` under the fixed ids
  defined in each vendor module, so a profile can reference them in `oid_template_ids`
  and every install shares the same ids. A built-in row is read-only to
  operators (`SNMPOIDTemplate` forbids updating or destroying it); an operator
  who wants a variant copies it into a custom template.

  Every seeded template can be polled directly. Read a scalar instance
  (`.0`) with a GET. Walk a table column to collect a series per index
  without knowing a device's row indexes in advance.

  The Cisco, Juniper and Arista browsing templates include columns without
  a walk mode. Operators can copy these into explicit targets or custom
  templates and set the indexes or walks they need.

  `default_profile_template_ids/0` names the templates the default SNMP profile
  polls: system uptime and the interface counters.
  """

  alias ServiceRadar.SNMPProfiles.BuiltinTemplates.NetworkVendors
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates.Power
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates.Standard
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates.Synology
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate

  require Ash.Query
  require Logger

  @doc """
  Returns all built-in OID templates.
  """
  @spec all() :: [map()]
  def all do
    seeded() ++ NetworkVendors.cisco() ++ NetworkVendors.juniper() ++ NetworkVendors.arista()
  end

  @doc """
  Returns all built-in OID templates, each with an `:id` the template browser
  selects it by: a seeded template's fixed id, otherwise a slug of its vendor
  and name.
  """
  @spec all_templates() :: [map()]
  def all_templates do
    Enum.map(all(), fn template ->
      Map.put_new_lazy(template, :id, fn ->
        slug =
          template.name
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9]+/, "-")
          |> String.trim("-")

        "#{String.downcase(template.vendor)}-#{slug}"
      end)
    end)
  end

  @doc """
  The built-in templates written into the database, each with its fixed `:id`.
  """
  @spec seeded() :: [map()]
  def seeded, do: Standard.all() ++ Synology.all() ++ NetworkVendors.seeded() ++ Power.all()

  @doc """
  The ids of the templates the default SNMP profile polls.

  The migration that attaches them to an existing default profile
  (`20261115191431_attach_standard_snmp_templates_to_default_profile.exs`)
  restates these ids literally, as a migration must not depend on code that
  later changes.
  """
  @spec default_profile_template_ids() :: [String.t()]
  defdelegate default_profile_template_ids(), to: Standard

  @doc """
  Returns the list of supported vendors with display information.
  """
  @spec vendors() :: [map()]
  def vendors do
    [
      %{id: "standard", name: "Standard"},
      %{id: "cisco", name: "Cisco"},
      %{id: "juniper", name: "Juniper"},
      %{id: "arista", name: "Arista"},
      %{id: "synology", name: "Synology"},
      %{id: "power", name: "Power"}
    ]
  end

  @doc """
  Returns templates for a specific vendor.
  """
  @spec for_vendor(String.t()) :: [map()]
  def for_vendor("Standard"), do: Standard.all()
  def for_vendor("standard"), do: Standard.all()
  def for_vendor("Cisco"), do: NetworkVendors.cisco()
  def for_vendor("cisco"), do: NetworkVendors.cisco()
  def for_vendor("Juniper"), do: NetworkVendors.juniper()
  def for_vendor("juniper"), do: NetworkVendors.juniper()
  def for_vendor("Arista"), do: NetworkVendors.arista()
  def for_vendor("arista"), do: NetworkVendors.arista()
  def for_vendor("synology"), do: Synology.all()
  def for_vendor("Synology"), do: Synology.all()
  def for_vendor("power"), do: Power.all()
  def for_vendor("Power"), do: Power.all()
  def for_vendor(_), do: []

  @doc """
  Writes every seeded template whose id is not in the database yet and
  returns how many it created.

  An existing row is left as it is, so seeding is idempotent. A template that
  cannot be created is logged and skipped rather than failing the others; the
  one expected cause is an operator's custom template that already holds the
  same vendor and name, which seeding never overwrites.

  The schema is determined by the DB connection's search_path.
  """
  @spec seed(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def seed(actor) do
    ids = Enum.map(seeded(), & &1.id)

    query =
      SNMPOIDTemplate
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id])

    with {:ok, existing} <- Ash.read(query, actor: actor) do
      present = MapSet.new(existing, & &1.id)

      created =
        seeded()
        |> Enum.reject(&MapSet.member?(present, &1.id))
        |> Enum.count(&create_builtin(&1, actor))

      {:ok, created}
    end
  end

  defp create_builtin(template, actor) do
    {id, attrs} = Map.pop!(template, :id)

    SNMPOIDTemplate
    |> Ash.Changeset.for_create(:seed_builtin, Map.put(attrs, :builtin_id, id), actor: actor)
    |> Ash.create(actor: actor)
    |> case do
      {:ok, _template} ->
        true

      {:error, reason} ->
        Logger.warning(
          "Built-in SNMP OID template #{template.vendor}/#{template.name} was not seeded: " <>
            Exception.message(reason)
        )

        false
    end
  end
end
