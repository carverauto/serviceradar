defmodule ServiceRadar.SysmonProfiles.Validations.ValidateThresholds do
  @moduledoc """
  Validates that `thresholds` is a map of non-empty string keys to string values,
  matching `map<string, string>` in `Monitoring.SysmonConfig`.
  """

  use Ash.Resource.Validation

  alias Ash.Changeset

  @impl true
  def atomic(changeset, opts, context) do
    case validate(changeset, opts, context) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @impl true
  def validate(changeset, _opts, _context) do
    if changeset.action_type == :create or Changeset.changing_attribute?(changeset, :thresholds) do
      case Changeset.get_attribute(changeset, :thresholds) do
        nil ->
          :ok

        value ->
          if valid?(value) do
            :ok
          else
            {:error,
             field: :thresholds,
             message: "must be a map of non-empty string keys to string values"}
          end
      end
    else
      :ok
    end
  end

  @spec valid?(term()) :: boolean()
  def valid?(value) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, val} ->
      is_binary(key) and String.trim(key) != "" and is_binary(val)
    end)
  end

  def valid?(_), do: false
end
