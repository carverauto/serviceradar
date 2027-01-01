# Device Configuration Guide

This guide provides detailed instructions for configuring network devices to send monitoring data to ServiceRadar via SNMP, Syslog, and SNMP traps.

## Overview

ServiceRadar can collect data from network devices through multiple protocols:

- **SNMP Polling**: Active monitoring via SNMP GET requests
- **Syslog**: Log message collection via UDP/TCP
- **SNMP Traps**: Event notifications from devices
- **ICMP**: Network reachability testing

## Device Details Metadata

Device tags appear as read-only chips in the device list's **Tags** column and
the device detail summary. Tags display as `key=value`, or just `key` when the
value is empty. A device without tags shows a dash in the list and no Tags row
in its summary.

The device details page groups enrichment metadata by source instead of dumping raw integration keys. SNMP, Armis, UniFi, MikroTik, Proxmox, NetBox, discovery, classification, inventory, and sweep fields are shown in separate sections when there is evidence that the source actually contributed useful data.

Redundant alias summaries and opaque "additional metadata keys" counts are intentionally hidden. IP aliases are shown in the dedicated IP Aliases table, and raw/debug payload keys stay out of the details card.

The **Logs** tab searches the last 24 hours using the
[SRQL device filter](./srql-language-reference.md#logs) and separate
`source` and `source_ip` queries for known device names and addresses.
When the device has a non-IP hostname, the tab also searches
`service_name` for that hostname. The tab initially shows zero rows while
the queries run. Use "Open full logs view" for broader filtering.

Provider-neutral northbound action results are shown in the device Action History section for users with `northbound.actions.view`. Retained Ansible-provider invocations are excluded; canonical Ansible evidence appears only in the Ansible Operations history under `ansible.runs.view`. Launch feedback should direct operators to Action History, and target summaries should omit nil or unavailable fields.

### Geo Location

In the Device Details summary, choose **Set** or **Edit** under **Geo Location**.
Click the map, drag the pin, or enter latitude and longitude in decimal degrees.
The map and fields update together, even without a Mapbox token. Either coordinate
can be zero, but the pair `(0, 0)` is invalid.

Optionally enter a site name and code. Select **Pin manual coordinates** to
prevent discovery or IPAM sync from replacing the point, then choose **Save
Location**. To let sync take over again, uncheck the box and save.
**Clear Coordinates** removes the point and pin while keeping the site labels.

Use [SRQL device filters](./srql-language-reference.md#devices) to find nearby
devices or list those still missing coordinates.

### Optical and hardware health

Open **Optical Health** (`/optical-health`) to triage transceivers across
devices. Compare receive (RX) and transmit (TX) power with the module's
reported thresholds. The RX sparkline shows the last 24 hours when history
is available. On multi-lane optics, RX and TX can show different worst lanes.

Use **RX low**, **RX high**, **TX low** or **TX high** to find ports with
less than 3 dB of headroom in that direction, including threshold breaches.
These filters are independent of health. A port can still be healthy with
2 dB to spare. A missing margin means there is no reading or applicable
threshold to compare.

On a device, check **Details** for uptime, last reboot, open alerts,
vulnerability counts, CPU trends and memory usage when available. Select a
severity or KEV badge to filter the device's vulnerability assessments.
Select EPSS to see the highest scores first.

The 365-day availability heatmap carries the last known state across UTC days
without transitions. Unknown time is excluded from the uptime percentage.
Use **Health** for sensors and resource utilization such as TCAM, and
**Inventory** for chassis, modules and field-replaceable units.

### Interfaces

The **Interfaces** tab stays available while the device has retained interface
inventory, regardless of when the interfaces were last observed. The tab and
the device query bar's default Interfaces query use the same SRQL inventory
query, which asks for the latest row per interface without a time filter.
The **Last observed** column shows the timestamp of each displayed inventory row.
The **DOM** column shows [optical health](#optical-and-hardware-health)
when the interface has a matching transceiver.

If the inventory query returns no rows, the tab can infer interfaces from
SNMP metrics collected in the last 24 hours. A notice identifies these rows as
inferred from SNMP metrics.

## Editing a Device IP Address

Saving an IP already assigned to another non-deleted device in the same
partition returns `ip: has already been taken`. The edit is rejected without
changing either device's address. An inactive or stale device still holds its
address; editing another device does not automatically release it.

Choose an unassigned address, or correct the existing holder's inventory record
before retrying. Keeping the device's own IP is allowed, and the same IP in a
different partition does not conflict. A soft-deleted device does not reserve
its former address.

## Deleting a Device

Deleting a device hides it from the inventory. It stays deleted until someone
restores it, even if a sweep, an integration or an agent finds it again. To see
deleted devices that are still found, open
[Deleted, still seen](./network-sweeps.md#deleted-devices-that-a-sweep-still-finds)
or **Kept deleted** from the **Devices** page.

## Bulk Import Cameras

With `devices.import` permission, select **Bulk Import Cameras** on Devices,
Cameras, or Settings > Networks > Credentials. All three open the same dialog
on Devices.

1. Download `cameras-template.csv` and replace the sample rows. Supply an
   `ip` or `hostname` for each camera. Use `|` between tags. A row's
   `partition` overrides the partition selected in the dialog. To add cameras
   to existing groups, include the optional [`device_groups` column](./rbac-and-roles.md#managing-device-groups-and-grants).
   Keep passwords out of the CSV and manage them in [Credentials](./credentials.md).
2. Upload one CSV file (up to 10 MB) and select **Preview**. Select **Dry run
   only** and then **Validate** to check rows without writing inventory.
   Review skipped rows and validation errors before selecting **Done**.
3. Reopen the dialog, upload the corrected file and preview it again. Leave
   **Dry run only** unchecked and select **Import**. More than 250 parsed
   rows run in the background. Keep the dialog open to follow progress.
4. Check the created, updated, failed and skipped counts. Valid rows can
   commit even if others fail. Rows match existing inventory only by UID, IP
   or IP identifier; hostname matches never merge or restore devices (see the
   [DIRE identity model](./dire-identity-model.md)). Review **Warnings**
   (shown with a **Completed with warnings** badge when no errors occurred)
   for multi-device hostname collisions, and review group errors separately,
   since a camera can import successfully without its requested memberships.
   After the last chunk, the importer requests
   one credential rule reconciliation if any rows were written.

With `settings.credentials.manage`, you can review active SRQL rule matches
before import and for successfully written rows afterward. For unmatched
cameras, use the rule creation link to open a new rule with the target query
filled in. Review the query, credential and scope before saving.

## Device Type and Integration Convergence

A later integration inference can replace an earlier inferred device type. An
explicit type selected through manual creation or bulk import is protected from
integration updates, even when the selected value matches the current inference.
Both `camera` and `IOT` select the IoT device type (`type_id` 7).
Importing a device without a type does not protect its inferred classification;
blank and `Unknown` types remain eligible for enrichment.

When a strongly identified integration record claims an IP already held by an
established device in the same partition, sync can converge onto that holder if
both nonblank hostnames match after trimming whitespace and ignoring case, and
neither record's strong identifiers are registered to a device outside the pair.
A new record adopts the holder's UID; an existing duplicate uses the audited
merge path, retaining its associated data and combining discovery sources.
If the guard fails or the merge is refused, the incoming record retains its
separate identity without claiming the occupied IP. Integration identifiers
remain identifying according to their source policy.

A merge preserves a meaningful manual classification from the duplicate when
the survivor has none; if both have manual classifications, the survivor's wins.
Manual discovery provenance alone does not turn an inferred type into a manual
classification. Older records without an explicit ownership marker retain the
legacy protection for a meaningful type with manual provenance.

## SNMP Configuration

### SNMP Prerequisites

Before configuring SNMP on devices:

1. **Determine SNMP version**: SNMPv2c (community-based) or SNMPv3 (secure)
2. **Plan community strings**: Use secure, unique strings for each device class
3. **Network access**: Ensure ServiceRadar can reach devices on UDP port 161
4. **Security**: Consider read-only access for monitoring

### Cisco IOS/IOS-XE Devices

#### Basic SNMP v2c Configuration

```cisco
! Enable SNMP v2c with read-only community
snmp-server community monitoring RO
snmp-server community private RW

! Set system information
snmp-server location "Data Center 1, Rack 42"
snmp-server contact "Network Team <network@company.com>"

! Enable SNMP traps
snmp-server enable traps snmp
snmp-server enable traps config
snmp-server enable traps entity
snmp-server enable traps envmon
snmp-server enable traps flash
snmp-server enable traps power-ethernet
snmp-server enable traps cpu threshold

! Configure trap destination
snmp-server host 192.168.1.100 monitoring

! Optional: Restrict SNMP access by source IP
access-list 10 permit 192.168.1.100
snmp-server community monitoring RO 10
```

#### SNMP v3 Configuration (Recommended)

```cisco
! Create SNMP v3 user with authentication and privacy
snmp-server user serviceradar-user serviceradar-group v3 auth sha serviceradar-auth-key priv aes 256 serviceradar-priv-key

! Create SNMP group with read access
snmp-server group serviceradar-group v3 priv read iso context serviceradar-context

! Enable SNMP v3 traps
snmp-server host 192.168.1.100 version 3 priv serviceradar-user
```

### Cisco Nexus Devices

```cisco
! Enable SNMP v2c
snmp-server community monitoring group network-operator
snmp-server community private group network-admin

! Configure system information
snmp-server location "Data Center 1, Switch Stack A"
snmp-server contact "Network Operations <netops@company.com>"

! Enable traps
snmp-server enable traps
snmp-server enable traps link
snmp-server enable traps rf
snmp-server enable traps feature-control
snmp-server enable traps license
snmp-server enable traps cfs
snmp-server enable traps config

! Configure trap destination
snmp-server host 192.168.1.100 traps version 2c monitoring
```

### Juniper JunOS Devices

```junos
# Configure SNMP v2c
set snmp community monitoring authorization read-only
set snmp community private authorization read-write

# Set system information
set snmp location "Data Center 1, Core Router"
set snmp contact "Network Engineering <neteng@company.com>"

# Configure trap destinations
set snmp trap-group serviceradar version v2
set snmp trap-group serviceradar targets 192.168.1.100

# Enable specific traps
set snmp trap-options source-address 10.0.0.1
```

### Arista EOS Devices

```eos
! Enable SNMP v2c
snmp-server community monitoring ro
snmp-server community private rw

! Set system information
snmp-server location "Edge Location 1"
snmp-server contact "Network Team <network@company.com>"

! Enable traps
snmp-server enable traps
snmp-server host 192.168.1.100 version 2c monitoring
```

### Linux/Unix Systems

#### Net-SNMP Configuration

Edit `/etc/snmp/snmpd.conf`:

```bash
# Community configuration
rocommunity monitoring 192.168.1.100
rwcommunity private 192.168.1.100

# System information
syslocation "Server Room A, Rack 10"
syscontact "System Admin <sysadmin@company.com>"

# Security settings
agentAddress udp:161

# Process monitoring
proc httpd
proc sshd
proc ntpd

# Disk monitoring
disk / 10%
disk /var 15%
disk /tmp 10%

# Load monitoring
load 12 10 5

# Extend with custom scripts
extend temperature /usr/local/bin/get-temperature.sh
extend disk-usage /usr/local/bin/disk-usage.sh
```

Start and enable the SNMP daemon:

```bash
sudo systemctl enable snmpd
sudo systemctl start snmpd
sudo systemctl status snmpd
```

#### SNMP v3 Configuration

Add to `/etc/snmp/snmpd.conf`:

```bash
# Create SNMP v3 user
createUser serviceradar-user SHA "serviceradar-auth-password" AES "serviceradar-priv-password"

# Configure access
rouser serviceradar-user priv
```

## Syslog Configuration

### Centralized Logging Setup

ServiceRadar collects syslog messages on UDP port 514. Configure devices to forward logs:

ServiceRadar accepts RFC 3164, RFC 5424, and ClearPass standard syslog headers
automatically. Use RFC 5424 when the sender supports it. CEF and LEEF payloads
are retained as opaque log bodies for now; vendor-specific CEF/LEEF field
extraction is not required for delivery.

### Cisco IOS/IOS-XE Syslog

```cisco
! Configure syslog server
logging host 192.168.1.100

! Set logging level (0=emergency, 7=debug)
logging trap informational

! Optional: Set logging source interface
logging source-interface Loopback0

! Configure logging facility
logging facility local0

! Enable specific logging categories
logging enable

! Optional: Configure logging rate limiting
logging rate-limit 1000

! Example: Log configuration changes
archive
 log config
  logging enable
  notify syslog
```

### Cisco Nexus Syslog

```cisco
! Configure logging server
logging server 192.168.1.100 5 facility local0

! Set logging levels
logging level local0 6

! Optional: Configure VRF for logging
logging server 192.168.1.100 5 facility local0 vrf management
```

### Juniper JunOS Syslog

```junos
# Configure syslog destination
set system syslog host 192.168.1.100 any info
set system syslog host 192.168.1.100 facility-override local0

# Configure specific facilities
set system syslog host 192.168.1.100 kernel info
set system syslog host 192.168.1.100 daemon info
set system syslog host 192.168.1.100 authorization info
```

### Linux Syslog (rsyslog)

Edit `/etc/rsyslog.conf` or create `/etc/rsyslog.d/50-serviceradar.conf`:

```bash
# Forward all logs to ServiceRadar
*.* @192.168.1.100:514

# Forward specific facilities
local0.* @192.168.1.100:514
kern.* @192.168.1.100:514
auth.* @192.168.1.100:514

# Use TCP for reliable delivery (optional)
*.* @@192.168.1.100:514

# Forward with specific template
$template ServiceRadarFormat,"%timestamp% %hostname% %syslogtag% %msg%\n"
*.* @192.168.1.100:514;ServiceRadarFormat
```

Restart rsyslog:

```bash
sudo systemctl restart rsyslog
sudo systemctl status rsyslog
```

### Windows Event Log Forwarding

For Windows systems, use NXLog or similar:

#### NXLog Configuration

Edit `C:\Program Files (x86)\nxlog\conf\nxlog.conf`:

```xml
<Extension syslog>
    Module      xm_syslog
</Extension>

<Input eventlog>
    Module      im_msvistalog
    Query       <QueryList>\
                    <Query Id="0">\
                        <Select Path="Application">*</Select>\
                        <Select Path="System">*</Select>\
                        <Select Path="Security">*</Select>\
                    </Query>\
                </QueryList>
</Input>

<Output serviceradar>
    Module      om_udp
    Host        192.168.1.100
    Port        514
    Exec        to_syslog_bsd();
</Output>

<Route eventlog_to_serviceradar>
    Path        eventlog => serviceradar
</Route>
```

## SNMP Trap Configuration

Configure devices to send SNMP traps to ServiceRadar (UDP port 162):

### Cisco SNMP Traps

```cisco
! Configure trap destination
snmp-server host 192.168.1.100 version 2c monitoring

! Enable global trap settings
snmp-server enable traps

! Enable specific trap types
snmp-server enable traps snmp authentication linkdown linkup coldstart warmstart
snmp-server enable traps config
snmp-server enable traps entity
snmp-server enable traps envmon fan shutdown supply temperature
snmp-server enable traps flash insertion removal
snmp-server enable traps bgp
snmp-server enable traps ospf state-change
snmp-server enable traps power-ethernet group 1-2 police

! Optional: Configure trap source interface
snmp-server trap-source Loopback0
```

### SNMP v3 Traps

```cisco
! Configure v3 trap destination
snmp-server host 192.168.1.100 version 3 auth serviceradar-user

! Configure v3 user (if not already configured)
snmp-server user serviceradar-user serviceradar-group v3 auth sha serviceradar-auth-key
```

### Juniper SNMP Traps

```junos
# Configure trap destinations
set snmp trap-group serviceradar version v2
set snmp trap-group serviceradar targets 192.168.1.100

# Enable specific traps
set snmp trap-options source-address 10.0.0.1
```

### Linux SNMP Traps

Configure in `/etc/snmp/snmpd.conf`:

```bash
# Configure trap destination
trap2sink 192.168.1.100 monitoring

# Or for SNMP v3
trapsink 192.168.1.100 monitoring
```

## Device-Specific Configuration Examples

### Cisco ASA Firewall

```cisco
! SNMP Configuration
snmp-server community monitoring
snmp-server location "DMZ Firewall"
snmp-server contact "Security Team <security@company.com>"
snmp-server enable traps

! Syslog Configuration
logging enable
logging host inside 192.168.1.100
logging trap informational
logging facility 20
```

### Palo Alto Networks Firewall

```xml
<!-- Via CLI -->
set deviceconfig system snmp-setting community monitoring authorization read-only
set deviceconfig system snmp-setting location "Perimeter Firewall"
set deviceconfig system snmp-setting contact "Security Operations"

<!-- Syslog -->
set shared log-settings syslog serviceradar server 192.168.1.100 transport UDP port 514 facility LOG_USER
```

### F5 BIG-IP Load Balancer

```bash
# SNMP Configuration
tmsh modify sys snmp communities add { monitoring { community-name monitoring oid 1 access ro } }
tmsh modify sys snmp contact "Load Balancer Team <lb@company.com>"
tmsh modify sys snmp location "Load Balancer Farm"

# Syslog Configuration
tmsh create sys syslog remotesyslog serviceradar { host 192.168.1.100 remotereport enabled }
```

### VMware vSphere ESXi

```bash
# Enable SNMP via esxcli
esxcli system snmp set --communities monitoring
esxcli system snmp set --enable true
esxcli system snmp set --targets 192.168.1.100@161/monitoring

# Configure syslog
esxcli system syslog config set --loghost 192.168.1.100:514
esxcli system syslog reload
```

## Network Equipment by Vendor

### HPE/Aruba Switches

```arubaos
# SNMP Configuration
snmp-server community "monitoring" restricted
snmp-server location "Access Layer Switch"
snmp-server contact "Network Team"
snmp-server enable traps

# Syslog Configuration
logging 192.168.1.100
logging level warning
```

### Dell/Force10 Switches

```dell
! SNMP Configuration
snmp-server community monitoring ro
snmp-server location "Distribution Switch"
snmp-server contact "Network Operations"
snmp-server enable traps

! Syslog Configuration
logging 192.168.1.100
logging level informational
```

### Ubiquiti EdgeOS

```edgeos
# SNMP Configuration
set service snmp community monitoring authorization ro
set service snmp location "Edge Router"
set service snmp contact "Network Admin"

# Syslog Configuration
set system syslog host 192.168.1.100 facility all level info
```

## Security Considerations

### SNMP Security Best Practices

1. **Use SNMP v3** when possible for authentication and encryption
2. **Unique community strings** for each device class
3. **Read-only access** for monitoring (avoid RW communities)
4. **Source IP restrictions** using ACLs
5. **Regular credential rotation**

### Syslog Security

1. **Network segmentation** for logging traffic
2. **Encrypted transport** (TLS) for sensitive environments
3. **Log integrity** verification
4. **Access controls** on log data

### Network Access Controls

```cisco
! Example ACL for SNMP access
ip access-list extended SNMP-ACCESS
 permit udp host 192.168.1.100 any eq snmp
 permit udp host 192.168.1.100 any eq snmptrap
 deny udp any any eq snmp
 deny udp any any eq snmptrap

! Apply to interfaces
interface GigabitEthernet0/1
 ip access-group SNMP-ACCESS in
```

## Troubleshooting

### SNMP Troubleshooting

#### Test SNMP connectivity

```bash
# From ServiceRadar host
snmpwalk -v2c -c monitoring 192.168.1.1 1.3.6.1.2.1.1.1.0

# Test specific OIDs
snmpget -v2c -c monitoring 192.168.1.1 1.3.6.1.2.1.1.5.0  # System name
snmpget -v2c -c monitoring 192.168.1.1 1.3.6.1.2.1.1.1.0  # System description
```

#### Common SNMP issues

1. **Connection timeouts**: Check network connectivity, firewalls
2. **Authentication failures**: Verify community strings, SNMP version
3. **Permission denied**: Check SNMP access lists, IP restrictions
4. **No response**: Verify SNMP is enabled on target device

### Syslog Troubleshooting

#### Test syslog connectivity

```bash
# Generate test message
logger -n 192.168.1.100 -P 514 "Test message from $(hostname)"

# Use netcat to test UDP connectivity
echo "Test message" | nc -u 192.168.1.100 514

# Check if port is listening
netstat -tulnp | grep :514
```

#### Common syslog issues

1. **Messages not received**: Check network path, firewall rules
2. **Format issues**: Verify syslog format compatibility
3. **Dropped messages**: Check logging rate limits, buffer sizes
4. **Time synchronization**: Ensure NTP is configured

### ServiceRadar Verification

#### Check ServiceRadar collection

```bash
# View SNMP collection logs
docker compose logs agent-gateway | grep -i snmp

# View syslog collection logs
docker compose logs log-collector

# View trap collection logs
docker compose logs trapd
```

To inspect collected device data, query it through SRQL in the web-ng UI - for
example `in:devices` or a scoped `show devices` query. See the
[SRQL Language Reference](./srql-language-reference.md) for the full query syntax.

## Advanced Configuration

### Custom SNMP OIDs

For custom monitoring, define additional OIDs in ServiceRadar:

```json
{
  "custom_oids": {
    "custom_temperature": "1.3.6.1.4.1.9.9.13.1.3.1.3",
    "custom_cpu_usage": "1.3.6.1.4.1.9.9.109.1.1.1.1.7",
    "custom_memory_used": "1.3.6.1.4.1.9.9.48.1.1.1.5"
  }
}
```

### Syslog Message Parsing

The unified log collector receives raw syslog on UDP/TCP 514 and forwards
messages to NATS JetStream. Its default Flowgger input format is `auto`, which
detects RFC 3164, RFC 5424, and ClearPass standard headers. Unknown payloads are
still retained as raw log bodies with fallback metadata. The collector-observed
transport address is stored as `logs.source_ip` and shown in the log detail
view; the address may be a load balancer or Gateway address if Kubernetes
source NAT is enabled.

To extract vendor fields from CEF or LEEF payloads, configure
[syslog Zen rules](./syslog.md#zen-rules). Flowgger's header parser does
not extract those fields automatically.

### Integration with External Systems

#### Network Management Systems

Configure SNMP forwarding to other NMS:

```cisco
! Forward traps to multiple destinations
snmp-server host 192.168.1.100 monitoring  ! ServiceRadar
snmp-server host 192.168.1.101 monitoring  ! Primary NMS
snmp-server host 192.168.1.102 monitoring  ! Backup NMS
```

#### SIEM Integration

Forward logs to both ServiceRadar and SIEM:

```bash
# rsyslog configuration for dual forwarding
*.* @192.168.1.100:514  # ServiceRadar
*.* @192.168.1.200:514  # SIEM
```
