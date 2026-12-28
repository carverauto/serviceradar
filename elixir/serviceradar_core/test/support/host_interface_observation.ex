defmodule ServiceRadar.TestSupport.HostInterfaceObservation do
  @moduledoc "Synthetic Sysmon state records and pending topology jobs in the caller's sandbox."

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.NetworkDiscovery.TopologyProjectionWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners, as: Owners

  def prepare do
    device = insert_device()
    agent = "agent-example-#{Ecto.UUID.generate()}"

    Repo.query!(
      "INSERT INTO platform.ocsf_agents (uid, ip, device_uid) VALUES ($1, $2, $3)",
      [agent, "192.0.2.44", device]
    )

    %{device: device, agent: agent, time: System.system_time(:second) - 30}
  end

  def insert_device do
    uid = "sr:#{Ecto.UUID.generate()}"

    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices (uid, type, name, hostname, created_time, modified_time)
      VALUES ($1, 1, $1, 'host.example.com', now(), now())
      """,
      [uid]
    )

    uid
  end

  def observe(ctx, offset, extra \\ %{}) do
    attrs =
      %{
        "interface" => "eth0",
        "interface_kind" => "physical",
        "oper_state" => "up",
        "interface_mac" => "02:00:00:00:00:71",
        "agent_id" => ctx.agent
      }
      |> Map.merge(extra)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    Owners.interface_host_observation(%{
      device_uid: ctx.device,
      host_ip: "192.0.2.44",
      partition: "default",
      interface_uid: "ifindex:7",
      if_index: 7,
      observed_at_ns: (ctx.time + offset) * 1_000_000_000,
      attributes_json: Jason.encode!(attrs)
    })
  end

  def pending(device) do
    worker = Oban.Worker.to_string(TopologyProjectionWorker)

    Repo.all(
      from(j in Oban.Job,
        where:
          j.worker == ^worker and j.state in ["available", "scheduled", "retryable"] and
            j.args["device_id"] == ^device
      ),
      prefix: "platform"
    )
  end
end
