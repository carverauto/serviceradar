defmodule ServiceRadar.Edge.KubernetesTokenReviewerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.KubernetesTokenReviewer

  @audience "serviceradar-collector-enrollment"

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "sr-k8s-policy-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    yaml_path = Path.join(dir, "policy.yaml")

    File.write!(yaml_path, """
    audience: #{@audience}
    bindings:
      - namespace: monitoring
        service_account: serviceradar-flow-collector
        collector_type: flow_collector
      - namespace: monitoring
        service_account: serviceradar-gnmi-collector
        collector_type: gnmi
        audience: custom-gnmi-aud
    """)

    json_path = Path.join(dir, "policy.json")

    File.write!(
      json_path,
      Jason.encode!(%{
        "audience" => @audience,
        "bindings" => [
          %{
            "namespace" => "security",
            "service_account" => "serviceradar-trivy-sidecar",
            "collector_type" => "trivy_sidecar"
          }
        ]
      })
    )

    %{dir: dir, yaml_path: yaml_path, json_path: json_path}
  end

  defp review_ok(ns, sa, audiences \\ [@audience]) do
    fn _token, _aud, _opts ->
      {:ok,
       %{
         "status" => %{
           "authenticated" => true,
           "audiences" => audiences,
           "user" => %{"username" => "system:serviceaccount:#{ns}:#{sa}"}
         }
       }}
    end
  end

  test "authorizes matching ServiceAccount from YAML and JSON policies", ctx do
    assert {:ok, identity} =
             KubernetesTokenReviewer.verify("synthetic-jwt-1", "flow_collector",
               policy_file: ctx.yaml_path,
               token_review_client: review_ok("monitoring", "serviceradar-flow-collector")
             )

    assert identity == %{
             namespace: "monitoring",
             service_account: "serviceradar-flow-collector",
             collector_type: :flow_collector,
             workload_identity: "k8s:monitoring:serviceradar-flow-collector:flow_collector"
           }

    assert {:ok, trivy} =
             KubernetesTokenReviewer.verify("synthetic-jwt-2", :trivy_sidecar,
               policy_file: ctx.json_path,
               token_review_client: review_ok("security", "serviceradar-trivy-sidecar")
             )

    assert trivy.workload_identity == "k8s:security:serviceradar-trivy-sidecar:trivy_sidecar"
  end

  test "rejects unmapped ServiceAccount, wrong collector type, and mismatched binding audience",
       ctx do
    assert {:error, :unauthorized_service_account} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "bmp",
               policy_file: ctx.yaml_path,
               token_review_client: review_ok("monitoring", "serviceradar-flow-collector")
             )

    assert {:error, :unauthorized_service_account} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "flow_collector",
               policy_file: ctx.yaml_path,
               token_review_client: review_ok("other-ns", "serviceradar-flow-collector")
             )

    assert {:error, :unauthorized_service_account} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "gnmi",
               policy_file: ctx.yaml_path,
               token_review_client: review_ok("monitoring", "serviceradar-gnmi-collector")
             )
  end

  test "rejects unauthenticated review, wrong audience, and non-serviceaccount username", ctx do
    unauthenticated = fn _t, _a, _o -> {:ok, %{"status" => %{"authenticated" => false}}} end

    assert {:error, :unauthenticated} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "flow_collector",
               policy_file: ctx.yaml_path,
               token_review_client: unauthenticated
             )

    assert {:error, :unauthenticated} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "flow_collector",
               policy_file: ctx.yaml_path,
               token_review_client:
                 review_ok("monitoring", "serviceradar-flow-collector", ["wrong-audience"])
             )

    non_sa = fn _t, _a, _o ->
      {:ok,
       %{
         "status" => %{
           "authenticated" => true,
           "audiences" => [@audience],
           "user" => %{"username" => "system:node:worker-01"}
         }
       }}
    end

    assert {:error, :unauthenticated} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "flow_collector",
               policy_file: ctx.yaml_path,
               token_review_client: non_sa
             )
  end

  test "reports policy, token, collector type, and transport failures distinctly", ctx do
    assert {:error, :invalid_token} =
             KubernetesTokenReviewer.verify("  ", "flow_collector", policy_file: ctx.yaml_path)

    assert {:error, :unsupported_collector_type} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "nonexistent_collector_xyz",
               policy_file: ctx.yaml_path
             )

    assert {:error, :policy_unavailable} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "flow_collector",
               policy_file: Path.join(ctx.dir, "missing.yaml")
             )

    bad_policy = Path.join(ctx.dir, "bad.yaml")
    File.write!(bad_policy, "bindings: not-a-list\n")

    assert {:error, :policy_unavailable} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "flow_collector",
               policy_file: bad_policy
             )

    assert {:error, :token_review_unavailable} =
             KubernetesTokenReviewer.verify("synthetic-jwt", "flow_collector",
               policy_file: ctx.yaml_path,
               token_review_client: fn _t, _a, _o -> {:error, :timeout} end
             )
  end
end
