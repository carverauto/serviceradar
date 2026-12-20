defmodule ServiceRadar.Identity.OAuthClient.Changes.RotateSecret do
  @moduledoc """
  Atomically replaces an OAuth client's bcrypt secret hash and display prefix
  from the sensitive `:client_secret` argument.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    raw_secret = Ash.Changeset.get_argument(changeset, :client_secret)

    if is_binary(raw_secret) and byte_size(raw_secret) >= 8 do
      changeset
      |> Ash.Changeset.force_change_attribute(:secret_hash, Bcrypt.hash_pwd_salt(raw_secret))
      |> Ash.Changeset.force_change_attribute(:secret_prefix, String.slice(raw_secret, 0, 8))
    else
      Ash.Changeset.add_error(changeset,
        field: :client_secret,
        message: "must be at least 8 characters"
      )
    end
  end

  @impl true
  def atomic(changeset, _opts, _context) do
    raw_secret = Ash.Changeset.get_argument(changeset, :client_secret)

    if is_binary(raw_secret) and byte_size(raw_secret) >= 8 do
      {:atomic,
       %{
         secret_hash: Bcrypt.hash_pwd_salt(raw_secret),
         secret_prefix: String.slice(raw_secret, 0, 8)
       }}
    else
      {:error,
       Ash.Error.Changes.InvalidArgument.exception(
         field: :client_secret,
         message: "must be at least 8 characters"
       )}
    end
  end
end
