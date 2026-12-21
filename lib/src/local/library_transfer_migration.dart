part of 'local_library.dart';

String? _legacyMacTransferPath(Directory managedDir) {
  const suffix = '/Library/Application Support/sone/$_transferDirectoryName';
  const container = '/Library/Containers/dev.sone.sone/Data';
  final path = managedDir.path;
  if (!path.startsWith('/') || !path.endsWith(suffix)) return null;
  final home = path.substring(0, path.length - suffix.length);
  if (home.endsWith(container)) return null;
  return '$home$container$suffix';
}

void _repairMacTransferPaths(Database db, Directory managedDir) {
  final oldRoot = _legacyMacTransferPath(managedDir);
  if (oldRoot == null) return;
  final newRoot = managedDir.path;
  // Binary range for descendants of oldRoot, not similarly named folders.
  final oldRange = ['$oldRoot/', '${oldRoot}0'];
  // Retained paths are deliberate; do not reconsider them on every launch
  // when unrelated files may have since appeared at the destination.
  const marker = 'mac_transfer_paths_repaired';
  bool alreadyRepaired() =>
      db.select('SELECT 1 FROM local_meta WHERE key = ?', [marker]).isNotEmpty;
  if (alreadyRepaired() ||
      db.select('''
    SELECT 1 FROM local_transfer_media WHERE path >= ? AND path < ? LIMIT 1
    ''', oldRange).isEmpty) {
    return;
  }

  db.execute('BEGIN IMMEDIATE');
  try {
    if (!alreadyRepaired()) {
      _repairRegisteredMacTransferPaths(db, oldRoot, newRoot, oldRange);
      db.execute('INSERT INTO local_meta (key, value) VALUES (?, ?)', [
        marker,
        '1',
      ]);
    }
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

void _repairRegisteredMacTransferPaths(
  Database db,
  String oldRoot,
  String newRoot,
  List<String> oldRange,
) {
  db.execute('''
    PRAGMA defer_foreign_keys = ON;
    CREATE TEMP TABLE mac_transfer_paths (
      old_path TEXT PRIMARY KEY,
      new_path TEXT NOT NULL UNIQUE,
      blocked INTEGER NOT NULL DEFAULT 0,
      old_mtime_ms INTEGER,
      new_mtime_ms INTEGER,
      size INTEGER
    );
    ''');
  final insert = db.prepare(
    'INSERT INTO mac_transfer_paths (old_path, new_path) VALUES (?, ?)',
  );
  try {
    for (final row in db.select('''
      SELECT path FROM local_transfer_media WHERE path >= ? AND path < ?
      ''', oldRange)) {
      final path = row['path'] as String;
      final relative = _macTransferRelativePath(path, oldRoot);
      if (relative != null) insert.execute([path, '$newRoot/$relative']);
    }
  } finally {
    insert.dispose();
  }

  // Do not merge two identities, including orphaned per-path state at the
  // destination. The source and its references remain usable in the old root.
  const pathTables = [
    'local_folder',
    'local_transfer_media',
    'local_track',
    'local_track_override',
    'local_embedded_art',
    'local_favorite',
    'local_removed_track',
    'local_duplicate_decision',
  ];
  db.execute('''
    UPDATE mac_transfer_paths SET blocked = 1
    WHERE ${pathTables.map((t) => 'EXISTS (SELECT 1 FROM $t WHERE path = new_path)').join(' OR ')}
      OR new_path IN (SELECT track_key FROM user_playlist_track)
      OR new_path IN (SELECT path FROM sync_pending_media)
    ''');

  final verify = db.prepare('''
    UPDATE mac_transfer_paths SET old_mtime_ms = ?, new_mtime_ms = ?, size = ?
    WHERE old_path = ?
    ''');
  try {
    for (final row in db.select('''
      SELECT m.old_path, m.new_path, COALESCE(t.size, r.size) AS size,
        COALESCE(t.mtime_ms, r.mtime_ms) AS mtime_ms,
        t.path IS NULL OR r.path IS NOT NULL OR d.decision IS 'hidden' AS exact
      FROM mac_transfer_paths m
      LEFT JOIN local_track t ON t.path = m.old_path
      LEFT JOIN local_removed_track r ON r.path = m.old_path
      LEFT JOIN local_duplicate_decision d ON d.path = m.old_path
      WHERE m.blocked = 0
      ''')) {
      final oldPath = row['old_path'] as String;
      final stats = _matchingMacTransferCopy(
        oldPath,
        row['new_path'] as String,
        expectedSize: row['size'] as int?,
        expectedMtimeMs: row['mtime_ms'] as int?,
        exact: row['exact'] == 1,
      );
      if (stats != null) {
        final (source, copy) = stats;
        verify.execute([
          source.modified.millisecondsSinceEpoch,
          copy.modified.millisecondsSinceEpoch,
          source.size,
          oldPath,
        ]);
      }
    }
  } finally {
    verify.dispose();
  }

  if (db
      .select(
        'SELECT 1 FROM mac_transfer_paths WHERE new_mtime_ms IS NULL LIMIT 1',
      )
      .isNotEmpty) {
    _insertMacTransferFolder(db, oldRoot, newRoot);
    db.execute(
      '''
      UPDATE local_track SET folder_path = ?
      WHERE folder_path != ? AND path IN (
        SELECT old_path FROM mac_transfer_paths WHERE new_mtime_ms IS NULL
      )
      ''',
      [oldRoot, oldRoot],
    );
  }
  db.execute('DELETE FROM mac_transfer_paths WHERE new_mtime_ms IS NULL');
  if (db.select('SELECT 1 FROM mac_transfer_paths LIMIT 1').isNotEmpty) {
    _insertMacTransferFolder(db, newRoot, oldRoot);
    _repairMacTransferArtwork(db, oldRoot, newRoot);
    db.execute(
      '''
      UPDATE local_track SET (path, folder_path, mtime_ms) = (
        SELECT new_path, ?, new_mtime_ms FROM mac_transfer_paths
        WHERE old_path = local_track.path
      ) WHERE path IN (SELECT old_path FROM mac_transfer_paths)
      ''',
      [newRoot],
    );
    for (final table in ['local_removed_track', 'local_duplicate_decision']) {
      db.execute('''
        UPDATE $table SET (path, mtime_ms) = (
          SELECT m.new_path,
            CASE WHEN $table.mtime_ms = m.old_mtime_ms AND $table.size = m.size
              THEN m.new_mtime_ms ELSE $table.mtime_ms END
          FROM mac_transfer_paths AS m WHERE m.old_path = $table.path
        ) WHERE path IN (SELECT old_path FROM mac_transfer_paths)
        ''');
    }
    for (final (table, key) in const [
      ('local_transfer_media', 'path'),
      ('local_transfer_track', 'path'),
      ('local_track_override', 'path'),
      ('local_embedded_art', 'path'),
      ('local_favorite', 'path'),
      ('user_playlist_track', 'track_key'),
      ('sync_pending_media', 'path'),
    ]) {
      db.execute('''
        UPDATE $table SET $key = (
          SELECT new_path FROM mac_transfer_paths WHERE old_path = $table.$key
        ) WHERE $key IN (SELECT old_path FROM mac_transfer_paths)
        ''');
    }
    db.execute(
      '''
      DELETE FROM local_folder WHERE path = ?
        AND NOT EXISTS (SELECT 1 FROM local_track WHERE folder_path = ?)
        AND NOT EXISTS (SELECT 1 FROM local_transfer_media WHERE path >= ? AND path < ?)
      ''',
      [oldRoot, oldRoot, ...oldRange],
    );
  }
  db.execute('DROP TABLE mac_transfer_paths');
}

void _insertMacTransferFolder(Database db, String path, String previousPath) {
  db.execute(
    '''
    INSERT OR IGNORE INTO local_folder (path, label, added_at) VALUES (
      ?,
      COALESCE((SELECT label FROM local_folder WHERE path = ?), ?),
      COALESCE((SELECT added_at FROM local_folder WHERE path = ?), ?)
    )
    ''',
    [
      path,
      previousPath,
      _transferFolderLabel,
      previousPath,
      DateTime.now().millisecondsSinceEpoch,
    ],
  );
}

void _repairMacTransferArtwork(Database db, String oldRoot, String newRoot) {
  final oldDir = '${File(oldRoot).parent.path}/custom_artwork';
  final newDir = '${File(newRoot).parent.path}/custom_artwork';
  final copies = <String, String?>{};
  for (final row in db.select('''
    SELECT t.path, t.artwork_path FROM local_track_override AS t
    JOIN mac_transfer_paths AS m ON t.path = m.old_path
    WHERE t.artwork_path != ''
    ''')) {
    final oldPath = row['artwork_path'] as String;
    final copy = copies.putIfAbsent(oldPath, () {
      final relative = _macTransferRelativePath(oldPath, oldDir);
      if (relative == null) return null;
      final newPath = '$newDir/$relative';
      return _matchingMacTransferCopy(oldPath, newPath) == null
          ? null
          : newPath;
    });
    if (copy != null) {
      db.execute(
        'UPDATE local_track_override SET artwork_path = ? WHERE path = ?',
        [copy, row['path']],
      );
    }
  }
}

String? _macTransferRelativePath(String path, String root) {
  if (!path.startsWith('$root/') || path.contains('\x00')) return null;
  final relative = path.substring(root.length + 1);
  return relative
          .split('/')
          .any((part) => part.isEmpty || part == '.' || part == '..')
      ? null
      : relative;
}

// The sandbox copy did not record file hashes and can give copies a new mtime.
// Compare a bounded amount of data from the same relative file in each tree.
// For hidden/uncatalogued media, require a full match before moving any state
// that can authorize deletion. Larger unverified files stay in the old root.
(FileStat, FileStat)? _matchingMacTransferCopy(
  String oldPath,
  String newPath, {
  int? expectedSize,
  int? expectedMtimeMs,
  bool exact = false,
}) {
  const sampleSize = 4096;
  final source = File(oldPath);
  final copy = File(newPath);
  try {
    final sourceStat = source.statSync();
    final copyStat = copy.statSync();
    final size = sourceStat.size;
    if (sourceStat.type != FileSystemEntityType.file ||
        copyStat.type != FileSystemEntityType.file ||
        size != copyStat.size ||
        (expectedSize != null && size != expectedSize) ||
        (expectedMtimeMs != null &&
            sourceStat.modified.millisecondsSinceEpoch != expectedMtimeMs) ||
        (exact && size > 3 * sampleSize) ||
        source.resolveSymbolicLinksSync() != oldPath ||
        copy.resolveSymbolicLinksSync() != newPath) {
      return null;
    }
    final a = source.openSync();
    try {
      final b = copy.openSync();
      try {
        bool equalAt(int offset, int length) {
          a.setPositionSync(offset);
          b.setPositionSync(offset);
          final bytes = a.readSync(length);
          return bytes.length == length &&
              listEquals(bytes, b.readSync(length));
        }

        final equal = size <= 3 * sampleSize
            ? equalAt(0, size)
            : equalAt(0, sampleSize) &&
                  equalAt((size - sampleSize) ~/ 2, sampleSize) &&
                  equalAt(size - sampleSize, sampleSize);
        if (equal &&
            _matchesTransferStat(oldPath, sourceStat) &&
            _matchesTransferStat(newPath, copyStat)) {
          return (sourceStat, copyStat);
        }
      } finally {
        b.closeSync();
      }
    } finally {
      a.closeSync();
    }
  } on FileSystemException {
    // Missing, unreadable, or changing files are not safe to remap.
  }
  return null;
}
