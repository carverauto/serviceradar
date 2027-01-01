"""Synology Web Station owns TLS, the browser shortcut and the HTTPS listener."""

WEB_INFO = """description="ServiceRadar monitoring stack. Choose Open for HTTPS on port 18443. Restrict access to your trusted network."
install_dep_packages="ContainerManager>=20.10.23-1432:WebStation>=3.0.0-0302"
install_provide_packages="WEBSTATION_SERVICE"
adminprotocol="https"
adminport="18443"
checkport="yes"
"""

PRIVATE_INFO = """description="ServiceRadar monitoring stack with local web access on port 18080."
install_dep_packages="ContainerManager>=20.10.23-1432"
"""


def webservice():
    """Expose only the web UI. Use a port-based portal so no DNS setup is required."""
    return {
        "services": [{
            "service": "serviceradar",
            "display_name": "ServiceRadar",
            "type": "reverse_proxy",
            "support_alias": False,
            "support_server": True,
            "proxy_target": "http://127.0.0.1:18080",
            "proxy_http_version": 1,
            "proxy_headers": [
                {"name": "Host", "value": "$http_host"},
                {"name": "X-Forwarded-Proto", "value": "$scheme"},
                {"name": "Upgrade", "value": "$http_upgrade"},
                {"name": "Connection", "value": "$connection_upgrade"},
            ],
            "read_timeout": 3600,
        }],
        "portals": [{
            "name": "serviceradar",
            "service": "serviceradar",
            "display_name": "ServiceRadar",
            "app": "com.carverauto.packages.ServiceRadar",
            "type": "server",
            "https_port": [18443],
        }],
        "pkg_dir_prepare": [],
    }


# Legacy packages never created this marker. Keep existing data private even
# when a user reinstalls after choosing "Keep data" in Package Center.
PORTAL_GUARD = b"""
if [ -d "$data" ] && { [ ! -d "$data/.web-portal" ] || [ -L "$data/.web-portal" ]; }; then
    mode_fail "Existing ServiceRadar data is private. Install a matching --private-web package."
fi
"""
PRIVATE_GUARD = b"""
if [ -e "$data/.web-portal" ] || [ -L "$data/.web-portal" ]; then
    mode_fail "Existing ServiceRadar data uses Web Station. Install a matching HTTPS package."
fi
"""
MARK_PORTAL = b"""
if [ ! -d "$root/.web-portal" ]; then
    mkdir -m 700 "$root/.web-portal"
fi
"""

# DSM checks adminport (18443). Check the actual IPv4 destination before
# registration. An IPv6 wildcard may or may not accept IPv4 connections.
# Only curl's "could not connect" (7) indicates no reachable backend.
CHECK_BACKEND = b"""
if [ "${SYNOPKG_PKG_STATUS:-}" = INSTALL ]; then
    backend_status=0
    /usr/bin/curl -q --noproxy '*' --silent --head --max-time 2 -o /dev/null http://127.0.0.1:18080/health/ready || backend_status=$?
    [ "$backend_status" = 7 ] || mode_fail "ServiceRadar requires a free local TCP port 18080."
fi
"""
