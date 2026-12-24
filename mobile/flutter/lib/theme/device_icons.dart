/// Status overlay badge drawn on top of a device glyph.
enum DeviceBadgeStatus { none, offline, unknown }

/// Maps ServiceRadar device types/kinds to the 29 bundled SVG icons under
/// `assets/icons/devices/`.
abstract final class ShiftDeviceIcons {
  static const String assetPrefix = 'assets/icons/devices/';
  static const String fallbackKind = 'unknown';

  static const List<String> allKinds = <String>[
    'access-point',
    'camera',
    'container',
    'desk-phone',
    'desktop',
    'door',
    'firewall',
    'hypervisor',
    'industrial',
    'iot',
    'laptop',
    'load-balancer',
    'media',
    'phone',
    'printer',
    'recorder',
    'router',
    'satellite',
    'sensor',
    'server',
    'speaker',
    'storage',
    'switch',
    'tablet',
    'time-clock',
    'unknown',
    'ups',
    'virtual-machine',
    'wifi-controller',
  ];

  static final Set<String> _knownKinds = allKinds.toSet();

  static const Map<String, String> _aliases = <String, String>{
    'ap': 'access-point',
    'accesspoint': 'access-point',
    'wireless-ap': 'access-point',
    'wifi-ap': 'access-point',
    'wap': 'access-point',
    'cam': 'camera',
    'ip-camera': 'camera',
    'cctv': 'camera',
    'docker': 'container',
    'k8s': 'container',
    'kubernetes': 'container',
    'pod': 'container',
    'voip': 'desk-phone',
    'voip-phone': 'desk-phone',
    'ip-phone': 'desk-phone',
    'pc': 'desktop',
    'workstation': 'desktop',
    'imac': 'desktop',
    'computer': 'desktop',
    'badge-reader': 'door',
    'access-control': 'door',
    'smart-lock': 'door',
    'lock': 'door',
    'fw': 'firewall',
    'utm': 'firewall',
    'security-appliance': 'firewall',
    'esxi': 'hypervisor',
    'proxmox': 'hypervisor',
    'kvm': 'hypervisor',
    'host': 'hypervisor',
    'plc': 'industrial',
    'scada': 'industrial',
    'ot': 'industrial',
    'smart-home': 'iot',
    'notebook': 'laptop',
    'macbook': 'laptop',
    'lb': 'load-balancer',
    'adc': 'load-balancer',
    'tv': 'media',
    'smart-tv': 'media',
    'display': 'media',
    'apple-tv': 'media',
    'mobile': 'phone',
    'smartphone': 'phone',
    'iphone': 'phone',
    'android': 'phone',
    'handheld': 'phone',
    'mfg': 'printer',
    'mfp': 'printer',
    'copier': 'printer',
    'scanner': 'printer',
    'nvr': 'recorder',
    'dvr': 'recorder',
    'gateway': 'router',
    'gw': 'router',
    'starlink': 'satellite',
    'dish': 'satellite',
    'probe': 'sensor',
    'temp-sensor': 'sensor',
    'srv': 'server',
    'bare-metal': 'server',
    'linux': 'server',
    'audio': 'speaker',
    'amp': 'speaker',
    'nas': 'storage',
    'san': 'storage',
    'raid': 'storage',
    'sw': 'switch',
    'managed-switch': 'switch',
    'poe-switch': 'switch',
    'ipad': 'tablet',
    'clock': 'time-clock',
    'timeclock': 'time-clock',
    'ntp': 'time-clock',
    'battery': 'ups',
    'pdu': 'ups',
    'power': 'ups',
    'vm': 'virtual-machine',
    'guest': 'virtual-machine',
    'instance': 'virtual-machine',
    'wlc': 'wifi-controller',
    'wireless-controller': 'wifi-controller',
    'controller': 'wifi-controller',
    'other': 'unknown',
    'generic': 'unknown',
  };

  /// Normalizes a raw device type/kind string to one of [allKinds], falling
  /// back to [fallbackKind] when unrecognized or empty.
  static String resolveDeviceKind(String? rawType) {
    if (rawType == null) return fallbackKind;
    final normalized = rawType
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[_\s/]+'), '-')
        .replaceAll(RegExp(r'-+'), '-');
    if (normalized.isEmpty) return fallbackKind;
    if (_knownKinds.contains(normalized)) return normalized;
    return _aliases[normalized] ?? fallbackKind;
  }

  /// Returns the bundled SVG asset path for [kind], falling back to
  /// `unknown.svg` if [kind] is not a known icon key.
  static String assetPathForKind(String kind) {
    final resolved = resolveDeviceKind(kind);
    return '$assetPrefix$resolved.svg';
  }
}
