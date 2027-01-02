package schema

#SecretMeta: {
	present:       true
	format:        *"unknown" | "plaintext" | "type7" | "md5" | "sha256" | "scrypt" | "bcrypt" | "aes" | "pbkdf2" | "ssh_key"
	sha256_prefix: =~"^[0-9a-f]{8,16}$"
}

#LineSpan: {
	start_line: int & >=1
	end_line:   int & >=1
}

#UnmodeledStanza: {
	path: [...string]
	tag:       string
	line_span: #LineSpan
	raw:       string
}

#ACLEntry: {
	seq?:       int
	action:     "permit" | "deny" | "remark"
	protocol?:  string
	src?:       string
	dst?:       string
	dst_port?:  string
	raw?:       string
	line_span?: #LineSpan
}

#ACLConfig: {
	name:   string
	family: "ipv4" | "ipv6" | "l2"
	entries: [...#ACLEntry]
}

#PrefixListEntry: {
	seq?:       int
	action:     "permit" | "deny"
	prefix:     string
	ge?:        int
	le?:        int
	line_span?: #LineSpan
}

#PrefixListConfig: {
	name:   string
	family: "ipv4" | "ipv6"
	entries: [...#PrefixListEntry]
}

#InterfaceConfig: {
	name:         string
	description?: string
	enabled?:     bool
	vrf?:         string
	ipv4_addresses?: [...string]
	ipv6_addresses?: [...string]
	vlan?:      int
	mtu?:       int
	line_span?: #LineSpan
}

#VrfConfig: {
	name: string
	rd?:  string
	route_targets?: [...string]
}

#StaticRoute: {
	prefix:   string
	next_hop: string
	vrf?:     string
	distance?: int
}

#BgpNeighbor: {
	address:      string
	remote_as:    int
	description?: string
	vrf?:         string
	auth_meta?:   #SecretMeta
}

#BgpConfig: {
	asn:        int
	router_id?: string
	neighbors?: [...#BgpNeighbor]
}

#OspfConfig: {
	process_id: string | int
	router_id?: string
	areas?: [...string]
}

#IsisConfig: {
	tag: string
	net?: string
}

#RouteMapEntry: {
	seq?:    int
	action:  "permit" | "deny"
	match?:  [...string]
	set?:    [...string]
}

#RouteMapConfig: {
	name: string
	entries: [...#RouteMapEntry]
}

#FirewallRule: {
	name:   string
	seq?:   int
	action: "allow" | "deny" | "drop" | "permit"
	src_zones?: [...string]
	dst_zones?: [...string]
	src_addrs?: [...string]
	dst_addrs?: [...string]
	services?: [...string]
	disabled?: bool
	line_span?: #LineSpan
}

#FirewallPolicy: {
	name: string
	rules: [...#FirewallRule]
}

#AuthServer: {
	name?:       string
	host:        string
	port?:       int
	vrf?:        string
	secret_meta?: #SecretMeta
}

#OidcProvider: {
	name:               string
	issuer_url:         string
	client_id?:         string
	client_secret_meta?: #SecretMeta
}

#LocalUser: {
	username:      string
	role?:         string
	privilege?:    int
	password_meta?: #SecretMeta
}

#SnmpCommunity: {
	access:         "ro" | "rw"
	acl?:           string
	community_meta: #SecretMeta
}

#SnmpV3User: {
	username:   string
	group?:     string
	auth_proto?: string
	priv_proto?: string
	auth_meta?: #SecretMeta
	priv_meta?: #SecretMeta
}

#SnmpConfig: {
	enabled?: bool
	communities?: [...#SnmpCommunity]
	v3_users?: [...#SnmpV3User]
}

#NtpAuthKey: {
	key_id:   int
	algo?:    string
	key_meta: #SecretMeta
}

#NtpConfig: {
	servers?: [...string]
	auth_enabled?: bool
	auth_keys?: [...#NtpAuthKey]
}

#DnsConfig: {
	domain?: string
	servers?: [...string]
}

#SyslogConfig: {
	servers?: [...string]
	vrf?: string
}

#Trustpoint: {
	name:     string
	subject?: string
}

#TlsProfile: {
	name:       string
	min_version?: string
}

#DeviceConfig: {
	schema_version: "1"
	metadata: {
		hostname?:                  string
		device_context?:            string
		vendor_syntax:              string
		syntax_family:              "indent" | "brace" | "set" | "xml" | "json_ietf"
		includes_implicit_defaults: bool | *false
	}
	interfaces?: [...#InterfaceConfig]
	vrfs?: [...#VrfConfig]
	routing?: {
		bgp?:  #BgpConfig
		ospf?: #OspfConfig
		isis?: #IsisConfig
		static_routes?: [...#StaticRoute]
	}
	acls?: [...#ACLConfig]
	prefix_lists?: [...#PrefixListConfig]
	route_maps?: [...#RouteMapConfig]
	firewall_policies?: [...#FirewallPolicy]
	aaa?: {
		new_model?: bool
		radius_servers?: [...#AuthServer]
		tacacs_servers?: [...#AuthServer]
		oidc_providers?: [...#OidcProvider]
		local_users?: [...#LocalUser]
	}
	services?: {
		ssh?: {
			enabled:  bool
			version?: int
		}
		telnet?: {
			enabled: bool
		}
		http_server?: {
			enabled: bool
		}
		https_server?: {
			enabled: bool
		}
		snmp?:   #SnmpConfig
		ntp?:    #NtpConfig
		dns?:    #DnsConfig
		syslog?: #SyslogConfig
	}
	pki?: {
		trustpoints?: [...#Trustpoint]
		tls_profiles?: [...#TlsProfile]
	}
	unmodeled_stanzas?: [...#UnmodeledStanza]
}

#ExternalDependency: {
	id:            string
	kind:          "idp_credential" | "gateway_tls" | "radius_auth" | "tacacs_auth" | "vault_secret" | "bgp_peer" | "dns_ntp" | "http_api"
	target:        string
	port?:         int & >=1 & <=65535
	vrf?:          string
	severity:      *"critical" | "warning" | "info"
	probe_plugin?: string
	ir_paths: [...string]
}

#CveRule: {
	cve_id:                     string
	title:                      string
	severity:                   "critical" | "high" | "medium" | "low"
	requires_implicit_defaults: bool | *false
	vulnerable_when_path:       string
	mitigated_description:      string
	affected_ports?: [...int]
}

#PreflightContract: {
	id:      string
	version: string
	trigger_kinds: [...string]
	probe_plugin: string
	probe_mode:   "read_only"
	timeout_ms:   int | *5000
}

#ConfigNode: {
	path: [...string]
	tag:       string
	attrs:     [string]: string
	line_span: #LineSpan
	children: [...#ConfigNode]
	raw: string
}

#ConfigAST: {
	parser_version: "config_ast_v1"
	syntax_family:  "indent" | "brace" | "set" | "xml" | "json_ietf"
	content_hash:   string
	node_count:     int
	root:           #ConfigNode
}

#IngestContext: {
	device_uid:                 string
	vendor_syntax:              string
	config_kind:                "running" | "startup" | "scoped_gnmi"
	includes_implicit_defaults: bool | *false
}

#PolicyContext: {
	includes_implicit_defaults: bool | *false
	config_kind?:               "running" | "startup" | "scoped_gnmi"
	scope_paths?: [...string]
}

#HygieneFinding: {
	rule_id:      string
	severity:     "critical" | "high" | "medium" | "low" | "info"
	status:       "pass" | "fail"
	ir_path:      string
	message:      string
	remediation?: string
}

#CveRuleEval: {
	cve_id:                     string
	vulnerable:                 bool
	requires_implicit_defaults: bool
	ir_path?:                   string
	line_span?:                 #LineSpan
	message?:                   string
}

#PackContract: {
	meta: {
		pack_id:       string
		version:       string
		vendor_syntax: string
		syntax_family: "indent" | "brace" | "set" | "xml" | "json_ietf"
		egress_format: "cli" | "xml" | "json_ietf"
	}
	ingest: {
		input_ast: #ConfigAST
		context:   #IngestContext
		output: {
			ir: #DeviceConfig
			unmodeled_stanzas: [...#UnmodeledStanza]
			external_dependencies: [...#ExternalDependency]
			findings: [...#HygieneFinding]
		}
	}
	constraints: {
		input_ir: #DeviceConfig
		context:  #PolicyContext
		findings: [...#HygieneFinding]
		cve_rules: [...#CveRuleEval]
	}
	cve_rules: [...#CveRule]
	unify: {
		observed_ir: #DeviceConfig
		desired_ir:  #DeviceConfig
		merged_ir:   #DeviceConfig
		external_dependencies: [...#ExternalDependency]
	}
	render: {
		desired:       #DeviceConfig
		observed:      *{} | #DeviceConfig
		target_format: "cli" | "xml" | "json_ietf"
		payload_text:  string
		payload_json:  _ | *null
		commands: [...string]
	}
}
