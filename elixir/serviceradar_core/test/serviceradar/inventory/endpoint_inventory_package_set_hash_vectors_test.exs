defmodule ServiceRadar.Inventory.EndpointInventoryPackageSetHashVectorsTest do
  @moduledoc """
  package_set_hash vectors shared with the Go producer.

  `go/pkg/endpointinventory/testdata/package_set_hash_v2.json` was generated
  from this module's implementation, and `go/pkg/endpointinventory` tests its
  ComputePackageSetHash and BuildCycloneDX against the same file. Ingest compares the reported hash
  with the one recomputed here and forces a full re-upload on any difference, so
  a change that fails this test breaks every agent's delta uploads. Regenerate
  the vectors and change the Go side in the same commit, or bump the hash
  algorithm version.

  `package_set_hash_v1.json` holds the sha256-v1 vectors from before origin
  evidence. Agents that upload sha256-v1, or no algorithm at all, still have to
  match them, so the file is never regenerated.
  """
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.EndpointInventoryPackageSet, as: PackageSet

  @vector_files %{
    "sha256-v1" => "package_set_hash_v1.json",
    "sha256-v2" => "package_set_hash_v2.json"
  }

  defp vectors!(hash_algorithm) do
    path =
      Path.expand(
        "../../../../../go/pkg/endpointinventory/testdata/#{Map.fetch!(@vector_files, hash_algorithm)}",
        __DIR__
      )

    case File.read(path) do
      {:ok, contents} -> Jason.decode!(contents)
      {:error, reason} -> flunk("could not read #{path}: #{inspect(reason)}")
    end
  end

  # An upload that names no algorithm hashed with sha256-v1.
  defp declared_algorithms("sha256-v1"), do: ["sha256-v1", nil]
  defp declared_algorithms(hash_algorithm), do: [hash_algorithm]

  for hash_algorithm <- ["sha256-v1", "sha256-v2"] do
    test "#{hash_algorithm} package payloads hash and canonicalize as the shared vectors record" do
      hash_algorithm = unquote(hash_algorithm)

      %{"hash_algorithm" => ^hash_algorithm, "cases" => [_ | _] = cases} =
        vectors!(hash_algorithm)

      for %{"name" => name, "packages" => packages} = vector <- cases,
          declared <- declared_algorithms(hash_algorithm) do
        normalized = PackageSet.normalize_packages(%{"packages" => packages})

        purls =
          Enum.map(packages, fn package ->
            case PackageSet.normalize_packages(%{"packages" => [package]}) do
              [normalized_package] -> normalized_package.purl_canonical
              [] -> nil
            end
          end)

        assert purls == vector["expected_purls"], name
        assert length(normalized) == vector["expected_package_count"], name

        assert PackageSet.server_package_set_hash(normalized, declared) ==
                 vector["expected_hash"],
               name
      end
    end

    # The producer hashes its packages but uploads them as CycloneDX components,
    # and ingest recomputes the hash from those components. Every case therefore
    # has to hash identically in both forms, or every upload is a mismatch.
    test "#{hash_algorithm} CycloneDX components hash like the packages they encode" do
      hash_algorithm = unquote(hash_algorithm)
      %{"cases" => [_ | _] = cases} = vectors!(hash_algorithm)

      for %{"name" => name, "components" => [_ | _] = components} = vector <- cases do
        normalized = PackageSet.normalize_packages(%{"sbom" => %{"components" => components}})

        assert length(normalized) == vector["expected_package_count"], name

        assert PackageSet.server_package_set_hash(normalized, hash_algorithm) ==
                 vector["expected_hash"],
               name
      end
    end
  end
end
