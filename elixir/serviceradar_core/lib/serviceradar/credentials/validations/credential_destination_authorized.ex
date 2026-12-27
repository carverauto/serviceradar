defmodule ServiceRadar.Credentials.Validations.CredentialDestinationAuthorized do
  @moduledoc """
  Requires `settings.credentials.manage` to change where a stored credential is
  used.

  Without that permission an action may not:

    * set or change a credential reference, or
    * change a destination attribute of a record that keeps using a stored
      credential.

  Clearing a reference is allowed unless the record then uses another stored
  credential in its place (see `:fallback`). Changing the destination of a record
  that stores its own secret is allowed when the same action supplies a new one. A
  new secret does not lift the rule while the record still references a stored
  credential, because the reference is used in its place.

  System actors are exempt. A changeset built without an actor is refused, so a
  caller must pass its actor or scope when it builds the changeset.

  ## Options

    * `:reference` - the attribute that references the stored credential, or a
      list of them when the record uses several. The destination stays fixed
      while any of them remains set.
    * `:fallback` - a keyword list of `reference: attribute` pairs. While the
      reference is nil the record uses the credential in that attribute instead,
      so clearing the reference is refused when the stored attribute holds a
      different credential.
    * `:destination` - attributes that decide where the credential is used. An
      `{attribute, {module, function}}` entry compares only the part of the value
      that the function returns for a map or record holding the attribute.
    * `:inline_secret` - the AshCloak attribute holding the record's own secret
  """

  use Ash.Resource.Validation

  alias Ash.Changeset.OriginalDataNotAvailable
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.Validations.CredentialReference
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @permission "settings.credentials.manage"
  @message "Changing where a stored credential is used needs permission to manage credentials. Ask an administrator."

  @impl true
  def atomic(%{data: %OriginalDataNotAvailable{}}, _opts, context) do
    if permitted?(context.actor),
      do: :ok,
      else: {:not_atomic, "checking the stored credential requires the loaded record"}
  end

  def atomic(changeset, opts, context), do: validate(changeset, opts, context)

  @impl true
  def validate(changeset, opts, context) do
    if permitted?(context.actor), do: :ok, else: check(changeset, opts)
  end

  @doc "Whether the actor may decide where stored credentials are used."
  @spec permitted?(term()) :: boolean()
  def permitted?(actor) do
    SystemActor.system_actor?(actor) or
      ActorHasPermission.match?(actor, [permission: @permission], %{})
  end

  @doc "The error for a change that needs the permission."
  @spec refusal(atom()) :: {:error, keyword()}
  def refusal(attribute), do: {:error, field: attribute, message: @message}

  @doc "The message of `refusal/1`, for callers that show it to a user."
  @spec refusal_message() :: String.t()
  def refusal_message, do: @message

  defp check(changeset, opts) do
    references = opts |> Keyword.fetch!(:reference) |> List.wrap()
    fallbacks = Keyword.get(opts, :fallback, [])

    case Enum.find(references, &sets?(changeset, &1, fallbacks[&1])) do
      nil -> check_destination(changeset, opts, Enum.any?(references, &keeps?(changeset, &1)))
      reference -> refusal(reference)
    end
  end

  defp sets?(changeset, reference, fallback) do
    case CredentialReference.changed(changeset, reference) do
      :unchanged -> false
      {:changed, nil} -> falls_back?(changeset.data, reference, fallback)
      _set -> true
    end
  end

  # Whether clearing the reference puts a different stored credential into use.
  defp falls_back?(_stored, _reference, nil), do: false

  defp falls_back?(stored, reference, fallback) do
    Map.get(stored, fallback) not in [nil, Map.get(stored, reference)]
  end

  defp keeps?(changeset, reference) do
    CredentialReference.changed(changeset, reference) == :unchanged and
      not is_nil(Map.get(changeset.data, reference))
  end

  defp check_destination(changeset, opts, keeps_reference?) do
    if keeps_reference? or keeps_inline_secret?(changeset, opts[:inline_secret]) do
      opts
      |> Keyword.get(:destination, [])
      |> Enum.find_value(:ok, &moved(changeset, &1))
    else
      :ok
    end
  end

  defp moved(changeset, {attribute, {module, function}}) do
    case CredentialReference.changed(changeset, attribute) do
      :unchanged ->
        nil

      {:changed, value} ->
        [new, stored] =
          for holder <- [%{attribute => value}, changeset.data],
              do: apply(module, function, [holder])

        if new != stored, do: refusal(attribute)

      {:not_atomic, _reason} ->
        refusal(attribute)
    end
  end

  defp moved(changeset, attribute) do
    if CredentialReference.changed(changeset, attribute) != :unchanged, do: refusal(attribute)
  end

  # AshCloak stores the attribute as `encrypted_<name>` and turns the plain name
  # into an action argument. A blank argument is cast to nil.
  defp keeps_inline_secret?(_changeset, nil), do: false

  defp keeps_inline_secret?(changeset, attribute) do
    stored = Map.get(changeset.data, String.to_existing_atom("encrypted_#{attribute}"))
    not is_nil(stored) and is_nil(Ash.Changeset.get_argument(changeset, attribute))
  end
end
