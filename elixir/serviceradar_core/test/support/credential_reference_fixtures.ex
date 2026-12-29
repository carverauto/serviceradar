defmodule ServiceRadar.TestSupport.CredentialReferenceFixtures do
  @moduledoc false

  import ExUnit.Assertions, only: [flunk: 1]

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Credentials.NetworkCredentialSecretBinding
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.Repo

  require Ash.Query

  @partition_id "credential-reference-constraints"

  def bindings_for(secret_id) do
    NetworkCredentialSecretBinding
    |> Ash.Query.filter(secret_id == ^secret_id)
    |> Ash.read!(actor: system_actor())
  end

  def binding_paths(secret_id) do
    secret_id
    |> bindings_for()
    |> Enum.map(& &1.field_path)
    |> Enum.sort()
  end

  def delete_secret_row(secret_id) do
    case SQL.query(
           Repo,
           "DELETE FROM platform.network_credential_secrets WHERE id = $1",
           [Ecto.UUID.dump!(secret_id)]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  def secret_fixture do
    NetworkCredentialSecret.create_secret!(
      %{
        name: "DB constraint secret #{System.unique_integer([:positive])}",
        provider: "credential-reference-constraints",
        credential_kind: :api_token,
        secret_payload: "credential-reference-constraint-marker"
      },
      actor: system_actor()
    )
  end

  def plugin_assignment_fixture(overrides) do
    suffix = System.unique_integer([:positive])
    plugin_id = "credential-reference-constraints-#{suffix}"
    agent_uid = "credential-reference-agent-#{suffix}"

    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_uid,
        name: "Credential reference constraints agent",
        capabilities: ["wasm"]
      },
      actor: system_actor()
    )
    |> Ash.create!()

    Plugin
    |> Ash.Changeset.for_create(
      :create,
      %{plugin_id: plugin_id, name: "Credential reference constraints"},
      actor: system_actor()
    )
    |> Ash.create!()

    manifest = %{
      "id" => plugin_id,
      "name" => "Credential reference constraints",
      "version" => "1.0.0",
      "entrypoint" => "run_check",
      "runtime" => "wasi-preview1",
      "capabilities" => ["submit_result"],
      "outputs" => "serviceradar.plugin_result.v1",
      "resources" => %{
        "requested_memory_mb" => 32,
        "requested_cpu_ms" => 100,
        "max_open_connections" => 1
      }
    }

    package =
      PluginPackage
      |> Ash.Changeset.for_create(
        :create,
        %{
          plugin_id: plugin_id,
          name: "Credential reference constraints",
          version: "1.0.0",
          entrypoint: "run_check",
          runtime: "wasi-preview1",
          outputs: "serviceradar.plugin_result.v1",
          manifest: manifest,
          config_schema: %{},
          display_contract: %{},
          content_hash: "sha256:#{plugin_id}",
          signature: %{},
          source_type: :upload
        },
        actor: system_actor()
      )
      |> Ash.create!()

    package =
      package
      |> Ash.Changeset.for_update(:approve, %{approved_by: "test"}, actor: system_actor())
      |> Ash.update!()

    register_control_session!(agent_uid)

    attrs =
      Map.merge(
        %{
          agent_uid: agent_uid,
          plugin_package_id: package.id,
          source: :manual,
          enabled: true,
          interval_seconds: 3_600,
          timeout_seconds: 600,
          params: %{}
        },
        Map.new(overrides)
      )

    PluginAssignment
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  defp register_control_session!(agent_uid) do
    {:ok, _pid} =
      ProcessRegistry.register(
        {:agent_control, @partition_id, agent_uid, node()},
        %{
          agent_id: agent_uid,
          partition_id: @partition_id,
          gateway_node: node(),
          capabilities: ["wasm"]
        }
      )

    Process.put({__MODULE__, :agent_uids}, [
      agent_uid | Process.get({__MODULE__, :agent_uids}, [])
    ])

    assert_control_partition(agent_uid, 40)
  end

  defp assert_control_partition(_agent_uid, 0),
    do: flunk("test control-session partition did not converge")

  defp assert_control_partition(agent_uid, attempts) do
    case AgentCommandBus.resolve_control_session_evidence(@partition_id, agent_uid, nil) do
      {:ok, %{agent_id: ^agent_uid, partition_id: @partition_id}} ->
        :ok

      _other ->
        Process.sleep(10)
        assert_control_partition(agent_uid, attempts - 1)
    end
  end

  def unregister_fixture_sessions do
    {__MODULE__, :agent_uids}
    |> Process.get([])
    |> Enum.each(fn agent_uid ->
      ProcessRegistry.unregister({:agent_control, @partition_id, agent_uid, node()})
    end)
  end

  def system_actor, do: SystemActor.system(:credential_reference_constraints_test)
end
