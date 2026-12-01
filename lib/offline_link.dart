
import 'offline_link_platform_interface.dart';

class OfflineLink {
  Future<String?> getPlatformVersion() {
    return OfflineLinkPlatform.instance.getPlatformVersion();
  }
}
