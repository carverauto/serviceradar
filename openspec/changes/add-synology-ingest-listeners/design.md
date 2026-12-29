## Decisions

Select ports during packaging because Container Manager owns the project
before service startup. Do not modify Docker from package hooks. Require
a specific private LAN address, validate ports and reject collisions.
Publish syslog over TCP and UDP and OTLP over gRPC using the existing
TLS configuration. Require verified server identity and trusted senders.
Only enable the optional trap service for a requested UDP listener.
Use unprivileged internal ports and retain private storage and spool ownership.
Keep the gateway and all authentication settings independent. Limit access
to known senders with a site firewall. Do not open ports on a live NAS as
part of packaging verification.
