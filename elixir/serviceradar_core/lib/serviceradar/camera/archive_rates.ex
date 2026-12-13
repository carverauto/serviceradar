defmodule ServiceRadar.Camera.ArchiveRates do
  @moduledoc """
  How much each archiving camera adds to object storage per day, and for how long
  its recordings are kept. The space warnings and the storage report share it.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.RetentionCalculator

  require Ash.Query

  @system_actor SystemActor.system(:camera_archive_capacity)

  @type rate :: %{
          id: String.t(),
          rate_bytes_per_day: number(),
          basis: RetentionCalculator.rate_basis(),
          retention_days: pos_integer() | :unlimited,
          configured_days: pos_integer() | :unlimited
        }

  @doc """
  One entry per camera stream that archives. Empty while archiving is off.

  The rate comes from what was uploaded, or from the stream's nominal bitrate
  until there is enough history. With neither, it is 0 with the basis `:unknown`.
  """
  @spec load(map(), map() | nil, ArchiveCapacity.usage(), DateTime.t()) ::
          {:ok, [rate()]} | {:error, term()}
  def load(%{archive_enabled: true} = settings, entitlement, usage, %DateTime{} = now) do
    with {:ok, policies} <- archiving_policies() do
      by_stream = Map.new(usage.cameras, &{{&1.camera_source_id, &1.stream_profile_id}, &1})
      {:ok, Enum.map(policies, &rate(&1, by_stream, settings, entitlement, now))}
    end
  end

  def load(_settings, _entitlement, _usage, %DateTime{}), do: {:ok, []}

  defp archiving_policies do
    CameraRecordingPolicy
    |> Ash.Query.filter(mode == :continuous and storage == :local_and_archive)
    |> Ash.Query.load(:stream_profile)
    |> Ash.read(actor: @system_actor)
  end

  defp rate(policy, by_stream, settings, entitlement, now) do
    stored = Map.get(by_stream, {policy.camera_source_id, policy.stream_profile_id}, %{})

    rate =
      RetentionCalculator.rate_from_history_or_nominal(%{
        history_seconds: history_seconds(stored[:measured_since], now),
        trailing_24h_bytes: stored[:trailing_24h_bytes],
        trailing_7d_bytes: stored[:trailing_7d_bytes],
        nominal_bitrate_bps:
          CameraRecordingPolicies.profile_estimate(policy.stream_profile).bitrate_bps
      })

    retention =
      CameraRecordingPolicies.effective_policy_retention_details(policy, settings, entitlement)

    %{
      id: policy.id,
      rate_bytes_per_day: rate.bytes_per_day,
      basis: rate.basis,
      retention_days: retention.effective_days,
      configured_days: retention.configured_days
    }
  end

  defp history_seconds(%DateTime{} = since, now), do: max(0, DateTime.diff(now, since))
  defp history_seconds(nil, _now), do: 0
end
