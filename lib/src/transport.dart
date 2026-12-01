/// A way for two phones to reach each other without the internet.
///
/// When you don't name one, [OfflineLink] tries them in the order they're
/// declared here: fastest first, most compatible last.
enum Transport {
  /// Wi-Fi Aware (Neighbor Awareness Networking). Fast and direct, no router
  /// needed. Android 10+ on hardware that supports it; iOS 26+ is
  /// experimental.
  aware,

  /// Both phones on the same Wi-Fi network or hotspot, found over Bonjour /
  /// DNS-SD. Works everywhere, including iPhone to Android.
  lan,

  /// Bluetooth Low Energy. Slow (tens of KB/s) but works between almost any
  /// two phones, iPhone and Android included.
  ble,
}

/// Whether a [Transport] can be used on this device right now.
enum TransportStatus {
  /// Ready to advertise, discover and connect.
  available,

  /// The OS supports it, but the user hasn't granted the permission yet. Call
  /// `OfflineLink.requestPermissions`.
  needsPermission,

  /// Supported but switched off, for example Wi-Fi or Bluetooth is off.
  disabled,

  /// This device or OS version can't do it at all.
  unsupported,
}

/// A [TransportStatus] plus a human-readable reason when it isn't available.
class TransportSupport {
  /// Creates a support result.
  const TransportSupport(this.status, [this.reason]);

  /// Parses the map the native side sends.
  factory TransportSupport.fromMap(Map<Object?, Object?> map) {
    final name = map['status'] as String?;
    final status = TransportStatus.values.firstWhere(
      (s) => s.name == name,
      orElse: () => TransportStatus.unsupported,
    );
    return TransportSupport(status, map['reason'] as String?);
  }

  /// Whether the transport can be used now.
  final TransportStatus status;

  /// Why it can't be used, for example "Needs Android 10 or newer". Null when
  /// [status] is [TransportStatus.available].
  final String? reason;

  /// Shorthand for `status == TransportStatus.available`.
  bool get isAvailable => status == TransportStatus.available;

  @override
  bool operator ==(Object other) =>
      other is TransportSupport &&
      other.status == status &&
      other.reason == reason;

  @override
  int get hashCode => Object.hash(status, reason);

  @override
  String toString() =>
      reason == null ? status.name : '${status.name} ($reason)';
}
