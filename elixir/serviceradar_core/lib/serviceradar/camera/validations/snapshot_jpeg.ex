defmodule ServiceRadar.Camera.Validations.SnapshotJpeg do
  @moduledoc "Accepts only a bounded JPEG as a `ServiceRadar.Camera.Snapshot` image."

  use Ash.Resource.Validation

  alias ServiceRadar.Camera.Snapshot

  @impl true
  def validate(changeset, _opts, _context),
    do: check(Ash.Changeset.get_attribute(changeset, :image))

  @impl true
  def atomic(changeset, _opts, _context) do
    with :error <- Keyword.fetch(changeset.atomics, :image),
         :error <- Ash.Changeset.fetch_change(changeset, :image) do
      :ok
    else
      {:ok, image} when is_binary(image) or is_nil(image) -> check(image)
      {:ok, _expression} -> {:not_atomic, "image must be a concrete binary"}
    end
  end

  defp check(image) do
    if Snapshot.valid_jpeg?(image),
      do: :ok,
      else:
        {:error,
         field: :image, message: "must be a JPEG of at most #{Snapshot.max_bytes()} bytes"}
  end
end
