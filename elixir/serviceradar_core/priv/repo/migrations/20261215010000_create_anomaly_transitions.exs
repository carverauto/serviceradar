defmodule ServiceRadar.Repo.Migrations.CreateAnomalyTransitions do
  @moduledoc false
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE platform.anomaly_transitions (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      episode_uid text NOT NULL REFERENCES platform.anomaly_episodes(episode_uid) ON DELETE CASCADE,
      device_uid text NOT NULL,
      detector text NOT NULL,
      metric_name text,
      if_index bigint,
      observed_at timestamp(6) NOT NULL,
      transition text NOT NULL,
      reason text,
      evidence jsonb NOT NULL,
      producer_uid text NOT NULL,
      UNIQUE (episode_uid, observed_at, producer_uid, transition)
    )
    """)

    create index(:anomaly_transitions, [:device_uid, :observed_at], prefix: "platform")
    create index(:anomaly_transitions, [:observed_at], prefix: "platform")
  end

  def down do
    drop table(:anomaly_transitions, prefix: "platform")
  end
end
