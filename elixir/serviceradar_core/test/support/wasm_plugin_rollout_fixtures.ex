defmodule ServiceRadar.TestSupport.WasmPluginRolloutFixtures do
  @moduledoc """
  Synthetic owners, packages and plugin results for Wasm plugin rollout tests.

  Health evidence is the plugin results an agent pushed, written here as
  `service_status` rows the way `PluginResultIngestor` stores them, with the
  host-stamped provenance under `_serviceradar_plugin_result.provenance`.
  Assignment rows are inserted directly: a rollout test is about what a rollout
  does to rows that already exist.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.AddonRolloutCoordinator
  alias ServiceRadar.Plugins.AddonRolloutTarget
  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.PluginTargetPolicy
  alias ServiceRadar.Repo

  require Ash.Query

  @system SystemActor.system(:wasm_plugin_rollout_fixtures)
  @partition "default"

  # An approved plugin version and a newer one, with a clock for the case.
  def rollout_context! do
    unique = System.unique_integer([:positive])
    plugin_id = "example-rollout-#{unique}"
    plugin!(plugin_id)

    # Far enough in the past that every result a case writes relative to it
    # has outlived the downstream-ingest settle period.
    now = DateTime.shift(DateTime.utc_now(), minute: -15)

    [
      unique: unique,
      previous: package!(plugin_id, "1.0.0"),
      candidate: package!(plugin_id, "1.1.0"),
      now: now
    ]
  end

  def tracking_owner(ctx), do: [package: ctx.candidate, update_policy: "track_latest_approved"]

  def reconcile!(ctx, seconds) do
    {:ok, _summary} = AddonRolloutCoordinator.reconcile(actor: @system, now: at(ctx, seconds))
  end

  def rollouts(source_type, %{id: id}) do
    AddonRollout
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      artifact_kind == :wasm_plugin and source_type == ^source_type and source_id == ^id
    )
    |> Ash.read!(actor: @system)
  end

  def batches(opts) do
    %{
      "canary_size" => Keyword.fetch!(opts, :canary_size),
      "batch_size" => 1,
      "max_parallel" => Keyword.fetch!(opts, :max_parallel),
      "soak_seconds" => Keyword.fetch!(opts, :soak_seconds),
      "health_timeout_seconds" => 600
    }
  end

  def at(ctx, seconds), do: DateTime.shift(ctx.now, second: seconds)

  def policy_with_members!(ctx, count, opts \\ []) do
    package = Keyword.get(opts, :package, ctx.previous)

    policy =
      PluginTargetPolicy
      |> Ash.Changeset.for_create(:create, %{
        name: "example-rollout-policy-#{ctx.unique}",
        plugin_package_id: package.id,
        input_definitions: [],
        params_template: %{},
        enabled: true,
        update_policy: Keyword.get(opts, :update_policy, "pinned")
      })
      |> Ash.create!(actor: @system)

    members =
      for index <- 1..count do
        member!(ctx, "agent-#{ctx.unique}-#{index}", "policy", to_string(policy.id),
          package: package
        )
      end

    {policy, members}
  end

  def manual_member!(ctx), do: member!(ctx, "agent-#{ctx.unique}-manual", "manual", nil)

  # Options: `:package` (default the previous package) and `:update_policy`
  # (default pinned, the column default).
  def member!(ctx, agent_uid, source, policy_id, opts \\ []) do
    agent!(agent_uid)
    id = Ecto.UUID.generate()
    package = Keyword.get(opts, :package, ctx.previous)

    Repo.query!(
      """
      INSERT INTO platform.plugin_assignments
        (id, agent_uid, partition_id, plugin_package_id, plugin_id, source, source_key, policy_id,
         enabled, update_policy)
      VALUES ($1::text::uuid, $2, $3, $4::text::uuid, $5, $6, $7, $8, true, $9)
      """,
      [
        id,
        agent_uid,
        @partition,
        package.id,
        package.plugin_id,
        source,
        "example-source-key-#{id}",
        policy_id,
        Keyword.get(opts, :update_policy, "pinned")
      ]
    )

    %{id: id, agent_uid: agent_uid}
  end

  defp agent!(uid) do
    Agent
    |> Ash.Changeset.for_create(:register_connected, %{
      uid: uid,
      name: "Example rollout agent",
      version: "1.4.0",
      capabilities: [],
      host: "192.0.2.10",
      port: 50_051,
      metadata: %{"os" => "linux", "arch" => "amd64"}
    })
    |> Ash.create!(actor: @system)
  end

  # A plugin result as PluginResultIngestor stores it, stamped by the agent host
  # with the assignment, package and module hash that produced it.
  def result!(member, package, status, received_at, observation \\ nil) do
    marker =
      Map.merge(
        %{"kind" => "reported", "provenance" => provenance(member, package)},
        observation_marker(observation)
      )

    details =
      Jason.encode!(%{
        "status" => status,
        "summary" => "example result",
        "_serviceradar_plugin_result" => marker
      })

    observed_at = if observation, do: observation.observed_at, else: received_at
    status_row!(member, package, observed_at, received_at, status == "OK", details)
  end

  # The marker row PluginResultIngestor writes when a downstream handler failed
  # for an observation: timestamped and created at the observation's time.
  def downstream_failure!(member, package, observation),
    do: downstream_marker!(member, package, observation, "failed", 1)

  # The marker the ingestor writes when a retried downstream ingest succeeds for
  # an observation whose earlier attempt failed: timestamped after the failure.
  def downstream_recovery!(member, package, observation),
    do: downstream_marker!(member, package, observation, "succeeded", 2)

  defp downstream_marker!(member, package, observation, status, offset_us) do
    marked_at = DateTime.add(observation.observed_at, offset_us, :microsecond)

    details =
      Jason.encode!(%{
        "status" => if(status == "failed", do: "CRITICAL", else: "OK"),
        "summary" => "example downstream #{status}",
        "downstream_ingest" =>
          Map.merge(
            %{"status" => status, "provenance" => provenance(member, package)},
            observation_marker(observation)
          )
      })

    status_row!(member, package, marked_at, marked_at, status != "failed", details)
  end

  defp provenance(member, package) do
    %{
      "assignment_id" => member.id,
      "plugin_id" => package.plugin_id,
      "plugin_package_id" => package.id,
      "plugin_version" => package.version,
      "content_hash" => package.content_hash
    }
  end

  defp observation_marker(nil), do: %{}

  defp observation_marker(observation) do
    %{
      "observation_timestamp" => DateTime.to_iso8601(observation.observed_at),
      "payload_digest" => observation.digest
    }
  end

  defp status_row!(member, package, observed_at, received_at, available, details) do
    Repo.query!(
      """
      INSERT INTO platform.service_status
        ("timestamp", gateway_id, agent_id, service_name, service_type, available,
         message, details, partition, created_at)
      VALUES ($1, $2, $3, $4, 'plugin', $5, 'example result', $6, $7, $8)
      """,
      [
        observed_at,
        "example-gateway-#{member.agent_uid}",
        member.agent_uid,
        package.name,
        available,
        details,
        @partition,
        received_at
      ]
    )
  end

  def assignment(%{id: id}), do: Ash.get!(PluginAssignment, id, actor: @system)

  def target(rollout, member) do
    AddonRolloutTarget
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(rollout_id == ^rollout.id and plugin_assignment_id == ^member.id)
    |> Ash.read_one!(actor: @system)
  end

  def reload(%AddonRollout{id: id}), do: Ash.get!(AddonRollout, id, actor: @system)
  def reload(%PluginTargetPolicy{id: id}), do: Ash.get!(PluginTargetPolicy, id, actor: @system)

  def plugin!(plugin_id) do
    Plugin
    |> Ash.Changeset.for_create(:create, %{plugin_id: plugin_id, name: "Example Rollout"})
    |> Ash.create!(actor: @system)
  end

  def package!(plugin_id, version), do: plugin_id |> staged_package!(version) |> approve!()

  def approve!(package) do
    {:ok, approved} = approve(package)
    approved
  end

  def approve(package) do
    package
    |> Ash.Changeset.for_update(:approve, %{approved_by: "example-reviewer"})
    |> Ash.update(actor: @system)
  end

  def staged_package!(plugin_id, version) do
    PluginPackage
    |> Ash.Changeset.for_create(:create, %{
      plugin_id: plugin_id,
      name: "Example Rollout",
      version: version,
      entrypoint: "run_check",
      runtime: "wasi-preview1",
      outputs: "serviceradar.plugin_result.v1",
      manifest: %{
        "id" => plugin_id,
        "name" => "Example Rollout",
        "version" => version,
        "entrypoint" => "run_check",
        "runtime" => "wasi-preview1",
        "outputs" => "serviceradar.plugin_result.v1",
        "capabilities" => ["submit_result"],
        "resources" => %{"requested_memory_mb" => 32, "requested_cpu_ms" => 100}
      },
      config_schema: %{},
      display_contract: %{},
      content_hash: Base.encode16(:crypto.hash(:sha256, "#{plugin_id}:#{version}"), case: :lower),
      signature: %{},
      source_type: :upload
    })
    |> Ash.create!(actor: @system)
    |> Ash.Changeset.for_update(:update, %{
      wasm_object_key: "plugins/#{plugin_id}/#{version}/plugin.wasm"
    })
    |> Ash.update!(actor: @system)
  end
end
