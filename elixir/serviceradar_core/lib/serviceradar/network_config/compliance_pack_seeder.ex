defmodule ServiceRadar.NetworkConfig.CompliancePackSeeder do
  @moduledoc """
  Seeds the built-in NCM management-plane compliance policy packs on
  coordinator startup so they always have persistent UUIDs in CNPG and remain
  available alongside operator-authored packs.
  """

  use ServiceRadar.DelayedSeeder, delay_ms: 8_000, callback: :seed_all

  alias ServiceRadar.NetworkConfig.Compliance

  require Logger

  @spec seed_all() :: :ok
  def seed_all do
    if repo_enabled?() do
      case Compliance.seed_builtin_packs() do
        {:ok, _packs} ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to seed built-in NCM compliance packs", reason: inspect(reason))
      end
    end

    :ok
  end
end
