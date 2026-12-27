defmodule ServiceRadarWebNGWeb.Settings.AuditHistoryLiveTest do
  @moduledoc """
  Coverage for a user-reported set of bugs in Settings -> Audit -> History:

    * AshPaperTrail-only rows (e.g. AuthLockout, Controller, Playbook) never
      showed an Actor, because `version_action_inputs` never captured one --
      see `ServiceRadar.Security.Changes.StampAuditActor`.
    * A resolved actor rendered as a raw id/email rather than calling out a
      system/background actor explicitly.
    * Clicking a row appeared to do nothing, because the diff opened in an
      inline panel below a potentially long table rather than a modal.
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Security.AuditHistory
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadarWebNG.AccountsFixtures

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  setup :register_and_log_in_admin_user

  @path "/settings/audit/history"

  defp register_and_log_in_admin_user(%{conn: conn}) do
    user = AccountsFixtures.user_fixture(%{role: :admin})

    %{conn: log_in_user(conn, user), user: user}
  end

  defp lock_actor(actor_id, actor) do
    AuthLockout
    |> Ash.Changeset.for_create(
      :lock,
      %{actor_id: actor_id, reason: "audit history test lockout"},
      actor: actor
    )
    |> Ash.create!()
  end

  defp version_id_for(%resource{id: source_id}) do
    [entry] =
      [resource_types: [resource], actor: system_actor()]
      |> AuditHistory.list_recent()
      |> Enum.filter(&(&1.version.version_source_id == source_id))

    entry.version.id
  end

  test "the timeline loads on the connected page, not in the static render", %{conn: conn} do
    lockout = lock_actor("locked-actor-#{System.unique_integer([:positive])}", admin_actor())

    static_html = conn |> get(@path) |> html_response(200)

    assert static_html =~ "Loading version history."
    refute static_html =~ "No version history for the current filters."
    refute static_html =~ lockout.id
    refute static_html =~ "Audit events (24h)"

    {:ok, _live, html} = live(conn, @path)

    assert html =~ lockout.id
    assert html =~ "Audit events (24h)"
    refute html =~ "Loading version history."
  end

  test "a plain-map actor (the real production shape) shows its email, not a raw id", %{
    conn: conn
  } do
    actor = admin_actor()
    lock_actor("locked-actor-#{System.unique_integer([:positive])}", actor)

    {:ok, _live, html} = live(conn, @path)

    assert html =~ actor.email
    refute html =~ actor.id
  end

  test "a system actor is called out explicitly instead of showing its raw id", %{conn: conn} do
    actor = SystemActor.system(:audit_history_test)
    lock_actor("locked-actor-#{System.unique_integer([:positive])}", actor)

    {:ok, _live, html} = live(conn, @path)

    assert html =~ "System · audit_history_test"
    refute html =~ actor.id
  end

  test "the actor filter accepts the label shown for a system actor", %{conn: conn} do
    account = "locked-actor-#{System.unique_integer([:positive])}"
    by_system = lock_actor(account, SystemActor.system(:audit_history_test))
    by_admin = lock_actor("#{account}-other", admin_actor())

    {:ok, live, _html} = live(conn, @path)

    live
    |> element("form[phx-change='filter']")
    |> render_change(%{"actor" => "System · audit_history_test"})

    assert has_element?(live, "tr[phx-value-id='#{version_id_for(by_system)}']")
    refute has_element?(live, "tr[phx-value-id='#{version_id_for(by_admin)}']")
  end

  test "the actor filter finds a row that records only the id by the email the page shows", %{
    conn: conn
  } do
    author = AccountsFixtures.user_fixture(%{role: :admin})
    author_email = to_string(author.email)
    account = "locked-actor-#{System.unique_integer([:positive])}"
    by_author = lock_actor(account, %{id: to_string(author.id), role: :admin})
    by_other = lock_actor("#{account}-other", admin_actor())

    {:ok, live, _html} = live(conn, @path)

    author_cell = "tr[phx-value-id='#{version_id_for(by_author)}'] td:nth-child(4)"
    assert has_element?(live, author_cell, author_email)

    live
    |> element("form[phx-change='filter']")
    |> render_change(%{"actor" => author_email})

    assert has_element?(live, author_cell, author_email)
    refute has_element?(live, "tr[phx-value-id='#{version_id_for(by_other)}']")
  end

  test "a row that records no actor shows a dash, not the account named in its inputs", %{
    conn: conn
  } do
    locked_account = Ecto.UUID.generate()

    lockout =
      AuthLockout
      |> Ash.Changeset.for_create(:lock, %{actor_id: locked_account})
      |> Ash.create!(authorize?: false)

    {:ok, live, _html} = live(conn, @path)

    actor_cell = "tr[phx-value-id='#{version_id_for(lockout)}'] td:nth-child(4)"
    assert has_element?(live, actor_cell, ~r/\A\s*—\s*\z/)
    refute has_element?(live, actor_cell, locked_account)
  end

  test "clicking a row opens a modal with the diff", %{conn: conn} do
    actor = admin_actor()
    lockout = lock_actor("locked-actor-#{System.unique_integer([:positive])}", actor)

    {:ok, live, _html} = live(conn, @path)

    refute has_element?(live, "#audit-history-version-modal")

    version_id = version_id_for(lockout)

    html =
      live
      |> element("tr[phx-value-id='#{version_id}']")
      |> render_click()

    assert html =~ ~s(id="audit-history-version-modal")
    assert html =~ "Changes"
    assert html =~ "Action inputs"
    assert html =~ lockout.reason
  end

  test "clicking a row whose resource stores no action inputs opens the modal", %{conn: conn} do
    secret =
      NetworkCredentialSecret.create_secret!(
        %{
          name: "audit-history-secret-#{System.unique_integer([:positive])}",
          provider: "example-network",
          credential_kind: :api_token,
          secret_payload: "invented-token"
        },
        actor: system_actor()
      )

    {:ok, live, _html} = live(conn, @path)

    live
    |> element("tr[phx-value-id='#{version_id_for(secret)}']")
    |> render_click()

    assert has_element?(live, "#audit-history-version-modal", secret.name)
  end
end
