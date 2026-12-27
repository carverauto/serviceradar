defmodule ServiceRadarWebNGWeb.ListLimit do
  @moduledoc """
  The bounded `limit` query parameter shared by the CLI session and auth
  lockout list endpoints and their OpenAPI operations.
  """

  @default_limit 100
  @max_limit 500

  @doc "Parses `limit`: absent means #{@default_limit}, otherwise an integer string in 1..#{@max_limit}."
  @spec parse(term()) :: {:ok, pos_integer()} | {:error, :invalid_limit}
  def parse(nil), do: {:ok, @default_limit}

  def parse(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 1..@max_limit -> {:ok, n}
      _ -> {:error, :invalid_limit}
    end
  end

  def parse(_value), do: {:error, :invalid_limit}

  @doc "The error message for a `limit` that `parse/1` rejects."
  @spec invalid_message() :: String.t()
  def invalid_message, do: "limit must be an integer between 1 and #{@max_limit}"

  @doc "The OpenAPI schema of the `limit` that `parse/1` accepts."
  @spec schema() :: map()
  def schema, do: %{"type" => "integer", "minimum" => 1, "maximum" => @max_limit, "default" => @default_limit}
end
