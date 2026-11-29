import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import 'design.dart';

/// Placeholder tab for upcoming multi-source search and external URL downloads.
final class SearchView extends StatelessWidget {
  const SearchView({required this.compact, super.key});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final pad = compact ? SoneSpace.lg : SoneSpace.xl;
    // TODO(search): Implement unified search across sources plus SoundCloud /
    // YouTube link pasting with download and audio format conversion.
    return Padding(
      padding: EdgeInsets.fromLTRB(pad, pad, pad, pad),
      child: Align(
        alignment: Alignment.topLeft,
        child: Semantics(
          header: true,
          child: Text(
            l10n.search,
            style: compact
                ? SoneType.headline.copyWith(fontSize: 25)
                : SoneType.headline,
          ),
        ),
      ),
    );
  }
}
