defmodule Palisade.SessionCookie do
  @moduledoc """
  Hardened cookie options builder and `__Host-` / `__Secure-` prefix validator
  compatible with `Plug.Conn.put_resp_cookie/4` and `Plug.Session`.

  Enforces `http_only: true`, `secure: true`, `path: "/"`, and `same_site: "Lax"`
  by default, and validates RFC 6265bis `__Host-` prefix invariants (`secure: true`,
  `path: "/"`, no `:domain`).
  """

  @cookie_name_regex ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
  @valid_same_site %{
    :lax => "Lax",
    "lax" => "Lax",
    :strict => "Strict",
    "strict" => "Strict",
    :none => "None",
    "none" => "None"
  }

  @doc """
  Builds Plug-compatible cookie options for `name`, forcing `http_only: true`,
  `secure: true`, and `path: "/"` and defaulting `same_site` to `"Lax"`.

  Raises `ArgumentError` if `name` is invalid, if `__Host-` prefix invariants
  are violated by `opts` (`:domain` set, `path != "/"`, or `secure: false`),
  or if `:same_site` / `:http_only` / `:max_age` are invalid.
  """
  @spec cookie_options(String.t(), keyword()) :: keyword()
  def cookie_options(name, opts \\ [])

  def cookie_options(name, opts) when is_binary(name) and is_list(opts) do
    validate_host_prefix!(name, opts)

    if Keyword.get(opts, :http_only, true) != true do
      raise ArgumentError, "session cookie #{inspect(name)} cannot disable http_only"
    end

    if Keyword.get(opts, :secure, true) != true do
      raise ArgumentError, "session cookie #{inspect(name)} cannot disable secure"
    end

    same_site = normalize_same_site!(Keyword.get(opts, :same_site, :lax))
    max_age = validate_max_age!(Keyword.get(opts, :max_age))

    base = [
      http_only: true,
      secure: true,
      same_site: same_site,
      path: "/"
    ]

    base =
      if is_integer(max_age) do
        Keyword.put(base, :max_age, max_age)
      else
        base
      end

    pass_through = Keyword.take(opts, [:extra, :sign, :encrypt])
    base ++ pass_through
  end

  def cookie_options(name, _opts) do
    raise ArgumentError, "invalid cookie name or options for #{inspect(name)}"
  end

  @doc """
  Validates RFC 6265bis `__Host-` and `__Secure-` cookie prefix requirements
  for `name` and `opts`.

  Raises `ArgumentError` when:
    * `name` is empty or contains whitespace, semicolons, or control characters
    * `name` starts with `"__Host-"` and `:domain` is set, `:path` is not `"/"`,
      or `:secure` is `false`
    * `name` starts with `"__Secure-"` and `:secure` is `false`
  """
  @spec validate_host_prefix!(String.t(), keyword()) :: :ok
  def validate_host_prefix!(name, opts \\ [])

  def validate_host_prefix!(name, opts) when is_binary(name) and is_list(opts) do
    if not String.valid?(name) or not Regex.match?(@cookie_name_regex, name) do
      raise ArgumentError, "invalid cookie name #{inspect(name)}"
    end

    cond do
      String.starts_with?(name, "__Host-") ->
        validate_host_invariants!(name, opts)

      String.starts_with?(name, "__Secure-") ->
        if Keyword.get(opts, :secure, true) != true do
          raise ArgumentError, "__Secure- cookie #{inspect(name)} requires secure: true"
        end

        :ok

      true ->
        :ok
    end
  end

  def validate_host_prefix!(name, _opts) do
    raise ArgumentError, "invalid cookie name or options for #{inspect(name)}"
  end

  defp validate_host_invariants!(name, opts) do
    if Keyword.get(opts, :secure, true) != true do
      raise ArgumentError, "__Host- cookie #{inspect(name)} requires secure: true"
    end

    if Keyword.get(opts, :domain) != nil do
      raise ArgumentError, "__Host- cookie #{inspect(name)} must not set :domain"
    end

    if Keyword.get(opts, :path, "/") != "/" do
      raise ArgumentError, "__Host- cookie #{inspect(name)} requires path: \"/\""
    end

    :ok
  end

  defp normalize_same_site!(value) when is_atom(value) do
    case Map.fetch(@valid_same_site, value) do
      {:ok, normalized} -> normalized
      :error -> raise ArgumentError, "invalid same_site #{inspect(value)}"
    end
  end

  defp normalize_same_site!(value) when is_binary(value) do
    case Map.fetch(@valid_same_site, String.downcase(value)) do
      {:ok, normalized} -> normalized
      :error -> raise ArgumentError, "invalid same_site #{inspect(value)}"
    end
  end

  defp normalize_same_site!(value) do
    raise ArgumentError, "invalid same_site #{inspect(value)}"
  end

  defp validate_max_age!(nil), do: nil

  defp validate_max_age!(value) when is_integer(value) and value >= 0, do: value

  defp validate_max_age!(value) do
    raise ArgumentError, "invalid max_age #{inspect(value)}; expected non-negative integer"
  end
end
