defmodule ServiceRadar.BootConfig.ObjectStoreRetention do
  @moduledoc false

  import Config

  # Both releases must configure retention. Otherwise a full DiscardNew
  # object store rejects uploads even when its retention job is scheduled.
  def configure do
    object_store_retention_enabled =
      System.get_env("OBJECT_STORE_RETENTION_ENABLED", "true") in ~w(true 1 yes)

    object_store_retention_dry_run =
      System.get_env("OBJECT_STORE_RETENTION_DRY_RUN", "false") in ~w(true 1 yes)

    config :serviceradar_core, :object_store_retention,
      enabled?: object_store_retention_enabled,
      dry_run?: object_store_retention_dry_run,
      agent_release_keep_latest:
        String.to_integer(
          System.get_env("OBJECT_STORE_RETENTION_AGENT_RELEASE_KEEP_LATEST") || "1"
        ),
      native_addon_orphan_grace_seconds:
        String.to_integer(
          System.get_env("OBJECT_STORE_RETENTION_NATIVE_ADDON_ORPHAN_GRACE_SECONDS") || "604800"
        ),
      datasvc_timeout_ms:
        String.to_integer(System.get_env("OBJECT_STORE_RETENTION_DATASVC_TIMEOUT_MS") || "30000")
  end
end
