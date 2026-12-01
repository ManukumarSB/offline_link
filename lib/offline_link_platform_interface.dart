import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'offline_link_method_channel.dart';

abstract class OfflineLinkPlatform extends PlatformInterface {
  /// Constructs a OfflineLinkPlatform.
  OfflineLinkPlatform() : super(token: _token);

  static final Object _token = Object();

  static OfflineLinkPlatform _instance = MethodChannelOfflineLink();

  /// The default instance of [OfflineLinkPlatform] to use.
  ///
  /// Defaults to [MethodChannelOfflineLink].
  static OfflineLinkPlatform get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [OfflineLinkPlatform] when
  /// they register themselves.
  static set instance(OfflineLinkPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<String?> getPlatformVersion() {
    throw UnimplementedError('platformVersion() has not been implemented.');
  }
}
