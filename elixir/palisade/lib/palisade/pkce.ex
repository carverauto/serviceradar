defmodule Palisade.PKCE do
  @moduledoc """
  RFC 7636 Proof Key for Code Exchange (PKCE) helpers.

  Only the `S256` challenge method is implemented. `plain` is intentionally
  unsupported.
  """

  @default_verifier_bytes 32
  @min_verifier_bytes 32
  @max_verifier_bytes 96
  @verifier_regex ~r/\A[A-Za-z0-9~._-]{43,128}\z/
  @challenge_regex ~r/\A[A-Za-z0-9_-]{43}\z/

  @doc """
  Generates a cryptographically random PKCE `code_verifier` encoded as
  unpadded base64url.

  `byte_length` defaults to `32` (43 characters) and must be between `32` and
  `96` bytes so the encoded verifier stays within RFC 7636's 43–128 character
  bounds.
  """
  @spec generate_verifier(pos_integer()) :: String.t()
  def generate_verifier(byte_length \\ @default_verifier_bytes)

  def generate_verifier(byte_length)
      when is_integer(byte_length) and byte_length >= @min_verifier_bytes and
             byte_length <= @max_verifier_bytes do
    byte_length
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  def generate_verifier(byte_length) do
    raise ArgumentError,
          "invalid PKCE verifier byte_length #{inspect(byte_length)}; expected integer in 32..96"
  end

  @doc """
  Derives the `S256` code challenge (`BASE64URL(SHA256(verifier))` without
  padding) per RFC 7636 Section 4.2.
  """
  @spec challenge_s256(String.t()) :: String.t()
  def challenge_s256(verifier) when is_binary(verifier) do
    :sha256
    |> :crypto.hash(verifier)
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Returns `true` if `verifier` conforms to the RFC 7636 Section 4.1 unreserved
  character set and 43–128 character length bounds.
  """
  @spec valid_verifier_format?(term()) :: boolean()
  def valid_verifier_format?(verifier) when is_binary(verifier) do
    Regex.match?(@verifier_regex, verifier)
  end

  def valid_verifier_format?(_verifier), do: false

  @doc """
  Verifies `verifier` against `expected_challenge` using constant-time
  comparison (`Plug.Crypto.secure_compare/2`) and validates RFC 7636 format
  constraints on both inputs.
  """
  @spec valid_s256?(term(), term()) :: boolean()
  def valid_s256?(verifier, expected_challenge)
      when is_binary(verifier) and is_binary(expected_challenge) do
    valid_verifier_format?(verifier) and
      Regex.match?(@challenge_regex, expected_challenge) and
      Plug.Crypto.secure_compare(challenge_s256(verifier), expected_challenge)
  end

  def valid_s256?(_verifier, _expected_challenge), do: false
end
