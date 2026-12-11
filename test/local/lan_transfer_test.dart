import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/transfer/lan_transfer.dart';

void main() {
  test(
    'wrong QR secret leaves the receiver available for the intended peer',
    () async {
      final received = BytesBuilder();
      final commit = Completer<void>();
      final payloadRead = Completer<void>();
      final offer = await LanReceiver.open(
        loopbackOnly: true,
        receive: (data, _) async {
          await for (final bytes in data) {
            received.add(bytes);
          }
          payloadRead.complete();
          await commit.future;
        },
      );
      addTearDown(offer.close);
      addTearDown(() {
        if (!commit.isCompleted) commit.complete();
      });
      final code = offer.code;
      final firstTokenChar = code.lastIndexOf(':') + 1;
      final badCode = code.replaceRange(
        firstTokenChar,
        firstTokenChar + 1,
        code[firstTokenChar] == 'A' ? 'B' : 'A',
      );
      await expectLater(
        LanSender.connect(badCode, allowLoopback: true),
        throwsException,
      );
      final sender = await LanSender.connect(code, allowLoopback: true);
      addTearDown(sender.close);
      final original = Uint8List.fromList(
        List.generate(150000, (i) => i % 251),
      );
      var acknowledged = false;
      final sending = sender
          .send(Stream.value(original))
          .then((_) => acknowledged = true);
      sending.ignore();
      await payloadRead.future;
      expect(received.takeBytes(), original);
      expect(acknowledged, isFalse);
      commit.complete();
      await sending;
      await offer.done;
      expect(acknowledged, isTrue);
      await expectLater(
        LanSender.connect(code, allowLoopback: true),
        throwsException,
      );
    },
  );

  test(
    'closing the receiver interrupts an active sender before commit',
    () async {
      final readFirstChunk = Completer<void>();
      var committed = false;
      final offer = await LanReceiver.open(
        loopbackOnly: true,
        receive: (data, _) async {
          await for (final _ in data) {
            if (!readFirstChunk.isCompleted) readFirstChunk.complete();
          }
          committed = true;
        },
      );
      addTearDown(offer.close);
      final sender = await LanSender.connect(offer.code, allowLoopback: true);
      addTearDown(sender.close);
      final source = StreamController<List<int>>();
      addTearDown(source.close);
      final sent = expectLater(sender.send(source.stream), throwsException);
      final received = expectLater(offer.done, throwsException);
      source.add([1, 2, 3]);
      await readFirstChunk.future;
      await offer.close();
      await sent;
      await received;
      expect(committed, isFalse);
    },
  );

  test('sender disconnect after EOF cancels publication', () async {
    final drained = Completer<void>();
    final publish = Completer<void>();
    final committed = Completer<bool>();
    final offer = await LanReceiver.open(
      loopbackOnly: true,
      receive: (data, isCancelled) async {
        await data.drain<void>();
        drained.complete();
        await publish.future;
        committed.complete(!isCancelled());
      },
    );
    addTearDown(offer.close);
    addTearDown(() {
      if (!publish.isCompleted) publish.complete();
    });
    final sender = await LanSender.connect(offer.code, allowLoopback: true);
    addTearDown(sender.close);
    final sent = expectLater(
      sender.send(Stream.value([1, 2, 3])),
      throwsException,
    );
    final received = expectLater(offer.done, throwsException);
    await drained.future;
    await sender.close();
    await received;
    publish.complete();
    expect(await committed.future, isFalse);
    await sent;
  });

  test(
    'two-phase exchange delivers head, request, and filtered tail',
    () async {
      final seenHead = BytesBuilder();
      final seenTail = BytesBuilder();
      final commit = Completer<void>();
      final tailRead = Completer<void>();

      final offer = await LanReceiver.openExchange(
        loopbackOnly: true,
        receive: (head, requestBlobs, _) async {
          await for (final chunk in head) {
            seenHead.add(chunk);
          }
          final blobs = await requestBlobs(() async => [7, 8, 9]);
          await for (final chunk in blobs) {
            seenTail.add(chunk);
          }
          tailRead.complete();
          await commit.future;
        },
      );
      addTearDown(offer.close);
      addTearDown(() {
        if (!commit.isCompleted) commit.complete();
      });

      final sender = await LanSender.connect(offer.code, allowLoopback: true);
      addTearDown(sender.close);
      expect(sender.supportsExchange, isTrue);

      late Uint8List receivedRequest;
      var acknowledged = false;
      final sending = sender
          .sendExchange(
            head: Stream.fromIterable([
              const <int>[],
              [1, 2, 3, 4],
            ]),
            tail: (request) {
              receivedRequest = request;
              return Stream.value([10, 11, 12]);
            },
          )
          .then((_) => acknowledged = true);
      sending.ignore();

      await tailRead.future;
      expect(seenHead.takeBytes(), [1, 2, 3, 4]);
      expect(receivedRequest, [7, 8, 9]);
      expect(seenTail.takeBytes(), [10, 11, 12]);
      expect(acknowledged, isFalse);

      commit.complete();
      await sending;
      await offer.done;
      expect(acknowledged, isTrue);
    },
  );
}
