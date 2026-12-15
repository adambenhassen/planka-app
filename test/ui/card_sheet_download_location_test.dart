import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/envelope.dart';
import 'package:planka_app/api/models.dart';
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';
import 'package:planka_app/l10n/gen/app_localizations.dart';
import 'package:planka_app/state/board_state.dart';
import 'package:planka_app/ui/card_sheet.dart';

// Uses only the app's existing providers and APIs, and mocks the platform's
// directories, so it runs on main as well as on the change under review. On
// main the download lands in the temp directory; the change moves it out.

const _pathProvider = MethodChannel('plugins.flutter.io/path_provider');

class _BoardNotifier extends BoardNotifier {
  _BoardNotifier(super.boardId, this.seed);

  final BoardState Function(BoardState) seed;

  @override
  Future<BoardState> build() async {
    final base = BoardState.fromEnvelope(
      Envelope.parse(
        jsonDecode(File('test/fixtures/board_show.json').readAsStringSync())
            as Map<String, dynamic>,
      ),
    );
    return seed(base);
  }

  @override
  Future<List<PlankaComment>> fetchComments(String cardId) async => const [];
}

class _CardAccountNotifier extends CurrentAccountNotifier {
  @override
  Account build() => Account(
    serverUrl: 'http://card-sheet',
    token: 'tok',
    userId: 'card-sheet-user',
    displayName: 'Card sheet user',
  );
}

/// Writes a PDF header where the download was asked to write, then stops, so the
/// test never reaches the platform's default app.
class _DownloadWriter extends PlankaApi {
  _DownloadWriter() : super('http://card-sheet', 'tok');

  String? savedTo;

  @override
  Future<void> download(String urlPath, String savePath) async {
    savedTo = savePath;
    File(savePath).writeAsBytesSync(const [0x25, 0x50, 0x44, 0x46]);
    throw ApiException(null, 'download stopped in test');
  }
}

void main() {
  final cardIdFixture = () {
    final fixture =
        jsonDecode(File('test/fixtures/board_show.json').readAsStringSync())
            as Map<String, dynamic>;
    return (
      boardId: (fixture['item'] as Map)['id'] as String,
      cardId:
          (((fixture['included'] as Map)['cards'] as List).first as Map)['id']
              as String,
    );
  }();

  testWidgets('an opened attachment is downloaded outside the temp directory, '
      'owner-only', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // Owner-only directories standing in for the platform's, under the project
    // so the system temp directory is not the support directory.
    final tool = Directory(p.join(Directory.current.path, '.dart_tool'))
      ..createSync(recursive: true);
    final support = tool.createTempSync('planka-card-download-support');
    final cache = tool.createTempSync('planka-card-download-cache');
    final tmp = Directory.systemTemp.createTempSync('planka-card-download-tmp');
    addTearDown(() {
      support.deleteSync(recursive: true);
      cache.deleteSync(recursive: true);
      tmp.deleteSync(recursive: true);
    });
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_pathProvider, (call) async {
      return switch (call.method) {
        'getTemporaryDirectory' => tmp.path,
        'getApplicationSupportDirectory' => support.path,
        // macOS keeps copies in the caches directory.
        'getApplicationCacheDirectory' => cache.path,
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_pathProvider, null));

    final api = _DownloadWriter();
    final attachment = PlankaAttachment(
      id: 'att-1',
      cardId: cardIdFixture.cardId,
      type: 'file',
      name: 'report.pdf',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentAccountProvider.overrideWith(_CardAccountNotifier.new),
          boardProvider.overrideWith2(
            (arg) => _BoardNotifier(
              arg,
              (state) => state.copyWith(attachments: [attachment]),
            ),
          ),
          apiProvider.overrideWithValue(api),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: CardSheet(
              boardId: cardIdFixture.boardId,
              cardId: cardIdFixture.cardId,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // The copy is made with real file and process I/O. Its completions only
    // arrive in real time, so the tap runs outside the fake clock too.
    await tester.runAsync(() => tester.tap(find.text('report.pdf')));
    // The copy is made with real file and process I/O, which only completes
    // outside the test's fake clock, so wait for the download in real time.
    // Each real-time wait lets the copy finish; each pump then runs the
    // continuation that starts the download.
    for (var i = 0; i < 500 && api.savedTo == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }

    final savedTo = api.savedTo;
    expect(savedTo, isNotNull);
    expect(p.isWithin(tmp.path, savedTo!), isFalse);
    final expectedBase = Platform.isMacOS ? cache.path : support.path;
    final rejectedBase = Platform.isMacOS ? support.path : cache.path;
    expect(p.isWithin(expectedBase, savedTo), isTrue);
    expect(p.isWithin(rejectedBase, savedTo), isFalse);
    expect(File(savedTo).readAsBytesSync(), [0x25, 0x50, 0x44, 0x46]);
    expect(FileStat.statSync(savedTo).mode & 0x1ff, 0x180); // 0o600
  }, skip: Platform.isWindows); // POSIX modes do not apply on Windows
}
