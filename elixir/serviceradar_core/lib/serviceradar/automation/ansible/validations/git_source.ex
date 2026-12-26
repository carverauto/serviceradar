defmodule ServiceRadar.Automation.Ansible.Validations.GitSource do
  @moduledoc """
  The rules for a playbook repository's Git address and ref.

  Attached to the `PlaybookRepository` create and update actions, once for each
  attribute (`attribute: :git_url` and `attribute: :git_ref`). The REST controller
  and `GitCatalogSyncWorker` call `check/2`, so each value has one definition.

  An address is HTTPS with no credentials, query parameters or fragment. A ref is
  a branch or tag name.
  """

  use Ash.Resource.Validation

  @max_bytes %{git_url: 4096, git_ref: 255}
  @attributes Map.keys(@max_bytes)

  @impl true
  def init(opts) do
    if opts[:attribute] in @attributes,
      do: {:ok, opts},
      else: {:error, "#{inspect(__MODULE__)} requires `attribute: :git_url` or `:git_ref`"}
  end

  @impl true
  def validate(changeset, opts, _context) do
    attribute = Keyword.fetch!(opts, :attribute)

    case fetch_incoming(changeset, attribute) do
      # A missing value is reported by the attribute's own `allow_nil?`.
      {:ok, value} when not is_nil(value) -> check_attribute(attribute, value)
      _none -> :ok
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    attribute = Keyword.fetch!(opts, :attribute)

    case fetch_incoming(changeset, attribute) do
      {:ok, value} when not is_binary(value) and not is_nil(value) ->
        {:not_atomic, "#{attribute} must be set to a literal value to be checked"}

      _literal_or_none ->
        validate(changeset, opts, context)
    end
  end

  @doc """
  Checks one value. The message completes a sentence that starts with the
  attribute name and never contains the value.
  """
  @spec check(:git_url | :git_ref, term()) :: :ok | {:error, String.t()}
  def check(attribute, value) when attribute in @attributes do
    with :ok <- check_text(value, Map.fetch!(@max_bytes, attribute)),
         do: check_format(attribute, value)
  end

  defp check_attribute(attribute, value) do
    with {:error, message} <- check(attribute, value),
         do: {:error, field: attribute, message: message}
  end

  # A fully atomic update keeps accepted values in `atomics`, not `attributes`.
  # Ash drops a supplied value equal to the stored one from the changes, so the
  # casted attributes are read too.
  defp fetch_incoming(changeset, attribute) do
    with :error <- Ash.Changeset.fetch_change(changeset, attribute),
         :error <- Map.fetch(changeset.casted_attributes, attribute),
         do: Keyword.fetch(changeset.atomics, attribute)
  end

  defp check_text(value, max)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max do
    if String.valid?(value) and String.trim(value) == value and
         not String.contains?(value, <<0>>),
       do: :ok,
       else: {:error, "must be a non-empty string without surrounding whitespace"}
  end

  defp check_text(_value, max), do: {:error, "must be a non-empty string of at most #{max} bytes"}

  defp check_format(:git_url, value) do
    case URI.new(value) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil}}
      when is_binary(host) and host != "" ->
        :ok

      _other ->
        {:error, "must be HTTPS without credentials, query parameters, or a fragment"}
    end
  end

  defp check_format(:git_ref, value) do
    # Stricter than Git, which allows bytes above 0x7f: refuses Unicode spaces and controls.
    if value == "@" or Regex.match?(~r/[\p{Z}\p{Cc}~^:?*\[\\]/u, value) or
         String.contains?(value, ["..", "@{"]) or String.starts_with?(value, "-") or
         String.ends_with?(value, ".") or
         Enum.any?(String.split(value, "/"), &invalid_ref_component?/1) do
      {:error, "must be a Git branch or tag name"}
    else
      :ok
    end
  end

  defp invalid_ref_component?(component) do
    component == "" or String.starts_with?(component, ".") or
      String.ends_with?(component, ".lock")
  end
end
