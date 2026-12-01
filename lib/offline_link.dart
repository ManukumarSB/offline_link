/// Connect nearby phones with no internet over Wi-Fi Aware, the local
/// network or Bluetooth LE, behind one API.
library;

export 'src/connection.dart' show OfflineLinkException, Peer, PeerConnection;
export 'src/offline_link.dart' show OfflineLink;
export 'src/transport.dart' show Transport, TransportStatus, TransportSupport;
