# serviceradar-trapd

`serviceradar-trapd` is an asynchronous SNMP trap receiver for the ServiceRadar platform. It listens for traps and publishes them to NATS JetStream in JSON format.

## Configuration

Create a JSON file with the following fields:

```json
{
  "listen_addr": "0.0.0.0:162",
  "nats_url": "nats://127.0.0.1:4222",
  "nats_domain": "edge",
  "stream_name": "events",
  "subject": "logs.snmp"
}
```

Optionally enable TLS for NATS by adding a `nats_security` section:

```json
{
  "listen_addr": "0.0.0.0:162",
  "nats_url": "nats://127.0.0.1:4222",
  "stream_name": "events",
  "subject": "logs.snmp",
  "nats_security": {
    "cert_file": "/etc/serviceradar/certs/trapd.pem",
    "key_file": "/etc/serviceradar/certs/trapd-key.pem",
    "ca_file": "/etc/serviceradar/certs/root.pem"
  }
}
```

To enable the gRPC health check server, add `grpc_listen_addr` and optional
`grpc_security` settings:

```json
{
  "listen_addr": "0.0.0.0:162",
  "nats_url": "nats://127.0.0.1:4222",
  "stream_name": "events",
  "subject": "logs.snmp",
  "nats_security": {
    "cert_file": "/etc/serviceradar/certs/trapd.pem",
    "key_file": "/etc/serviceradar/certs/trapd-key.pem",
    "ca_file": "/etc/serviceradar/certs/root.pem"
  },
  "grpc_listen_addr": "0.0.0.0:50056",
  "grpc_security": {
    "cert_file": "/etc/serviceradar/certs/core.pem",
    "key_file": "/etc/serviceradar/certs/core-key.pem",
    "ca_file": "/etc/serviceradar/certs/root.pem"
  }
}
```

Run the service with:

```sh
serviceradar-trapd --config trapd.json
```

## Published message

Trapd publishes one JSON message per decoded SNMPv1 trap, SNMPv2c trap or
SNMPv2c inform:

```json
{
  "source": "192.0.2.1:50162",
  "source_ip": "192.0.2.1",
  "version": "V1",
  "body": "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.1: ethernet7",
  "varbinds": [
    {
      "oid": "1.3.6.1.2.1.2.2.1.2.7",
      "value": "OCTET STRING: ethernet7",
      "type": "OCTET STRING"
    }
  ],
  "attributes": {
    "snmp": {
      "pdu_type": "trap-v1",
      "trap": { "oid": "1.3.6.1.6.3.1.1.5.3" },
      "uptime": 4242,
      "enterprise": "1.3.6.1.4.1.99999.7",
      "agent_address": "192.0.2.7",
      "generic_trap": 2,
      "specific_trap": 0
    }
  }
}
```

- `value` is for people: an octet string that does not look like text is shown as
  `0x` and hex. `raw` holds the exact bytes in hex, without the BER tag and
  length, when `value` does not show them exactly. An octet string without `raw`
  is exactly the text in `value`, although a short binary value can look like
  text.
- The community string is never published: not the one of the message, and not an
  `snmpTrapCommunity` varbind, which is left out.
- `pdu_type` is `trap-v1`, `trap-v2` or `inform`. Only SNMPv1 traps have
  `enterprise`, `agent_address`, `generic_trap` and `specific_trap`. Their trap
  OID follows RFC 3584 section 3.1.
- For SNMPv2c, trapd sets `attributes.snmp.trap.oid` from `snmpTrapOID.0`
  and `attributes.snmp.uptime` from `sysUpTime.0` when available. Uptime
  is in hundredths of a second for both versions.
- If a varbind cannot be decoded or bytes remain after the varbind list inside
  the SNMP message, trapd keeps the varbinds decoded so far and sets
  `attributes.snmp.partial` to `true`. Under `attributes.snmp`, `undecoded_varbind`
  gives the one-based position of the failed varbind or the next position after
  the list. `undecoded_bytes` counts bytes from that point to the end of the
  message. Trapd never publishes or logs those bytes and ignores datagram
  padding outside the message.

## Counters

The log shows the totals since start every 30 seconds:

```
SNMP traps: received: 5, malformed: 2, published: 2, failed: 1
```

Every datagram counts as `received`. Empty or rejected datagrams count as
`malformed`. Complete and partial records count as `published` once JetStream
acknowledges them. Trapd logs serialization and publication errors, counts
them as `failed` and continues receiving without retrying the record.
