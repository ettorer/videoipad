import 'package:material_ui/material_ui.dart';

import 'dlna_discovery.dart';

class DlnaDiscoveryScreen extends StatefulWidget {
  const DlnaDiscoveryScreen({super.key});

  @override
  State<DlnaDiscoveryScreen> createState() => _DlnaDiscoveryScreenState();
}

class _DlnaDiscoveryScreenState extends State<DlnaDiscoveryScreen> {
  final DlnaDiscovery _discovery = DlnaDiscovery();
  bool _scanning = true;
  DlnaDiscoveryResult? _result;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _error = null;
    });
    try {
      final result = await _discovery.discover();
      if (!mounted) {
        return;
      }
      setState(() {
        _result = result;
        _scanning = false;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = error.toString();
        _scanning = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return Scaffold(
      appBar: AppBar(
        title: const Text('DLNA discovery'),
        actions: [
          IconButton(
            onPressed: _scanning ? null : _scan,
            icon: const Icon(Icons.refresh),
            tooltip: 'Scan again',
          ),
        ],
      ),
      body: _scanning
          ? const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 16),
                  Text('Searching the local network and 192.168.1.254…'),
                ],
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_error != null)
                  Text(_error!, style: const TextStyle(color: Colors.redAccent)),
                Text(
                  result == null
                      ? 'No scan result.'
                      : '${result.devices.length} device description(s), ${result.hits.length} SSDP reply(ies).',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                const Text('Direct query target: 192.168.1.254'),
                const SizedBox(height: 12),
                if (result != null && result.devices.isEmpty && result.hits.isEmpty)
                  const Text(
                    'No DLNA/UPnP replies arrived. Allow Local Network access if iPad asks, then scan again.',
                  ),
                if (result != null) ...[
                  Text(
                    '192.168.1.254',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  ..._hostSection(result, DlnaDiscovery.knownHost),
                ],
                if (result != null)
                  for (final device in result.devices)
                    if (!_locationOnHost(device.location, DlnaDiscovery.knownHost))
                      _DeviceCard(device: device),
                if (result != null &&
                    result.hits.any((hit) => hit.address != DlnaDiscovery.knownHost)) ...[
                  const SizedBox(height: 16),
                  Text('Other SSDP replies', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  for (final hit in result.hits)
                    if (hit.address != DlnaDiscovery.knownHost) _HitCard(hit: hit),
                ],
                if (result != null) ...[
                  const SizedBox(height: 16),
                  Text('Scan log', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  SelectableText(result.log.join('\n')),
                ],
              ],
            ),
    );
  }
}

bool _locationOnHost(String location, String host) {
  final uri = Uri.tryParse(location);
  return uri?.host == host;
}

List<Widget> _hostSection(DlnaDiscoveryResult result, String host) {
  final devices = result.devices
      .where((device) => _locationOnHost(device.location, host))
      .toList();
  final hits = result.hits.where((hit) => hit.address == host).toList();
  if (devices.isEmpty && hits.isEmpty) {
    return [
      const Text('No SSDP replies or device descriptions arrived from this address.'),
    ];
  }
  return [
    for (final device in devices) _DeviceCard(device: device),
    if (hits.isNotEmpty) ...[
      const SizedBox(height: 8),
      for (final hit in hits) _HitCard(hit: hit),
    ],
  ];
}

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({required this.device});

  final DlnaDeviceInfo device;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ExpansionTile(
        title: Text(device.friendlyName.isEmpty ? device.location : device.friendlyName),
        subtitle: Text(
          [
            if (device.isMediaServer) 'Media server',
            if (device.deviceType.isNotEmpty) device.deviceType,
            if (device.manufacturer.isNotEmpty) device.manufacturer,
            if (device.modelName.isNotEmpty) device.modelName,
          ].join(' · '),
        ),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          _line('Location', device.location),
          _line('UDN', device.udn),
          _line('Model number', device.modelNumber),
          if (device.fetchError != null) _line('Fetch error', device.fetchError!),
          const Align(
            alignment: Alignment.centerLeft,
            child: Text('Services'),
          ),
          if (device.services.isEmpty) const Text('None reported'),
          for (final service in device.services)
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '${service.serviceType}\n${service.controlUrl}',
              ),
            ),
          if (device.rawXml.isNotEmpty) ...[
            const SizedBox(height: 8),
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('Device description'),
            ),
            SelectableText(device.rawXml),
          ],
        ],
      ),
    );
  }

  Widget _line(String label, String value) {
    if (value.isEmpty) {
      return const SizedBox.shrink();
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: SelectableText('$label: $value'),
      ),
    );
  }
}

class _HitCard extends StatelessWidget {
  const _HitCard({required this.hit});

  final DlnaSsdpHit hit;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ExpansionTile(
        title: Text('${hit.address}:${hit.port}'),
        subtitle: Text(hit.st.isEmpty ? hit.server : hit.st),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          SelectableText(hit.raw),
        ],
      ),
    );
  }
}
