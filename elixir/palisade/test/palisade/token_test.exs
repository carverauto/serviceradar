defmodule Palisade.TokenTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Palisade.Token

  test "generate/1 produces unique unpadded base64url strings" do
    t1 = Token.generate()
    t2 = Token.generate()

    assert byte_size(t1) == 43
    assert t1 =~ ~r/\A[A-Za-z0-9_-]+\z/
    assert t1 != t2
    assert byte_size(Token.generate(16)) == 22

    assert_raise ArgumentError, fn -> Token.generate(0) end
    assert_raise ArgumentError, fn -> Token.generate(-1) end
  end

  test "generate_hex/1 produces lowercase hex strings" do
    hex = Token.generate_hex(32)

    assert byte_size(hex) == 64
    assert hex =~ ~r/\A[0-9a-f]{64}\z/
    assert hex != Token.generate_hex(32)

    assert_raise ArgumentError, fn -> Token.generate_hex(0) end
  end

  test "digest/1, digest_hex/1, and verify_digest/2" do
    raw = Token.generate(32)
    raw_digest = Token.digest(raw)
    hex_digest = Token.digest_hex(raw)

    assert byte_size(raw_digest) == 32
    assert byte_size(hex_digest) == 64
    assert hex_digest == Base.encode16(raw_digest, case: :lower)

    assert Token.verify_digest(raw, raw_digest)
    assert Token.verify_digest(raw, hex_digest)
    assert Token.verify_digest(raw, String.upcase(hex_digest))

    refute Token.verify_digest(raw <> "x", raw_digest)
    refute Token.verify_digest(raw <> "x", hex_digest)
    refute Token.verify_digest("", raw_digest)
    refute Token.verify_digest(nil, raw_digest)
    refute Token.verify_digest(raw, "too-short")
    refute Token.verify_digest(raw, String.duplicate("z", 64))
  end

  property "non-empty tokens verify against their own raw and hex SHA-256 digests" do
    check all(
            a <- StreamData.binary(min_length: 1, max_length: 128),
            b <- StreamData.binary(min_length: 1, max_length: 128),
            a != b
          ) do
      assert Token.verify_digest(a, Token.digest(a))
      assert Token.verify_digest(a, Token.digest_hex(a))
      refute Token.verify_digest(b, Token.digest(a))
      refute Token.verify_digest(b, Token.digest_hex(a))
    end
  end
end
