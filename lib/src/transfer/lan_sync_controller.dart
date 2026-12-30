import 'dart:async';

import 'package:flutter/foundation.dart';

import '../local/local_library.dart';
import 'lan_sync.dart';

enum LanSyncActivityKind {
  idle,
  syncingOps,
  sendingMedia,
  receivingMedia,
  completed,
  error,
}

@immutable
final class LanSyncBannerStatus {
  const LanSyncBannerStatus({
    required this.kind,
    this.peerName = '',
    this.completedItems = 0,
    this.totalItems = 0,
    this.transferredBytes = 0,
    this.totalBytes = 0,
    this.errorMessage,
  });

  static const idle = LanSyncBannerStatus(kind: LanSyncActivityKind.idle);

  final LanSyncActivityKind kind;
  final String peerName;
  final int completedItems;
  final int totalItems;
  final int transferredBytes;
  final int totalBytes;
  final String? errorMessage;

  bool get isVisible => kind != LanSyncActivityKind.idle;

  bool get isActive =>
      kind == LanSyncActivityKind.syncingOps ||
      kind == LanSyncActivityKind.sendingMedia ||
      kind == LanSyncActivityKind.receivingMedia;

  double? get progressFraction {
    if (totalBytes > 0) {
      return (transferredBytes / totalBytes).clamp(0.0, 1.0);
    }
    if (totalItems > 0) {
      return (completedItems / totalItems).clamp(0.0, 1.0);
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is LanSyncBannerStatus &&
      other.kind == kind &&
      other.peerName == peerName &&
      other.completedItems == completedItems &&
      other.totalItems == totalItems &&
      other.transferredBytes == transferredBytes &&
      other.totalBytes == totalBytes &&
      other.errorMessage == errorMessage;

  @override
  int get hashCode => Object.hash(
    kind,
    peerName,
    completedItems,
    totalItems,
    transferredBytes,
    totalBytes,
    errorMessage,
  );
}

/// Application-layer controller for continuous LAN discovery and pairing.
///
/// Wraps [LanSyncService] and [LocalLibraryController] so widgets only consume
/// immutable state and trigger high-level actions.
final class LanSyncController extends ChangeNotifier {
  LanSyncController({
    required this.localLibrary,
    this.discoveryPort = kDefaultLanSyncDiscoveryPort,
    this.loopbackOnly = false,
    LanSyncService? service,
  }) : _service =
           service ??
           LanSyncService(
             deviceId: localLibrary.syncDeviceId,
             displayName: localLibrary.syncDisplayName,
             platform: currentSyncPlatform(),
             discoveryPort: discoveryPort,
             loopbackOnly: loopbackOnly,
             vectorDigestProvider: () => localLibrary.syncEngine.vectorDigest,
             mediaDigestProvider: () => localLibrary.libraryMediaDigest,
           ) {
    _service.replicationEngine = localLibrary.syncEngine;
    _service.requestedMetadataSignatures = _requestTransferMetadata;
    _service.lookupTrackMetadata = localLibrary.lookupTrackMetadata;
    _service.onTrackMetadataReceived = (peerId, requested, replies) {
      if (_disposed ||
          !_service.isRunning ||
          localLibrary.syncPeerById(peerId)?.syncEnabled != true) {
        return;
      }
      localLibrary.repairTransferMetadata(replies);
      if (localLibrary.missingTransferMetadata.isNotEmpty) {
        _metadataRequests
            .putIfAbsent(peerId, () => <String>{})
            .addAll(requested);
      }
    };
    _service.mediaExporter = (trackPaths) {
      final delta = localLibrary.exportLibraryDelta(
        trackPaths: trackPaths,
        onProgress: _onOutgoingMediaProgress,
      );
      return (head: delta.head, tail: delta.tail);
    };
    _service.mediaImporter = (head, requestBlobs, isCancelled) async {
      await localLibrary.importLibraryDelta(
        head,
        requestBlobs,
        isCancelled: isCancelled,
        preserveSyncState: true,
        onProgress: _onIncomingMediaProgress,
      );
    };
    _service.onIncomingSyncState = _handleIncomingSyncState;
    _service.onIncomingMediaState = _handleIncomingMediaState;
    _service.receiveDirectoryProvider =
        localLibrary.ensureTransferredMusicDirectory;
    _service.onIncomingTrackOffer = _handleIncomingTrackOffer;
    _service.onTrackReceived = (savedPath) async {
      await localLibrary.registerTransferredTrack(savedPath);
      _lastStatus = 'Received track: ${sanitizeDropFileName(savedPath)}';
      _notifySafely();
    };
    _service.peerLookup = localLibrary.syncPeerById;
    _service.onIncomingPairing = _handleIncomingPairing;
    _service.onPeerPaired = _handlePeerPaired;
    _service.onPeerSeen = _handlePeerSeen;
    _service.onChanged = _handleServiceChanged;
    _lastLocalSeq = localLibrary.syncEngine.store.readLocalSeq(
      localLibrary.syncDeviceId,
    );
    _lastMediaDigest = localLibrary.libraryMediaDigest;
    localLibrary.addListener(_onLibraryChanged);
  }

  final LocalLibraryController localLibrary;
  final int discoveryPort;
  final bool loopbackOnly;
  final LanSyncService _service;

  bool _disposed = false;
  bool _starting = false;
  bool _scanning = false;
  String? _error;
  String? _lastStatus;
  final _inFlightSyncs = <String, Future<({int received, int sent})>>{};
  final Set<String> _inFlightMediaSyncs = {};
  final Map<String, String> _activeOutgoingOpsPeers = {};
  final Map<String, String> _activeIncomingOpsPeers = {};
  final Map<String, String> _activeOutgoingMediaPeers = {};
  final Map<String, String> _activeIncomingMediaPeers = {};
  LibraryTransferProgress? _outgoingMediaProgress;
  LibraryTransferProgress? _incomingMediaProgress;
  LanSyncBannerStatus? _bannerResult;
  LanSyncBannerStatus? _bannerOverride;
  Timer? _bannerClearTimer;
  final Map<String, DateTime> _lastSyncAttempt = {};
  final Map<String, DateTime> _mediaFailures = {};
  // Don't keep contacting an old peer (or one without the matching songs)
  // on every announcement when our operation vectors already agree.
  final _metadataRequests = <String, Set<String>>{};
  int _lastLocalSeq = 0;
  String _lastMediaDigest = '0';
  ({SyncPairingRequest request, Completer<bool> completer})? _pendingPairing;
  final List<({IncomingTrackOffer offer, Completer<bool> completer})>
  _pendingTrackOffers = [];

  bool get isRunning => _service.isRunning;
  bool get enabled => localLibrary.lanSyncEnabled;
  bool get isStarting => _starting;
  bool get isScanning => _scanning;
  bool get broadcastAvailable => _service.broadcastAvailable;
  int get tcpPort => _service.tcpPort;
  String get deviceId => localLibrary.syncDeviceId;
  String get displayName => localLibrary.syncDisplayName;
  String? get error => _error;
  String? get lastStatus => _lastStatus;
  bool isSyncingPeer(String deviceId) => _inFlightSyncs.containsKey(deviceId);
  bool isMediaSyncingPeer(String deviceId) =>
      _inFlightMediaSyncs.contains(deviceId);
  LanSyncBannerStatus get bannerStatus {
    final override = _bannerOverride;
    if (override != null) return override;
    if (_activeOutgoingMediaPeers.isNotEmpty) {
      final progress = _outgoingMediaProgress;
      return LanSyncBannerStatus(
        kind: LanSyncActivityKind.sendingMedia,
        peerName: _activeOutgoingMediaPeers.values.first,
        completedItems: progress?.completedItems ?? 0,
        totalItems: progress?.totalItems ?? 0,
        transferredBytes: progress?.transferredBytes ?? 0,
        totalBytes: progress?.totalBytes ?? 0,
      );
    }
    if (_activeIncomingMediaPeers.isNotEmpty) {
      final progress = _incomingMediaProgress;
      return LanSyncBannerStatus(
        kind: LanSyncActivityKind.receivingMedia,
        peerName: _activeIncomingMediaPeers.values.first,
        completedItems: progress?.completedItems ?? 0,
        totalItems: progress?.totalItems ?? 0,
        transferredBytes: progress?.transferredBytes ?? 0,
        totalBytes: progress?.totalBytes ?? 0,
      );
    }
    if (_activeOutgoingOpsPeers.isNotEmpty ||
        _activeIncomingOpsPeers.isNotEmpty) {
      final peerName = _activeOutgoingOpsPeers.isNotEmpty
          ? _activeOutgoingOpsPeers.values.first
          : _activeIncomingOpsPeers.values.first;
      return LanSyncBannerStatus(
        kind: LanSyncActivityKind.syncingOps,
        peerName: peerName,
      );
    }
    return _bannerResult ?? LanSyncBannerStatus.idle;
  }

  void dismissBannerStatus() {
    _bannerClearTimer?.cancel();
    _bannerClearTimer = null;
    if (_bannerResult == null && _bannerOverride == null) return;
    _bannerResult = null;
    _bannerOverride = null;
    _notifySafely();
  }

  @visibleForTesting
  void debugSetBannerStatus(LanSyncBannerStatus? status) {
    _bannerClearTimer?.cancel();
    _bannerClearTimer = null;
    _bannerOverride = status;
    _notifySafely();
  }

  void _onOutgoingMediaProgress(LibraryTransferProgress progress) {
    if (_disposed || _activeOutgoingMediaPeers.isEmpty) return;
    _outgoingMediaProgress = progress;
    _notifySafely();
  }

  void _onIncomingMediaProgress(LibraryTransferProgress progress) {
    if (_disposed || _activeIncomingMediaPeers.isEmpty) return;
    _incomingMediaProgress = progress;
    _notifySafely();
  }

  void _handleIncomingSyncState(
    String peerId,
    String peerName,
    bool active, {
    int received = 0,
    int sent = 0,
    bool failed = false,
  }) {
    if (_disposed) return;
    if (active) {
      _bannerClearTimer?.cancel();
      _bannerResult = null;
      _activeIncomingOpsPeers[peerId] = peerName;
    } else {
      _activeIncomingOpsPeers.remove(peerId);
      if (!failed && (received > 0 || sent > 0)) {
        _setBannerResult(
          LanSyncBannerStatus(
            kind: LanSyncActivityKind.completed,
            peerName: peerName,
          ),
          const Duration(milliseconds: 3500),
        );
      } else if (failed) {
        _setBannerResult(
          LanSyncBannerStatus(
            kind: LanSyncActivityKind.error,
            peerName: peerName,
            errorMessage: 'Sync failed with $peerName.',
          ),
          const Duration(seconds: 6),
        );
      }
    }
    _notifySafely();
  }

  void _handleIncomingMediaState(
    String peerId,
    String peerName,
    bool active, {
    bool failed = false,
  }) {
    if (_disposed) return;
    if (active) {
      _bannerClearTimer?.cancel();
      _bannerResult = null;
      _incomingMediaProgress = null;
      _activeIncomingMediaPeers[peerId] = peerName;
    } else {
      _activeIncomingMediaPeers.remove(peerId);
      _incomingMediaProgress = null;
      if (failed) {
        _setBannerResult(
          LanSyncBannerStatus(
            kind: LanSyncActivityKind.error,
            peerName: peerName,
            errorMessage: 'Audio sync failed with $peerName.',
          ),
          const Duration(seconds: 6),
        );
      } else {
        _setBannerResult(
          LanSyncBannerStatus(
            kind: LanSyncActivityKind.completed,
            peerName: peerName,
          ),
          const Duration(milliseconds: 3500),
        );
      }
    }
    _notifySafely();
  }

  void _setBannerResult(LanSyncBannerStatus status, Duration duration) {
    _bannerClearTimer?.cancel();
    _bannerResult = status;
    _bannerClearTimer = Timer(duration, () {
      if (_disposed || !identical(_bannerResult, status)) return;
      _bannerResult = null;
      _notifySafely();
    });
  }

  SyncPairingRequest? get pendingPairing => _pendingPairing?.request;
  List<IncomingTrackOffer> get pendingTrackOffers =>
      List.unmodifiable([for (final entry in _pendingTrackOffers) entry.offer]);

  /// All nearby reachable devices (both paired and unpaired) for direct sends.
  List<
    ({
      String deviceId,
      String displayName,
      String platform,
      String host,
      int port,
      bool paired,
    })
  >
  get reachableDevices {
    final byId =
        <
          String,
          ({
            String deviceId,
            String displayName,
            String platform,
            String host,
            int port,
            bool paired,
          })
        >{};
    for (final peer in pairedPeers) {
      if (!peer.hasEndpoint) continue;
      byId[peer.deviceId] = (
        deviceId: peer.deviceId,
        displayName: peer.displayName,
        platform: peer.platform,
        host: peer.lastHost,
        port: peer.lastPort,
        paired: true,
      );
    }
    for (final peer in _service.discoveredPeers) {
      byId[peer.deviceId] = (
        deviceId: peer.deviceId,
        displayName: peer.displayName,
        platform: peer.platform,
        host: peer.host,
        port: peer.port,
        paired: byId[peer.deviceId]?.paired ?? false,
      );
    }
    final list = byId.values.toList(growable: false);
    list.sort((a, b) => a.displayName.compareTo(b.displayName));
    return list;
  }

  List<SyncPeer> get pairedPeers => localLibrary.syncPeers;

  /// Discovered peers that are not yet paired.
  List<DiscoveredSyncPeer> get unpairedPeers {
    final pairedIds = {for (final peer in pairedPeers) peer.deviceId};
    return _service.discoveredPeers
        .where((peer) => !pairedIds.contains(peer.deviceId))
        .toList(growable: false);
  }

  /// Whether a paired peer was seen recently in discovery or via direct probe.
  bool isPeerOnline(String deviceId) {
    for (final peer in _service.discoveredPeers) {
      if (peer.deviceId == deviceId) return true;
    }
    return false;
  }

  /// Only the settings switch changes startup intent. Discovery and direct
  /// sends can start the service temporarily, and shutdown always stops it.
  Future<void> setEnabled(bool value) async {
    if (_disposed) return;
    localLibrary.setLanSyncEnabled(value);
    if (value) {
      await start();
    } else {
      await stop();
    }
  }

  Future<void> start() async {
    if (_disposed || _service.isRunning || _starting) return;
    _starting = true;
    _error = null;
    _notifySafely();
    try {
      _service.displayName = localLibrary.syncDisplayName;
      await _service.start();
      for (final peer in pairedPeers) {
        if (peer.hasEndpoint) unawaited(_pushPendingMedia(peer));
      }
    } catch (e) {
      _error = e is LanSyncException ? e.message : 'Could not start LAN sync.';
    } finally {
      _starting = false;
      _notifySafely();
    }
  }

  Future<void> stop() async {
    _bannerClearTimer?.cancel();
    _bannerClearTimer = null;
    _bannerResult = null;
    _activeOutgoingOpsPeers.clear();
    _activeIncomingOpsPeers.clear();
    _activeOutgoingMediaPeers.clear();
    _activeIncomingMediaPeers.clear();
    _outgoingMediaProgress = null;
    _incomingMediaProgress = null;
    _cancelPendingPairing();
    _cancelPendingTrackOffer();
    await _service.stop();
    _metadataRequests.clear();
    _mediaFailures.clear();
    _notifySafely();
  }

  /// Broadcasts a fresh UDP announcement and probes all paired peers directly
  /// over TCP in case Wi-Fi drops broadcasts.
  Future<void> refreshDiscovery() async {
    if (_disposed || _scanning) return;
    if (!_service.isRunning) {
      await start();
      if (!_service.isRunning) return;
    }
    _scanning = true;
    _error = null;
    _notifySafely();
    try {
      await _service.broadcastNow();
      final peers = pairedPeers.where((p) => p.hasEndpoint).toList();
      await Future.wait([
        for (final peer in peers)
          _service
              .probePeer(peer.lastHost, peer.lastPort)
              .catchError(
                (_) => DiscoveredSyncPeer(
                  deviceId: '',
                  displayName: '',
                  platform: '',
                  host: '',
                  port: 0,
                  protocolVersion: kLanSyncProtocolVersion,
                  vectorDigest: '',
                  lastSeenAt: 0,
                ),
              ),
      ]);
    } finally {
      _scanning = false;
      _notifySafely();
    }
  }

  /// Probes a peer directly by `host:port` and adds it to discovered peers.
  Future<DiscoveredSyncPeer> probeEndpoint(String input) async {
    final parsed = parseSyncEndpoint(input, allowLoopback: loopbackOnly);
    if (parsed == null) {
      throw const LanSyncException(
        'Enter a valid local IPv4 address and port.',
      );
    }
    if (!_service.isRunning) {
      await start();
    }
    return _service.probePeer(parsed.host, parsed.port);
  }

  /// Starts pairing with a discovered peer. Both devices must confirm the
  /// 6-digit verification code via [confirmPairing].
  Future<SyncPeer> pairWith(DiscoveredSyncPeer peer) async {
    if (!_service.isRunning) {
      await start();
    }
    _error = null;
    _notifySafely();
    try {
      return await _service.pairWithPeer(
        host: peer.host,
        port: peer.port,
        onConfirm: _requestConfirmation,
      );
    } on LanSyncException catch (e) {
      _error = e.message;
      _notifySafely();
      rethrow;
    }
  }

  /// Responds to an active incoming or outgoing pairing confirmation prompt.
  void confirmPairing(bool accepted) {
    final pending = _pendingPairing;
    if (pending == null) return;
    _pendingPairing = null;
    if (!pending.completer.isCompleted) {
      pending.completer.complete(accepted);
    }
    _notifySafely();
  }

  /// Sends a single track file to a nearby device (works even if unpaired).
  /// Returns `true` if the receiver accepted and saved the file.
  Future<bool> sendTrackToDevice({
    required String host,
    required int port,
    required String filePath,
    required String title,
    required String artist,
  }) async {
    if (!_service.isRunning) {
      await start();
    }
    _error = null;
    _lastStatus = null;
    _notifySafely();
    try {
      final accepted = await _service.sendTrackToDevice(
        host: host,
        port: port,
        filePath: filePath,
        title: title,
        artist: artist,
      );
      _lastStatus = accepted ? 'Track sent' : 'Transfer declined';
      return accepted;
    } on LanSyncException catch (e) {
      _error = e.message;
      _lastStatus = null;
      rethrow;
    } catch (_) {
      _error = 'Could not send track.';
      _lastStatus = null;
      rethrow;
    } finally {
      _notifySafely();
    }
  }

  /// Accepts or rejects a specific incoming single-track offer.
  void respondToTrackOffer(IncomingTrackOffer offer, bool accepted) {
    final index = _pendingTrackOffers.indexWhere(
      (entry) => identical(entry.offer, offer),
    );
    if (index < 0) return;
    final entry = _pendingTrackOffers.removeAt(index);
    if (!entry.completer.isCompleted) {
      entry.completer.complete(accepted);
    }
    _notifySafely();
  }

  /// Accepts or rejects every queued incoming single-track offer.
  void respondToAllTrackOffers(bool accepted) {
    if (_pendingTrackOffers.isEmpty) return;
    final entries = List.of(_pendingTrackOffers);
    _pendingTrackOffers.clear();
    for (final entry in entries) {
      if (!entry.completer.isCompleted) {
        entry.completer.complete(accepted);
      }
    }
    _notifySafely();
  }

  Future<bool> _handleIncomingTrackOffer(IncomingTrackOffer offer) {
    if (_disposed) return Future.value(false);
    final completer = Completer<bool>();
    _pendingTrackOffers.add((offer: offer, completer: completer));
    _notifySafely();
    return completer.future;
  }

  void _cancelPendingTrackOffer() {
    respondToAllTrackOffers(false);
  }

  void setPeerEnabled(String deviceId, bool enabled) {
    _metadataRequests.remove(deviceId);
    localLibrary.setSyncPeerEnabled(deviceId: deviceId, enabled: enabled);
  }

  void removePeer(String deviceId) {
    _metadataRequests.remove(deviceId);
    localLibrary.removeSyncPeer(deviceId);
  }

  // An artwork delta must not overtake the operation that identifies its
  // winning hash. Share the exchange with discovery and concurrent edits.
  Future<({int received, int sent})> _syncOps(SyncPeer peer) =>
      _inFlightSyncs.putIfAbsent(peer.deviceId, () async {
        _bannerClearTimer?.cancel();
        _bannerResult = null;
        _activeOutgoingOpsPeers[peer.deviceId] = peer.displayName;
        _notifySafely();
        var sent = 0;
        var received = 0;
        try {
          do {
            final before = _lastLocalSeq;
            final result = await _service.syncWithPeer(peer);
            sent += result.sent;
            received += result.received;
            if (before == _lastLocalSeq) break;
          } while (_canSend(peer.deviceId));
          if (received > 0 || sent > 0) {
            _setBannerResult(
              LanSyncBannerStatus(
                kind: LanSyncActivityKind.completed,
                peerName: peer.displayName,
              ),
              const Duration(milliseconds: 3500),
            );
          }
          return (sent: sent, received: received);
        } finally {
          _activeOutgoingOpsPeers.remove(peer.deviceId);
          _inFlightSyncs.remove(peer.deviceId);
          _notifySafely();
        }
      });

  bool _canSend(String id) =>
      !_disposed &&
      _service.isRunning &&
      localLibrary.syncPeerById(id)?.syncEnabled == true;

  /// Exchanges missing operations with a paired, sync-enabled peer.
  Future<({int received, int sent})> syncWithPeer(String deviceId) async {
    final peer = localLibrary.syncPeerById(deviceId);
    if (peer == null) {
      throw const LanSyncException('Peer not found.');
    }
    if (!_service.isRunning) {
      await start();
    }
    _error = null;
    _lastStatus = null;
    _metadataRequests.remove(deviceId);
    final sync = _syncOps(peer);
    _notifySafely();
    try {
      final result = await sync;
      _lastStatus =
          'Synced metadata with ${peer.displayName}: '
          '↓${result.received} ↑${result.sent}';
      _setBannerResult(
        LanSyncBannerStatus(
          kind: LanSyncActivityKind.completed,
          peerName: peer.displayName,
        ),
        const Duration(milliseconds: 3500),
      );
      return result;
    } on LanSyncException catch (e) {
      _error = e.message;
      _lastStatus = null;
      _setBannerResult(
        LanSyncBannerStatus(
          kind: LanSyncActivityKind.error,
          peerName: peer.displayName,
          errorMessage: e.message,
        ),
        const Duration(seconds: 6),
      );
      rethrow;
    } catch (_) {
      _error = 'Could not sync with ${peer.displayName}.';
      _lastStatus = null;
      _setBannerResult(
        LanSyncBannerStatus(
          kind: LanSyncActivityKind.error,
          peerName: peer.displayName,
          errorMessage: _error,
        ),
        const Duration(seconds: 6),
      );
      rethrow;
    } finally {
      _notifySafely();
    }
  }

  /// Pushes missing audio files and custom covers to a paired, sync-enabled peer
  /// over an encrypted `sone-transfer:2:` brokered session.
  Future<void> pushMediaDelta(String deviceId) async {
    final peer = localLibrary.syncPeerById(deviceId);
    if (peer == null) {
      throw const LanSyncException('Peer not found.');
    }
    if (_inFlightMediaSyncs.contains(deviceId)) return;
    if (!_service.isRunning) {
      await start();
    }
    _error = null;
    _lastStatus = 'Sending missing audio files to ${peer.displayName}…';
    _inFlightMediaSyncs.add(deviceId);
    _bannerClearTimer?.cancel();
    _bannerResult = null;
    _outgoingMediaProgress = null;
    _activeOutgoingMediaPeers[deviceId] = peer.displayName;
    _notifySafely();
    try {
      final pending = localLibrary.pendingSyncMediaForPeer(deviceId);
      await _syncOps(peer);
      if (!_canSend(deviceId)) throw const LanSyncException('Sync stopped.');
      await _service.pushMediaDeltaToPeer(peer);
      localLibrary.clearPendingSyncMediaForPeer(deviceId, pending);
      _lastStatus = 'Audio sync complete with ${peer.displayName}';
      _setBannerResult(
        LanSyncBannerStatus(
          kind: LanSyncActivityKind.completed,
          peerName: peer.displayName,
        ),
        const Duration(milliseconds: 3500),
      );
    } on LanSyncException catch (e) {
      _error = e.message;
      _lastStatus = null;
      _setBannerResult(
        LanSyncBannerStatus(
          kind: LanSyncActivityKind.error,
          peerName: peer.displayName,
          errorMessage: e.message,
        ),
        const Duration(seconds: 6),
      );
      rethrow;
    } catch (_) {
      _error = 'Audio sync failed with ${peer.displayName}.';
      _lastStatus = null;
      _setBannerResult(
        LanSyncBannerStatus(
          kind: LanSyncActivityKind.error,
          peerName: peer.displayName,
          errorMessage: _error,
        ),
        const Duration(seconds: 6),
      );
      rethrow;
    } finally {
      _activeOutgoingMediaPeers.remove(deviceId);
      _outgoingMediaProgress = null;
      _inFlightMediaSyncs.remove(deviceId);
      if (_error == null && _canSend(deviceId)) {
        unawaited(_pushPendingMedia(peer));
      }
      _notifySafely();
    }
  }

  /// Runs delta op sync with every paired, enabled peer that has an endpoint.
  Future<void> syncAllEnabledPeers() async {
    if (_disposed) return;
    if (!_service.isRunning) {
      await start();
      if (!_service.isRunning) return;
    }
    for (final peer in pairedPeers) {
      if (!peer.syncEnabled || !peer.hasEndpoint) continue;
      try {
        await _syncOps(peer);
      } catch (_) {
        // Offline or unreachable peers catch up on the next refresh/resume.
      }
    }
  }

  Future<void> setDisplayName(String name) async {
    await localLibrary.setSyncDisplayName(name);
    _service.displayName = localLibrary.syncDisplayName;
    if (_service.isRunning) {
      unawaited(_service.broadcastNow());
    }
    _notifySafely();
  }

  Future<bool> _handleIncomingPairing(SyncPairingRequest request) =>
      _requestConfirmation(request);

  Future<bool> _requestConfirmation(SyncPairingRequest request) {
    if (_disposed) return Future.value(false);
    _cancelPendingPairing();
    final completer = Completer<bool>();
    _pendingPairing = (request: request, completer: completer);
    _notifySafely();
    return completer.future;
  }

  void _cancelPendingPairing() {
    final pending = _pendingPairing;
    _pendingPairing = null;
    if (pending != null && !pending.completer.isCompleted) {
      pending.completer.complete(false);
    }
  }

  void _handlePeerPaired(SyncPeer peer) {
    _metadataRequests.remove(peer.deviceId);
    localLibrary.upsertSyncPeer(peer);
    if (peer.syncEnabled && peer.hasEndpoint) {
      _syncOps(peer).ignore();
      unawaited(_pushPendingMedia(peer));
    }
    _maybeAutoSync();
  }

  void _handlePeerSeen(
    String deviceId,
    String displayName,
    String platform,
    String host,
    int port,
    int seenAt,
  ) {
    final peer = localLibrary.syncPeerById(deviceId);
    if (peer != null && (peer.lastHost != host || peer.lastPort != port)) {
      _metadataRequests.remove(deviceId);
      _lastSyncAttempt.remove(deviceId);
      _mediaFailures.remove(deviceId);
    }
    localLibrary.updateSyncPeerEndpoint(
      deviceId: deviceId,
      displayName: displayName,
      platform: platform,
      host: host,
      port: port,
      lastSeenAt: seenAt,
    );
    final current = localLibrary.syncPeerById(deviceId);
    if (current != null && current.hasEndpoint) {
      unawaited(_pushPendingMedia(current));
    }
    _maybeAutoSync();
  }

  void _handleServiceChanged() {
    _notifySafely();
    _maybeAutoSync();
  }

  List<String> _requestTransferMetadata(String peerId) {
    final missing = localLibrary.missingTransferMetadata;
    if (_disposed || missing.isEmpty) return const [];
    final requested = _metadataRequests[peerId];
    return missing
        .where((sig) => requested == null || !requested.contains(sig))
        .take(kMaxLanMetadataRepairSignatures)
        .toList(growable: false);
  }

  void _maybeAutoSync() {
    if (_disposed || !_service.isRunning) return;
    final myVector = localLibrary.syncEngine.vectorDigest;
    final now = DateTime.now();
    final missing = localLibrary.missingTransferMetadata;
    for (final discovered in _service.discoveredPeers) {
      final paired = localLibrary.syncPeerById(discovered.deviceId);
      if (paired == null || !paired.syncEnabled) continue;
      final target = paired.copyWith(
        lastHost: discovered.host,
        lastPort: discovered.port,
      );
      final vectorDiffers =
          discovered.vectorDigest.isNotEmpty &&
          discovered.vectorDigest != myVector;
      final requested = _metadataRequests[paired.deviceId];
      final needsRepair =
          missing.isNotEmpty &&
          (requested == null || !requested.containsAll(missing));
      if ((vectorDiffers || needsRepair) && !isSyncingPeer(paired.deviceId)) {
        final lastAttempt = _lastSyncAttempt[paired.deviceId];
        if (lastAttempt == null ||
            now.difference(lastAttempt) >= const Duration(seconds: 5)) {
          _lastSyncAttempt[paired.deviceId] = now;
          _syncOps(target).ignore();
        }
      }
      unawaited(_pushPendingMedia(target));
    }
  }

  Future<void> _pushPendingMedia(SyncPeer target) async {
    final id = target.deviceId;
    if (!_canSend(id) || _inFlightMediaSyncs.contains(id)) return;
    final failure = _mediaFailures[id];
    if (failure != null &&
        DateTime.now().difference(failure) < const Duration(seconds: 5)) {
      return;
    }
    var pending = localLibrary.pendingSyncMediaForPeer(id);
    if (pending.isEmpty) return;
    _inFlightMediaSyncs.add(id);
    _bannerClearTimer?.cancel();
    _bannerResult = null;
    _outgoingMediaProgress = null;
    _activeOutgoingMediaPeers[id] = target.displayName;
    _notifySafely();
    try {
      while (pending.isNotEmpty && _canSend(id)) {
        try {
          if (pending.keys.any(localLibrary.hasCustomArtwork)) {
            await _syncOps(target);
            if (!_canSend(id)) return;
          }
          await _service.pushMediaDeltaToPeer(
            target,
            trackPaths: pending.keys.toSet(),
          );
          if (!_canSend(id)) return;
          localLibrary.clearPendingSyncMediaForPeer(id, pending);
          _mediaFailures.remove(id);
          _setBannerResult(
            LanSyncBannerStatus(
              kind: LanSyncActivityKind.completed,
              peerName: target.displayName,
            ),
            const Duration(milliseconds: 3500),
          );
        } catch (error) {
          if (!_canSend(id)) return;
          // A replaced cover can invalidate the file being streamed. Send
          // the newer snapshot immediately; throttle only unchanged failures.
          if (mapEquals(pending, localLibrary.pendingSyncMediaForPeer(id))) {
            _mediaFailures[id] = DateTime.now();
            _error = error is LanSyncException
                ? error.message
                : 'Audio sync failed with ${target.displayName}.';
            _setBannerResult(
              LanSyncBannerStatus(
                kind: LanSyncActivityKind.error,
                peerName: target.displayName,
                errorMessage: _error,
              ),
              const Duration(seconds: 6),
            );
            return;
          }
        }
        pending = localLibrary.pendingSyncMediaForPeer(id);
      }
    } finally {
      _activeOutgoingMediaPeers.remove(id);
      _outgoingMediaProgress = null;
      _inFlightMediaSyncs.remove(id);
      _notifySafely();
    }
  }

  void _onLibraryChanged() {
    if (_disposed) return;
    _service.displayName = localLibrary.syncDisplayName;
    if (localLibrary.missingTransferMetadata.isEmpty) _metadataRequests.clear();
    final currentSeq = localLibrary.syncEngine.store.readLocalSeq(
      localLibrary.syncDeviceId,
    );
    final currentMediaDigest = localLibrary.libraryMediaDigest;
    final opsChanged = currentSeq > _lastLocalSeq;
    final mediaChanged = currentMediaDigest != _lastMediaDigest;
    if (opsChanged) _lastLocalSeq = currentSeq;
    if (mediaChanged) _lastMediaDigest = currentMediaDigest;
    if (_service.isRunning) {
      if (opsChanged || mediaChanged) {
        unawaited(_service.broadcastNow());
      }
      for (final peer in pairedPeers) {
        if (!peer.syncEnabled || !peer.hasEndpoint) continue;
        if (opsChanged) _syncOps(peer).ignore();
        unawaited(_pushPendingMedia(peer));
      }
    }
    _notifySafely();
  }

  void _notifySafely() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _bannerClearTimer?.cancel();
    _bannerClearTimer = null;
    localLibrary.removeListener(_onLibraryChanged);
    _cancelPendingPairing();
    _cancelPendingTrackOffer();
    _service.stop().ignore();
    super.dispose();
  }
}
