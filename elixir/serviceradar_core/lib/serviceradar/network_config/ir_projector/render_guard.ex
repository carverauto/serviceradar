defmodule ServiceRadar.NetworkConfig.IrProjector.RenderGuard do
  @moduledoc """
  Validates egress render requests against first-party CUE pack render
  capabilities and structural invariants (`RenderInvariants`).
  """

  alias ServiceRadar.NetworkConfig.IrProjector.RenderInvariants

  @iface_base_fields MapSet.new(~w(description ipv4_addresses enabled))
  @iface_oc_fields MapSet.new(~w(description enabled))
  @acl_entry_fields MapSet.new(~w(seq action protocol src dst dst_port raw))
  @pl_entry_fields MapSet.new(~w(seq action prefix ge le))
  @fw_rule_fields MapSet.new(~w(action src_zones dst_zones src_addrs dst_addrs services disabled))
  @ipv4_only MapSet.new(["ipv4"])
  @enabled_only MapSet.new(["enabled"])
  @servers_only MapSet.new(["servers"])

  @render_capabilities %{
    {"cisco_ios", "indent"} => %{
      hostname: false,
      interfaces: @iface_base_fields,
      acls: %{families: @ipv4_only, entry_fields: @acl_entry_fields, numbered_no_seq: true},
      prefix_lists: %{families: @ipv4_only, entry_fields: @pl_entry_fields},
      services: %{
        "http_server" => @enabled_only,
        "https_server" => @enabled_only,
        "ssh" => MapSet.new(["version"]),
        "ntp" => @servers_only
      }
    },
    {"cisco_nxos", "indent"} => %{
      hostname: false,
      interfaces: @iface_base_fields,
      acls: %{families: @ipv4_only, entry_fields: @acl_entry_fields, numbered_no_seq: false},
      services: %{
        "telnet" => @enabled_only,
        "https_server" => @enabled_only,
        "ntp" => @servers_only
      }
    },
    {"arista_eos", "indent"} => %{
      hostname: false,
      interfaces: @iface_base_fields,
      acls: %{families: @ipv4_only, entry_fields: @acl_entry_fields, numbered_no_seq: false},
      services: %{
        "http_server" => @enabled_only,
        "ntp" => @servers_only
      }
    },
    {"aruba_aoscx", "indent"} => %{
      hostname: false,
      interfaces: @iface_base_fields,
      acls: %{families: @ipv4_only, entry_fields: @acl_entry_fields, numbered_no_seq: false},
      services: %{
        "ssh" => @enabled_only,
        "https_server" => @enabled_only,
        "ntp" => @servers_only
      }
    },
    {"fortinet_fortios", "brace"} => %{
      hostname: true,
      interfaces: @iface_base_fields,
      firewall_policies: %{rule_fields: @fw_rule_fields},
      services: %{"ntp" => @servers_only}
    },
    {"juniper_junos", "set"} => %{
      hostname: true,
      interfaces: @iface_base_fields,
      services: %{
        "telnet" => @enabled_only,
        "http_server" => @enabled_only,
        "https_server" => @enabled_only,
        "ssh" => @enabled_only,
        "ntp" => @servers_only
      }
    },
    {"juniper_junos", "xml"} => %{
      hostname: true,
      interfaces: @iface_base_fields,
      services: %{
        "telnet" => @enabled_only,
        "http_server" => @enabled_only,
        "https_server" => @enabled_only,
        "ssh" => @enabled_only,
        "ntp" => @servers_only
      }
    },
    {"paloalto_panos", "xml"} => %{
      hostname: true,
      firewall_policies: %{rule_fields: @fw_rule_fields},
      services: %{
        "http_server" => @enabled_only,
        "https_server" => @enabled_only,
        "ntp" => @servers_only
      }
    },
    {"openconfig_gnmi", "json_ietf"} => %{
      hostname: true,
      interfaces: @iface_oc_fields,
      services: %{"ssh" => @enabled_only, "ntp" => @servers_only}
    }
  }

  @ignored_top_keys MapSet.new(~w(schema_version metadata unmodeled_stanzas))

  @spec validate_render_request(String.t(), String.t(), map(), map()) :: :ok | {:error, term()}
  def validate_render_request(vendor, family, desired_ir, observed_ir)
      when is_binary(vendor) and is_binary(family) and is_map(desired_ir) and is_map(observed_ir) do
    with :ok <- validate_ir_metadata(desired_ir, vendor, family),
         :ok <- validate_observed_metadata(observed_ir, vendor, family),
         :ok <- RenderInvariants.validate_ir_shapes(desired_ir),
         :ok <- RenderInvariants.validate_ir_shapes(observed_ir) do
      case Map.get(@render_capabilities, {vendor, family}) do
        nil ->
          RenderInvariants.validate(vendor, desired_ir, observed_ir)

        caps ->
          with :ok <- check_supported_paths(caps, desired_ir, observed_ir) do
            RenderInvariants.validate(vendor, desired_ir, observed_ir)
          end
      end
    end
  end

  defp check_supported_paths(caps, desired_ir, observed_ir) do
    unsupported =
      caps
      |> unsupported_render_paths(desired_ir, observed_ir)
      |> Enum.uniq()
      |> Enum.sort()

    if unsupported == [], do: :ok, else: {:error, {:unsupported_render_paths, unsupported}}
  end

  defp validate_ir_metadata(ir, expected_vendor, expected_family) do
    meta = Map.get(ir, "metadata")

    cond do
      is_nil(meta) ->
        :ok

      not is_map(meta) ->
        {:error, :invalid_ir_metadata}

      is_binary(meta["vendor_syntax"]) and meta["vendor_syntax"] != "" and
          meta["vendor_syntax"] != expected_vendor ->
        {:error, {:vendor_syntax_mismatch, expected_vendor, meta["vendor_syntax"]}}

      is_binary(meta["syntax_family"]) and meta["syntax_family"] != "" and
          meta["syntax_family"] != expected_family ->
        {:error, {:syntax_family_mismatch, expected_family, meta["syntax_family"]}}

      true ->
        :ok
    end
  end

  defp validate_observed_metadata(observed_ir, _vendor, _family) when map_size(observed_ir) == 0,
    do: :ok

  defp validate_observed_metadata(observed_ir, vendor, family),
    do: validate_ir_metadata(observed_ir, vendor, family)

  defp unsupported_render_paths(caps, desired_ir, observed_ir) do
    has_observed? = map_size(observed_ir) > 0
    obs_meta = Map.get(observed_ir, "metadata") || %{}
    des_meta = Map.get(desired_ir, "metadata") || %{}

    host_unsupported =
      if not caps.hostname and Map.has_key?(des_meta, "hostname") and
           (not has_observed? or Map.get(des_meta, "hostname") != Map.get(obs_meta, "hostname")) do
        ["metadata.hostname"]
      else
        []
      end

    top_unsupported =
      Enum.flat_map(desired_ir, fn {key, des_val} ->
        k = to_string(key)
        obs_val = if has_observed?, do: Map.get(observed_ir, k)

        cond do
          MapSet.member?(@ignored_top_keys, k) ->
            []

          has_observed? and strip_line_spans(obs_val) == strip_line_spans(des_val) ->
            []

          k == "services" and is_map(des_val) ->
            unsupported_service_paths(caps.services, des_val, obs_val, has_observed?)

          k == "interfaces" and is_list(des_val) ->
            unsupported_interface_paths(
              Map.get(caps, :interfaces),
              des_val,
              obs_val,
              has_observed?
            )

          k == "acls" and is_list(des_val) ->
            unsupported_acl_paths(Map.get(caps, :acls), des_val, obs_val, has_observed?)

          k == "prefix_lists" and is_list(des_val) ->
            unsupported_prefix_list_paths(
              Map.get(caps, :prefix_lists),
              des_val,
              obs_val,
              has_observed?
            )

          k == "firewall_policies" and is_list(des_val) ->
            unsupported_firewall_policy_paths(
              Map.get(caps, :firewall_policies),
              des_val,
              obs_val,
              has_observed?
            )

          true ->
            [k]
        end
      end)

    host_unsupported ++ top_unsupported
  end

  defp unsupported_service_paths(supported_services, des_services, obs_services, has_observed?) do
    Enum.flat_map(des_services, fn {sk_raw, des_sv} ->
      sk = to_string(sk_raw)
      obs_sv = if has_observed? and is_map(obs_services), do: Map.get(obs_services, sk)

      cond do
        has_observed? and strip_line_spans(obs_sv) == strip_line_spans(des_sv) ->
          []

        not Map.has_key?(supported_services, sk) ->
          ["services.#{sk}"]

        is_map(des_sv) ->
          allowed = Map.fetch!(supported_services, sk)

          Enum.flat_map(des_sv, fn {fk_raw, fv} ->
            fk = to_string(fk_raw)

            unchanged? =
              has_observed? and is_map(obs_sv) and
                strip_line_spans(Map.get(obs_sv, fk)) == strip_line_spans(fv)

            if unchanged? or MapSet.member?(allowed, fk), do: [], else: ["services.#{sk}.#{fk}"]
          end)

        true ->
          []
      end
    end)
  end

  defp unsupported_interface_paths(nil, _, _, _), do: ["interfaces"]

  defp unsupported_interface_paths(allowed_fields, des_ifaces, obs_ifaces, has_observed?) do
    obs_by_name = if has_observed?, do: index_by_name(obs_ifaces), else: %{}

    Enum.flat_map(des_ifaces, fn
      des_iface when is_map(des_iface) ->
        obs_iface = Map.get(obs_by_name, Map.get(des_iface, "name"))

        Enum.flat_map(des_iface, fn {fk_raw, fv} ->
          fk = to_string(fk_raw)

          cond do
            fk in ["name", "line_span"] -> []
            is_map(obs_iface) and Map.get(obs_iface, fk) == fv -> []
            MapSet.member?(allowed_fields, fk) -> []
            true -> ["interfaces.#{fk}"]
          end
        end)

      _ ->
        []
    end)
  end

  defp unsupported_acl_paths(nil, _, _, _), do: ["acls"]

  defp unsupported_acl_paths(acl_caps, des_acls, obs_acls, has_observed?) do
    obs_by_name = if has_observed?, do: index_by_name(obs_acls), else: %{}

    Enum.flat_map(des_acls, fn
      des_acl when is_map(des_acl) ->
        obs_acl = Map.get(obs_by_name, Map.get(des_acl, "name"))

        if is_map(obs_acl) and strip_line_spans(obs_acl) == strip_line_spans(des_acl) do
          []
        else
          numbered? = acl_caps.numbered_no_seq and numbered_acl_name?(Map.get(des_acl, "name"))
          family_err = check_family_field(des_acl, obs_acl, acl_caps.families, "acls.family")
          extra_keys = extra_object_keys(des_acl, ~w(name family entries), "acls")
          entry_errs = check_acl_entry_fields(des_acl, acl_caps.entry_fields, numbered?)
          family_err ++ extra_keys ++ entry_errs
        end

      _ ->
        []
    end)
  end

  defp check_acl_entry_fields(des_acl, allowed_fields, numbered?) do
    des_acl
    |> Map.get("entries", [])
    |> List.wrap()
    |> Enum.flat_map(fn
      entry when is_map(entry) ->
        Enum.flat_map(entry, fn {ek_raw, _} ->
          ek = to_string(ek_raw)

          cond do
            ek == "line_span" -> []
            numbered? and ek == "seq" -> ["acls.entries.seq"]
            MapSet.member?(allowed_fields, ek) -> []
            true -> ["acls.entries.#{ek}"]
          end
        end)

      _ ->
        []
    end)
  end

  defp unsupported_prefix_list_paths(nil, _, _, _), do: ["prefix_lists"]

  defp unsupported_prefix_list_paths(pl_caps, des_pls, obs_pls, has_observed?) do
    obs_by_name = if has_observed?, do: index_by_name(obs_pls), else: %{}

    Enum.flat_map(des_pls, fn
      des_pl when is_map(des_pl) ->
        obs_pl = Map.get(obs_by_name, Map.get(des_pl, "name"))

        if is_map(obs_pl) and strip_line_spans(obs_pl) == strip_line_spans(des_pl) do
          []
        else
          family_err = check_family_field(des_pl, obs_pl, pl_caps.families, "prefix_lists.family")
          extra_keys = extra_object_keys(des_pl, ~w(name family entries), "prefix_lists")

          entry_errs =
            des_pl
            |> Map.get("entries", [])
            |> List.wrap()
            |> Enum.flat_map(fn
              entry when is_map(entry) ->
                Enum.flat_map(entry, fn {ek_raw, _} ->
                  ek = to_string(ek_raw)

                  if ek == "line_span" or MapSet.member?(pl_caps.entry_fields, ek),
                    do: [],
                    else: ["prefix_lists.entries.#{ek}"]
                end)

              _ ->
                []
            end)

          family_err ++ extra_keys ++ entry_errs
        end

      _ ->
        []
    end)
  end

  defp unsupported_firewall_policy_paths(nil, _, _, _), do: ["firewall_policies"]

  defp unsupported_firewall_policy_paths(fp_caps, des_fps, obs_fps, has_observed?) do
    obs_by_name = if has_observed?, do: index_by_name(obs_fps), else: %{}

    Enum.flat_map(des_fps, fn
      des_fp when is_map(des_fp) ->
        obs_fp = Map.get(obs_by_name, Map.get(des_fp, "name"))

        if is_map(obs_fp) and strip_line_spans(obs_fp) == strip_line_spans(des_fp) do
          []
        else
          extra_keys = extra_object_keys(des_fp, ~w(name rules), "firewall_policies")
          obs_rules = if is_map(obs_fp), do: index_by_name(Map.get(obs_fp, "rules")), else: %{}

          rule_errs =
            des_fp
            |> Map.get("rules", [])
            |> List.wrap()
            |> Enum.flat_map(fn
              rule when is_map(rule) ->
                obs_rule = Map.get(obs_rules, Map.get(rule, "name"))

                Enum.flat_map(rule, fn {rk_raw, rv} ->
                  rk = to_string(rk_raw)

                  cond do
                    rk in ["name", "line_span"] -> []
                    is_map(obs_rule) and Map.get(obs_rule, rk) == rv -> []
                    MapSet.member?(fp_caps.rule_fields, rk) -> []
                    true -> ["firewall_policies.rules.#{rk}"]
                  end
                end)

              _ ->
                []
            end)

          extra_keys ++ rule_errs
        end

      _ ->
        []
    end)
  end

  defp check_family_field(des_obj, obs_obj, allowed_families, err_path) do
    case Map.fetch(des_obj, "family") do
      {:ok, fam} ->
        changed? = is_map(obs_obj) and Map.get(obs_obj, "family") != fam
        if changed? or not MapSet.member?(allowed_families, fam), do: [err_path], else: []

      :error ->
        []
    end
  end

  defp extra_object_keys(obj, allowed, prefix) do
    obj
    |> Map.keys()
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 in allowed))
    |> Enum.map(&"#{prefix}.#{&1}")
  end

  defp index_by_name(items) when is_list(items) do
    Enum.reduce(items, %{}, fn
      %{"name" => name} = item, acc when is_binary(name) -> Map.put_new(acc, name, item)
      _other, acc -> acc
    end)
  end

  defp index_by_name(_), do: %{}

  defp numbered_acl_name?(name) when is_binary(name) do
    case Integer.parse(name) do
      {_, ""} -> true
      _ -> false
    end
  end

  defp numbered_acl_name?(_), do: false

  defp strip_line_spans(map) when is_map(map),
    do: map |> Map.delete("line_span") |> Map.new(fn {k, v} -> {k, strip_line_spans(v)} end)

  defp strip_line_spans(list) when is_list(list), do: Enum.map(list, &strip_line_spans/1)
  defp strip_line_spans(other), do: other
end
