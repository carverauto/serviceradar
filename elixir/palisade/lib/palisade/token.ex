defmodule Palisade.Token do
  @moduledoc """
  CSPRNG opaque token generation, SHA-256 digesting, and constant-time
  verification.
  """

  @default_bytes 32
  @sha256_bytes 32
  @sha256_hex_regex ~r/\A[0-9a-fA-F]{64}\z/

  @doc """
  Generates `byte_length` random bytes encoded as unpadded base64url.
  """
  @spec generate(pos_integer()) :: String.t()
  def generate(byte_length \\ @default_bytes)

  def generate(byte_length) when is_integer(byte_length) and byte_length > 0 do
    byte_length
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  def generate(byte_length) do
    raise ArgumentError, "invalid byte_length #{inspect(byte_length)}; expected positive integer"
  end

  @doc """
  Generates `byte_length` random bytes encoded as lowercase hexadecimal.
  """
  @spec generate_hex(pos_integer()) :: String.t()
  def generate_hex(byte_length \\ @default_bytes)

  def generate_hex(byte_length) when is_integer(byte_length) and byte_length > 0 do
    byte_length
    |> :crypto.strong_rand_bytes()
    |> Base.encode16(case: :lower)
  end

  def generate_hex(byte_length) do
    raise ArgumentError, "invalid byte_length #{inspect(byte_length)}; expected positive integer"
  end

  @doc """
  Computes the raw 32-byte SHA-256 digest of `raw_token`.
  """
  @spec digest(binary()) :: binary()
  def digest(raw_token) when is_binary(raw_token) do
    :crypto.hash(:sha256, raw_token)
  end

  @doc """
  Computes the lowercase 64-character hexadecimal SHA-256 digest of `raw_token`.
  """
  @spec digest_hex(binary()) :: String.t()
  def digest_hex(raw_token) when is_binary(raw_token) do
    raw_token
    |> digest()
    |> Base.encode16(case: :lower)
  end

  @doc """
  Verifies `raw_token` against `expected_digest` (either a 32-byte raw SHA-256
  binary or a 64-character hex SHA-256 string) using constant-time comparison.
  """
  @spec verify_digest(term(), term()) :: boolean()
  def verify_digest(raw_token, expected_digest)
      when is_binary(raw_token) and raw_token != "" and is_binary(expected_digest) do
    cond do
      byte_size(expected_digest) == @sha256_bytes ->
        actual = digest(raw_token)

        byte_size(actual) == byte_size(expected_digest) and
          Plug.Crypto.secure_compare(actual, expected_digest)

      byte_size(expected_digest) == 64 and Regex.match?(@sha256_hex_regex, expected_digest) ->
        actual = digest_hex(raw_token)
        normalized_expected = String.downcase(expected_digest)

        byte_size(actual) == byte_size(normalized_expected) and
          Plug.Crypto.secure_compare(actual, normalized_expected)

      true ->
        false
    end
  end

  def verify_digest(_raw_token, _expected_digest), do: false
end
