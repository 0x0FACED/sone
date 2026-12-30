import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:developer' show log;
import 'dart:io';
import 'dart:math' hide log;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'lan_sync_oplog.dart';
import 'lan_transfer.dart';

/// Protocol version announced over UDP and negotiated on the sync TCP port.
const int kLanSyncProtocolVersion = 1;

/// Default UDP broadcast port used for LAN peer discovery.
const int kDefaultLanSyncDiscoveryPort = 47831;

/// Maximum number of audio signatures in one LAN metadata repair request.
const int kMaxLanMetadataRepairSignatures = 256;

const int _maxAnnouncementBytes = 1024;
const int _maxControlBytes = 64 * 1024;
const int _maxDisplayNameLength = 64;
const int _maxDeviceIdLength = 64;
const int _maxPlatformLength = 24;
const int _maxDigestLength = 64;
const int _maxPendingPeers = 8;

const _magic = [0x53, 0x4f, 0x4e, 0x45]; // SONE
const _msgProbeReq = 0x10;
const _msgProbeRes = 0x11;
const _msgPairReq = 0x20;
const _msgPairRes = 0x21;
const _msgPairDecision = 0x22;
const _msgAuthReq = 0x30;
const _msgAuthRes = 0x31;
const _msgAuthProof = 0x32;
const _msgSyncReq = 0x40;
const _msgSyncRes = 0x41;
const _msgSyncProof = 0x42;
const _msgSyncFrame = 0x43;
const _msgMediaReq = 0x50;
const _msgMediaRes = 0x51;
const _msgMediaProof = 0x52;
const _msgDropReq = 0x60;
const _msgDropDecision = 0x61;
const _msgDropAck = 0x62;

const _maxSyncPayloadBytes = 4 * 1024 * 1024;
const _maxMetadataFieldLength = 1024;
const _metadataRequestField = 'metadataRequest';
const _metadataReplyField = 'metadataReply';
const _maxDropFileBytes = 512 * 1024 * 1024; // 512 MB cap
const _dropChunkBytes = 64 * 1024;
final _syncCipher = Chacha20.poly1305Aead();

const _keyBytes = 32;
const _challengeBytes = 32;
const _proofBytes = 32;
const _pairDecisionReject = 0;
const _pairDecisionAccept = 1;

const _defaultBroadcastInterval = Duration(seconds: 4);
const _defaultPeerTtl = Duration(seconds: 20);
const _defaultConnectTimeout = Duration(seconds: 2);
const _defaultControlTimeout = Duration(seconds: 6);
const _defaultPairingConfirmTimeout = Duration(minutes: 2);

final _random = Random.secure();
final _hmac = Hmac.sha256();
final _x25519 = X25519();
final _pairHkdf = Hkdf(hmac: _hmac, outputLength: _keyBytes + 4);
final _sessionHkdf = Hkdf(hmac: _hmac, outputLength: 3 * _keyBytes);
final _pairInfo = ascii.encode('sone-sync/v1 pair');
final _pairInitProofRole = ascii.encode('sone-sync/v1 pair-init');
final _pairRespProofRole = ascii.encode('sone-sync/v1 pair-resp');
final _sessionInfo = ascii.encode('sone-sync/v1 session');
final _authClientRole = [1];
final _authServerRole = [2];
final _deviceIdPattern = RegExp(r'^[a-zA-Z0-9_-]{8,64}$');
final _platformPattern = RegExp(r'^[a-z0-9_-]{1,24}$');
// Stored audio signatures are payload length followed by two lowercase hashes.
final _audioSignaturePattern = RegExp(
  r'[0-9]{1,19}:[0-9a-f]{1,14}:[0-9a-f]{1,14}',
);

/// Generates a random persistent device identifier (32 lowercase hex chars).
String generateSyncDeviceId() {
  final bytes = Uint8List(16);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = _random.nextInt(256);
  }
  final buffer = StringBuffer();
  for (final byte in bytes) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Returns the current host platform identifier used in LAN announcements.
String currentSyncPlatform() {
  if (Platform.isAndroid) return 'android';
  if (Platform.isIOS) return 'ios';
  if (Platform.isMacOS) return 'macos';
  if (Platform.isWindows) return 'windows';
  if (Platform.isLinux) return 'linux';
  return 'unknown';
}

/// Default human-readable display name for this device.
String defaultSyncDisplayName() {
  try {
    final host = Platform.localHostname.trim();
    if (host.isNotEmpty && host.toLowerCase() != 'localhost') {
      return _sanitizeName(host);
    }
  } catch (_) {
    // Fall back to platform name below.
  }
  return 'Sone (${currentSyncPlatform()})';
}

/// Formats a 6-digit pairing verification code for display (e.g. `123 456`).
String formatPairingCode(String code) {
  final digits = code.replaceAll(RegExp(r'\s+'), '');
  if (digits.length != 6) return digits;
  return '${digits.substring(0, 3)} ${digits.substring(3)}';
}

/// Checks whether [address] is a private/link-local IPv4 LAN address.
bool isLanSyncAddress(InternetAddress address, {bool allowLoopback = false}) {
  if (address.type != InternetAddressType.IPv4) return false;
  final bytes = address.rawAddress;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      (bytes[0] == 169 && bytes[1] == 254) ||
      (allowLoopback && address.isLoopback);
}

/// Lists local private IPv4 addresses suitable for LAN sync connections.
Future<List<InternetAddress>> localLanIpv4Addresses() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLinkLocal: true,
  );
  final addresses = <InternetAddress>{
    for (final interface in interfaces)
      for (final address in interface.addresses)
        if (isLanSyncAddress(address)) address,
  };
  return [
    ...addresses.where((a) => !a.isLinkLocal),
    ...addresses.where((a) => a.isLinkLocal),
  ];
}

/// Parses a `host:port` string for manual direct-endpoint probing.
({String host, int port})? parseSyncEndpoint(
  String input, {
  bool allowLoopback = false,
}) {
  final trimmed = input.trim();
  final colon = trimmed.lastIndexOf(':');
  if (colon <= 0 || colon >= trimmed.length - 1) return null;
  final host = trimmed.substring(0, colon).trim();
  final portText = trimmed.substring(colon + 1).trim();
  final port = int.tryParse(portText);
  if (port == null || port < 1024 || port > 65535 || '$port' != portText) {
    return null;
  }
  final address = InternetAddress.tryParse(host);
  if (address == null ||
      !isLanSyncAddress(address, allowLoopback: allowLoopback)) {
    return null;
  }
  return (host: address.address, port: port);
}

String _sanitizeName(String value) {
  final cleaned = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  if (cleaned.isEmpty) return 'Sone device';
  if (cleaned.length <= _maxDisplayNameLength) return cleaned;
  return cleaned.substring(0, _maxDisplayNameLength);
}

/// Minimal public payload announced over UDP broadcast.
/// Never carries secrets or library contents.
final class SyncAnnouncement {
  const SyncAnnouncement({
    required this.deviceId,
    required this.displayName,
    required this.platform,
    required this.port,
    this.protocolVersion = kLanSyncProtocolVersion,
    this.vectorDigest = '',
    this.mediaDigest = '',
  });

  final String deviceId;
  final String displayName;
  final String platform;
  final int port;
  final int protocolVersion;
  final String vectorDigest;
  final String mediaDigest;

  Uint8List encode() {
    final map = <String, Object>{
      'type': 'sone-sync-announce',
      'v': protocolVersion,
      'id': deviceId,
      'name': _sanitizeName(displayName),
      'plat': platform,
      'port': port,
      'vv': vectorDigest.length <= _maxDigestLength
          ? vectorDigest
          : vectorDigest.substring(0, _maxDigestLength),
      'md': mediaDigest.length <= _maxDigestLength
          ? mediaDigest
          : mediaDigest.substring(0, _maxDigestLength),
    };
    final bytes = utf8.encode(jsonEncode(map));
    if (bytes.length > _maxAnnouncementBytes) {
      throw const LanSyncException('Sync announcement exceeds size limit.');
    }
    return Uint8List.fromList(bytes);
  }

  static SyncAnnouncement? tryDecode(List<int> bytes) {
    if (bytes.isEmpty || bytes.length > _maxAnnouncementBytes) return null;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['type'] != 'sone-sync-announce') return null;
      final version = decoded['v'];
      final id = decoded['id'];
      final name = decoded['name'];
      final plat = decoded['plat'];
      final port = decoded['port'];
      final digest = decoded['vv'] ?? '';
      final mediaDigest = decoded['md'] ?? '';
      if (version is! int || version != kLanSyncProtocolVersion) return null;
      if (id is! String ||
          id.length > _maxDeviceIdLength ||
          !_deviceIdPattern.hasMatch(id)) {
        return null;
      }
      if (name is! String) return null;
      if (plat is! String ||
          plat.length > _maxPlatformLength ||
          !_platformPattern.hasMatch(plat)) {
        return null;
      }
      if (port is! int || port < 1024 || port > 65535) return null;
      if (digest is! String || digest.length > _maxDigestLength) return null;
      if (mediaDigest is! String || mediaDigest.length > _maxDigestLength) {
        return null;
      }
      return SyncAnnouncement(
        deviceId: id,
        displayName: _sanitizeName(name),
        platform: plat,
        port: port,
        protocolVersion: version,
        vectorDigest: digest,
        mediaDigest: mediaDigest,
      );
    } on FormatException {
      return null;
    }
  }
}

/// An unpaired or live device seen on the local network.
final class DiscoveredSyncPeer {
  const DiscoveredSyncPeer({
    required this.deviceId,
    required this.displayName,
    required this.platform,
    required this.host,
    required this.port,
    required this.protocolVersion,
    required this.vectorDigest,
    this.mediaDigest = '',
    required this.lastSeenAt,
  });

  final String deviceId;
  final String displayName;
  final String platform;
  final String host;
  final int port;
  final int protocolVersion;
  final String vectorDigest;
  final String mediaDigest;
  final int lastSeenAt;

  String get endpoint => '$host:$port';

  DiscoveredSyncPeer copyWith({
    String? displayName,
    String? platform,
    String? host,
    int? port,
    int? protocolVersion,
    String? vectorDigest,
    String? mediaDigest,
    int? lastSeenAt,
  }) => DiscoveredSyncPeer(
    deviceId: deviceId,
    displayName: displayName ?? this.displayName,
    platform: platform ?? this.platform,
    host: host ?? this.host,
    port: port ?? this.port,
    protocolVersion: protocolVersion ?? this.protocolVersion,
    vectorDigest: vectorDigest ?? this.vectorDigest,
    mediaDigest: mediaDigest ?? this.mediaDigest,
    lastSeenAt: lastSeenAt ?? this.lastSeenAt,
  );
}

/// Persisted paired device record.
///
/// [peerKeyBase64] is a 256-bit shared secret derived during one-time pairing.
/// It is intentionally excluded from [toString].
final class SyncPeer {
  const SyncPeer({
    required this.deviceId,
    required this.displayName,
    required this.platform,
    required this.lastHost,
    required this.lastPort,
    required this.peerKeyBase64,
    required this.syncEnabled,
    required this.pairedAt,
    required this.lastSeenAt,
  });

  final String deviceId;
  final String displayName;
  final String platform;
  final String lastHost;
  final int lastPort;
  final String peerKeyBase64;
  final bool syncEnabled;
  final int pairedAt;
  final int lastSeenAt;

  bool get hasEndpoint => lastHost.isNotEmpty && lastPort > 0;
  String get endpoint => hasEndpoint ? '$lastHost:$lastPort' : '';

  SyncPeer copyWith({
    String? displayName,
    String? platform,
    String? lastHost,
    int? lastPort,
    String? peerKeyBase64,
    bool? syncEnabled,
    int? pairedAt,
    int? lastSeenAt,
  }) => SyncPeer(
    deviceId: deviceId,
    displayName: displayName ?? this.displayName,
    platform: platform ?? this.platform,
    lastHost: lastHost ?? this.lastHost,
    lastPort: lastPort ?? this.lastPort,
    peerKeyBase64: peerKeyBase64 ?? this.peerKeyBase64,
    syncEnabled: syncEnabled ?? this.syncEnabled,
    pairedAt: pairedAt ?? this.pairedAt,
    lastSeenAt: lastSeenAt ?? this.lastSeenAt,
  );

  @override
  String toString() =>
      'SyncPeer(id=$deviceId, name=$displayName, platform=$platform, '
      'endpoint=$endpoint, syncEnabled=$syncEnabled)';
}

/// Pairing confirmation challenge shown on both devices.
final class SyncPairingRequest {
  const SyncPairingRequest({
    required this.deviceId,
    required this.displayName,
    required this.platform,
    required this.host,
    required this.port,
    required this.verificationCode,
    required this.incoming,
  });

  final String deviceId;
  final String displayName;
  final String platform;
  final String host;
  final int port;
  final String verificationCode;
  final bool incoming;
}

/// User-facing error surfaced by [LanSyncService].
final class LanSyncException implements Exception {
  const LanSyncException(this.message);
  final String message;

  @override
  String toString() => message;
}

typedef SyncPairingConfirm = Future<bool> Function(SyncPairingRequest request);
typedef SyncPeerLookup = SyncPeer? Function(String deviceId);
typedef SyncPeerPaired = void Function(SyncPeer peer);
typedef SyncPeerSeen =
    void Function(
      String deviceId,
      String displayName,
      String platform,
      String host,
      int port,
      int seenAt,
    );

/// Incoming single-track LAN drop offer awaiting user accept/reject.
final class IncomingTrackOffer {
  const IncomingTrackOffer({
    required this.senderDeviceId,
    required this.senderName,
    required this.senderPlatform,
    required this.host,
    required this.fileName,
    required this.title,
    required this.artist,
    required this.sizeBytes,
  });

  final String senderDeviceId;
  final String senderName;
  final String senderPlatform;
  final String host;
  final String fileName;
  final String title;
  final String artist;
  final int sizeBytes;
}

/// Sanitizes an incoming filename so path traversal is impossible.
String sanitizeDropFileName(String raw) {
  var name = raw.replaceAll('\\', '/');
  final slash = name.lastIndexOf('/');
  if (slash >= 0) name = name.substring(slash + 1);
  name = name
      .replaceAll(RegExp(r'[\x00-\x1f\x7f<>:"|?*]'), '_')
      .replaceAll('..', '_')
      .trim();
  if (name.isEmpty || name == '.' || name == '_') return 'track.mp3';
  if (name.length > 160) {
    final dot = name.lastIndexOf('.');
    if (dot > 0 && name.length - dot <= 12) {
      final ext = name.substring(dot);
      return '${name.substring(0, 160 - ext.length)}$ext';
    }
    return name.substring(0, 160);
  }
  return name;
}

typedef SyncTrackOfferConfirm = Future<bool> Function(IncomingTrackOffer offer);
typedef SyncTrackReceived = Future<void> Function(String savedPath);
typedef SyncReceiveDirectoryProvider = Future<Directory> Function();

typedef SyncMediaExport =
    ({Stream<List<int>> head, Stream<List<int>> Function(Uint8List) tail})
    Function(Set<String>? trackPaths);

/// Continuous LAN discovery, direct-endpoint TCP probing, and one-time pairing
/// using ephemeral X25519 + HKDF-SHA-256 + 6-digit SAS confirmation.
final class LanSyncService {
  LanSyncService({
    required this.deviceId,
    required this.displayName,
    required this.platform,
    this.discoveryPort = kDefaultLanSyncDiscoveryPort,
    this.loopbackOnly = false,
    this.broadcastInterval = _defaultBroadcastInterval,
    this.peerTtl = _defaultPeerTtl,
    this.vectorDigestProvider,
    this.mediaDigestProvider,
    this.peerLookup,
    this.onIncomingPairing,
    this.onPeerPaired,
    this.onPeerSeen,
    this.onChanged,
  });

  final String deviceId;
  String displayName;
  final String platform;
  final int discoveryPort;
  final bool loopbackOnly;
  final Duration broadcastInterval;
  final Duration peerTtl;
  final String Function()? vectorDigestProvider;
  final String Function()? mediaDigestProvider;
  SyncReplicationEngine? replicationEngine;

  /// Stored audio signatures to request from this peer on the next ops sync.
  List<String> Function(String peerId)? requestedMetadataSignatures;

  /// Looks up title and artist by requested audio signature, never by path.
  Map<String, ({String title, String artist})> Function(Set<String>)?
  lookupTrackMetadata;

  /// Reports a sent batch after ops sync succeeds, even if the peer lacks
  /// metadata to return or doesn't implement metadata repair.
  void Function(
    String peerId,
    Set<String> requested,
    Map<String, ({String title, String artist})> replies,
  )?
  onTrackMetadataReceived;

  SyncMediaExport? mediaExporter;
  LanExchangeReceive? mediaImporter;
  void Function(
    String peerId,
    String peerName,
    bool active, {
    int received,
    int sent,
    bool failed,
  })?
  onIncomingSyncState;
  void Function(String peerId, String peerName, bool active, {bool failed})?
  onIncomingMediaState;
  SyncTrackOfferConfirm? onIncomingTrackOffer;
  SyncTrackReceived? onTrackReceived;
  SyncReceiveDirectoryProvider? receiveDirectoryProvider;
  SyncPeerLookup? peerLookup;
  SyncPairingConfirm? onIncomingPairing;
  SyncPeerPaired? onPeerPaired;
  SyncPeerSeen? onPeerSeen;
  void Function()? onChanged;

  ServerSocket? _tcpServer;
  RawDatagramSocket? _udpSocket;
  Timer? _broadcastTimer;
  Timer? _pruneTimer;
  bool _running = false;
  bool _broadcastAvailable = false;
  int _activePairingCount = 0;
  int _lifecycleGeneration = 0;
  int _dropSeq = 0;

  final Map<String, DiscoveredSyncPeer> _discovered = {};
  final Set<Socket> _pendingSockets = {};
  final Set<String> _reservedDropPaths = {};

  bool get isRunning => _running;
  bool get broadcastAvailable => _broadcastAvailable;
  int get tcpPort => _tcpServer?.port ?? 0;

  List<DiscoveredSyncPeer> get discoveredPeers {
    final list = _discovered.values.toList(growable: false);
    list.sort((a, b) => a.displayName.compareTo(b.displayName));
    return list;
  }

  /// Starts the TCP listener and (when possible) the UDP broadcast socket.
  ///
  /// UDP bind failures are tolerated because direct-endpoint TCP probing still
  /// works on restrictive networks and platforms.
  Future<void> start() async {
    if (_running) return;
    _running = true;
    final gen = ++_lifecycleGeneration;
    final bindAddress = loopbackOnly
        ? InternetAddress.loopbackIPv4
        : InternetAddress.anyIPv4;
    try {
      final server = await ServerSocket.bind(
        bindAddress,
        0,
        backlog: _maxPendingPeers,
      );
      if (gen != _lifecycleGeneration || !_running) {
        try {
          await server.close();
        } catch (_) {}
        return;
      }
      _tcpServer = server;
      server.listen(
        _acceptTcp,
        onError: (Object _) {},
        onDone: () {
          if (_running && gen == _lifecycleGeneration) stop().ignore();
        },
      );
    } catch (_) {
      if (gen == _lifecycleGeneration) _running = false;
      rethrow;
    }

    if (!loopbackOnly && discoveryPort > 0) {
      await _startUdpBroadcast(gen);
    }
    if (gen != _lifecycleGeneration || !_running) return;

    _pruneTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _pruneStalePeers(),
    );
    onChanged?.call();
  }

  Future<void> _startUdpBroadcast(int gen) async {
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      if (gen != _lifecycleGeneration || !_running) {
        socket.close();
        return;
      }
      socket.broadcastEnabled = true;
      _udpSocket = socket;
      _broadcastAvailable = true;
      socket.listen(
        (event) {
          if (event == RawSocketEvent.read && gen == _lifecycleGeneration) {
            _handleUdpRead();
          }
        },
        onError: (Object _) {
          if (gen != _lifecycleGeneration) return;
          _broadcastAvailable = false;
          onChanged?.call();
        },
        onDone: () {
          if (gen != _lifecycleGeneration) return;
          _broadcastAvailable = false;
          onChanged?.call();
        },
      );
      _broadcastTimer = Timer.periodic(broadcastInterval, (_) {
        unawaited(broadcastNow());
      });
      await broadcastNow();
    } on SocketException {
      if (gen == _lifecycleGeneration) {
        _broadcastAvailable = false;
      }
    }
  }

  Future<void> stop() async {
    _lifecycleGeneration++;
    if (!_running && _tcpServer == null && _udpSocket == null) return;
    _running = false;
    _broadcastAvailable = false;
    _broadcastTimer?.cancel();
    _broadcastTimer = null;
    _pruneTimer?.cancel();
    _pruneTimer = null;
    final udp = _udpSocket;
    _udpSocket = null;
    udp?.close();
    for (final socket in _pendingSockets.toList(growable: false)) {
      socket.destroy();
    }
    _pendingSockets.clear();
    final server = _tcpServer;
    _tcpServer = null;
    if (server != null) {
      try {
        await server.close();
      } catch (_) {
        // Ignore shutdown races.
      }
    }
    onChanged?.call();
  }

  /// Sends an immediate UDP broadcast announcement if the socket is active.
  Future<void> broadcastNow() async {
    final socket = _udpSocket;
    final port = tcpPort;
    if (!_running || socket == null || port <= 0 || discoveryPort <= 0) return;
    final payload = SyncAnnouncement(
      deviceId: deviceId,
      displayName: displayName,
      platform: platform,
      port: port,
      vectorDigest: vectorDigestProvider?.call() ?? '',
      mediaDigest: mediaDigestProvider?.call() ?? '',
    ).encode();

    final targets = <InternetAddress>{InternetAddress('255.255.255.255')};
    try {
      for (final addr in await localLanIpv4Addresses()) {
        final raw = addr.rawAddress;
        targets.add(InternetAddress('${raw[0]}.${raw[1]}.${raw[2]}.255'));
      }
    } catch (_) {
      // Stick with 255.255.255.255.
    }

    for (final target in targets) {
      try {
        socket.send(payload, target, discoveryPort);
      } catch (_) {
        // Ignore per-interface broadcast errors (e.g. ENETUNREACH).
      }
    }
  }

  /// Injects or updates a discovered peer (used by tests and manual discovery).
  void _recordDiscoveredPeer(DiscoveredSyncPeer peer) {
    if (peer.deviceId == deviceId) return;
    final existing = _discovered[peer.deviceId];
    final changed =
        existing == null ||
        existing.displayName != peer.displayName ||
        existing.platform != peer.platform ||
        existing.host != peer.host ||
        existing.port != peer.port ||
        existing.vectorDigest != peer.vectorDigest ||
        existing.mediaDigest != peer.mediaDigest;
    _discovered[peer.deviceId] = peer;
    onPeerSeen?.call(
      peer.deviceId,
      peer.displayName,
      peer.platform,
      peer.host,
      peer.port,
      peer.lastSeenAt,
    );
    if (changed) onChanged?.call();
  }

  void _handleUdpRead() {
    final socket = _udpSocket;
    if (socket == null) return;
    while (true) {
      final datagram = socket.receive();
      if (datagram == null) break;
      final address = datagram.address;
      if (!isLanSyncAddress(address, allowLoopback: loopbackOnly)) continue;
      final announcement = SyncAnnouncement.tryDecode(datagram.data);
      if (announcement == null || announcement.deviceId == deviceId) continue;
      final now = DateTime.now().millisecondsSinceEpoch;
      _recordDiscoveredPeer(
        DiscoveredSyncPeer(
          deviceId: announcement.deviceId,
          displayName: announcement.displayName,
          platform: announcement.platform,
          host: address.address,
          port: announcement.port,
          protocolVersion: announcement.protocolVersion,
          vectorDigest: announcement.vectorDigest,
          mediaDigest: announcement.mediaDigest,
          lastSeenAt: now,
        ),
      );
    }
  }

  void _pruneStalePeers() {
    if (_discovered.isEmpty) return;
    final cutoff =
        DateTime.now().millisecondsSinceEpoch - peerTtl.inMilliseconds;
    final before = _discovered.length;
    _discovered.removeWhere((_, peer) => peer.lastSeenAt < cutoff);
    if (_discovered.length != before) {
      onChanged?.call();
    }
  }

  /// Directly probes a peer over TCP (useful when UDP broadcasts are dropped).
  Future<DiscoveredSyncPeer> probePeer(String host, int port) async {
    final address = InternetAddress.tryParse(host.trim());
    if (address == null ||
        !isLanSyncAddress(address, allowLoopback: loopbackOnly)) {
      throw const LanSyncException('Invalid local IPv4 address.');
    }
    if (port < 1024 || port > 65535) {
      throw const LanSyncException('Invalid sync port.');
    }
    Socket? socket;
    try {
      socket = await Socket.connect(
        address,
        port,
        timeout: _defaultConnectTimeout,
      );
      final channel = _SyncChannel(socket);
      await channel.writeJson(_msgProbeReq, {
        'v': kLanSyncProtocolVersion,
        'id': deviceId,
        'name': _sanitizeName(displayName),
        'plat': platform,
        'port': tcpPort,
        'vv': vectorDigestProvider?.call() ?? '',
        'md': mediaDigestProvider?.call() ?? '',
      });
      final response = await channel.readJson(_msgProbeRes);
      final peer = _peerFromMap(response, host: address.address);
      if (peer == null || peer.deviceId == deviceId) {
        throw const LanSyncException('Invalid sync peer response.');
      }
      _recordDiscoveredPeer(peer);
      return peer;
    } on LanSyncException {
      rethrow;
    } on SocketException {
      throw const LanSyncException('Could not reach peer.');
    } on TimeoutException {
      throw const LanSyncException('Peer probe timed out.');
    } finally {
      socket?.destroy();
    }
  }

  /// Completes a one-time pairing handshake with [host]:[port].
  ///
  /// Both sides derive a shared 256-bit `peerKey` and a 6-digit verification
  /// code via ephemeral X25519 + HKDF-SHA-256. The peer is returned and stored
  /// only if both users confirm and both HMAC proofs match.
  Future<SyncPeer> pairWithPeer({
    required String host,
    required int port,
    required SyncPairingConfirm onConfirm,
  }) async {
    final address = InternetAddress.tryParse(host.trim());
    if (address == null ||
        !isLanSyncAddress(address, allowLoopback: loopbackOnly)) {
      throw const LanSyncException('Invalid local IPv4 address.');
    }
    if (port < 1024 || port > 65535) {
      throw const LanSyncException('Invalid sync port.');
    }
    Socket? socket;
    SecretKeyData? peerKey;
    try {
      socket = await Socket.connect(
        address,
        port,
        timeout: _defaultConnectTimeout,
      );
      final channel = _SyncChannel(socket);
      final localPair = await _x25519.newKeyPair();
      final localPublic = await localPair.extractPublicKey();
      final initPubBytes = Uint8List.fromList(localPublic.bytes);

      await channel.writeJson(_msgPairReq, {
        'v': kLanSyncProtocolVersion,
        'id': deviceId,
        'name': _sanitizeName(displayName),
        'plat': platform,
        'port': tcpPort,
        'vv': vectorDigestProvider?.call() ?? '',
        'md': mediaDigestProvider?.call() ?? '',
        'pub': base64Url.encode(initPubBytes),
      });

      final response = await channel.readJson(_msgPairRes);
      final remote = _peerFromMap(response, host: address.address);
      final respPubB64 = response['pub'];
      if (remote == null ||
          remote.deviceId == deviceId ||
          respPubB64 is! String) {
        throw const LanSyncException('Invalid pairing response.');
      }
      final respPubBytes = base64Url.decode(respPubB64);
      if (respPubBytes.length != 32) {
        throw const LanSyncException('Invalid pairing key.');
      }

      final derived = await _derivePairSecret(
        localPair: localPair,
        remotePublicBytes: respPubBytes,
        initPubBytes: initPubBytes,
        respPubBytes: respPubBytes,
      );
      peerKey = derived.peerKey;

      final accepted = await onConfirm(
        SyncPairingRequest(
          deviceId: remote.deviceId,
          displayName: remote.displayName,
          platform: remote.platform,
          host: remote.host,
          port: remote.port,
          verificationCode: derived.verificationCode,
          incoming: false,
        ),
      );
      if (!accepted) {
        await channel.writeDecision(_msgPairDecision, _pairDecisionReject);
        throw const LanSyncException('Pairing cancelled.');
      }

      final transcript = _pairTranscript(
        initId: deviceId,
        respId: remote.deviceId,
        initPub: initPubBytes,
        respPub: respPubBytes,
      );
      final myProof = await _hmac.calculateMac([
        ..._pairInitProofRole,
        ...transcript,
      ], secretKey: peerKey);
      await channel.writeDecision(
        _msgPairDecision,
        _pairDecisionAccept,
        myProof.bytes,
      );

      final peerDecision = await channel.readDecision(
        _msgPairDecision,
        timeout: _defaultPairingConfirmTimeout,
      );
      if (!peerDecision.accepted) {
        throw const LanSyncException('Pairing rejected by peer.');
      }
      final expectedPeerProof = await _hmac.calculateMac([
        ..._pairRespProofRole,
        ...transcript,
      ], secretKey: peerKey);
      if (expectedPeerProof != Mac(peerDecision.proof)) {
        throw const LanSyncException('Pairing verification failed.');
      }

      final now = DateTime.now().millisecondsSinceEpoch;
      final paired = SyncPeer(
        deviceId: remote.deviceId,
        displayName: remote.displayName,
        platform: remote.platform,
        lastHost: remote.host,
        lastPort: remote.port,
        peerKeyBase64: base64Url.encode(peerKey.bytes),
        syncEnabled: true,
        pairedAt: now,
        lastSeenAt: now,
      );
      _recordDiscoveredPeer(remote.copyWith(lastSeenAt: now));
      onPeerPaired?.call(paired);
      onChanged?.call();
      return paired;
    } on LanSyncException {
      rethrow;
    } on SocketException {
      throw const LanSyncException('Could not connect to peer for pairing.');
    } on TimeoutException {
      throw const LanSyncException('Pairing timed out.');
    } on FormatException {
      throw const LanSyncException('Invalid pairing payload.');
    } finally {
      peerKey?.destroy();
      socket?.destroy();
    }
  }

  /// Offers a single local audio file to a nearby device (paired or unpaired).
  ///
  /// The file bytes are streamed only after the receiver explicitly accepts.
  Future<bool> sendTrackToDevice({
    required String host,
    required int port,
    required String filePath,
    required String title,
    required String artist,
  }) async {
    final address = InternetAddress.tryParse(host.trim());
    if (address == null ||
        !isLanSyncAddress(address, allowLoopback: loopbackOnly)) {
      throw const LanSyncException('Invalid local IPv4 address.');
    }
    if (port < 1024 || port > 65535) {
      throw const LanSyncException('Invalid target port.');
    }
    final file = File(filePath);
    if (!await file.exists()) {
      throw const LanSyncException('Track file does not exist.');
    }
    final size = await file.length();
    if (size <= 0 || size > _maxDropFileBytes) {
      throw const LanSyncException('Track file size is unsupported.');
    }
    final fileName = sanitizeDropFileName(filePath);

    Socket? socket;
    try {
      socket = await Socket.connect(
        address,
        port,
        timeout: _defaultConnectTimeout,
      );
      final channel = _SyncChannel(socket);
      await channel.writeJson(_msgDropReq, {
        'v': kLanSyncProtocolVersion,
        'id': deviceId,
        'name': _sanitizeName(displayName),
        'plat': platform,
        'file': fileName,
        'title': _sanitizeName(title.isNotEmpty ? title : fileName),
        'artist': _sanitizeName(artist),
        'size': size,
      });

      final decision = await channel.readDecision(
        _msgDropDecision,
        timeout: _defaultPairingConfirmTimeout,
        requireProof: false,
      );
      if (!decision.accepted) {
        return false;
      }

      await for (final chunk in file.openRead()) {
        for (var offset = 0; offset < chunk.length; offset += _dropChunkBytes) {
          final end = min(offset + _dropChunkBytes, chunk.length);
          socket.add(
            offset == 0 && end == chunk.length
                ? chunk
                : chunk.sublist(offset, end),
          );
        }
        await socket.flush();
      }

      final ack = await channel.readJson(_msgDropAck);
      return ack['ok'] == true;
    } on LanSyncException {
      rethrow;
    } on SocketException {
      throw const LanSyncException('Could not send track to device.');
    } on TimeoutException {
      throw const LanSyncException('Track send timed out.');
    } finally {
      socket?.destroy();
    }
  }

  Future<void> _handleIncomingTrackDrop(
    _SyncChannel channel,
    InternetAddress remote,
    int bodyLength,
  ) async {
    final confirm = onIncomingTrackOffer;
    final getDir = receiveDirectoryProvider;
    if (confirm == null || getDir == null) {
      await channel.writeDecision(_msgDropDecision, _pairDecisionReject);
      return;
    }
    File? tempFile;
    IOSink? sink;
    String? reservedDropKey;
    try {
      final req = await channel.readJsonBody(bodyLength);
      final version = req['v'];
      final senderId = req['id'];
      final senderName = req['name'];
      final senderPlat = req['plat'];
      final rawFile = req['file'];
      final title = req['title'];
      final artist = req['artist'];
      final size = req['size'];
      if (version != kLanSyncProtocolVersion ||
          senderId is! String ||
          senderId == deviceId ||
          senderName is! String ||
          senderPlat is! String ||
          rawFile is! String ||
          size is! int ||
          size <= 0 ||
          size > _maxDropFileBytes) {
        await channel.writeDecision(_msgDropDecision, _pairDecisionReject);
        return;
      }
      final fileName = sanitizeDropFileName(rawFile);
      final accepted = await confirm(
        IncomingTrackOffer(
          senderDeviceId: senderId,
          senderName: _sanitizeName(senderName),
          senderPlatform: senderPlat,
          host: remote.address,
          fileName: fileName,
          title: title is String ? _sanitizeName(title) : fileName,
          artist: artist is String ? _sanitizeName(artist) : '',
          sizeBytes: size,
        ),
      );
      if (!accepted) {
        await channel.writeDecision(_msgDropDecision, _pairDecisionReject);
        return;
      }

      final targetDir = await getDir();
      await targetDir.create(recursive: true);
      final targetPath = _reserveDropPath(targetDir, fileName);
      reservedDropKey = targetPath.toLowerCase();
      final sep = Platform.pathSeparator;
      tempFile = File(
        '${targetDir.path}$sep.sone-drop-${DateTime.now().microsecondsSinceEpoch}-${_dropSeq++}.part',
      );
      sink = tempFile.openWrite();

      await channel.writeDecision(_msgDropDecision, _pairDecisionAccept);

      var received = 0;
      while (received < size) {
        final want = min(_dropChunkBytes, size - received);
        final chunk = await channel._readAtMost(
          want,
          timeout: const Duration(seconds: 30),
        );
        sink.add(chunk);
        received += chunk.length;
      }
      await sink.flush();
      await sink.close();
      sink = null;

      final finalFile = await tempFile.rename(targetPath);
      tempFile = null;
      await onTrackReceived?.call(finalFile.path);
      await channel.writeJson(_msgDropAck, {'ok': true});
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      if (tempFile != null && await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
    } finally {
      if (reservedDropKey != null) {
        _reservedDropPaths.remove(reservedDropKey);
      }
    }
  }

  String _reserveDropPath(Directory dir, String fileName) {
    final sep = Platform.pathSeparator;
    String nextCandidate(String name) => '${dir.path}$sep$name';
    bool isAvailable(String path) =>
        !_reservedDropPaths.contains(path.toLowerCase()) &&
        FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.notFound;

    var candidate = nextCandidate(fileName);
    if (isAvailable(candidate)) {
      _reservedDropPaths.add(candidate.toLowerCase());
      return candidate;
    }
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    final ext = dot > 0 ? fileName.substring(dot) : '';
    var i = 1;
    while (!isAvailable(candidate)) {
      candidate = nextCandidate('$stem ($i)$ext');
      i++;
    }
    _reservedDropPaths.add(candidate.toLowerCase());
    return candidate;
  }

  /// Brokers a one-shot `sone-transfer:2:` delta media transfer with a paired,
  /// sync-enabled peer over an authenticated ChaCha20-Poly1305 control channel.
  ///
  /// The ephemeral transfer code is sent strictly inside the encrypted channel.
  Future<void> pushMediaDeltaToPeer(
    SyncPeer peer, {
    Set<String>? trackPaths,
  }) async {
    final exporter = mediaExporter;
    if (exporter == null || !peer.syncEnabled || !peer.hasEndpoint) {
      throw const LanSyncException('Media sync is unavailable for this peer.');
    }
    final address = InternetAddress.tryParse(peer.lastHost);
    if (address == null ||
        !isLanSyncAddress(address, allowLoopback: loopbackOnly)) {
      throw const LanSyncException('Invalid peer address.');
    }
    SecretKeyData? secret;
    _SessionKeys? keys;
    Socket? socket;
    LanSender? sender;
    try {
      final keyBytes = base64Url.decode(peer.peerKeyBase64);
      if (keyBytes.length != _keyBytes) {
        throw const LanSyncException('Invalid peer key.');
      }
      secret = SecretKeyData(keyBytes, overwriteWhenDestroyed: true);
      socket = await Socket.connect(
        address,
        peer.lastPort,
        timeout: _defaultConnectTimeout,
      );
      final channel = _SyncChannel(socket);
      final clientChallenge = _randomBytes(_challengeBytes);
      await channel.writeJson(_msgMediaReq, {
        'v': kLanSyncProtocolVersion,
        'id': deviceId,
        'c': base64Url.encode(clientChallenge),
      });
      final res = await channel.readJson(_msgMediaRes);
      if (res['id'] != peer.deviceId) {
        throw const LanSyncException('Peer identity mismatch.');
      }
      final serverChallenge = base64Url.decode(res['c'] as String);
      final serverProof = base64Url.decode(res['p'] as String);
      if (serverChallenge.length != _challengeBytes ||
          serverProof.length != _proofBytes) {
        throw const LanSyncException('Invalid media sync challenge.');
      }
      keys = await _deriveSessionKeys(
        secret,
        clientChallenge,
        Uint8List.fromList(serverChallenge),
      );
      final expectedServer = await _hmac.calculateMac(
        _authServerRole,
        secretKey: keys.proof,
      );
      if (expectedServer != Mac(serverProof)) {
        throw const LanSyncException('Peer authentication failed.');
      }
      final clientProof = await _hmac.calculateMac(
        _authClientRole,
        secretKey: keys.proof,
      );
      await channel.writeJson(_msgMediaProof, {
        'p': base64Url.encode(clientProof.bytes),
      });

      final incoming = _EncryptedFrames(channel, keys.toClient);
      final offer = await incoming.readJson();
      final code = offer['code'];
      if (code is! String || code.isEmpty) {
        throw const LanSyncException('Peer declined media transfer.');
      }

      sender = await LanSender.connect(code, allowLoopback: loopbackOnly);
      final delta = exporter(trackPaths);
      await sender.sendExchange(head: delta.head, tail: delta.tail);
    } on LanSyncException {
      rethrow;
    } on SocketException {
      throw const LanSyncException('Could not connect to peer for media sync.');
    } on TimeoutException {
      throw const LanSyncException('Media sync timed out.');
    } on FormatException {
      throw const LanSyncException('Invalid media sync payload.');
    } on FileSystemException {
      throw const LanSyncException(
        'Could not read audio files for media sync.',
      );
    } on StateError catch (e) {
      throw LanSyncException(e.message);
    } on Exception catch (e) {
      throw LanSyncException('$e');
    } finally {
      await sender?.close();
      keys?.destroy();
      secret?.destroy();
      socket?.destroy();
    }
  }

  Future<void> _handleIncomingMedia(
    _SyncChannel channel,
    InternetAddress remote,
    int bodyLength,
  ) async {
    final importer = mediaImporter;
    if (importer == null) return;
    SecretKeyData? secret;
    _SessionKeys? keys;
    LanReceiver? receiver;
    String? activePeerId;
    var activePeerName = '';
    var succeeded = false;
    try {
      final req = await channel.readJsonBody(bodyLength);
      final peerId = req['id'];
      final clientChallengeB64 = req['c'];
      if (peerId is! String || clientChallengeB64 is! String) return;
      final peer = peerLookup?.call(peerId);
      if (peer == null || !peer.syncEnabled) return;
      final clientChallenge = base64Url.decode(clientChallengeB64);
      final keyBytes = base64Url.decode(peer.peerKeyBase64);
      if (clientChallenge.length != _challengeBytes ||
          keyBytes.length != _keyBytes) {
        return;
      }
      secret = SecretKeyData(keyBytes, overwriteWhenDestroyed: true);
      final serverChallenge = _randomBytes(_challengeBytes);
      keys = await _deriveSessionKeys(
        secret,
        Uint8List.fromList(clientChallenge),
        serverChallenge,
      );
      final serverProof = await _hmac.calculateMac(
        _authServerRole,
        secretKey: keys.proof,
      );
      await channel.writeJson(_msgMediaRes, {
        'id': deviceId,
        'c': base64Url.encode(serverChallenge),
        'p': base64Url.encode(serverProof.bytes),
      });
      final proofMsg = await channel.readJson(_msgMediaProof);
      final clientProofB64 = proofMsg['p'];
      if (clientProofB64 is! String) return;
      final expectedClient = await _hmac.calculateMac(
        _authClientRole,
        secretKey: keys.proof,
      );
      if (expectedClient != Mac(base64Url.decode(clientProofB64))) return;

      activePeerId = peer.deviceId;
      activePeerName = peer.displayName;
      onIncomingMediaState?.call(activePeerId, activePeerName, true);

      receiver = await LanReceiver.openExchange(
        receive: importer,
        loopbackOnly: loopbackOnly,
      );
      final outgoing = _EncryptedFrames(channel, keys.toClient);
      await outgoing.writeJson({'code': receiver.code});
      await receiver.done;
      succeeded = true;

      onPeerSeen?.call(
        peer.deviceId,
        peer.displayName,
        peer.platform,
        remote.address,
        peer.lastPort,
        DateTime.now().millisecondsSinceEpoch,
      );
    } catch (_) {
      // Ensure temporary receiver is closed on any failure.
    } finally {
      if (activePeerId != null) {
        onIncomingMediaState?.call(
          activePeerId,
          activePeerName,
          false,
          failed: !succeeded,
        );
      }
      await receiver?.close();
      keys?.destroy();
      secret?.destroy();
    }
  }

  /// Exchanges missing `op_log` operations with a paired, enabled peer over an
  /// authenticated ChaCha20-Poly1305 session derived from its `peerKey`.
  Future<({int received, int sent})> syncWithPeer(SyncPeer peer) async {
    final engine = replicationEngine;
    if (engine == null || !peer.syncEnabled || !peer.hasEndpoint) {
      throw const LanSyncException('Sync is unavailable for this peer.');
    }
    final address = InternetAddress.tryParse(peer.lastHost);
    if (address == null ||
        !isLanSyncAddress(address, allowLoopback: loopbackOnly)) {
      throw const LanSyncException('Invalid peer address.');
    }
    SecretKeyData? secret;
    _SessionKeys? keys;
    Socket? socket;
    try {
      final keyBytes = base64Url.decode(peer.peerKeyBase64);
      if (keyBytes.length != _keyBytes) {
        throw const LanSyncException('Invalid peer key.');
      }
      secret = SecretKeyData(keyBytes, overwriteWhenDestroyed: true);
      socket = await Socket.connect(
        address,
        peer.lastPort,
        timeout: _defaultConnectTimeout,
      );
      final channel = _SyncChannel(socket);
      final clientChallenge = _randomBytes(_challengeBytes);
      await channel.writeJson(_msgSyncReq, {
        'v': kLanSyncProtocolVersion,
        'id': deviceId,
        'c': base64Url.encode(clientChallenge),
      });
      final res = await channel.readJson(_msgSyncRes);
      if (res['id'] != peer.deviceId) {
        throw const LanSyncException('Peer identity mismatch.');
      }
      final serverChallenge = base64Url.decode(res['c'] as String);
      final serverProof = base64Url.decode(res['p'] as String);
      if (serverChallenge.length != _challengeBytes ||
          serverProof.length != _proofBytes) {
        throw const LanSyncException('Invalid sync challenge.');
      }
      keys = await _deriveSessionKeys(
        secret,
        clientChallenge,
        Uint8List.fromList(serverChallenge),
      );
      final expectedServer = await _hmac.calculateMac(
        _authServerRole,
        secretKey: keys.proof,
      );
      if (expectedServer != Mac(serverProof)) {
        throw const LanSyncException('Peer authentication failed.');
      }
      final clientProof = await _hmac.calculateMac(
        _authClientRole,
        secretKey: keys.proof,
      );
      await channel.writeJson(_msgSyncProof, {
        'p': base64Url.encode(clientProof.bytes),
      });

      final outgoing = _EncryptedFrames(channel, keys.toServer);
      final incoming = _EncryptedFrames(channel, keys.toClient);

      // 1. Send our version vector and optional metadata repair request.
      final requested = _metadataRequestFor(peer.deviceId);
      final requestedOnWire = await outgoing.writeJson({
        'vv': engine.versionVector,
        if (requested.isNotEmpty)
          _metadataRequestField: requested.toList(growable: false),
      }, optionalField: _metadataRequestField);

      // 2. Receive peer's version vector + ops we are missing.
      final peerPacket = await incoming.readJson();
      final peerVector = _decodeVector(peerPacket['vv']);
      final incomingOps = _decodeOps(peerPacket['ops']);
      engine.applyRemoteOps(incomingOps);

      // 3. Send ops peer is missing (strictly from our op_log; never echoed).
      final toSend = engine.missingOpsFor(peerVector);
      await outgoing.writeJson({
        'ops': [for (final op in toSend) op.toJson()],
      });

      // 4. Wait for authenticated commit ack.
      final ack = await incoming.readJson();
      if (ack['ok'] != true) {
        throw const LanSyncException('Sync was not acknowledged by peer.');
      }
      if (requestedOnWire) {
        _receiveMetadataReply(
          peer.deviceId,
          requested,
          peerPacket[_metadataReplyField],
        );
      }

      onPeerSeen?.call(
        peer.deviceId,
        peer.displayName,
        peer.platform,
        address.address,
        peer.lastPort,
        DateTime.now().millisecondsSinceEpoch,
      );
      return (received: incomingOps.length, sent: toSend.length);
    } on LanSyncException {
      rethrow;
    } on SocketException {
      throw const LanSyncException('Could not connect to peer for sync.');
    } on TimeoutException {
      throw const LanSyncException('Sync timed out.');
    } on FormatException {
      throw const LanSyncException('Invalid sync payload.');
    } finally {
      keys?.destroy();
      secret?.destroy();
      socket?.destroy();
    }
  }

  Set<String> _metadataRequestFor(String peerId) {
    try {
      return _decodeMetadataSignatures(
        requestedMetadataSignatures?.call(peerId),
      );
    } catch (error, stackTrace) {
      log(
        'Preparing LAN metadata repair request failed.',
        error: error,
        stackTrace: stackTrace,
      );
      return const {};
    }
  }

  Map<String, Map<String, String>> _metadataReplyFor(Object? raw) {
    final lookup = lookupTrackMetadata;
    if (lookup == null) return const {};
    final requested = _decodeMetadataSignatures(raw);
    if (requested.isEmpty) return const {};
    try {
      final metadata = lookup(UnmodifiableSetView(requested));
      final reply = <String, Map<String, String>>{};
      for (final signature in requested) {
        final track = metadata[signature];
        if (track != null && _validMetadataFields(track.title, track.artist)) {
          reply[signature] = {'title': track.title, 'artist': track.artist};
        }
      }
      return reply;
    } catch (error, stackTrace) {
      log(
        'Looking up LAN metadata repair failed.',
        error: error,
        stackTrace: stackTrace,
      );
      return const {};
    }
  }

  void _receiveMetadataReply(
    String peerId,
    Set<String> requested,
    Object? raw,
  ) {
    final receive = onTrackMetadataReceived;
    if (receive == null) return;
    final reply = <String, ({String title, String artist})>{};
    if (raw is Map) {
      for (final signature in requested) {
        if (raw[signature] case {
          'title': final String title,
          'artist': final String artist,
        } when _validMetadataFields(title, artist)) {
          reply[signature] = (title: title, artist: artist);
        }
      }
    }
    try {
      receive(peerId, UnmodifiableSetView(requested), reply);
    } catch (error, stackTrace) {
      log(
        'Applying LAN metadata repair failed.',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Verifies that a paired peer still holds the matching 256-bit `peerKey`
  /// using HKDF-SHA-256 + HMAC-SHA-256 mutual challenge-response.
  Future<bool> verifyPairedPeer(SyncPeer peer) async {
    if (!peer.hasEndpoint) return false;
    final address = InternetAddress.tryParse(peer.lastHost);
    if (address == null ||
        !isLanSyncAddress(address, allowLoopback: loopbackOnly)) {
      return false;
    }
    SecretKeyData? secret;
    SecretKeyData? proofKey;
    Socket? socket;
    try {
      final keyBytes = base64Url.decode(peer.peerKeyBase64);
      if (keyBytes.length != _keyBytes) return false;
      secret = SecretKeyData(keyBytes, overwriteWhenDestroyed: true);
      socket = await Socket.connect(
        address,
        peer.lastPort,
        timeout: _defaultConnectTimeout,
      );
      final channel = _SyncChannel(socket);
      final clientChallenge = _randomBytes(_challengeBytes);
      await channel.writeJson(_msgAuthReq, {
        'v': kLanSyncProtocolVersion,
        'id': deviceId,
        'c': base64Url.encode(clientChallenge),
      });
      final res = await channel.readJson(_msgAuthRes);
      if (res['id'] != peer.deviceId) return false;
      final serverChallengeB64 = res['c'];
      final serverProofB64 = res['p'];
      if (serverChallengeB64 is! String || serverProofB64 is! String) {
        return false;
      }
      final serverChallenge = base64Url.decode(serverChallengeB64);
      final serverProof = base64Url.decode(serverProofB64);
      if (serverChallenge.length != _challengeBytes ||
          serverProof.length != _proofBytes) {
        return false;
      }
      proofKey = await _deriveSessionProofKey(
        secret,
        clientChallenge,
        Uint8List.fromList(serverChallenge),
      );
      final expectedServer = await _hmac.calculateMac(
        _authServerRole,
        secretKey: proofKey,
      );
      if (expectedServer != Mac(serverProof)) return false;
      final clientProof = await _hmac.calculateMac(
        _authClientRole,
        secretKey: proofKey,
      );
      await channel.writeJson(_msgAuthProof, {
        'p': base64Url.encode(clientProof.bytes),
      });
      onPeerSeen?.call(
        peer.deviceId,
        peer.displayName,
        peer.platform,
        address.address,
        peer.lastPort,
        DateTime.now().millisecondsSinceEpoch,
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      proofKey?.destroy();
      secret?.destroy();
      socket?.destroy();
    }
  }

  void _acceptTcp(Socket socket) {
    if (!_running || _pendingSockets.length >= _maxPendingPeers) {
      socket.destroy();
      return;
    }
    final InternetAddress remote;
    try {
      remote = socket.remoteAddress;
    } on SocketException {
      socket.destroy();
      return;
    }
    if (!isLanSyncAddress(remote, allowLoopback: loopbackOnly)) {
      socket.destroy();
      return;
    }
    _pendingSockets.add(socket);
    unawaited(
      _serveTcp(socket, remote).whenComplete(() {
        _pendingSockets.remove(socket);
        socket.destroy();
      }),
    );
  }

  Future<void> _serveTcp(Socket socket, InternetAddress remote) async {
    final channel = _SyncChannel(socket);
    try {
      final first = await channel.readHeader();
      switch (first.type) {
        case _msgProbeReq:
          final map = await channel.readJsonBody(first.length);
          final peer = _peerFromMap(map, host: remote.address);
          if (peer != null && peer.deviceId != deviceId) {
            _recordDiscoveredPeer(peer);
          }
          await channel.writeJson(_msgProbeRes, {
            'v': kLanSyncProtocolVersion,
            'id': deviceId,
            'name': _sanitizeName(displayName),
            'plat': platform,
            'port': tcpPort,
            'vv': vectorDigestProvider?.call() ?? '',
            'md': mediaDigestProvider?.call() ?? '',
          });
        case _msgPairReq:
          await _handleIncomingPair(channel, remote, first.length);
        case _msgAuthReq:
          await _handleIncomingAuth(channel, remote, first.length);
        case _msgSyncReq:
          await _handleIncomingSync(channel, remote, first.length);
        case _msgMediaReq:
          await _handleIncomingMedia(channel, remote, first.length);
        case _msgDropReq:
          await _handleIncomingTrackDrop(channel, remote, first.length);
        default:
          return;
      }
    } catch (_) {
      // Drop malformed or timed-out connections quietly.
    }
  }

  Future<void> _handleIncomingPair(
    _SyncChannel channel,
    InternetAddress remote,
    int bodyLength,
  ) async {
    final confirm = onIncomingPairing;
    if (confirm == null || _activePairingCount > 0) return;
    _activePairingCount++;
    SecretKeyData? peerKey;
    try {
      final req = await channel.readJsonBody(bodyLength);
      final peer = _peerFromMap(req, host: remote.address);
      final initPubB64 = req['pub'];
      if (peer == null || peer.deviceId == deviceId || initPubB64 is! String) {
        return;
      }
      final initPubBytes = base64Url.decode(initPubB64);
      if (initPubBytes.length != 32) return;

      final localPair = await _x25519.newKeyPair();
      final localPublic = await localPair.extractPublicKey();
      final respPubBytes = Uint8List.fromList(localPublic.bytes);

      final derived = await _derivePairSecret(
        localPair: localPair,
        remotePublicBytes: initPubBytes,
        initPubBytes: initPubBytes,
        respPubBytes: respPubBytes,
      );
      peerKey = derived.peerKey;

      await channel.writeJson(_msgPairRes, {
        'v': kLanSyncProtocolVersion,
        'id': deviceId,
        'name': _sanitizeName(displayName),
        'plat': platform,
        'port': tcpPort,
        'vv': vectorDigestProvider?.call() ?? '',
        'md': mediaDigestProvider?.call() ?? '',
        'pub': base64Url.encode(respPubBytes),
      });

      final accepted = await confirm(
        SyncPairingRequest(
          deviceId: peer.deviceId,
          displayName: peer.displayName,
          platform: peer.platform,
          host: peer.host,
          port: peer.port,
          verificationCode: derived.verificationCode,
          incoming: true,
        ),
      );
      if (!accepted) {
        await channel.writeDecision(_msgPairDecision, _pairDecisionReject);
        return;
      }

      final transcript = _pairTranscript(
        initId: peer.deviceId,
        respId: deviceId,
        initPub: initPubBytes,
        respPub: respPubBytes,
      );
      final myProof = await _hmac.calculateMac([
        ..._pairRespProofRole,
        ...transcript,
      ], secretKey: peerKey);
      await channel.writeDecision(
        _msgPairDecision,
        _pairDecisionAccept,
        myProof.bytes,
      );

      final initDecision = await channel.readDecision(
        _msgPairDecision,
        timeout: _defaultPairingConfirmTimeout,
      );
      if (!initDecision.accepted) return;
      final expectedInitProof = await _hmac.calculateMac([
        ..._pairInitProofRole,
        ...transcript,
      ], secretKey: peerKey);
      if (expectedInitProof != Mac(initDecision.proof)) return;

      final now = DateTime.now().millisecondsSinceEpoch;
      final paired = SyncPeer(
        deviceId: peer.deviceId,
        displayName: peer.displayName,
        platform: peer.platform,
        lastHost: peer.host,
        lastPort: peer.port,
        peerKeyBase64: base64Url.encode(peerKey.bytes),
        syncEnabled: true,
        pairedAt: now,
        lastSeenAt: now,
      );
      _recordDiscoveredPeer(peer.copyWith(lastSeenAt: now));
      onPeerPaired?.call(paired);
      onChanged?.call();
    } finally {
      peerKey?.destroy();
      _activePairingCount--;
    }
  }

  Future<void> _handleIncomingSync(
    _SyncChannel channel,
    InternetAddress remote,
    int bodyLength,
  ) async {
    final engine = replicationEngine;
    if (engine == null) return;
    SecretKeyData? secret;
    _SessionKeys? keys;
    String? activePeerId;
    var activePeerName = '';
    var received = 0;
    var sent = 0;
    var succeeded = false;
    try {
      final req = await channel.readJsonBody(bodyLength);
      final peerId = req['id'];
      final clientChallengeB64 = req['c'];
      if (peerId is! String || clientChallengeB64 is! String) return;
      final peer = peerLookup?.call(peerId);
      if (peer == null || !peer.syncEnabled) return;
      final clientChallenge = base64Url.decode(clientChallengeB64);
      final keyBytes = base64Url.decode(peer.peerKeyBase64);
      if (clientChallenge.length != _challengeBytes ||
          keyBytes.length != _keyBytes) {
        return;
      }
      secret = SecretKeyData(keyBytes, overwriteWhenDestroyed: true);
      final serverChallenge = _randomBytes(_challengeBytes);
      keys = await _deriveSessionKeys(
        secret,
        Uint8List.fromList(clientChallenge),
        serverChallenge,
      );
      final serverProof = await _hmac.calculateMac(
        _authServerRole,
        secretKey: keys.proof,
      );
      await channel.writeJson(_msgSyncRes, {
        'id': deviceId,
        'c': base64Url.encode(serverChallenge),
        'p': base64Url.encode(serverProof.bytes),
      });
      final proofMsg = await channel.readJson(_msgSyncProof);
      final clientProofB64 = proofMsg['p'];
      if (clientProofB64 is! String) return;
      final expectedClient = await _hmac.calculateMac(
        _authClientRole,
        secretKey: keys.proof,
      );
      if (expectedClient != Mac(base64Url.decode(clientProofB64))) return;

      activePeerId = peer.deviceId;
      activePeerName = peer.displayName;
      onIncomingSyncState?.call(activePeerId, activePeerName, true);

      final incoming = _EncryptedFrames(channel, keys.toServer);
      final outgoing = _EncryptedFrames(channel, keys.toClient);

      // 1. Read initiator's version vector.
      final initHello = await incoming.readJson();
      final initVector = _decodeVector(initHello['vv']);

      // 2. Reply with our version vector, missing ops, and requested metadata.
      final toSend = engine.missingOpsFor(initVector);
      final metadata = _metadataReplyFor(initHello[_metadataRequestField]);
      await outgoing.writeJson({
        'vv': engine.versionVector,
        'ops': [for (final op in toSend) op.toJson()],
        if (metadata.isNotEmpty) _metadataReplyField: metadata,
      }, optionalField: _metadataReplyField);

      // 3. Apply ops sent back by initiator.
      final initOpsMsg = await incoming.readJson();
      final initOps = _decodeOps(initOpsMsg['ops']);
      engine.applyRemoteOps(initOps);

      // 4. Acknowledge.
      await outgoing.writeJson({'ok': true});
      received = initOps.length;
      sent = toSend.length;
      succeeded = true;

      onPeerSeen?.call(
        peer.deviceId,
        peer.displayName,
        peer.platform,
        remote.address,
        peer.lastPort,
        DateTime.now().millisecondsSinceEpoch,
      );
    } finally {
      if (activePeerId != null) {
        onIncomingSyncState?.call(
          activePeerId,
          activePeerName,
          false,
          received: received,
          sent: sent,
          failed: !succeeded,
        );
      }
      keys?.destroy();
      secret?.destroy();
    }
  }

  Future<void> _handleIncomingAuth(
    _SyncChannel channel,
    InternetAddress remote,
    int bodyLength,
  ) async {
    SecretKeyData? secret;
    SecretKeyData? proofKey;
    try {
      final req = await channel.readJsonBody(bodyLength);
      final peerId = req['id'];
      final clientChallengeB64 = req['c'];
      if (peerId is! String || clientChallengeB64 is! String) return;
      final peer = peerLookup?.call(peerId);
      if (peer == null) return;
      final clientChallenge = base64Url.decode(clientChallengeB64);
      final keyBytes = base64Url.decode(peer.peerKeyBase64);
      if (clientChallenge.length != _challengeBytes ||
          keyBytes.length != _keyBytes) {
        return;
      }
      secret = SecretKeyData(keyBytes, overwriteWhenDestroyed: true);
      final serverChallenge = _randomBytes(_challengeBytes);
      proofKey = await _deriveSessionProofKey(
        secret,
        Uint8List.fromList(clientChallenge),
        serverChallenge,
      );
      final serverProof = await _hmac.calculateMac(
        _authServerRole,
        secretKey: proofKey,
      );
      await channel.writeJson(_msgAuthRes, {
        'id': deviceId,
        'c': base64Url.encode(serverChallenge),
        'p': base64Url.encode(serverProof.bytes),
      });
      final proofMsg = await channel.readJson(_msgAuthProof);
      final clientProofB64 = proofMsg['p'];
      if (clientProofB64 is! String) return;
      final expectedClient = await _hmac.calculateMac(
        _authClientRole,
        secretKey: proofKey,
      );
      if (expectedClient != Mac(base64Url.decode(clientProofB64))) return;
      onPeerSeen?.call(
        peer.deviceId,
        peer.displayName,
        peer.platform,
        remote.address,
        peer.lastPort,
        DateTime.now().millisecondsSinceEpoch,
      );
    } finally {
      proofKey?.destroy();
      secret?.destroy();
    }
  }

  DiscoveredSyncPeer? _peerFromMap(
    Map<String, dynamic> map, {
    required String host,
  }) {
    final version = map['v'];
    final id = map['id'];
    final name = map['name'];
    final plat = map['plat'];
    final port = map['port'];
    final digest = map['vv'] ?? '';
    final mediaDigest = map['md'] ?? '';
    if (version is! int || version != kLanSyncProtocolVersion) return null;
    if (id is! String ||
        id.length > _maxDeviceIdLength ||
        !_deviceIdPattern.hasMatch(id)) {
      return null;
    }
    if (name is! String) return null;
    if (plat is! String ||
        plat.length > _maxPlatformLength ||
        !_platformPattern.hasMatch(plat)) {
      return null;
    }
    if (port is! int || port < 1024 || port > 65535) return null;
    if (digest is! String || digest.length > _maxDigestLength) return null;
    if (mediaDigest is! String || mediaDigest.length > _maxDigestLength) {
      return null;
    }
    return DiscoveredSyncPeer(
      deviceId: id,
      displayName: _sanitizeName(name),
      platform: plat,
      host: host,
      port: port,
      protocolVersion: version,
      vectorDigest: digest,
      mediaDigest: mediaDigest,
      lastSeenAt: DateTime.now().millisecondsSinceEpoch,
    );
  }
}

Future<({SecretKeyData peerKey, String verificationCode})> _derivePairSecret({
  required SimpleKeyPair localPair,
  required List<int> remotePublicBytes,
  required List<int> initPubBytes,
  required List<int> respPubBytes,
}) async {
  final shared = await _x25519.sharedSecretKey(
    keyPair: localPair,
    remotePublicKey: SimplePublicKey(
      remotePublicBytes,
      type: KeyPairType.x25519,
    ),
  );
  try {
    final salt = Uint8List(initPubBytes.length + respPubBytes.length)
      ..setAll(0, initPubBytes)
      ..setAll(initPubBytes.length, respPubBytes);
    final material = await _pairHkdf.deriveKey(
      secretKey: shared,
      nonce: salt,
      info: _pairInfo,
    );
    try {
      final bytes = await material.extractBytes();
      final keyBytes = Uint8List.fromList(bytes.sublist(0, _keyBytes));
      final sasBytes = Uint8List.fromList(bytes.sublist(_keyBytes));
      final codeNum = ByteData.sublistView(sasBytes).getUint32(0) % 1000000;
      return (
        peerKey: SecretKeyData(keyBytes, overwriteWhenDestroyed: true),
        verificationCode: codeNum.toString().padLeft(6, '0'),
      );
    } finally {
      material.destroy();
    }
  } finally {
    shared.destroy();
  }
}

Future<_SessionKeys> _deriveSessionKeys(
  SecretKeyData secret,
  Uint8List clientChallenge,
  Uint8List serverChallenge,
) async {
  final salt = Uint8List(clientChallenge.length + serverChallenge.length)
    ..setAll(0, clientChallenge)
    ..setAll(clientChallenge.length, serverChallenge);
  final material = await _sessionHkdf.deriveKey(
    secretKey: secret,
    nonce: salt,
    info: _sessionInfo,
  );
  try {
    final bytes = await material.extractBytes();
    SecretKeyData sliceKey(int offset) => SecretKeyData(
      Uint8List.fromList(bytes.sublist(offset, offset + _keyBytes)),
      overwriteWhenDestroyed: true,
    );
    return _SessionKeys(
      proof: sliceKey(0),
      toServer: sliceKey(_keyBytes),
      toClient: sliceKey(2 * _keyBytes),
    );
  } finally {
    material.destroy();
  }
}

final class _SessionKeys {
  _SessionKeys({
    required this.proof,
    required this.toServer,
    required this.toClient,
  });

  final SecretKeyData proof;
  final SecretKeyData toServer;
  final SecretKeyData toClient;

  void destroy() {
    proof.destroy();
    toServer.destroy();
    toClient.destroy();
  }
}

final class _EncryptedFrames {
  _EncryptedFrames(this._channel, this._key);

  final _SyncChannel _channel;
  final SecretKeyData _key;
  int _nonceSeq = 0;

  Uint8List _nextNonce() =>
      (ByteData(12)..setUint64(4, _nonceSeq++)).buffer.asUint8List();

  /// Returns whether [optionalField] was sent. Required data takes precedence
  /// when including the optional field would exceed the encrypted frame limit.
  Future<bool> writeJson(
    Map<String, Object?> body, {
    String? optionalField,
  }) async {
    var sentOptional = optionalField != null && body.containsKey(optionalField);
    var plain = utf8.encode(jsonEncode(body));
    if (sentOptional && plain.length > _maxSyncPayloadBytes) {
      body.remove(optionalField);
      sentOptional = false;
      plain = utf8.encode(jsonEncode(body));
    }
    if (plain.length > _maxSyncPayloadBytes) {
      throw const LanSyncException('Sync payload exceeds size limit.');
    }
    final header = ByteData(9)
      ..setUint8(0, _magic[0])
      ..setUint8(1, _magic[1])
      ..setUint8(2, _magic[2])
      ..setUint8(3, _magic[3])
      ..setUint8(4, _msgSyncFrame)
      ..setUint32(5, plain.length);
    final headerBytes = header.buffer.asUint8List();
    final box = await _syncCipher.encrypt(
      plain,
      secretKey: _key,
      nonce: _nextNonce(),
      aad: headerBytes,
    );
    _channel._socket.add(headerBytes);
    _channel._socket.add(box.cipherText);
    _channel._socket.add(box.mac.bytes);
    await _channel._socket.flush();
    return sentOptional;
  }

  Future<Map<String, dynamic>> readJson() async {
    final header = await _channel._readBytes(
      9,
      timeout: _defaultControlTimeout,
    );
    for (var i = 0; i < _magic.length; i++) {
      if (header[i] != _magic[i]) {
        throw const LanSyncException('Invalid encrypted sync frame.');
      }
    }
    if (header[_magic.length] != _msgSyncFrame) {
      throw const LanSyncException('Unexpected encrypted sync frame type.');
    }
    final length = ByteData.sublistView(header, _magic.length + 1).getUint32(0);
    if (length > _maxSyncPayloadBytes) {
      throw const LanSyncException('Encrypted sync frame exceeds size limit.');
    }
    final body = await _channel._readBytes(
      length + 16,
      timeout: _defaultControlTimeout,
    );
    final box = SecretBox(
      Uint8List.sublistView(body, 0, length),
      nonce: _nextNonce(),
      mac: Mac(Uint8List.sublistView(body, length)),
    );
    final plain = await _syncCipher.decrypt(box, secretKey: _key, aad: header);
    final decoded = jsonDecode(utf8.decode(plain));
    if (decoded is! Map<String, dynamic>) {
      throw const LanSyncException('Invalid decrypted sync payload.');
    }
    return decoded;
  }
}

Set<String> _decodeMetadataSignatures(Object? raw) {
  if (raw is! List) return const {};
  final signatures = <String>{};
  final limit = min(raw.length, kMaxLanMetadataRepairSignatures);
  for (var i = 0; i < limit; i++) {
    final signature = raw[i];
    if (signature is String &&
        _audioSignaturePattern.matchAsPrefix(signature)?.end ==
            signature.length) {
      signatures.add(signature);
    }
  }
  return signatures;
}

bool _validMetadataFields(String title, String artist) =>
    title.isNotEmpty &&
    title.length <= _maxMetadataFieldLength &&
    artist.length <= _maxMetadataFieldLength;

Map<String, int> _decodeVector(Object? raw) {
  if (raw is! Map) return const {};
  final result = <String, int>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    final val = entry.value;
    if (key is String && val is int && val > 0) {
      result[key] = val;
    }
  }
  return result;
}

List<SyncOp> _decodeOps(Object? raw) {
  if (raw is! List) return const [];
  final result = <SyncOp>[];
  for (final item in raw) {
    final op = SyncOp.tryFromJson(item);
    if (op != null) result.add(op);
  }
  return result;
}

Future<SecretKeyData> _deriveSessionProofKey(
  SecretKeyData secret,
  Uint8List clientChallenge,
  Uint8List serverChallenge,
) async {
  final salt = Uint8List(clientChallenge.length + serverChallenge.length)
    ..setAll(0, clientChallenge)
    ..setAll(clientChallenge.length, serverChallenge);
  final material = await _sessionHkdf.deriveKey(
    secretKey: secret,
    nonce: salt,
    info: _sessionInfo,
  );
  try {
    final bytes = await material.extractBytes();
    return SecretKeyData(
      Uint8List.fromList(bytes.sublist(0, _keyBytes)),
      overwriteWhenDestroyed: true,
    );
  } finally {
    material.destroy();
  }
}

Uint8List _pairTranscript({
  required String initId,
  required String respId,
  required List<int> initPub,
  required List<int> respPub,
}) {
  final builder = BytesBuilder(copy: false)
    ..add(utf8.encode(initId))
    ..addByte(0)
    ..add(utf8.encode(respId))
    ..addByte(0)
    ..add(initPub)
    ..add(respPub);
  return builder.takeBytes();
}

Uint8List _randomBytes(int length) {
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = _random.nextInt(256);
  }
  return bytes;
}

final class _SyncChannel {
  _SyncChannel(this._socket) : _chunks = StreamIterator(_socket) {
    _socket.done.ignore();
  }

  final Socket _socket;
  final StreamIterator<Uint8List> _chunks;
  Uint8List? _buffer;
  int _offset = 0;

  Future<({int type, int length})> readHeader({
    Duration timeout = _defaultControlTimeout,
  }) async {
    final header = await _readBytes(9, timeout: timeout);
    for (var i = 0; i < _magic.length; i++) {
      if (header[i] != _magic[i]) {
        throw const LanSyncException('Invalid sync frame header.');
      }
    }
    final type = header[_magic.length];
    final length = ByteData.sublistView(header, _magic.length + 1).getUint32(0);
    if (length > _maxControlBytes) {
      throw const LanSyncException('Sync frame exceeds size limit.');
    }
    return (type: type, length: length);
  }

  Future<Map<String, dynamic>> readJsonBody(
    int length, {
    Duration timeout = _defaultControlTimeout,
  }) async {
    final bytes = await _readBytes(length, timeout: timeout);
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) {
      throw const LanSyncException('Invalid sync JSON frame.');
    }
    return decoded;
  }

  Future<Map<String, dynamic>> readJson(
    int expectedType, {
    Duration timeout = _defaultControlTimeout,
  }) async {
    final header = await readHeader(timeout: timeout);
    if (header.type != expectedType) {
      throw const LanSyncException('Unexpected sync message type.');
    }
    return readJsonBody(header.length, timeout: timeout);
  }

  Future<void> writeJson(int type, Map<String, Object> body) async {
    final payload = utf8.encode(jsonEncode(body));
    final header = ByteData(9)
      ..setUint8(0, _magic[0])
      ..setUint8(1, _magic[1])
      ..setUint8(2, _magic[2])
      ..setUint8(3, _magic[3])
      ..setUint8(4, type)
      ..setUint32(5, payload.length);
    _socket.add(header.buffer.asUint8List());
    _socket.add(payload);
    await _socket.flush();
  }

  Future<void> writeDecision(
    int type,
    int decision, [
    List<int> proof = const [],
  ]) async {
    final header = ByteData(9)
      ..setUint8(0, _magic[0])
      ..setUint8(1, _magic[1])
      ..setUint8(2, _magic[2])
      ..setUint8(3, _magic[3])
      ..setUint8(4, type)
      ..setUint32(5, 1 + proof.length);
    _socket.add(header.buffer.asUint8List());
    _socket.add([decision]);
    if (proof.isNotEmpty) _socket.add(proof);
    await _socket.flush();
  }

  Future<({bool accepted, Uint8List proof})> readDecision(
    int expectedType, {
    Duration timeout = _defaultPairingConfirmTimeout,
    bool requireProof = true,
  }) async {
    final header = await readHeader(timeout: timeout);
    if (header.type != expectedType || header.length < 1) {
      throw const LanSyncException('Invalid decision frame.');
    }
    final body = await _readBytes(header.length, timeout: timeout);
    final accepted = body[0] == _pairDecisionAccept;
    if (accepted && requireProof && body.length != 1 + _proofBytes) {
      throw const LanSyncException('Missing pairing verification proof.');
    }
    return (
      accepted: accepted,
      proof: accepted && body.length > 1
          ? Uint8List.fromList(body.sublist(1))
          : Uint8List(0),
    );
  }

  Future<Uint8List> _readAtMost(
    int maxBytes, {
    required Duration timeout,
  }) async {
    if (maxBytes <= 0) return Uint8List(0);
    return _readAtMostInner(maxBytes).timeout(timeout);
  }

  Future<Uint8List> _readAtMostInner(int maxBytes) async {
    while (true) {
      final chunk = _buffer;
      if (chunk != null) {
        final count = min(chunk.length - _offset, maxBytes);
        final start = _offset;
        _offset += count;
        if (_offset == chunk.length) _buffer = null;
        return Uint8List.fromList(
          Uint8List.sublistView(chunk, start, start + count),
        );
      }
      final more = await _chunks.moveNext();
      if (!more) throw const LanSyncException('Sync connection closed.');
      _buffer = _chunks.current;
      _offset = 0;
    }
  }

  Future<Uint8List> _readBytes(int length, {required Duration timeout}) async {
    if (length == 0) return Uint8List(0);
    return _readBytesInner(length).timeout(timeout);
  }

  Future<Uint8List> _readBytesInner(int length) async {
    Uint8List? output;
    var copied = 0;
    while (true) {
      final chunk = _buffer;
      if (chunk != null) {
        final count = min(chunk.length - _offset, length - copied);
        final start = _offset;
        _offset += count;
        if (_offset == chunk.length) _buffer = null;
        if (copied == 0 && count == length) {
          return Uint8List.sublistView(chunk, start, start + count);
        }
        output ??= Uint8List(length);
        output.setRange(copied, copied + count, chunk, start);
        copied += count;
        if (copied == length) return output;
      }
      final more = await _chunks.moveNext();
      if (!more) throw const LanSyncException('Sync connection closed.');
      _buffer = _chunks.current;
      _offset = 0;
    }
  }
}
