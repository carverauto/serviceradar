defmodule ServiceRadar.Accounting.Validations.PortMemberIdentity do
  @moduledoc false
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(changeset, _opts, _context) do
    with :ok <- validate_non_empty_if_changed(changeset, :device_uid),
         :ok <- validate_non_empty_if_changed(changeset, :interface_uid) do
      validate_if_index(changeset)
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    case validate(changeset, opts, context) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_proposed(changeset, attr) do
    case Ash.Changeset.fetch_change(changeset, attr) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        case Map.fetch(changeset.atomics || %{}, attr) do
          {:ok, value} -> {:ok, value}
          :error -> :unchanged
        end
    end
  end

  defp validate_non_empty_if_changed(changeset, field) do
    case fetch_proposed(changeset, field) do
      :unchanged ->
        :ok

      {:ok, val} when is_binary(val) ->
        if String.trim(val) != "" do
          :ok
        else
          {:error, InvalidAttribute.exception(field: field, message: "must not be blank")}
        end

      {:ok, _} ->
        {:error, InvalidAttribute.exception(field: field, message: "must be a non-empty string")}
    end
  end

  defp validate_if_index(changeset) do
    case fetch_proposed(changeset, :if_index) do
      :unchanged ->
        :ok

      {:ok, nil} ->
        :ok

      {:ok, idx} when is_integer(idx) and idx >= 0 ->
        :ok

      {:ok, _} ->
        {:error,
         InvalidAttribute.exception(
           field: :if_index,
           message: "must be nil or a non-negative integer"
         )}
    end
  end
end
