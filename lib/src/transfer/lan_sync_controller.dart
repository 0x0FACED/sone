import 'dart:async';

import 'package:flutter/foundation.dart';

import '../local/local_library.dart';
import 'lan_sync.dart';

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
      final delta = localLibrary.exportLibraryDelta(trackPaths: trackPaths);
      return (head: delta.head, tail: delta.tail);
    };
    _service.mediaImporter = (head, requestBlobs, isCancelled) async {
      await localLibrary.importLibraryDelta(
        head,
        requestBlobs,
        isCancelled: isCancelled,
        preserveSyncState: true,
      );
    };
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
  final Set<String> _inFlightSyncs = {};
  final Set<String> _inFlightMediaSyncs = {};
  final Map<String, DateTime> _lastSyncAttempt = {};
  final Map<String, DateTime> _lastMediaAttempt = {};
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
  bool isSyncingPeer(String deviceId) => _inFlightSyncs.contains(deviceId);
  bool isMediaSyncingPeer(String deviceId) =>
      _inFlightMediaSyncs.contains(deviceId);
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
    } catch (e) {
      _error = e is LanSyncException ? e.message : 'Could not start LAN sync.';
    } finally {
      _starting = false;
      _notifySafely();
    }
  }

  Future<void> stop() async {
    _cancelPendingPairing();
    _cancelPendingTrackOffer();
    await _service.stop();
    _metadataRequests.clear();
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
    _inFlightSyncs.add(deviceId);
    _notifySafely();
    try {
      final result = await _service.syncWithPeer(peer);
      _lastStatus =
          'Synced metadata with ${peer.displayName}: '
          '↓${result.received} ↑${result.sent}';
      return result;
    } on LanSyncException catch (e) {
      _error = e.message;
      _lastStatus = null;
      rethrow;
    } catch (_) {
      _error = 'Could not sync with ${peer.displayName}.';
      _lastStatus = null;
      rethrow;
    } finally {
      _inFlightSyncs.remove(deviceId);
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
    _notifySafely();
    try {
      final pending = localLibrary.pendingSyncMediaForPeer(deviceId);
      await _service.pushMediaDeltaToPeer(peer);
      localLibrary.clearPendingSyncMediaForPeer(deviceId, pending);
      _lastStatus = 'Audio sync complete with ${peer.displayName}';
    } on LanSyncException catch (e) {
      _error = e.message;
      _lastStatus = null;
      rethrow;
    } catch (_) {
      _error = 'Audio sync failed with ${peer.displayName}.';
      _lastStatus = null;
      rethrow;
    } finally {
      _inFlightMediaSyncs.remove(deviceId);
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
        await _service.syncWithPeer(peer);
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
    }
    localLibrary.updateSyncPeerEndpoint(
      deviceId: deviceId,
      displayName: displayName,
      platform: platform,
      host: host,
      port: port,
      lastSeenAt: seenAt,
    );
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
      if ((vectorDiffers || needsRepair) &&
          !_inFlightSyncs.contains(paired.deviceId)) {
        final lastAttempt = _lastSyncAttempt[paired.deviceId];
        if (lastAttempt == null ||
            now.difference(lastAttempt) >= const Duration(seconds: 5)) {
          _inFlightSyncs.add(paired.deviceId);
          _lastSyncAttempt[paired.deviceId] = now;
          unawaited(
            _service
                .syncWithPeer(target)
                .catchError((_) => (received: 0, sent: 0))
                .whenComplete(() {
                  _inFlightSyncs.remove(paired.deviceId);
                  _notifySafely();
                }),
          );
        }
      }
      _maybePushPendingMediaToPeer(
        peerId: paired.deviceId,
        target: target,
        now: now,
      );
    }
  }

  void _maybePushPendingMediaToPeer({
    required String peerId,
    required SyncPeer target,
    required DateTime now,
  }) {
    if (_disposed || !_service.isRunning) return;
    if (_inFlightMediaSyncs.contains(peerId)) return;
    final pending = localLibrary.pendingSyncMediaForPeer(peerId);
    if (pending.isEmpty) return;
    final lastAttempt = _lastMediaAttempt[peerId];
    if (lastAttempt != null &&
        now.difference(lastAttempt) < const Duration(seconds: 5)) {
      return;
    }
    final paths = pending.toSet();
    _inFlightMediaSyncs.add(peerId);
    _lastMediaAttempt[peerId] = now;
    unawaited(
      _service
          .pushMediaDeltaToPeer(target, trackPaths: paths)
          .then((_) => localLibrary.clearPendingSyncMediaForPeer(peerId, paths))
          .catchError((_) {})
          .whenComplete(() {
            _inFlightMediaSyncs.remove(peerId);
            _notifySafely();
          }),
    );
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
      unawaited(_pushLocalChanges(pushOps: opsChanged));
    }
    _notifySafely();
  }

  Future<void> _pushLocalChanges({bool pushOps = true}) async {
    for (final peer in pairedPeers) {
      if (!peer.syncEnabled || !peer.hasEndpoint) continue;
      if (pushOps && !_inFlightSyncs.contains(peer.deviceId)) {
        _inFlightSyncs.add(peer.deviceId);
        try {
          while (!_disposed && _service.isRunning) {
            final seqBefore = localLibrary.syncEngine.store.readLocalSeq(
              localLibrary.syncDeviceId,
            );
            await _service.syncWithPeer(peer);
            final seqAfter = localLibrary.syncEngine.store.readLocalSeq(
              localLibrary.syncDeviceId,
            );
            if (seqAfter == seqBefore) break;
          }
        } catch (_) {
          // Offline or unreachable peers catch up on the next discovery/sync.
        } finally {
          _inFlightSyncs.remove(peer.deviceId);
        }
      }
      DiscoveredSyncPeer? discovered;
      for (final candidate in _service.discoveredPeers) {
        if (candidate.deviceId == peer.deviceId) {
          discovered = candidate;
          break;
        }
      }
      if (discovered == null) continue;
      _maybePushPendingMediaToPeer(
        peerId: peer.deviceId,
        target: peer.copyWith(
          lastHost: discovered.host,
          lastPort: discovered.port,
        ),
        now: DateTime.now(),
      );
    }
  }

  void _notifySafely() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    localLibrary.removeListener(_onLibraryChanged);
    _cancelPendingPairing();
    _cancelPendingTrackOffer();
    _service.stop().ignore();
    super.dispose();
  }
}
