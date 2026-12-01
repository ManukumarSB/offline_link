import 'package:flutter_test/flutter_test.dart';
import 'package:offline_link/offline_link.dart';
import 'package:offline_link/offline_link_platform_interface.dart';
import 'package:offline_link/offline_link_method_channel.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class MockOfflineLinkPlatform
    with MockPlatformInterfaceMixin
    implements OfflineLinkPlatform {

  @override
  Future<String?> getPlatformVersion() => Future.value('42');
}

void main() {
  final OfflineLinkPlatform initialPlatform = OfflineLinkPlatform.instance;

  test('$MethodChannelOfflineLink is the default instance', () {
    expect(initialPlatform, isInstanceOf<MethodChannelOfflineLink>());
  });

  test('getPlatformVersion', () async {
    OfflineLink offlineLinkPlugin = OfflineLink();
    MockOfflineLinkPlatform fakePlatform = MockOfflineLinkPlatform();
    OfflineLinkPlatform.instance = fakePlatform;

    expect(await offlineLinkPlugin.getPlatformVersion(), '42');
  });
}
