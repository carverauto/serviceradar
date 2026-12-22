defmodule ServiceRadar.Identity.OAuthClient.Checks.RestrictedClientScope do
  @moduledoc """
  Forbids creating a personal OAuth client with a reserved single-route scope
  (`rum.session_summary` or `docs.search`).
  """

  use Ash.Policy.SimpleCheck

  alias ServiceRadar.Identity.OAuthClient

  @impl true
  def describe(_opts) do
    "changeset requests a reserved single-route scope"
  end

  @impl true
  def match?(_actor, %{changeset: %Ash.Changeset{} = changeset}, _opts) do
    scopes = Ash.Changeset.get_attribute(changeset, :scopes) || []

    OAuthClient.rum_session_summary_scope() in scopes or
      OAuthClient.docs_search_scope() in scopes
  end

  def match?(_, _, _), do: false
end
