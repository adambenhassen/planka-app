import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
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
  _RecordingCopies(this.copyPath);

  final String copyPath;
  final prepared = <(String, String)>[];

  @override
  Future<String> prepare(String id, String name) async {
    prepared.add((id, name));
    return copyPath;
  }
}

/// Refuses every copy, as when the earlier copies could not be removed.
class _UnavailableCopies extends AttachmentCopies {
  @override
  Future<String> prepare(String id, String name) async {
    throw const FileSystemException(
      'Earlier attachment copies could not be removed; '
      'opening attachments is unavailable until the next launch',
    );
  }
}

/// Records where the download was asked to write, then fails so the test never
/// reaches the platform's default app.
class _DownloadRecorder extends PlankaApi {
  _DownloadRecorder() : super('http://card-sheet', 'tok');

  final savePaths = <String>[];

  @override
  Future<void> download(String urlPath, String savePath) async {
    savePaths.add(savePath);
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

  testWidgets('a refused copy shows its error and downloads nothing', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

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
          attachmentCopiesProvider.overrideWithValue(_UnavailableCopies()),
          apiProvider.overrideWithValue(api),
        ],
        child: MaterialApp(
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

    expect(
      find.textContaining('opening attachments is unavailable'),
      findsOneWidget,
    );
    expect(api.savePaths, isEmpty);
  });
}
