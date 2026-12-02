defmodule Palisade.PKCETest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Palisade.PKCE

  # RFC 7636 Appendix B
  @rfc_verifier "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
  @rfc_challenge "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

  test "S256 challenge matches RFC 7636 appendix B" do
    assert PKCE.challenge_s256(@rfc_verifier) == @rfc_challenge
    assert PKCE.valid_s256?(@rfc_verifier, @rfc_challenge)
  end

  test "generated verifier defaults to 43-char base64url without padding" do
    verifier = PKCE.generate_verifier()

    assert byte_size(verifier) == 43
    assert PKCE.valid_verifier_format?(verifier)
    refute String.contains?(verifier, "=")
    assert PKCE.generate_verifier() != PKCE.generate_verifier()
  end

  test "generate_verifier/1 validates byte_length bounds" do
    assert byte_size(PKCE.generate_verifier(96)) == 128

    assert_raise ArgumentError, fn -> PKCE.generate_verifier(31) end
    assert_raise ArgumentError, fn -> PKCE.generate_verifier(97) end
    assert_raise ArgumentError, fn -> PKCE.generate_verifier(:bad) end
  end

  test "valid_verifier_format?/1 rejects malformed verifiers" do
    assert PKCE.valid_verifier_format?(@rfc_verifier)
    refute PKCE.valid_verifier_format?("too-short")
    refute PKCE.valid_verifier_format?(String.duplicate("a", 129))
    refute PKCE.valid_verifier_format?(String.duplicate("a", 42) <> "=")
    refute PKCE.valid_verifier_format?(String.duplicate("a", 42) <> " ")
    refute PKCE.valid_verifier_format?(nil)
  end

  test "valid_s256?/2 rejects mismatches, plain, and malformed inputs" do
    challenge = PKCE.challenge_s256(@rfc_verifier)

    refute PKCE.valid_s256?(@rfc_verifier <> "x", challenge)
    refute PKCE.valid_s256?(@rfc_verifier, "plain")
    refute PKCE.valid_s256?("short", PKCE.challenge_s256("short"))
    refute PKCE.valid_s256?(nil, challenge)
    refute PKCE.valid_s256?(@rfc_verifier, nil)
  end

  property "generated verifiers across 32..96 bytes round-trip through S256 verification" do
    check all(byte_len <- StreamData.integer(32..96)) do
      verifier = PKCE.generate_verifier(byte_len)
      challenge = PKCE.challenge_s256(verifier)

      assert PKCE.valid_verifier_format?(verifier)
      assert byte_size(challenge) == 43
      assert PKCE.valid_s256?(verifier, challenge)

      tampered =
        if String.ends_with?(verifier, "a"),
          do: String.slice(verifier, 0..-2//1) <> "b",
          else: String.slice(verifier, 0..-2//1) <> "a"

      refute PKCE.valid_s256?(tampered, challenge)
    end
  end
end
