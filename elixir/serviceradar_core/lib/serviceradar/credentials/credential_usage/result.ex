defmodule ServiceRadar.Credentials.CredentialUsage.Result do
  @moduledoc "Redacted, complete usage result for one reusable credential."

  alias ServiceRadar.Credentials.CredentialUsage.Consumer
  alias ServiceRadar.Credentials.CredentialUsage.LiveGrant

  defstruct status: :available,
            managed_by: :operator,
            management_label: nil,
            consumers: [],
            live_grants: []

  @type t :: %__MODULE__{
          status: :available,
          managed_by: :operator | :control_plane,
          management_label: String.t() | nil,
          consumers: [Consumer.t()],
          live_grants: [LiveGrant.t()]
        }

  @doc """
  Whether the credential has no consumer and no live grant, so nothing would
  break if it were deleted or retired.
  """
  @spec unused?(t()) :: boolean()
  def unused?(%__MODULE__{consumers: [], live_grants: []}), do: true
  def unused?(%__MODULE__{}), do: false
end
