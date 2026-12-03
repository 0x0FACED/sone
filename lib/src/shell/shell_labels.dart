import '../../l10n/generated/app_localizations.dart';
import 'model.dart';

String sectionTitle(
  AppLocalizations l10n,
  LibrarySection section,
  String? value, [
  ShellController? model,
]) => switch (section) {
  LibrarySection.library => l10n.myMusic,
  LibrarySection.favorites => l10n.favorites,
  LibrarySection.search => l10n.search,
  LibrarySection.source =>
    value == null ? l10n.source : sourceName(l10n, value, model),
  LibrarySection.playlist =>
    value == null ? l10n.playlist : playlistName(l10n, value, model),
  LibrarySection.album => switch (model?.albumTitle(value ?? '') ??
      value?.split('\u0000').last) {
    null => l10n.album,
    '' => l10n.noAlbum,
    final name => name,
  },
  LibrarySection.artist => switch (model?.artistTitle(value ?? '') ?? value) {
    null => l10n.artist,
    '' => l10n.unknownArtist,
    final name => name,
  },
  LibrarySection.settings => l10n.settings,
};

// Fixtures use stable identifiers rather than labels as collection keys.
String sourceName(
  AppLocalizations l10n,
  String value, [
  ShellController? model,
]) {
  if (model?.isTransferredSource(value) == true) return l10n.transferredMusic;
  final knownTitle = model?.sourceTitle(value);
  final chat = model?.selectedChat;
  if (chat != null && chat.id.toString() == value) {
    return chat.isSavedMessages ? l10n.savedMessages : chat.title;
  }
  if (knownTitle != null && knownTitle.isNotEmpty) {
    return knownTitle;
  }
  return switch (value) {
    'savedMessages' => l10n.savedMessages,
    'musicCabinet' => 'Music Cabinet',
    'quietRadio' => l10n.quietRadio,
    _ => value,
  };
}

String playlistName(
  AppLocalizations l10n,
  String value, [
  ShellController? model,
]) {
  final customTitle = model?.playlistTitle(value);
  if (customTitle != null && customTitle.isNotEmpty) {
    return customTitle;
  }
  return switch (value) {
    'nightRoutes' => l10n.nightRoutes,
    'focus' => l10n.focusPlaylist,
    _ => value,
  };
}
