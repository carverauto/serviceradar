defmodule ServiceRadar.TestSupport.SnmpCommunityScrubFixtures do
  @moduledoc """
  Rows as an earlier release stored them, with an SNMP community in the text and
  attributes of a trap. Every value is invented.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Observability.SnmpCommunityScrubWorker, as: Worker
  alias ServiceRadar.Repo

  # Without the word "community", so that no row is found only because of its value.
  @community "example-value"
  @head "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: "
  @time ~U[2026-01-05 10:20:30.123456Z]
  @now ~U[2026-01-10 00:00:00Z]

  @doc "The time of a first run. The job begins to read an hour later."
  def now, do: @now

  def community, do: @community
  def head, do: @head
  def text, do: @head <> @community
  def redacted_text, do: @head <> "[REDACTED]"

  @doc "The attributes that EventWriter stored for a trap, as text."
  def attributes,
    do: Jason.encode!(Map.merge(ingest_attributes(), trap(@community, "OCTET STRING: ")))

  def redacted_attributes, do: Map.merge(ingest_attributes(), trap("[REDACTED]", ""))

  @doc "What is left of the attributes when the trap rule set none."
  def ingest_attributes do
    %{
      "serviceradar.ingest" => %{"subject" => "logs.snmp", "source_kind" => "snmp"},
      "bgp" => %{"community" => "64500:100"}
    }
  end

  defp trap(community, type) do
    %{
      "snmp" => %{
        "version" => "V2C",
        "community" => community,
        "detail" => community,
        "varbinds" => [%{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => type <> community}]
      }
    }
  end

  def insert_job!, do: %{} |> Worker.new() |> Repo.insert!() |> reload()
  def reload(job), do: Repo.get!(Oban.Job, job.id)

  @doc """
  A job that waits only for its time and begins at the table `target`, so that a test does
  not read the tables in front of it.
  """
  def insert_job_at!(target) do
    job = insert_job!()
    {:snooze, 300} = run(job, @now)
    args = Map.put(reload(job).args, "target", target)
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [args: args])
    job
  end

  @doc "Runs the job on a deployment of one core node without a warehouse."
  def run(job, now, opts \\ []) do
    Worker.run(reload(job), Keyword.merge([now: now, core_nodes: [], warehouse?: false], opts))
  end

  @doc "Runs the job until it ends, with two hours between the runs."
  def run_to_end(job, now \\ @now, runs \\ 20)
  def run_to_end(_job, _now, 0), do: raise("the job does not end")

  def run_to_end(job, now, runs) do
    case run(job, now) do
      {:snooze, _seconds} -> run_to_end(job, DateTime.shift(now, hour: 2), runs - 1)
      result -> result
    end
  end

  def insert_log!(body, attributes, opts \\ []) do
    insert!(
      """
      INSERT INTO platform.logs
        ("timestamp", severity_text, body, source, attributes, resource_attributes)
      VALUES ($1, 'WARN', $2, $3, $4, '{ "site" : "SITE01" }') RETURNING id
      """,
      [Keyword.get(opts, :time, @time), body, Keyword.get(opts, :source, "snmp"), attributes]
    )
  end

  def insert_event!(message, unmapped) do
    insert!(
      """
      INSERT INTO platform.ocsf_events
        (id, "time", class_uid, category_uid, type_uid, activity_id, message, unmapped)
      VALUES (gen_random_uuid(), $1, 1008, 1, 100801, 1, $2, $3) RETURNING id
      """,
      [@time, message, unmapped]
    )
  end

  def insert_alert!(title, description, metadata) do
    insert!(
      """
      INSERT INTO platform.alerts (title, description, metadata, created_at)
      VALUES ($1, $2, $3, $4) RETURNING id
      """,
      [title, description, metadata, DateTime.to_naive(@time)]
    )
  end

  def insert!(sql, params) do
    [[id]] = query!(sql, params)
    id
  end

  def row(table, id) do
    [[row]] = query!("SELECT to_jsonb(t) FROM platform.#{table} t WHERE id = $1", [id])
    row
  end

  def query!(sql, params \\ []), do: Repo.query!(sql, params).rows
end
