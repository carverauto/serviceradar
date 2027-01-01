defmodule ServiceRadar.Accounting.Policies.ChangesAutoEmailConfig do
  @moduledoc """
  Matches when a create or update changeset configures statement email delivery
  settings (`recipient_emails` or `auto_email_on_close`).
  """

  use Ash.Policy.SimpleCheck

  alias Ash.Policy.Authorizer

  @impl true
  def describe(_opts), do: "changeset configures statement email delivery settings"

  @impl true
  def match?(_actor, %Authorizer{changeset: %Ash.Changeset{} = changeset}, _opts) do
    configures_delivery?(changeset)
  end

  def match?(_actor, _opts, %{changeset: %Ash.Changeset{} = changeset}) do
    configures_delivery?(changeset)
  end

  def match?(_actor, _context, _opts), do: false

  defp configures_delivery?(%Ash.Changeset{action_type: :create} = changeset) do
    recipients = Ash.Changeset.get_attribute(changeset, :recipient_emails)
    auto_email = Ash.Changeset.get_attribute(changeset, :auto_email_on_close)
    (is_list(recipients) and recipients != []) or auto_email == true
  end

  defp configures_delivery?(%Ash.Changeset{action_type: :update} = changeset) do
    changing?(changeset, :recipient_emails) or changing?(changeset, :auto_email_on_close)
  end

  defp configures_delivery?(_), do: false

  defp changing?(changeset, attr) do
    Ash.Changeset.changing_attribute?(changeset, attr) or atomic_key?(changeset.atomics, attr)
  end

  defp atomic_key?(atomics, attr) when is_map(atomics), do: Map.has_key?(atomics, attr)

  defp atomic_key?(atomics, attr) when is_list(atomics),
    do: Keyword.keyword?(atomics) and Keyword.has_key?(atomics, attr)

  defp atomic_key?(_, _), do: false
end
