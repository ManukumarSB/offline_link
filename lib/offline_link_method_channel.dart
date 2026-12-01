import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'offline_link_platform_interface.dart';

/// An implementation of [OfflineLinkPlatform] that uses method channels.
class MethodChannelOfflineLink extends OfflineLinkPlatform {
  /// The method channel used to interact with the native platform.
  @visibleForTesting
  final methodChannel = const MethodChannel('offline_link');

  @override
  Future<String?> getPlatformVersion() async {
    final version = await methodChannel.invokeMethod<String>('getPlatformVersion');
    return version;
  }
}
