defmodule ServiceRadar.SysmonProfiles.SrqlTargetResolver do
  @moduledoc """
  Resolves sysmon profile targeting using SRQL queries.

  This module evaluates SRQL `target_query` fields on profiles to determine
  which profile should apply to a given device.

  In single-deployment architecture, the DB connection's
  search_path determines which schema is queried.

  ## Resolution Process

  1. Load all targeting profiles (enabled, with target_query)
  2. Sort by priority (highest first)
  3. For each profile, execute the SRQL query with a device UID filter
  4. Return the first profile where the query matches the device

  The compiler applies the same filters as the Host Health preview,
  intersecting the result with the device UID in the inventory query.
  """

  alias ServiceRadar.SRQLProfileResolver
  alias ServiceRadar.SysmonProfiles.SysmonProfile
  alias ServiceRadar.SysmonProfiles.Targeting

  @doc """
  Resolves the matching sysmon profile for a device using SRQL targeting.

  Returns the first profile whose target_query matches the device,
  or nil if no targeting profiles match.

  ## Parameters

  - `device_uid` - The UID of the device to match
  - `actor` - The actor for Ash operations

  ## Returns

  - `{:ok, profile}` - A matching profile was found
  - `{:ok, nil}` - No targeting profiles matched
  - `{:error, reason}` - An error occurred
  """
  @spec resolve_for_device(String.t(), map()) ::
          {:ok, SysmonProfile.t() | nil} | {:error, term()}
  def resolve_for_device(device_uid, actor) when is_binary(device_uid) do
    SRQLProfileResolver.resolve(device_uid, actor,
      load_profiles: &load_targeting_profiles/1,
      match_profile: &matches_device?/3,
      log_prefix: "SrqlTargetResolver"
    )
  end

  def resolve_for_device(nil, _actor), do: {:ok, nil}

  # Load all profiles with SRQL targeting, ordered by priority
  defp load_targeting_profiles(actor) do
    query = Ash.Query.for_read(SysmonProfile, :list_targeting_profiles, %{}, actor: actor)

    case Ash.read(query, actor: actor) do
      {:ok, profiles} -> {:ok, profiles}
      {:error, reason} -> {:error, reason}
    end
  end

  defp matches_device?(profile, device_uid, actor) do
    Targeting.matches_device?(profile.target_query, device_uid, actor)
  end
end
