import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:openreader_native/api.dart';
import 'package:openreader_native/offline_library.dart';
import 'package:openreader_native/offline_store.dart';
import 'package:openreader_native/playback.dart';
import 'package:openreader_native/passages.dart';
import 'package:openreader_native/reader.dart';
import 'package:openreader_native/server_narration.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_config.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'repair guessed synchronization without changing audio, then follow a nonzero passage offline',
    (tester) async {
      final preferences = await SharedPreferences.getInstance();
      await configureServer(preferences);
      final api = OpenReaderApi(Uri.parse(testServer));
      await api.signIn(
        testEmail,
        const String.fromEnvironment('TEST_PASSWORD'),
      );
      final bytes = (await http.get(testInstaller.resolve('/sync-check.pdf')))
          .bodyBytes;
      final uploaded = await api.uploadPdf(bytes, 'Synchronization demo.pdf');
      Json payload = {};
      for (var i = 0; i < 180; i++) {
        final response = await api.post(
          '/api/documents/${uploaded['id']}/reader-bootstrap',
        );
        if (response['status'] == 'ready') {
          payload = object(response['payload']);
          break;
        }
        if (response['status'] == 'error') {
          fail('Synthetic PDF preparation failed.');
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      expect(payload, isNotEmpty);
      final store = await OfflineStore.open();
      final document = await store.save(
        origin: api.base.origin,
        account: 'sync-test',
        document: uploaded,
        payload: payload,
        bytes: bytes,
      );
      final cache = ServerNarration(document);
      expect(
        await cache.prepare(
          api,
          payload,
          canceled: () => false,
          onProgress: (message, _) => debugPrint(message),
        ),
        isTrue,
      );
      final recording = (await cache.load())!;
      final digest = (await sha256.bind(recording.audio.openRead()).first)
          .toString();
      final selected = object(
        jsonDecode(
          await File('${cache.directory.path}/selected.json').readAsString(),
        ),
      );
      final manifestFile = File(
        '${cache.directory.path}/${selected['profile']}/recording.json',
      );
      final manifest = object(jsonDecode(await manifestFile.readAsString()));
      for (final row in objects(manifest['timeline'])) {
        row['durationMs'] = 800;
        row.remove('durationSource');
      }
      await manifestFile.writeAsString(jsonEncode(manifest));
      await expectLater(
        cache.load(),
        throwsA(isA<SavedServerTimingException>()),
      );
      await preferences.setString('offline-source:${document.key}', 'server');
      await tester.pumpWidget(
        MaterialApp(home: OfflineLibraryPage(preferences: preferences)),
      );
      Future<void> waitFor(
        bool Function() condition, [
        int seconds = 180,
      ]) async {
        for (var i = 0; i < seconds * 4; i++) {
          await tester.pump(const Duration(milliseconds: 250));
          if (condition()) return;
        }
        fail('Timed out waiting for synchronization repair.');
      }

      final entry = find.byKey(Key('offline-document-${document.key}'));
      await waitFor(() => entry.evaluate().isNotEmpty);
      expect(
        find.text('Saved audio kept / repair synchronization'),
        findsOneWidget,
      );
      await tester.ensureVisible(entry);
      await tester.tap(find.byKey(Key('offline-options-${document.key}')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Repair saved server synchronization'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(
        find.widgetWithText(FilledButton, 'Repair synchronization'),
      );
      await waitFor(
        () => find
            .text('Synchronization repaired / saved audio kept')
            .evaluate()
            .isNotEmpty,
      );
      await waitFor(
        () => find.widgetWithText(TextButton, 'Close').evaluate().isNotEmpty,
      );
      await tester.tap(find.widgetWithText(TextButton, 'Close'));
      await tester.pump(const Duration(seconds: 1));
      final repaired = (await cache.load())!;
      expect(
        (await sha256.bind(repaired.audio.openRead()).first).toString(),
        digest,
      );
      expect(repaired.timeline, recording.timeline);
      debugPrint(
        'Real server metadata repaired guessed passage durations without regenerating or downloading audio.',
      );
      debugPrint('OFFLINE_READY_FOR_AIRPLANE');
      await Future<void>.delayed(const Duration(seconds: 4));
      var disconnected = false;
      try {
        final socket = await Socket.connect(
          Uri.parse(testServer).host,
          3005,
          timeout: const Duration(seconds: 3),
        );
        socket.destroy();
      } on SocketException {
        disconnected = true;
      }
      expect(disconnected, isTrue);
      await tester.pumpWidget(
        MaterialApp(
          home: ReaderPage(
            api: api,
            preferences: preferences,
            document: uploaded,
            offline: document,
          ),
        ),
      );
      ReaderPlayback? reader;
      await waitFor(() {
        for (final element in find.byType(AnimatedBuilder).evaluate()) {
          final animation = (element.widget as AnimatedBuilder).animation;
          if (animation is ReaderPlayback) {
            reader = animation;
            if (reader!.error != null) fail(reader!.error!);
            return reader!.connected &&
                find.byType(PdfViewer).evaluate().isNotEmpty;
          }
        }
        return false;
      });
      final ordinal = reader!.plan.length ~/ 2;
      await reader!.startAt(ordinal);
      expect(reader!.error, isNull);
      debugPrint(
        'Decoded audio ${reader!.player.duration?.inMilliseconds} ms / exact timeline ${reader!.durationMs} ms; starting ordinal $ordinal.',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await reader!.pause();
      debugPrint(
        'Paused at ordinal ${reader!.currentOrdinal}, word ordinal ${reader!.activeWord?.ordinal}, PDF glyph matches ${find.byKey(const Key('pdf-spoken-word')).evaluate().length}.',
      );
      final viewer = tester.widget<PdfViewer>(find.byType(PdfViewer));
      final controller = viewer.controller!;
      final spoken = reader!.activeWord!;
      final page = controller.pages[spoken.page - 1];
      final native = (await page.loadText())!;
      final glyphs = pdfWordGlyphs(
        pageText: native.fullText,
        characterRects: native.charRects
            .map((r) => r.toRect(page: page))
            .toList(),
        blockBounds: [],
        segmentText: reader!.plan[ordinal]['text'] as String,
        word: spoken,
      );
      debugPrint(
        'Native text glyph matches ${glyphs.length}, spoken page ${spoken.page}, displayed page ${controller.pageNumber}, source contains spoken word ${(reader!.plan[ordinal]['text'] as String).contains(spoken.text)}.',
      );
      await waitFor(
        () =>
            reader!.activeWord?.ordinal == ordinal &&
            find.byKey(const Key('pdf-spoken-word')).evaluate().isNotEmpty,
        15,
      );
      expect(reader!.currentOrdinal, ordinal);
      final row = reader!.timeline[ordinal];
      expect(
        reader!.player.position.inMilliseconds,
        greaterThanOrEqualTo(integer(row['startMs'])),
      );
      expect(
        reader!.player.position.inMilliseconds,
        lessThan(integer(row['endMs'])),
      );
      expect(reader!.plan[ordinal]['text'], contains(reader!.activeWord!.text));
      await reader!.startAt(1);
      await tester.pump(const Duration(milliseconds: 500));
      await reader!.pause();
      await waitFor(
        () =>
            reader!.currentOrdinal == 1 &&
            reader!.activeWord?.ordinal == 1 &&
            find.byKey(const Key('pdf-spoken-word')).evaluate().isNotEmpty,
        15,
      );
      expect(reader!.error, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      api.close();
      debugPrint(
        'Repaired recording followed the correct PDF passage and word at a deep start and backward seek, in actual airplane mode.',
      );
    },
    timeout: const Timeout(Duration(minutes: 12)),
  );
}
