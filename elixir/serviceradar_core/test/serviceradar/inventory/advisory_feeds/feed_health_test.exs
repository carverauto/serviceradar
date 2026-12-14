defmodule ServiceRadar.Inventory.AdvisoryFeeds.FeedHealthTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.HealthTracker
  alias ServiceRadar.Inventory.AdvisoryFeeds.FeedHealth
  alias ServiceRadar.Inventory.VulnerabilityFeedDefinition
  alias ServiceRadar.Repo

  @moduletag :integration

  @hour 3600
  @entity "advisory_feed:debian-security-tracker"

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    config = Application.get_env(:serviceradar_core, :advisory_feeds, [])
    on_exit(fn -> Application.put_env(:serviceradar_core, :advisory_feeds, config) end)
    allow_feeds(true)
    Repo.query!("DELETE FROM platform.vulnerability_feed_definitions")

    {:ok, actor: SystemActor.system(:feed_health_test), now: DateTime.utc_now()}
  end

  defp allow_feeds(allowed?) do
    config = Application.get_env(:serviceradar_core, :advisory_feeds, [])

    Application.put_env(
      :serviceradar_core,
      :advisory_feeds,
      Keyword.put(config, :advisory_feeds_core_enabled, allowed?)
    )
  end

  defp feed!(actor, attrs \\ %{}) do
    defaults = %{
      provider: "debian",
      feed_key: "debian-security-tracker",
      display_name: "Debian Security Tracker",
      feed_type: "addon_normalized_advisory_feed",
      enabled: true,
      refresh_interval_seconds: 6 * @hour
    }

    VulnerabilityFeedDefinition.upsert!(Map.merge(defaults, attrs), actor: actor)
  end

  defp update!(feed, action, attrs, actor),
    do: feed |> Ash.Changeset.for_update(action, attrs, actor: actor) |> Ash.update!()

  defp states do
    {:ok, events} = HealthTracker.timeline(:core, @entity)
    events |> Enum.sort_by(& &1.event_sequence) |> Enum.map(& &1.new_state)
  end

  defp check_after!(now, hours),
    do: assert(:ok = FeedHealth.check(DateTime.shift(now, hour: hours)))

  test "a feed that does not complete is reported once, and once more when it does", context do
    feed = feed!(context.actor)

    check_after!(context.now, 17)
    assert states() == []

    check_after!(context.now, 19)
    check_after!(context.now, 20)
    assert states() == [:unhealthy]

    # An attempt that fails or is cut off is not a completed run.
    feed =
      update!(
        feed,
        :update_status,
        %{last_status: "running", last_attempt_at: DateTime.shift(context.now, hour: 20)},
        context.actor
      )

    check_after!(context.now, 21)
    assert states() == [:unhealthy]

    update!(
      feed,
      :update_status,
      %{last_status: "success", last_success_at: DateTime.shift(context.now, hour: 21)},
      context.actor
    )

    check_after!(context.now, 22)
    check_after!(context.now, 23)
    assert states() == [:unhealthy, :healthy]

    check_after!(context.now, 40)
    assert states() == [:unhealthy, :healthy, :unhealthy]
  end

  test "turning a feed off ends the report, and turning it on starts the time again", context do
    # A feed that was created and last completed long ago, and is turned on now.
    long_ago = DateTime.shift(context.now, day: -90)
    feed = feed!(context.actor, %{enabled: false, last_success_at: long_ago})
    Repo.query!("UPDATE platform.vulnerability_feed_definitions SET inserted_at = $1", [long_ago])
    feed = update!(feed, :update, %{enabled: true}, context.actor)

    check_after!(context.now, 1)
    assert states() == []

    check_after!(context.now, 19)
    assert states() == [:unhealthy]

    feed = update!(feed, :update, %{enabled: false}, context.actor)
    check_after!(context.now, 20)
    assert states() == [:unhealthy, :healthy]

    refute FeedHealth.overdue?(feed, DateTime.shift(context.now, day: 90))
  end

  test "saving other settings of a feed does not start the time again", context do
    feed = feed!(context.actor)
    saved = update!(feed, :update, %{refresh_interval_seconds: @hour}, context.actor)

    assert saved.enabled_at == feed.enabled_at
    assert FeedHealth.overdue?(saved, DateTime.shift(context.now, hour: 4))
  end

  test "a deployment that runs no feeds has no overdue ones", context do
    feed!(context.actor)
    allow_feeds(false)

    check_after!(context.now, 100)
    assert states() == []
  end
end
