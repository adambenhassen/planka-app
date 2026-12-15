import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/envelope.dart';
import 'package:planka_app/api/models.dart';
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/attachment_copies.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';
import 'package:planka_app/l10n/gen/app_localizations.dart';
import 'package:planka_app/state/board_state.dart';
import 'package:planka_app/ui/card_sheet.dart';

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

/// Hands out a fixed copy path and records every request for one.
class _RecordingCopies extends AttachmentCopies {
  _RecordingCopies(this.copyPath, {this.refusal, this.prepareGate});

  final String copyPath;
  FileSystemException? refusal;
  final Future<void>? prepareGate;
  final prepared = <(String, String)>[];

  @override
  Future<String> prepare(String id, String name) async {
    prepared.add((id, name));
    await prepareGate;
    final error = refusal;
    if (error != null) throw error;
    return copyPath;
  }
}

/// Records where the download was asked to write. By default it then fails, so
/// the test never reaches the platform's default app. With [writeBytes] it writes
/// a PDF header to the copy and succeeds, as a real download would.
class _DownloadRecorder extends PlankaApi {
  _DownloadRecorder({this.writeBytes = false, this.gate})
    : super('http://card-sheet', 'tok');

  final bool writeBytes;

  /// When set, the download waits for this before it writes the copy.
  final Future<void>? gate;
  final savePaths = <String>[];

  @override
  Future<void> download(String urlPath, String savePath) async {
    savePaths.add(savePath);
    if (!writeBytes) throw ApiException(null, 'download stopped in test');
    await gate;
    File(savePath).writeAsBytesSync(const [0x25, 0x50, 0x44, 0x46]);
  }
}

Future<List<String>> _captureDebugPrintLogs(
  Future<void> Function() body,
) async {
  final previousDebugPrint = debugPrint;
  final logs = <String>[];
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  try {
    await body();
  } finally {
    debugPrint = previousDebugPrint;
  }
  return logs;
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

  Future<void> pumpAttachmentCard(
    WidgetTester tester, {
    required AttachmentCopies copies,
    required PlankaApi api,
  }) async {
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
          attachmentCopiesProvider.overrideWithValue(copies),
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
  }

  testWidgets('opening an attachment downloads to the copy it prepared', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const copyPath =
        '/app-support/opened_attachments/run-test/open-0/planka-att-1-report.pdf';
    final copies = _RecordingCopies(copyPath);
    final api = _DownloadRecorder();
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
          attachmentCopiesProvider.overrideWithValue(copies),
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

    await tester.tap(find.text('report.pdf'));
    await tester.pumpAndSettle();

    expect(copies.prepared, [('att-1', 'report.pdf')]);
    expect(api.savePaths, [copyPath]);
  });

  testWidgets(
    'a purge failure shows a cleanup error and downloads nothing',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final api = _DownloadRecorder();
      final toolDirectory = Directory(
        p.join(Directory.current.path, '.dart_tool'),
      )..createSync(recursive: true);
      final copiesFolder = toolDirectory.createTempSync('card-sheet-shared-');
      final temp = Directory.systemTemp.createTempSync('card-sheet-temp');
      Process.runSync('chmod', ['770', copiesFolder.path]);
      addTearDown(() {
        copiesFolder.deleteSync(recursive: true);
        temp.deleteSync(recursive: true);
      });
      final copies = AttachmentCopies.forTesting(
        supportDirectory: () async => copiesFolder,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => copiesFolder,
      );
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
            attachmentCopiesProvider.overrideWithValue(copies),
            apiProvider.overrideWithValue(api),
          ],
          child: MaterialApp(
            theme: ThemeData(splashFactory: NoSplash.splashFactory),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showCardSheet(
                    context,
                    cardIdFixture.boardId,
                    cardIdFixture.cardId,
                  ),
                  child: const Text('show card'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('show card'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('report.pdf'));
      await tester.pumpAndSettle();

      await tester.runAsync(() => tester.tap(find.text('report.pdf')));
      FileSystemException? purgeFailure;
      await tester.runAsync(() async {
        try {
          await copies.purgeStale();
        } on FileSystemException catch (error) {
          purgeFailure = error;
        }
      });
      await tester.pumpAndSettle();

      final refusalDialog = find.byType(AlertDialog);
      expect(refusalDialog, findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(
        find.descendant(
          of: refusalDialog,
          matching: find.textContaining(copiesFolder.path),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: refusalDialog,
          matching: find.textContaining(
            'earlier attachment copies could not be removed at this path',
          ),
        ),
        findsOneWidget,
      );
      expect(purgeFailure, isNotNull);
      expect(purgeFailure!.path, copiesFolder.path);
      expect(
        purgeFailure!.message,
        contains('no private directory outside shared directories'),
      );
      expect(find.textContaining(copiesFolder.path), findsOneWidget);
      expect(find.textContaining('owner-only'), findsNothing);
      expect(find.textContaining('restart the app'), findsOneWidget);
      // The owner sees the next step, not the exception's type.
      expect(find.textContaining('FileSystemException'), findsNothing);
      expect(api.savePaths, isEmpty);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    },
    skip: Platform.isWindows,
  );

  testWidgets('a refusal dialog identifies HOME and backup causes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const backupPath = '/app-support/opened_attachments';
    final copies = _RecordingCopies(
      '',
      refusal: AttachmentCopiesRefusal(
        'HOME is unavailable',
        null,
        'HOME is unavailable',
        reason: AttachmentCopiesRefusalReason.homeUnavailable,
      ),
    );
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
          attachmentCopiesProvider.overrideWithValue(copies),
          apiProvider.overrideWithValue(_DownloadRecorder()),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showCardSheet(
                  context,
                  cardIdFixture.boardId,
                  cardIdFixture.cardId,
                ),
                child: const Text('show card'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('show card'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('report.pdf'));
    final homeLogs = await _captureDebugPrintLogs(() async {
      await tester.tap(find.text('report.pdf'));
      await tester.pumpAndSettle();
    });

    expect(
      find.textContaining('HOME environment variable is not set'),
      findsOneWidget,
    );
    expect(find.textContaining('Check storage permissions'), findsNothing);
    expect(
      homeLogs.join('\n'),
      contains('attachment copies refused: homeUnavailable'),
    );
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    copies.refusal = AttachmentCopiesRefusal(
      'backup exclusion failed',
      backupPath,
      'backup exclusion failed',
      reason: AttachmentCopiesRefusalReason.backupExclusion,
      osError: OSError('Operation not permitted', 13),
    );
    await tester.ensureVisible(find.text('report.pdf'));
    final backupLogs = await _captureDebugPrintLogs(() async {
      await tester.tap(find.text('report.pdf'));
      await tester.pumpAndSettle();
    });

    expect(
      find.textContaining('could not be excluded from backup'),
      findsOneWidget,
    );
    expect(find.textContaining(backupPath), findsOneWidget);
    expect(find.textContaining('Check storage permissions'), findsNothing);
    expect(
      backupLogs.join('\n'),
      contains('attachment copies refused: backupExclusion'),
    );
    expect(backupLogs.join('\n'), contains('backup exclusion failed'));
    expect(backupLogs.join('\n'), contains('errno = 13'));
    expect(backupLogs.join('\n'), isNot(contains(backupPath)));
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'a purge dialog names HOME when the fallback cannot resolve',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final toolDirectory = Directory(
        p.join(Directory.current.path, '.dart_tool'),
      )..createSync(recursive: true);
      final support = toolDirectory.createTempSync('card-sheet-home-');
      final temp = Directory.systemTemp.createTempSync('card-sheet-home-temp');
      addTearDown(() {
        support.deleteSync(recursive: true);
        temp.deleteSync(recursive: true);
      });
      final copies = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        homeDirectory: () => null,
      );
      addTearDown(copies.close);
      final api = _DownloadRecorder();
      await pumpAttachmentCard(tester, copies: copies, api: api);

      await tester.runAsync(() => tester.tap(find.text('report.pdf')));
      FileSystemException? purgeFailure;
      await tester.runAsync(() async {
        try {
          await copies.purgeStale();
        } on FileSystemException catch (error) {
          purgeFailure = error;
        }
      });
      await tester.pumpAndSettle();

      final refusalDialog = find.byType(AlertDialog);
      expect(refusalDialog, findsOneWidget);
      expect(
        find.descendant(
          of: refusalDialog,
          matching: find.textContaining('HOME environment variable is not set'),
        ),
        findsOneWidget,
      );
      expect(purgeFailure, isNotNull);
      expect(
        purgeFailure!.message,
        contains('HOME environment variable is not set'),
      );
      expect(api.savePaths, isEmpty);
    },
    skip: Platform.isWindows,
  );

  testWidgets('a purge dialog names a symbolic copies root', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final toolDirectory = Directory(
      p.join(Directory.current.path, '.dart_tool'),
    )..createSync(recursive: true);
    final support = toolDirectory.createTempSync('card-sheet-root-link-');
    final temp = Directory.systemTemp.createTempSync('card-sheet-root-temp');
    final target = Directory(p.join(temp.path, 'target'))..createSync();
    addTearDown(() {
      support.deleteSync(recursive: true);
      temp.deleteSync(recursive: true);
    });
    final root = Directory(p.join(support.path, 'opened_attachments'));
    Link(root.path).createSync(target.path);
    final copies = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      fallbackSupportDirectory: (_) async => support,
    );
    addTearDown(copies.close);
    final api = _DownloadRecorder();
    await pumpAttachmentCard(tester, copies: copies, api: api);

    await tester.runAsync(() => tester.tap(find.text('report.pdf')));
    FileSystemException? purgeFailure;
    await tester.runAsync(() async {
      try {
        await copies.purgeStale();
      } on FileSystemException catch (error) {
        purgeFailure = error;
      }
    });
    await tester.pumpAndSettle();

    final refusalDialog = find.byType(AlertDialog);
    expect(refusalDialog, findsOneWidget);
    expect(
      find.descendant(
        of: refusalDialog,
        matching: find.textContaining('copies root is a link or a file'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: refusalDialog,
        matching: find.textContaining(root.path),
      ),
      findsOneWidget,
    );
    expect(purgeFailure, isNotNull);
    expect(purgeFailure!.message, contains('copies root is a link or a file'));
    expect(api.savePaths, isEmpty);
  }, skip: Platform.isWindows);

  testWidgets('a filesystem refusal logs its redacted cause and OS error', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const privatePath = '/private/attachment-copy-run/planka-a1-report.pdf';
    final copies = _RecordingCopies(
      '',
      refusal: FileSystemException(
        'chmod failed: Operation not permitted for $privatePath',
        privatePath,
        OSError('Operation not permitted', 13),
      ),
    );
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
          attachmentCopiesProvider.overrideWithValue(copies),
          apiProvider.overrideWithValue(_DownloadRecorder()),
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

    final logs = await _captureDebugPrintLogs(() async {
      await tester.tap(find.text('report.pdf'));
      await tester.pumpAndSettle();
    });

    final diagnostic = logs.join('\n');
    expect(
      diagnostic,
      contains('attachment copies refused: FileSystemException'),
    );
    expect(diagnostic, contains('chmod failed: Operation not permitted'));
    expect(diagnostic, contains('errno = 13'));
    expect(diagnostic, contains('[PATH]'));
    expect(diagnostic, isNot(contains(privatePath)));
    expect(
      find.textContaining('chmod failed: Operation not permitted for [PATH]'),
      findsOneWidget,
    );
  });

  testWidgets('a copy the default app cannot open shows the open error', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final dir = Directory.systemTemp.createTempSync('card-sheet-open');
    addTearDown(() => dir.deleteSync(recursive: true));
    final copyPath = p.join(dir.path, 'planka-att-1-report.pdf');
    final copies = _RecordingCopies(copyPath);
    final api = _DownloadRecorder(writeBytes: true);
    final openedPaths = <String>[];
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
          attachmentCopiesProvider.overrideWithValue(copies),
          apiProvider.overrideWithValue(api),
          // The default app refuses the file, as when none is installed.
          attachmentOpenerProvider.overrideWithValue((path) async {
            openedPaths.add(path);
            return OpenResult(
              type: ResultType.noAppToOpen,
              message: 'no app for PDF',
            );
          }),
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

    await tester.tap(find.text('report.pdf'));
    await tester.pumpAndSettle();

    expect(api.savePaths, [copyPath]);
    expect(File(copyPath).readAsBytesSync(), [0x25, 0x50, 0x44, 0x46]);
    expect(openedPaths, [copyPath]);
    expect(
      find.textContaining('Could not open report.pdf: no app for PDF'),
      findsOneWidget,
    );
  });

  testWidgets('dismissing the sheet during a download still opens the copy', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final dir = Directory.systemTemp.createTempSync('card-sheet-dismiss');
    addTearDown(() => dir.deleteSync(recursive: true));
    final copyPath = p.join(dir.path, 'planka-att-1-report.pdf');
    final copies = _RecordingCopies(copyPath);
    final gate = Completer<void>();
    final api = _DownloadRecorder(writeBytes: true, gate: gate.future);
    final openedPaths = <String>[];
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
          attachmentCopiesProvider.overrideWithValue(copies),
          apiProvider.overrideWithValue(api),
          attachmentOpenerProvider.overrideWithValue((path) async {
            openedPaths.add(path);
            return OpenResult(type: ResultType.done, message: '');
          }),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(
                        body: CardSheet(
                          boardId: cardIdFixture.boardId,
                          cardId: cardIdFixture.cardId,
                        ),
                      ),
                    ),
                  ),
                  child: const Text('open sheet'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('report.pdf'));
    await tester.pumpAndSettle();

    // The download is still waiting when the owner dismisses the sheet.
    Navigator.of(tester.element(find.byType(CardSheet))).pop();
    await tester.pumpAndSettle();
    expect(find.byType(CardSheet), findsNothing);

    gate.complete();
    await tester.pumpAndSettle();

    expect(api.savePaths, [copyPath]);
    expect(openedPaths, [copyPath]);
  });

  testWidgets('dismissing the sheet during a refusal shows a snackbar', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const copyPath =
        '/app-support/opened_attachments/run-test/open-0/report.pdf';
    final gate = Completer<void>();
    final copies = _RecordingCopies(
      copyPath,
      refusal: FileSystemException('private copy unavailable'),
      prepareGate: gate.future,
    );
    final api = _DownloadRecorder();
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
          attachmentCopiesProvider.overrideWithValue(copies),
          apiProvider.overrideWithValue(api),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(
                        body: CardSheet(
                          boardId: cardIdFixture.boardId,
                          cardId: cardIdFixture.cardId,
                        ),
                      ),
                    ),
                  ),
                  child: const Text('open sheet'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('report.pdf'));
    await tester.tap(find.text('report.pdf'));
    await tester.pump();
    expect(copies.prepared, [('att-1', 'report.pdf')]);

    Navigator.of(tester.element(find.byType(CardSheet))).pop();
    await tester.pumpAndSettle();
    expect(find.byType(CardSheet), findsNothing);

    gate.complete();
    await tester.pumpAndSettle();

    expect(find.byType(SnackBar), findsOneWidget);
    expect(
      find.textContaining(
        'The attachment could not be opened because a private copy could not be created',
      ),
      findsOneWidget,
    );
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.savePaths, isEmpty);
  });
}
