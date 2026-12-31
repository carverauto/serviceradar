"""Connect the DSM HTTPS portal to the package's loopback Caddy listener."""

_CONFIG = "serviceradar/docker/compose/Caddyfile"
_MOUNT = "./docker/compose/Caddyfile:/etc/caddy/Caddyfile:ro"

# Web Station overwrites X-Forwarded-Proto with its scheme and preserves the
# original Host, including the port. Caddy otherwise reports its HTTP hop to
# Phoenix. Leave host-wide HSTS policy to DSM since other apps share the NAS.
# The header directive also filters WebSocket upgrades, which skip header_down.
_CADDYFILE = b"""{
	auto_https off
}

:80 {
	@portal {
		header Host *:18443
		header X-Forwarded-Proto https
	}
	handle @portal {
		header -Strict-Transport-Security
		reverse_proxy web-ng:4000 {
			header_up X-Forwarded-Proto https
		}
	}

	@loopback {
		host localhost 127.0.0.1
		path /health/ready
		header !X-Forwarded-Proto
	}
	handle @loopback {
		reverse_proxy web-ng:4000
	}

	handle {
		respond 403
	}
}
"""


def configure_proxy(services, files):
    """Configure the portal build without changing the original Compose archive."""
    if not files.get(_CONFIG) or _MOUNT not in services["caddy"].get("volumes", []):
        raise ValueError("expected the release Caddyfile and its read-only mount")

    web = services["web-ng"]
    env = web.get("environment", [])
    if not isinstance(env, list):
        raise ValueError("expected a web-ng environment list")
    # runtime.exs maps true to :conn, checking the browser's scheme, host
    # and port for each socket even when the NAS is reached by IPv4 address.
    web["environment"] = [
        entry for entry in env if entry.partition("=")[0] != "PHX_CHECK_ORIGIN"
    ] + ["PHX_CHECK_ORIGIN=true"]
    files[_CONFIG] = _CADDYFILE
