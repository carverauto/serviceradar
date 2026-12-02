defmodule Palisade.MixProject do
  use Mix.Project

  @version "0.3.0"
  @source_url "https://github.com/carverauto/serviceradar/tree/staging/elixir/palisade"

  def project do
    [
      app: :palisade,
      version: @version,
      # ~> 1.15 keeps the door open for CRM (1.19) and ServiceRadar
      # (also recent) to both consume without version-pinning churn.
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      aliases: aliases()
    ]
  end

  def application do
    # No application callback. The processes palisade provides
    # (Palisade.RateLimit.ETS, Palisade.ConnectionLimiter) are started
    # by the consumer from its own supervision tree via child_spec/1.
    [extra_applications: [:logger]]
  end

  defp description do
    """
    Trust-boundary and OIDC/JWT auth primitives for Elixir web services:
    SSRF-safe outbound URL policy and fetch, PKCE, tokens, redirect and
    __Host- cookie validation, OIDC discovery/JWKS/client, JWT verifier,
    and plugs for security headers, client IP, rate limiting, connection
    caps and malformed-request rejection.
    """
  end

  defp package do
    [
      maintainers: ["CarverAutomation"],
      licenses: ["Apache-2.0"],
      links: %{"Source" => @source_url},
      # Hex publish uploads these files (relative to the project
      # root). Excluded by default: _build, deps, .git, etc.
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
    ]
  end

  defp deps do
    [
      # HTTP client for OutboundFetch and OIDC HTTP requests.
      {:req, "~> 0.6 or ~> 0.7"},
      # Plug behaviour and Plug.Conn for web-edge plugs and secure compare.
      {:plug, "~> 1.14"},
      # JWT / JWK verification.
      {:jose, "~> 1.11.13"},
      # JSON encoding/decoding for JWT headers and OIDC payloads.
      {:jason, "~> 1.2"},
      # Dev / test tooling.
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.1", only: :test}
    ]
  end

  defp aliases do
    [
      precommit: [
        "compile --warnings-as-errors",
        "format",
        "credo",
        "test"
      ]
    ]
  end
end
