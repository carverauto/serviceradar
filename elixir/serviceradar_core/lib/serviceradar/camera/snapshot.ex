defmodule ServiceRadar.Camera.Snapshot do
  @moduledoc """
  The cached still of one camera (`platform.camera_snapshots`), at most one row
  per camera, overwritten in place.

  The row is also the camera's request claim. `:claim` succeeds only once
  `next_request_at` has passed, in one conditional upsert, so any number of
  viewers on any number of web-ng replicas start one edge request. The image is
  written by `:store` only for the request that holds the claim.

  Nothing but the system actor reads or writes a row: the image is served only
  by `ServiceRadar.Camera.Poster`, to a caller that already authorized the
  viewer for the camera.
  """

  use Ash.Resource,
    domain: ServiceRadar.Camera,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Camera.Validations.SnapshotJpeg

  @max_bytes 262_144

  @doc "Largest still the cache accepts, in bytes (256 KiB)."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "Whether `bytes` starts and ends as a JPEG and is within `max_bytes/0`."
  @spec valid_jpeg?(term()) :: boolean()
  def valid_jpeg?(<<0xFF, 0xD8, 0xFF, _rest::binary>> = bytes)
      when byte_size(bytes) >= 5 and byte_size(bytes) <= @max_bytes,
      do: binary_part(bytes, byte_size(bytes), -2) == <<0xFF, 0xD9>>

  def valid_jpeg?(_bytes), do: false

  postgres do
    table "camera_snapshots"
    repo ServiceRadar.Repo
    schema "platform"

    references do
      reference :camera_source, on_delete: :delete, name: "camera_snapshots_camera_source_id_fkey"
    end

    check_constraints do
      check_constraint :image, "camera_snapshots_image_valid",
        check:
          "(image IS NULL) = (captured_at IS NULL) AND " <>
            "(image IS NULL OR octet_length(image) <= 262144)"
    end
  end

  actions do
    defaults [:read, :destroy]

    create :claim do
      description "Take the camera's next edge request, unless one is not due yet."
      accept [:camera_source_id, :request_id, :requested_at, :next_request_at]
      upsert? true
      upsert_fields [:request_id, :requested_at, :next_request_at, :failure_class]
      change set_attribute(:failure_class, nil)
      upsert_condition expr(next_request_at <= upsert_conflict(:requested_at))
      return_skipped_upsert? true
    end

    update :store do
      description "Store the still the claimed request returned."
      accept [:image, :captured_at, :next_request_at]
      require_attributes [:image, :captured_at]
      change set_attribute(:failure_class, nil)
      validate SnapshotJpeg
    end

    update :fail do
      description "Record why the claimed request returned no still. The cached image stays."
      accept [:failure_class, :next_request_at]
    end

    update :expire do
      description "Drop a still too old to show, keeping the claim and its cooldown."
      change set_attribute(:image, nil)
      change set_attribute(:captured_at, nil)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy always() do
      forbid_if always()
    end
  end

  attributes do
    attribute :camera_source_id, :uuid do
      primary_key? true
      allow_nil? false
      writable? true
    end

    attribute :image, :binary do
      sensitive? true
      select_by_default? false
    end

    attribute :captured_at, :utc_datetime_usec

    attribute :request_id, :uuid, allow_nil?: false
    attribute :requested_at, :utc_datetime_usec, allow_nil?: false
    attribute :next_request_at, :utc_datetime_usec, allow_nil?: false
    attribute :failure_class, :string
  end

  relationships do
    belongs_to :camera_source, ServiceRadar.Camera.Source do
      define_attribute? false
      source_attribute :camera_source_id
    end
  end
end
