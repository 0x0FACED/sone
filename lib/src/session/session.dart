import 'package:flutter/foundation.dart';

import '../library.dart';

enum SessionStage { starting, credentials, authorizing, ready, failed }

enum AuthInput { apiId, apiHash, phone, code, password, email, emailCode }

typedef AuthPrompt = ({AuthInput input, bool rejected, int? errorCode});
typedef ReadAuthInput = Future<String> Function(AuthPrompt prompt);

enum SessionProblem {
  profile,
  telegram,
  authorization,
  authorizationUnsupported,
  catalog,
  credentials,
}

abstract class MusicSession extends ChangeNotifier {
  SessionStage get stage;
  AuthInput? get input;
  bool get rejected;
  SessionProblem? get problem;
  int? get errorCode;
  SourceChat? get selectedChat;
  List<Track> get tracks;
  bool get syncing;
  bool get syncFailed;

  Future<void> start({bool replaceCredentials = false});
  void submit(String value);
  Future<List<SourceChat>> chats(String query);
  Future<void> selectChat(SourceChat chat);
  Future<void> sync();
  Future<String> download(Track track);

  /// Cancels outstanding work, closes native/local resources, and disposes.
  Future<void> close();
}
