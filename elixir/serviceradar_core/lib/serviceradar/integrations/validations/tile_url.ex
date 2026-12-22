defmodule ServiceRadar.Integrations.Validations.TileUrl do
  @moduledoc """
  Validates the address of a raster tile source, such as
  `https://tiles.example.com/{z}/{x}/{y}.png`.

  The mobile apps fill in `{z}`, `{x}` and `{y}` and no other placeholder.
  Private addresses are allowed: phones load the tiles, not the server.

  Takes the attribute as `attribute: :name`.
  """

  use Ash.Resource.Validation

  @max_bytes 2048
  @placeholders ~w({z} {x} {y})

  @impl true
  def validate(changeset, opts, _context) do
    attribute = Keyword.fetch!(opts, :attribute)

    with {:error, message} <- changeset |> Ash.Changeset.get_attribute(attribute) |> check() do
      {:error, field: attribute, message: message}
    end
  end

  @doc "The rule itself. No address is valid."
  @spec check(String.t() | nil) :: :ok | {:error, String.t()}
  def check(nil), do: :ok

  def check(url) when byte_size(url) > @max_bytes,
    do: {:error, "must be at most #{@max_bytes} bytes"}

  def check(url) do
    if url =~ ~r/[\s\p{Cc}]/u do
      {:error, "must not contain spaces or control characters"}
    else
      with :ok <- check_placeholders(url), do: check_address(url)
    end
  end

  defp check_placeholders(url) do
    found = ~r/\{[^{}]*\}/ |> Regex.scan(url) |> List.flatten()
    unsupported = Enum.find(found, &(&1 not in @placeholders))
    not_once = Enum.find(@placeholders, fn name -> Enum.count(found, &(&1 == name)) != 1 end)

    cond do
      unsupported ->
        {:error, "the placeholder #{unsupported} is not supported, only {z}, {x} and {y} are"}

      url |> String.replace(@placeholders, "") |> String.contains?(["{", "}"]) ->
        {:error, "must not contain braces other than {z}, {x} and {y}"}

      not_once ->
        {:error, "must contain #{not_once} exactly once"}

      true ->
        :ok
    end
  end

  # Braces are not valid in an address. Encoded, they stay invalid in the host and port.
  defp check_address(url) do
    case url |> String.replace("{", "%7B") |> String.replace("}", "%7D") |> URI.new() do
      {:ok, %URI{scheme: scheme}} when scheme != "https" ->
        {:error, "must start with https://"}

      {:ok, %URI{userinfo: userinfo}} when is_binary(userinfo) ->
        {:error, "must not contain a user name or password"}

      # Never sent to the server, so placeholders in it would give one tile everywhere.
      {:ok, %URI{fragment: fragment}} when is_binary(fragment) ->
        {:error, "must not contain a # part"}

      {:ok, %URI{host: host, port: port}} when is_binary(host) and port in 1..65_535 ->
        if host =~ ~r/\A[A-Za-z0-9._:-]+\z/, do: :ok, else: invalid_host()

      {:ok, _uri} ->
        invalid_host()

      {:error, _part} ->
        {:error, "is not a valid address"}
    end
  end

  defp invalid_host, do: {:error, "must have a valid host name and port"}
end
