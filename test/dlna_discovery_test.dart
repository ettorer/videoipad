import 'package:flutter_test/flutter_test.dart';
import 'package:videoipad/dlna_discovery.dart';

void main() {
  test('SSDP headers are parsed case-insensitively', () {
    const raw = 'HTTP/1.1 200 OK\r\n'
        'LOCATION: http://192.168.1.1:8200/rootDesc.xml\r\n'
        'ST: urn:schemas-upnp-org:device:MediaServer:1\r\n'
        'USN: uuid:demo::upnp:rootdevice\r\n';
    final headers = parseSsdpHeaders(raw);
    expect(headers['location'], 'http://192.168.1.1:8200/rootDesc.xml');
    expect(headers['st'], 'urn:schemas-upnp-org:device:MediaServer:1');
  });

  test('device description exposes media server services', () {
    const xml = '''
<root>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>
    <friendlyName>Modem DLNA</friendlyName>
    <manufacturer>Example</manufacturer>
    <modelName>Router</modelName>
    <UDN>uuid:demo</UDN>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:ContentDirectory</serviceId>
        <controlURL>/ctl/ContentDir</controlURL>
      </service>
    </serviceList>
  </device>
</root>
''';
    final device = parseDeviceDescription('http://192.168.1.1:8200/rootDesc.xml', xml);
    expect(device.friendlyName, 'Modem DLNA');
    expect(device.isMediaServer, isTrue);
    expect(device.services.single.controlUrl, '/ctl/ContentDir');
  });

  test('unicast M-SEARCH names the modem address', () {
    final payload = buildMSearch('ssdp:all', DlnaDiscovery.knownHost);
    expect(payload, contains('HOST: 192.168.1.254:1900'));
    expect(payload, contains('ST: ssdp:all'));
  });
}
