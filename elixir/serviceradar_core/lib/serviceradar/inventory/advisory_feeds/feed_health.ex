defmodule ServiceRadar.Inventory.AdvisoryFeeds.FeedHealth do
  @moduledoc """
  Tells when an advisory feed stopped delivering.

  A feed that is turned on is overdue when it has not completed a run for three
  refresh intervals. The time counts from when it was turned on if it has not
  completed since. The last status does not show this: a run that is cut off
  leaves it at "running", and the next attempt clears the error of the one before.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.HealthTracker
  alias ServiceRadar.Inventory.AdvisoryFeeds.Config
  alias ServiceRadar.Inventory.AdvisoryFeeds.FeedRegistry
  alias ServiceRadar.Inventory.VulnerabilityFeedDefinition

  @intervals 3

  @doc "Whether the feed is turned on and has not completed for three refresh intervals."
  @spec overdue?(VulnerabilityFeedDefinition.t(), DateTime.t()) :: boolean()
  def overdue?(%{enabled: true} = feed, now) do
    since =
      [feed.last_success_at, feed.enabled_at || feed.inserted_at]
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime)

    DateTime.diff(now, since) > @intervals * feed.refresh_interval_seconds
  end

  def overdue?(_feed, _now), do: false

  @doc """
  Records an event for each feed that became overdue, or is no longer, since the
  last check. The events of core's health checks raise and clear the alert.
  """
  @spec check(DateTime.t()) :: :ok | {:error, term()}
  def check(now \\ DateTime.utc_now()) do
    actor = SystemActor.system(:advisory_feed_health)

    with {:ok, feeds} <- Ash.read(VulnerabilityFeedDefinition, actor: actor) do
      feeds
      # Add-ons can register feeds that core does not run.
      |> Enum.filter(&match?({:ok, _feed}, FeedRegistry.feed_for(&1.provider, &1.feed_key)))
      |> Enum.reduce(:ok, fn feed, result ->
        case record(feed, overdue?(feed, now) and allowed?(feed.feed_key)) do
          {:error, _reason} = error -> error
          _recorded -> result
        end
      end)
    end
  end

  # The deployment can turn feeds off, whatever their definition says.
  defp allowed?("nist-nvd2"), do: Config.enabled?() and Config.nist_nvd2_enabled?()
  defp allowed?(_feed_key), do: Config.enabled?()

  # A feed that was never overdue has no history, and none is started for it.
  defp record(feed, overdue?) do
    entity_id = "advisory_feed:#{feed.feed_key}"
    known = HealthTracker.current_status(:core, entity_id)

    if overdue? or match?({:ok, %{}}, known) do
      HealthTracker.record_health_check(:core, entity_id,
        healthy: not overdue?,
        metadata: %{
          display_name: feed.display_name,
          enabled: feed.enabled,
          last_success_at: feed.last_success_at
        }
      )
    end
  end
end
