defmodule ServiceRadarWebNG.TestSupport.PluginPackageFixtures do
  @moduledoc false
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import ServiceRadarWebNG.AshTestHelpers, only: [system_actor: 0]

  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginPackage

  @github_repo_url "https://github.com/example-org/http-check"
  @github_wasm "github wasm payload"

  defmodule GitHubClient do
    @moduledoc false

    alias ServiceRadarWebNG.TestSupport.PluginPackageFixtures

    @sha String.duplicate("b", 40)

    def fetch_body(url, opts), do: get(url, opts)

    def get(url, _opts) do
      cond do
        String.contains?(url, "api.github.com/repos/example-org/http-check/commits/") ->
          verification =
            if Process.get(:github_commit_unsigned),
              do: %{"verified" => false, "reason" => "unsigned"},
              else: %{"verified" => true, "reason" => "valid", "signer" => %{"login" => "trusted-maintainer"}}

          {:ok, %Req.Response{status: 200, body: %{"sha" => @sha, "commit" => %{"verification" => verification}}}}

        String.contains?(url, "api.github.com/repos/example-org/http-check") ->
          {:ok, %Req.Response{status: 200, body: %{"default_branch" => "main"}}}

        String.ends_with?(url, "/#{@sha}/plugin.yaml") ->
          {:ok, %Req.Response{status: 200, body: Jason.encode!(PluginPackageFixtures.manifest())}}

        String.ends_with?(url, "/#{@sha}/plugin.wasm") ->
          {:ok, %Req.Response{status: 200, body: Process.get(:github_wasm, PluginPackageFixtures.github_wasm())}}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end
  end

  @manifest %{
    "id" => "http-check",
    "name" => "HTTP Check",
    "version" => "1.0.0",
    "entrypoint" => "run_check",
    "outputs" => "serviceradar.plugin_result.v1",
    "capabilities" => ["submit_result"],
    "resources" => %{
      "requested_cpu_ms" => 1000,
      "requested_memory_mb" => 64
    },
    "permissions" => %{"allowed_domains" => []}
  }

  def manifest, do: @manifest
  def github_wasm, do: @github_wasm

  def alert_package(id, version, threshold) do
    rule = %{
      "name" => "fan-alert",
      "signal" => "metric",
      "match" => %{"metric_name" => "synthetic.fan.trip"},
      "group_by" => ["hostname"],
      "threshold" => threshold,
      "window_seconds" => 540,
      "cooldown_seconds" => 120,
      "description" => "Synthetic fan " <> version,
      "event" => %{"message" => "Synthetic fan condition"}
    }

    manifest = Map.merge(@manifest, %{"id" => id, "name" => id, "version" => version, "alert_rules" => [rule]})
    %{source_type: :upload, manifest: manifest, config_schema: %{}, signature: %{}}
  end

  def put_trusted_github_policy do
    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: true,
      allow_unsigned_uploads: true,
      trusted_github_signers: ["trusted-maintainer"]
    )
  end

  def github_import_attrs do
    %{source_type: :github, source_repo_url: @github_repo_url, source_commit: ""}
  end

  def restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  def restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  def use_test_storage do
    original = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    store_name = :"sr_package_policy_test_#{System.unique_integer([:positive])}"

    start_supervised!(%{
      id: store_name,
      start: {ServiceRadarWebNG.PluginStorageTestClient, :start_link, [store_name]}
    })

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: ServiceRadarWebNG.PluginStorageTestClient,
      test_store: store_name
    )

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:serviceradar_web_ng, :plugin_storage)
      else
        Application.put_env(:serviceradar_web_ng, :plugin_storage, original)
      end
    end)
  end

  def create_plugin do
    Plugin
    |> Ash.Changeset.for_create(
      :create,
      %{
        plugin_id: "http-check",
        name: "HTTP Check",
        description: "Test plugin"
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  def create_package(attrs) do
    defaults = %{
      plugin_id: "http-check",
      name: "HTTP Check",
      version: "1.0.0",
      entrypoint: "run_check",
      outputs: "serviceradar.plugin_result.v1",
      manifest: @manifest,
      config_schema: %{},
      signature: %{}
    }

    PluginPackage
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), actor: system_actor())
    |> Ash.create!()
  end
end
