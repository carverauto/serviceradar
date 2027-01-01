defmodule ServiceRadar.Accounting.Validations.AutoEmailRecipients do
  @moduledoc false

  use Ash.Resource.Validation

  import Ash.Expr

  alias Ash.Error.Changes.InvalidAttribute
  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Validations.ProposedValue

  @missing_message "must include at least one valid email when auto_email_on_close is enabled"
  @invalid_message "must contain valid email addresses"
  @too_many_message "must contain at most 25 distinct email addresses"

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def validate(changeset, _opts, _context) do
    auto_email = Ash.Changeset.get_attribute(changeset, :auto_email_on_close)
    recipients = Ash.Changeset.get_attribute(changeset, :recipient_emails)
    validate_pair(auto_email, recipients)
  end

  @impl true
  def atomic(changeset, _opts, _context) do
    atomic_pair(
      ProposedValue.fetch(changeset, :auto_email_on_close),
      ProposedValue.fetch(changeset, :recipient_emails)
    )
  end

  defp atomic_pair({:not_atomic, _} = not_atomic, _recipients), do: not_atomic
  defp atomic_pair(_auto, {:not_atomic, _} = not_atomic), do: not_atomic

  defp atomic_pair(:unchanged, :unchanged), do: :ok

  defp atomic_pair({:changed, auto_email}, {:changed, recipients}) do
    validate_pair(auto_email, recipients)
  end

  defp atomic_pair({:changed, false}, :unchanged), do: :ok

  defp atomic_pair({:changed, true}, :unchanged) do
    {:atomic, [:recipient_emails],
     expr(
       fragment("COALESCE(array_length(?::text[], 1), 0) = 0", ^atomic_ref(:recipient_emails))
     ),
     expr(
       error(^InvalidAttribute, %{
         field: :recipient_emails,
         message: ^@missing_message
       })
     )}
  end

  defp atomic_pair({:changed, _other}, :unchanged), do: :ok

  defp atomic_pair(:unchanged, {:changed, recipients}) when is_list(recipients) do
    if recipients == [] do
      {:atomic, [:auto_email_on_close], expr(^atomic_ref(:auto_email_on_close) == true),
       expr(
         error(^InvalidAttribute, %{
           field: :recipient_emails,
           message: ^@missing_message
         })
       )}
    else
      validate_non_empty_recipients(recipients)
    end
  end

  defp atomic_pair(:unchanged, {:changed, _other}) do
    {:error, invalid_attr(:invalid_recipient_email)}
  end

  defp validate_pair(true, recipients) do
    case StatementDispatch.validate_recipients(recipients) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, invalid_attr(reason)}
    end
  end

  defp validate_pair(_auto_email, recipients) when is_list(recipients) do
    if recipients == [] do
      :ok
    else
      validate_non_empty_recipients(recipients)
    end
  end

  defp validate_pair(_auto_email, nil), do: :ok

  defp validate_pair(_auto_email, _other), do: {:error, invalid_attr(:invalid_recipient_email)}

  defp validate_non_empty_recipients(recipients) do
    case StatementDispatch.validate_recipients(recipients) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, invalid_attr(reason)}
    end
  end

  defp invalid_attr(:missing_recipients),
    do: InvalidAttribute.exception(field: :recipient_emails, message: @missing_message)

  defp invalid_attr(:too_many_recipients),
    do: InvalidAttribute.exception(field: :recipient_emails, message: @too_many_message)

  defp invalid_attr(_),
    do: InvalidAttribute.exception(field: :recipient_emails, message: @invalid_message)
end
