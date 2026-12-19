import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Operation types replicated by Stage 2 continuous LAN sync.
enum SyncOpKind {
  trackMeta('track_meta'),
  trackDelete('track_delete'),
  favorite('favorite'),
  playlist('playlist'),
  playlistTrack('playlist_track');

  const SyncOpKind(this.wire);
  final String wire;

  static SyncOpKind? tryParse(String? value) {
    for (final kind in values) {
      if (kind.wire == value) return kind;
    }
    return null;
  }
}

/// Deterministic total order for Last-Write-Wins conflict resolution.
///
/// Higher [lamportA] wins; ties break lexicographically by [originA].
int compareSyncLww(int lamportA, String originA, int lamportB, String originB) {
  if (lamportA != lamportB) return lamportA.compareTo(lamportB);
  return originA.compareTo(originB);
}

/// Builds the canonical LWW entity key for a playlist membership record.
String playlistTrackEntityId(String playlistId, String trackKey) =>
    '$playlistId\u0000$trackKey';

/// Computes a short deterministic digest for a version vector map.
String computeVectorDigest(Map<String, int> vector) {
  if (vector.isEmpty) return '0';
  final keys = vector.keys.toList()..sort();
  final buffer = StringBuffer();
  for (final key in keys) {
    final seq = vector[key] ?? 0;
    if (seq <= 0) continue;
    buffer
      ..write(key)
      ..write(':')
      ..write(seq)
      ..write(';');
  }
  if (buffer.isEmpty) return '0';
  final hash = sha256.convert(utf8.encode(buffer.toString())).toString();
  return hash.substring(0, 16);
}

/// Immutable replicated operation keyed by `(originDeviceId, seq)`.
final class SyncOp {
  const SyncOp({
    required this.originDeviceId,
    required this.seq,
    required this.lamportTs,
    required this.kind,
    required this.entityId,
    required this.payload,
  });

  final String originDeviceId;
  final int seq;
  final int lamportTs;
  final SyncOpKind kind;
  final String entityId;
  final Map<String, Object?> payload;

  String get id => '$originDeviceId:$seq';

  Map<String, Object?> toJson() => {
    'o': originDeviceId,
    's': seq,
    't': lamportTs,
    'k': kind.wire,
    'e': entityId,
    'p': payload,
  };

  static SyncOp? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final origin = raw['o'];
    final seq = raw['s'];
    final lamport = raw['t'];
    final kindWire = raw['k'];
    final entityId = raw['e'];
    final payload = raw['p'];
    final kind = kindWire is String ? SyncOpKind.tryParse(kindWire) : null;
    if (origin is! String || origin.isEmpty || origin.length > 64) return null;
    if (seq is! int || seq <= 0) return null;
    if (lamport is! int || lamport < 0) return null;
    if (kind == null) return null;
    if (entityId is! String || entityId.isEmpty || entityId.length > 4096) {
      return null;
    }
    if (payload is! Map) return null;
    final normalized = <String, Object?>{};
    for (final entry in payload.entries) {
      if (entry.key is! String) return null;
      normalized[entry.key as String] = entry.value;
    }
    return SyncOp(
      originDeviceId: origin,
      seq: seq,
      lamportTs: lamport,
      kind: kind,
      entityId: entityId,
      payload: normalized,
    );
  }
}

/// Persisted winning state for a single `(kind, entityId)` pair.
final class SyncLwwEntry {
  const SyncLwwEntry({
    required this.kind,
    required this.entityId,
    required this.lamportTs,
    required this.originDeviceId,
    required this.payload,
  });

  final SyncOpKind kind;
  final String entityId;
  final int lamportTs;
  final String originDeviceId;
  final Map<String, Object?> payload;
}

/// Storage backend for [SyncReplicationEngine].
abstract interface class SyncOpStore {
  T runInTransaction<T>(T Function() action);
  Map<String, int> readVersionVector();
  int readLamportClock();
  bool hasOp(String originDeviceId, int seq);
  void putOp(SyncOp op);
  List<SyncOp> readOpsAfter(Map<String, int> peerSeen);
  SyncLwwEntry? readLwwState(SyncOpKind kind, String entityId);
  void putLwwState(SyncLwwEntry entry);
  void writeVersionVectorEntry(String deviceId, int maxSeq);
  void writeLamportClock(int value);
  int readLocalSeq(String localDeviceId);
  void writeLocalSeq(String localDeviceId, int seq);
  List<SyncLwwEntry> readAllLwwState([SyncOpKind? kind]);
}

/// Loop-free, deterministic replication engine using `op_log`, contiguous
/// version vectors, Lamport clocks, and LWW conflict resolution.
final class SyncReplicationEngine {
  SyncReplicationEngine({
    required this.localDeviceId,
    required this.store,
    this.applyInTransaction,
    this.onApplied,
  });

  final String localDeviceId;
  final SyncOpStore store;

  /// Invoked inside the same transaction as op-log / vector / LWW writes so
  /// downstream catalog updates either commit or roll back atomically with them.
  final void Function(List<SyncOp> won)? applyInTransaction;
  final void Function(List<SyncOp> applied)? onApplied;

  Map<String, int> get versionVector => store.readVersionVector();

  String get vectorDigest => computeVectorDigest(versionVector);

  /// Records a new local edit, assigning the next local `seq` and Lamport clock.
  SyncOp recordLocal({
    required SyncOpKind kind,
    required String entityId,
    required Map<String, Object?> payload,
  }) => store.runInTransaction(() {
    final nextSeq = store.readLocalSeq(localDeviceId) + 1;
    final nextLamport = store.readLamportClock() + 1;
    final op = SyncOp(
      originDeviceId: localDeviceId,
      seq: nextSeq,
      lamportTs: nextLamport,
      kind: kind,
      entityId: entityId,
      payload: Map<String, Object?>.from(payload),
    );
    store.putOp(op);
    store.writeLocalSeq(localDeviceId, nextSeq);
    store.writeLamportClock(nextLamport);
    _advanceContiguousVector(localDeviceId);
    _applyLwwIfNewer(op);
    return op;
  });

  /// Applies incoming remote operations idempotently.
  ///
  /// Preserves each operation's original `(originDeviceId, seq)` and never
  /// increments the local sequence number or re-emits the operation.
  /// Returns the list of operations that won LWW resolution and updated state.
  List<SyncOp> applyRemoteOps(Iterable<SyncOp> ops) {
    final applied = store.runInTransaction(() {
      final won = <SyncOp>[];
      var clock = store.readLamportClock();
      final touchedOrigins = <String>{};

      for (final op in ops) {
        if (store.hasOp(op.originDeviceId, op.seq)) {
          continue;
        }
        store.putOp(op);
        touchedOrigins.add(op.originDeviceId);
        if (op.lamportTs > clock) {
          clock = op.lamportTs;
        }
        if (_applyLwwIfNewer(op)) {
          won.add(op);
        }
      }

      if (clock != store.readLamportClock()) {
        store.writeLamportClock(clock);
      }
      for (final origin in touchedOrigins) {
        _advanceContiguousVector(origin);
      }
      if (won.isNotEmpty) {
        applyInTransaction?.call(won);
      }
      return won;
    });
    if (applied.isNotEmpty) {
      onApplied?.call(applied);
    }
    return applied;
  }

  /// Returns all operations that [peerSeen] is missing.
  List<SyncOp> missingOpsFor(Map<String, int> peerSeen) =>
      store.readOpsAfter(peerSeen);

  SyncLwwEntry? stateFor(SyncOpKind kind, String entityId) =>
      store.readLwwState(kind, entityId);

  List<SyncLwwEntry> allState([SyncOpKind? kind]) =>
      store.readAllLwwState(kind);

  bool _applyLwwIfNewer(SyncOp op) {
    final existing = store.readLwwState(op.kind, op.entityId);
    if (existing != null &&
        compareSyncLww(
              op.lamportTs,
              op.originDeviceId,
              existing.lamportTs,
              existing.originDeviceId,
            ) <=
            0) {
      return false;
    }
    store.putLwwState(
      SyncLwwEntry(
        kind: op.kind,
        entityId: op.entityId,
        lamportTs: op.lamportTs,
        originDeviceId: op.originDeviceId,
        payload: Map<String, Object?>.from(op.payload),
      ),
    );
    return true;
  }

  void _advanceContiguousVector(String originDeviceId) {
    final vector = store.readVersionVector();
    var current = vector[originDeviceId] ?? 0;
    while (store.hasOp(originDeviceId, current + 1)) {
      current++;
    }
    if (current != (vector[originDeviceId] ?? 0)) {
      store.writeVersionVectorEntry(originDeviceId, current);
    }
  }
}

/// Deterministic in-memory [SyncOpStore] for tests and simulations.
final class InMemorySyncOpStore implements SyncOpStore {
  final Map<String, SyncOp> _ops = {};
  final Map<String, SyncLwwEntry> _lww = {};
  final Map<String, int> _vector = {};
  final Map<String, int> _localSeq = {};
  int _lamport = 0;

  static String _lwwKey(SyncOpKind kind, String entityId) =>
      '${kind.wire}\u0000$entityId';

  @override
  T runInTransaction<T>(T Function() action) => action();

  @override
  Map<String, int> readVersionVector() => Map<String, int>.from(_vector);

  @override
  int readLamportClock() => _lamport;

  @override
  bool hasOp(String originDeviceId, int seq) =>
      _ops.containsKey('$originDeviceId:$seq');

  @override
  void putOp(SyncOp op) {
    _ops.putIfAbsent(op.id, () => op);
  }

  @override
  List<SyncOp> readOpsAfter(Map<String, int> peerSeen) {
    final result = <SyncOp>[
      for (final op in _ops.values)
        if (op.seq > (peerSeen[op.originDeviceId] ?? 0)) op,
    ];
    result.sort((a, b) {
      final byOrigin = a.originDeviceId.compareTo(b.originDeviceId);
      if (byOrigin != 0) return byOrigin;
      return a.seq.compareTo(b.seq);
    });
    return result;
  }

  @override
  SyncLwwEntry? readLwwState(SyncOpKind kind, String entityId) =>
      _lww[_lwwKey(kind, entityId)];

  @override
  void putLwwState(SyncLwwEntry entry) {
    _lww[_lwwKey(entry.kind, entry.entityId)] = entry;
  }

  @override
  void writeVersionVectorEntry(String deviceId, int maxSeq) {
    _vector[deviceId] = maxSeq;
  }

  @override
  void writeLamportClock(int value) {
    _lamport = value;
  }

  @override
  int readLocalSeq(String localDeviceId) => _localSeq[localDeviceId] ?? 0;

  @override
  void writeLocalSeq(String localDeviceId, int seq) {
    _localSeq[localDeviceId] = seq;
  }

  @override
  List<SyncLwwEntry> readAllLwwState([SyncOpKind? kind]) {
    if (kind == null) return _lww.values.toList(growable: false);
    return [
      for (final entry in _lww.values)
        if (entry.kind == kind) entry,
    ];
  }
}
