final _spacePattern = RegExp(r'\s+');

final _featureSplitPattern = RegExp(
  r'(?:\s*[(\[]\s*(?:feat\.?|ft\.?|featuring|with|при\s+уч\.?)(?=\s|$)|\s+(?:feat\.?|ft\.?|featuring|with|при\s+уч\.?)(?=\s|$))',
  caseSensitive: false,
);

final _titleParenFeaturePattern = RegExp(
  r'\s*[(\[]\s*(?:feat\.?|ft\.?|featuring|при\s+уч\.?)\s+([^()\[\]]+?)\s*[)\]]',
  caseSensitive: false,
);

final _titleInlineFeaturePattern = RegExp(
  r'(?:\s+[-–—]\s*|\s+)(?:feat\.?|ft\.?|featuring|при\s+уч\.?)\s+(.+?)(?=\s*[(\[]|\s+[-–—]\s|$)',
  caseSensitive: false,
);

final _delimiterPattern = RegExp(
  r'\s*(?:;\s*|\s+/\s+|×|\s+x\s+|,\s*|\s+&\s+)\s*',
);

final _commaNoSplitNext = RegExp(
  r'^(?:the\b|jr\.?$|sr\.?$|ii$|iii$|iv$|inc\.?$)',
  caseSensitive: false,
);

final _andTheBandPattern = RegExp(r'^.+\s+&\s+the\s+.+$', caseSensitive: false);

const _protectedArtistNames = <String>{
  'above & beyond',
  'angus & julia stone',
  'belle & sebastian',
  'brooks & dunn',
  'chase & status',
  'crosby, stills & nash',
  'crosby, stills, nash & young',
  'earth, wind & fire',
  'hall & oates',
  'iron & wine',
  'mumford & sons',
  'of mice & men',
  'simon & garfunkel',
  'tegan & sara',
};

/// Canonical comparison key for grouping and matching artist names across
/// whitespace and casing variations.
String normalizeArtistKey(String name) =>
    name.trim().replaceAll(_spacePattern, ' ').toLowerCase();

/// Picks the cleaner display casing when merging multiple occurrences of the
/// same normalized artist key.
String preferredArtistLabel(String current, String candidate) {
  final trimmed = candidate.trim().replaceAll(_spacePattern, ' ');
  if (trimmed.isEmpty) return current;
  if (current.isEmpty) return trimmed;
  final currentLower = current == current.toLowerCase();
  final candidateLower = trimmed == trimmed.toLowerCase();
  if (currentLower && !candidateLower) return trimmed;
  return current;
}

/// Extracts featured artist credits from [title] while keeping version tags
/// such as `(Remix)` or `(Live)` untouched.
({String title, List<String> artists}) splitTitleFeatures(String title) {
  final trimmed = title.trim();
  if (trimmed.isEmpty) return (title: '', artists: const []);

  final rawArtists = <String>[];
  var cleaned = trimmed.replaceAllMapped(_titleParenFeaturePattern, (match) {
    final inner = match.group(1)?.trim() ?? '';
    if (inner.isNotEmpty) rawArtists.add(inner);
    return ' ';
  });

  cleaned = cleaned.replaceAllMapped(_titleInlineFeaturePattern, (match) {
    final inner = match.group(1)?.trim() ?? '';
    if (inner.isNotEmpty) rawArtists.add(inner);
    return ' ';
  });

  cleaned = cleaned.replaceAll(_spacePattern, ' ').trim();
  if (rawArtists.isEmpty) return (title: cleaned, artists: const []);

  final parsed = <String>[];
  final seen = <String>{};
  for (final segment in rawArtists) {
    for (final artist in _splitArtistSegment(segment, splitDelimiters: true)) {
      final key = normalizeArtistKey(artist);
      if (key.isNotEmpty && seen.add(key)) {
        parsed.add(artist);
      }
    }
  }
  return (title: cleaned, artists: List.unmodifiable(parsed));
}

/// Resolves the individual artist credits for a track while keeping the display
/// string untouched.
List<String> parseTrackArtists(
  String artist, {
  String title = '',
  List<String> explicitArtists = const [],
}) {
  final result = <String>[];
  final seen = <String>{};

  void addArtist(String raw) {
    final cleaned = _cleanArtistToken(raw);
    final key = normalizeArtistKey(cleaned);
    if (key.isEmpty || !seen.add(key)) return;
    result.add(cleaned);
  }

  if (explicitArtists.length > 1) {
    for (final raw in explicitArtists) {
      for (final item in _splitFeatureClauses(raw, splitDelimiters: false)) {
        addArtist(item);
      }
    }
  } else {
    final source = explicitArtists.length == 1
        ? explicitArtists.single
        : artist;
    for (final item in _splitFeatureClauses(source, splitDelimiters: true)) {
      addArtist(item);
    }
  }

  if (title.isNotEmpty) {
    for (final featured in splitTitleFeatures(title).artists) {
      addArtist(featured);
    }
  }

  return List.unmodifiable(result);
}

List<String> _splitFeatureClauses(
  String input, {
  required bool splitDelimiters,
}) {
  final cleaned = input.trim().replaceAll(_spacePattern, ' ');
  if (cleaned.isEmpty) return const [];

  final matches = _featureSplitPattern.allMatches(cleaned).toList();
  if (matches.isEmpty) {
    return _splitArtistSegment(cleaned, splitDelimiters: splitDelimiters);
  }

  final output = <String>[];
  var cursor = 0;
  for (final match in matches) {
    if (match.start > cursor) {
      final head = cleaned.substring(cursor, match.start);
      output.addAll(
        _splitArtistSegment(head, splitDelimiters: splitDelimiters),
      );
    }
    cursor = match.end;
  }
  if (cursor < cleaned.length) {
    final tail = cleaned.substring(cursor);
    // Featured clauses may include `&` / `,` even when explicit tags are used.
    output.addAll(_splitArtistSegment(tail, splitDelimiters: true));
  }
  return output;
}

List<String> _splitArtistSegment(
  String segment, {
  required bool splitDelimiters,
}) {
  var text = _cleanArtistToken(segment);
  if (text.isEmpty) return const [];
  if (!splitDelimiters) return [text];

  final normalized = normalizeArtistKey(text);
  if (_protectedArtistNames.contains(normalized) ||
      _andTheBandPattern.hasMatch(text)) {
    return [text];
  }

  final parts = <String>[];
  var start = 0;
  for (final match in _delimiterPattern.allMatches(text)) {
    final delimiter = match.group(0)!.trim();
    final left = _cleanArtistToken(text.substring(start, match.start));
    final right = text.substring(match.end).trimLeft();
    if (left.isEmpty || right.isEmpty) continue;

    if (delimiter == ',' && _commaNoSplitNext.hasMatch(right)) {
      continue;
    }

    // Preserve protected names appearing as a suffix/prefix before splitting.
    final wholeTail = normalizeArtistKey(text.substring(start));
    if (_protectedArtistNames.contains(wholeTail) ||
        _andTheBandPattern.hasMatch(text.substring(start))) {
      break;
    }

    parts.add(left);
    start = match.end;
  }

  final tail = _cleanArtistToken(text.substring(start));
  if (tail.isNotEmpty) parts.add(tail);
  return parts;
}

String _cleanArtistToken(String raw) {
  var value = raw.trim().replaceAll(_spacePattern, ' ');
  while (value.isNotEmpty) {
    if ((value.startsWith('(') && value.endsWith(')')) ||
        (value.startsWith('[') && value.endsWith(']'))) {
      value = value.substring(1, value.length - 1).trim();
      continue;
    }
    if (value.endsWith(')') && !value.contains('(')) {
      value = value.substring(0, value.length - 1).trim();
      continue;
    }
    if (value.endsWith(']') && !value.contains('[')) {
      value = value.substring(0, value.length - 1).trim();
      continue;
    }
    if (value.startsWith('(') && !value.contains(')')) {
      value = value.substring(1).trim();
      continue;
    }
    if (value.startsWith('[') && !value.contains(']')) {
      value = value.substring(1).trim();
      continue;
    }
    break;
  }
  return value;
}
