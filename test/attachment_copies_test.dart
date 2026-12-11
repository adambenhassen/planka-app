import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/attachment_copies.dart';

void main() {
  late Directory support;

  setUp(() {
    support = Directory.systemTemp.createTempSync('planka-attachment-copies');
  });

  tearDown(() {
    if (support.existsSync()) support.deleteSync(recursive: true);
  });

  AttachmentCopies copies() =>
      AttachmentCopies(supportDirectory: () async => support);

  int mode(String path) => FileStat.statSync(path).mode & 0x1ff;

  test(
    'a copy is 600 inside a 700 directory owned by the user',
    () async {
      final path = await copies().prepare('a1', 'report.pdf');
      final root = p.dirname(path);

      expect(p.isWithin(support.path, path), isTrue);
      expect(mode(root), 0x1c0); // 0o700
      expect(mode(path), 0x180); // 0o600
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a downloaded copy keeps 600 and holds the server bytes',
    () async {
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) async {
        request.response.write('pdf-bytes');
        await request.response.close();
      });
      try {
        final api = PlankaApi('http://127.0.0.1:${server.port}', 'jwt');
        final path = await copies().prepare('a1', 'report.pdf');
        await api.download('/attachments/a1/download/report.pdf', path);

        expect(File(path).readAsStringSync(), 'pdf-bytes');
        expect(mode(path), 0x180); // 0o600
      } finally {
        await server.close(force: true);
      }
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test('a name with path separators stays inside the copy directory', () async {
    final copy = copies();
    final path = await copy.prepare('a1', '../../escape/../x.pdf');

    expect(p.dirname(path), p.dirname(await copy.prepare('a2', 'y')));
    expect(p.isWithin(support.path, path), isTrue);
  });

  test('purge removes copies of a run that has exited', () async {
    final earlier = copies();
    final path = await earlier.prepare('a1', 'report.pdf');
    File(path).writeAsStringSync('pdf');
    await earlier.close();

    await copies().purgeStale();

    expect(File(path).existsSync(), isFalse);
    expect(Directory(p.dirname(path)).existsSync(), isFalse);
  });

  test('purge keeps copies of a run that is still alive', () async {
    final live = copies();
    final path = await live.prepare('a1', 'report.pdf');
    File(path).writeAsStringSync('pdf');

    await copies().purgeStale();

    expect(File(path).existsSync(), isTrue);
    await live.close();
  });

  test('purge with no copies yet does nothing', () async {
    await copies().purgeStale();

    expect(support.existsSync(), isTrue);
  });

  test(
    'a stale run that cannot be removed stops new copies',
    () async {
      final root = Directory(p.join(support.path, 'opened_attachments'));
      final stale = Directory(p.join(root.path, 'run-stale'))
        ..createSync(recursive: true);
      File(p.join(stale.path, '.lock')).createSync();
      File(p.join(stale.path, 'planka-a0-old.pdf')).writeAsStringSync('pdf');
      // Entries cannot be removed from a directory the owner cannot write to.
      Process.runSync('chmod', ['500', root.path]);
      addTearDown(() => Process.runSync('chmod', ['700', root.path]));
      final copy = copies();

      await expectLater(copy.purgeStale(), throwsA(isA<FileSystemException>()));
      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(isA<FileSystemException>()),
      );
    },
    skip: Platform.isWindows || _isRoot()
        ? 'needs a non-root POSIX user to make a directory read-only'
        : false,
  );

  test('copies on iOS and Android never launch chmod', () async {
    final launched = <String>[];
    final copy = AttachmentCopies(
      supportDirectory: () async => support,
      usesPosixModes: () => false,
      runProcess: (executable, arguments) async {
        launched.add(executable);
        return ProcessResult(0, 0, '', '');
      },
    );

    final path = await copy.prepare('a1', 'report.pdf');

    expect(File(path).existsSync(), isTrue);
    expect(launched, isEmpty);
  });
}

bool _isRoot() =>
    !Platform.isWindows &&
    Process.runSync('id', ['-u']).stdout.toString().trim() == '0';
