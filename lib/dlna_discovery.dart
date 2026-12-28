import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xml/xml.dart';

class DlnaSsdpHit {
  const DlnaSsdpHit({
    required this.address,
    required this.port,
    required this.headers,
    required this.raw,
  });

  final String address;
  final int port;
  final Map<String, String> headers;
  final String raw;

  String get location => headers['location'] ?? '';
  String get st => headers['st'] ?? headers['nt'] ?? '';
  String get usn => headers['usn'] ?? '';
  String get server => headers['server'] ?? '';
}

class DlnaServiceInfo {
  const DlnaServiceInfo({
    required this.serviceType,
    required this.serviceId,
    required this.controlUrl,
  });

  final String serviceType;
  final String serviceId;
  final String controlUrl;
}

class DlnaDeviceInfo {
  const DlnaDeviceInfo({
    required this.location,
    required this.friendlyName,
    required this.deviceType,
    required this.manufacturer,
    required this.modelName,
    required this.modelNumber,
    required this.udn,
    required this.services,
    required this.rawXml,
    this.fetchError,
  });

  final String location;
  final String friendlyName;
  final String deviceType;
  final String manufacturer;
  final String modelName;
  final String modelNumber;
  final String udn;
  final List<DlnaServiceInfo> services;
  final String rawXml;
  final String? fetchError;

  bool get isMediaServer =>
      deviceType.toLowerCase().contains('mediaserver') ||
      services.any((service) => service.serviceType.toLowerCase().contains('contentdirectory'));
}

class DlnaDiscoveryResult {
  const DlnaDiscoveryResult({
    required this.hits,
    required this.devices,
    required this.log,
  });

  final List<DlnaSsdpHit> hits;
  final List<DlnaDeviceInfo> devices;
  final List<String> log;
}

class DlnaDiscovery {
  static const multicastAddress = '239.255.255.250';
  static const multicastPort = 1900;
  static const knownHost = '192.168.1.254';
  static const searchTargets = [
    'ssdp:all',
    'upnp:rootdevice',
    'urn:schemas-upnp-org:device:MediaServer:1',
    'urn:schemas-upnp-org:service:ContentDirectory:1',
  ];

  Future<DlnaDiscoveryResult> discover({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final log = <String>[];
    final hitsByKey = <String, DlnaSsdpHit>{};
    final sockets = <RawDatagramSocket>[];

    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      log.add(
        'IPv4 interfaces: ${interfaces.isEmpty ? 'none' : interfaces.map((iface) => '${iface.name}=${iface.addresses.map((a) => a.address).join(',')}').join(' | ')}',
      );

      sockets.add(await _bindSocket(InternetAddress.anyIPv4, log));
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          try {
            sockets.add(await _bindSocket(address, log));
          } catch (error) {
            log.add('Bind ${address.address} failed: $error');
          }
        }
      }

      for (final socket in sockets) {
        socket.listen((event) {
          if (event != RawSocketEvent.read) {
            return;
          }
          final datagram = socket.receive();
          if (datagram == null) {
            return;
          }
          final raw = utf8.decode(datagram.data, allowMalformed: true);
          final hit = DlnaSsdpHit(
            address: datagram.address.address,
            port: datagram.port,
            headers: parseSsdpHeaders(raw),
            raw: raw.trim(),
          );
          final key = '${hit.address}|${hit.usn}|${hit.st}|${hit.location}';
          hitsByKey[key] = hit;
        });
      }

      for (final socket in sockets) {
        for (final target in searchTargets) {
          _sendSearch(
            socket,
            target,
            InternetAddress(multicastAddress),
            multicastAddress,
            log,
          );
          _sendSearch(
            socket,
            target,
            InternetAddress(knownHost),
            knownHost,
            log,
          );
        }
      }
      log.add('Unicast M-SEARCH sent to $knownHost:$multicastPort');

      await Future<void>.delayed(timeout);
    } catch (error) {
      log.add('Discovery failed: $error');
    } finally {
      for (final socket in sockets) {
        socket.close();
      }
    }

    final hits = hitsByKey.values.toList()
      ..sort((a, b) => a.address.compareTo(b.address));
    log.add('SSDP replies: ${hits.length}');
    final knownHits = hits.where((hit) => hit.address == knownHost).toList();
    log.add('Replies from $knownHost: ${knownHits.length}');
    if (knownHits.isEmpty) {
      log.add('No SSDP reply from $knownHost.');
    } else {
      final mediaHits = knownHits.where((hit) {
        final st = hit.st.toLowerCase();
        return st.contains('mediaserver') || st.contains('contentdirectory');
      });
      if (mediaHits.isEmpty) {
        log.add(
          '$knownHost answered as a UPnP device without a MediaServer or ContentDirectory service.',
        );
      }
    }

    final locations = hits
        .map((hit) => hit.location)
        .where((location) => location.isNotEmpty)
        .toSet();
    final devices = <DlnaDeviceInfo>[];
    for (final location in locations) {
      devices.add(await _fetchDevice(location, log));
    }

    return DlnaDiscoveryResult(hits: hits, devices: devices, log: log);
  }

  Future<RawDatagramSocket> _bindSocket(
    InternetAddress address,
    List<String> log,
  ) async {
    final socket = await RawDatagramSocket.bind(address, 0);
    socket.broadcastEnabled = true;
    socket.multicastHops = 4;
    socket.readEventsEnabled = true;
    try {
      socket.joinMulticast(InternetAddress(multicastAddress));
    } catch (error) {
      log.add('Join multicast on ${address.address} failed: $error');
    }
    log.add('Socket ${address.address}:${socket.port} ready');
    return socket;
  }

  void _sendSearch(
    RawDatagramSocket socket,
    String searchTarget,
    InternetAddress destination,
    String hostHeader,
    List<String> log,
  ) {
    final payload = utf8.encode(buildMSearch(searchTarget, hostHeader));
    try {
      socket.send(payload, destination, multicastPort);
    } catch (error) {
      log.add(
        'M-SEARCH $searchTarget to ${destination.address} failed on port ${socket.port}: $error',
      );
    }
  }

  Future<DlnaDeviceInfo> _fetchDevice(String location, List<String> log) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.getUrl(Uri.parse(location));
      final response = await request.close().timeout(const Duration(seconds: 4));
      final xml = await utf8.decodeStream(response);
      log.add('Fetched $location (${response.statusCode})');
      return parseDeviceDescription(location, xml);
    } catch (error) {
      log.add('Fetch $location failed: $error');
      return DlnaDeviceInfo(
        location: location,
        friendlyName: location,
        deviceType: '',
        manufacturer: '',
        modelName: '',
        modelNumber: '',
        udn: '',
        services: const [],
        rawXml: '',
        fetchError: error.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }
}

String buildMSearch(String searchTarget, String hostHeader) {
  return 'M-SEARCH * HTTP/1.1\r\n'
      'HOST: $hostHeader:${DlnaDiscovery.multicastPort}\r\n'
      'MAN: "ssdp:discover"\r\n'
      'MX: 3\r\n'
      'ST: $searchTarget\r\n'
      'USER-AGENT: iPad UPnP/1.1 videoipad/1.0\r\n'
      '\r\n';
}

Map<String, String> parseSsdpHeaders(String raw) {
  final headers = <String, String>{};
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    final index = line.indexOf(':');
    if (index <= 0) {
      continue;
    }
    headers[line.substring(0, index).trim().toLowerCase()] =
        line.substring(index + 1).trim();
  }
  return headers;
}

DlnaDeviceInfo parseDeviceDescription(String location, String xml) {
  final document = XmlDocument.parse(xml);
  String text(String name) {
    final elements = document.findAllElements(name);
    if (elements.isEmpty) {
      return '';
    }
    return elements.first.innerText.trim();
  }

  final services = document.findAllElements('service').map((service) {
    String child(String name) {
      final match = service.findElements(name);
      if (match.isEmpty) {
        return '';
      }
      return match.first.innerText.trim();
    }

    return DlnaServiceInfo(
      serviceType: child('serviceType'),
      serviceId: child('serviceId'),
      controlUrl: child('controlURL'),
    );
  }).toList();

  return DlnaDeviceInfo(
    location: location,
    friendlyName: text('friendlyName'),
    deviceType: text('deviceType'),
    manufacturer: text('manufacturer'),
    modelName: text('modelName'),
    modelNumber: text('modelNumber'),
    udn: text('UDN'),
    services: services,
    rawXml: xml,
  );
}
