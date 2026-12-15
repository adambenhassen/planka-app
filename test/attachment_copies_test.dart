import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/attachment_copies.dart';

// The lock holders below are child Dart processes that take the same OS file
// locks as the app, so the cross-process tests also run on Windows.
String dartExecutable() {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null) {
    final bundled = p.join(
      flutterRoot,
      'bin',
      'cache',
      'dart-sdk',
      'bin',
      Platform.isWindows ? 'dart.exe' : 'dart',
    );
    if (File(bundled).existsSync()) return bundled;
  }
  return 'dart';
}

Future<Process> startLockHolder(String path) => Process.start(
  dartExecutable(),
  [
    p.join(Directory.current.path, 'test', 'support', 'file_lock_holder.dart'),
    path,
  ],
);

Future<List<String>> _captureLogs(Future<void> Function() body) async {
  final original = debugPrint;
  final logs = <String>[];
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  try {
    await body();
  } finally {
    debugPrint = original;
  }
  return logs;
}

// Simulates a concurrent launch. The first mkdir of [racedPath] is preceded by
// another launch's mkdir of the same path, made with [mode], so this launch's
// mkdir fails with EEXIST. Every other command runs for real.
Future<ProcessResult> Function(String, List<String>) _racing(
  String racedPath, {
  required String mode,
}) {
  var raced = false;
  return (executable, arguments) async {
    if (executable == 'mkdir' && !raced && arguments.last == racedPath) {
      raced = true;
      await Process.run('mkdir', ['-m', mode, racedPath]);
      return ProcessResult(
        0,
        1,
        '',
        'mkdir: cannot create directory: File exists',
      );
    }
    return Process.run(executable, arguments);
  };
}

void main() {
  late Directory support;
  late Directory temp;

  setUp(() {
    // Under .dart_tool, not the system temp dir: a copy written under /tmp
    // must not pass the location checks.
    final tool = Directory(p.join(Directory.current.path, '.dart_tool'))
      ..createSync(recursive: true);
    support = tool.createTempSync('planka-attachment-copies');
    temp = Directory.systemTemp.createTempSync('planka-temp-dir');
  });

  tearDown(() {
    if (support.existsSync()) support.deleteSync(recursive: true);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  AttachmentCopies copies() => AttachmentCopies.forTesting(
    supportDirectory: () async => support,
    temporaryDirectory: () async => temp,
  );

  int mode(String path) => FileStat.statSync(path).mode & 0x1ff;

  Directory runRoot() => Directory(p.join(support.path, 'opened_attachments'));

  String runName(String label) {
    final hex = label.codeUnits
        .map((unit) => unit.toRadixString(16).padLeft(2, '0'))
        .join();
    return 'run-${hex.padRight(32, '0').substring(0, 32)}';
  }

  // errno for a non-blocking lock that another process holds, per platform.
  int contendedErrno() {
    if (Platform.isWindows) return 33; // ERROR_LOCK_VIOLATION
    return Platform.isMacOS || Platform.isIOS ? 35 : 11; // EAGAIN
  }

  // What Windows reports when a file is still open in another app.
  // ERROR_SHARING_VIOLATION: errno 32.
  FileSystemException sharingViolation(String path) => FileSystemException(
    'delete failed',
    path,
    OSError('The process cannot access the file', 32),
  );

  // Makes a finished run on disk: a lock file and the published marker.
  Directory staleRun(String token) {
    final root = Directory(p.join(support.path, 'opened_attachments'));
    final run = Directory(p.join(root.path, runName(token)))
      ..createSync(recursive: true);
    File(p.join(run.path, '.lock')).createSync();
    File(p.join(run.path, '.ready')).createSync();
    File(p.join(run.path, 'planka-a0-old.pdf')).writeAsStringSync('pdf');
    return run;
  }

  test(
    'a copy is 600 inside a 700 directory owned by the user',
    () async {
      final path = await copies().prepare('a1', 'report.pdf');
      final root = p.dirname(path);

      expect(p.isWithin(support.path, path), isTrue);
      expect(p.isWithin(temp.path, path), isFalse);
      expect(p.isWithin(Directory.systemTemp.path, path), isFalse);
      expect(mode(root), 0x1c0); // 0o700
      expect(mode(path), 0x180); // 0o600
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a validated run reuses private ancestor checks for later opens',
    () async {
      const uid = 1234;
      final ownerChecks = <String>[];
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        ownerUid: (path) async {
          ownerChecks.add(path);
          return uid;
        },
        currentUid: () async => uid,
      );
      addTearDown(copy.close);

      final firstPath = await copy.prepare('a1', 'report.pdf');
      final runPath = p.dirname(p.dirname(firstPath));
      expect(ownerChecks, contains(support.path));
      expect(ownerChecks, contains(runPath));

      ownerChecks.clear();
      final secondPath = await copy.prepare('a2', 'second.pdf');

      expect(ownerChecks, unorderedEquals([p.dirname(secondPath), secondPath]));
    },
    skip: Platform.isWindows ? 'POSIX owners do not apply on Windows' : false,
  );

  for (final (label, requested, wrong, matches) in [
    (
      'copy directory',
      '700',
      '755',
      (String path) => p.basename(path).startsWith('open-'),
    ),
    (
      'copy file',
      '600',
      '644',
      (String path) => p.basename(path) == 'planka-a1-report.pdf',
    ),
  ]) {
    test(
      'a successful chmod that leaves the $label mode wrong refuses the path',
      () async {
        String? target;
        int? observedMode;
        final copy = AttachmentCopies.forTesting(
          supportDirectory: () async => support,
          temporaryDirectory: () async => temp,
          runProcess: (executable, arguments) async {
            if (executable == 'chmod' &&
                arguments.first == requested &&
                matches(arguments.last)) {
              target = arguments.last;
              final result = await Process.run('chmod', [
                wrong,
                arguments.last,
              ]);
              expect(result.exitCode, 0);
              observedMode = FileStat.statSync(arguments.last).mode & 0x1ff;
              return ProcessResult(result.pid, 0, '', '');
            }
            return Process.run(executable, arguments);
          },
        );
        addTearDown(copy.close);

        await expectLater(
          copy.prepare('a1', 'report.pdf'),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.path,
              'path',
              isNotNull,
            ),
          ),
        );

        expect(target, isNotNull);
        expect(observedMode, requested == '700' ? 0x1ed : 0x1a4);
      },
      skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
    );
  }

  test(
    'a copies directory owned by another user refuses its path',
    () async {
      final me = int.parse(
        Process.runSync('id', ['-u']).stdout.toString().trim(),
      );
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        ownerUid: (path) async =>
            p.basename(path).startsWith('open-') ? me + 1 : me,
      );
      addTearDown(copy.close);

      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.path,
            'path',
            endsWith('open-0'),
          ),
        ),
      );
    },
    skip: Platform.isWindows ? 'POSIX owners do not apply on Windows' : false,
  );

  test(
    'a cached run replaced by a link is refused before a second copy',
    () async {
      final copy = copies();
      addTearDown(copy.close);
      final firstPath = await copy.prepare('a1', 'report.pdf');
      final run = Directory(p.dirname(p.dirname(firstPath)));
      final moved = Directory(p.join(support.path, 'moved-run'));
      run.renameSync(moved.path);
      Link(run.path).createSync(temp.path);

      await expectLater(
        copy.prepare('a2', 'second.pdf'),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.path,
            'path',
            run.path,
          ),
        ),
      );

      expect(temp.listSync(), isEmpty);
    },
    skip: Platform.isWindows
        ? 'symbolic link permissions vary on Windows'
        : false,
  );

  test('Android backup rules exclude opened attachment copies', () {
    final extractionRules = File(
      'android/app/src/main/res/xml/data_extraction_rules.xml',
    ).readAsStringSync();
    final legacyRules = File(
      'android/app/src/main/res/xml/backup_rules.xml',
    ).readAsStringSync();
    final openedCopies = RegExp(
      r'<exclude domain="file" path="opened_attachments/"\s*/>',
    );

    expect(openedCopies.allMatches(extractionRules), hasLength(2));
    expect(openedCopies.allMatches(legacyRules), hasLength(1));
  });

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

  test(
    'reopening an attachment writes a new copy and keeps the earlier one',
    () async {
      final copy = copies();
      final first = await copy.prepare('a1', 'report.pdf');
      File(first).writeAsStringSync('first');

      final second = await copy.prepare('a1', 'report.pdf');

      expect(second, isNot(first));
      expect(File(first).readAsStringSync(), 'first');
      if (!Platform.isWindows) {
        expect(mode(second), 0x180); // 0o600
        expect(mode(p.dirname(second)), 0x1c0); // 0o700
      }
      await copy.close();
    },
  );

  test('a name with path separators stays inside the copy directory', () async {
    final copy = copies();
    final path = await copy.prepare('a1', '../../escape/../x.pdf');

    expect(p.basename(path), 'planka-a1-.._.._escape_.._x.pdf');
    expect(p.isWithin(support.path, path), isTrue);
    await copy.close();
  });

  test('an id with path separators stays inside its copy directory', () async {
    final copy = copies();
    final path = await copy.prepare('../../escape', 'x.pdf');

    expect(p.basename(p.dirname(path)), 'open-0');
    expect(File(path).existsSync(), isTrue);
    expect(p.isWithin(support.path, path), isTrue);
    await copy.close();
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

  test(
    'purge reports failures from both support and fallback roots',
    () async {
      final primaryRoot = runRoot();
      final primaryTarget = Directory(p.join(support.path, 'primary-target'))
        ..createSync();
      Link(primaryRoot.path).createSync(primaryTarget.path);
      final fallback = Directory(p.join(support.path, 'fallback'))
        ..createSync();
      final fallbackRoot = Directory(
        p.join(fallback.path, 'opened_attachments'),
      );
      final fallbackTarget = Directory(p.join(support.path, 'fallback-target'))
        ..createSync();
      Link(fallbackRoot.path).createSync(fallbackTarget.path);
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => fallback,
      );

      await expectLater(
        copy.purgeStale(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            allOf(contains(primaryRoot.path), contains(fallbackRoot.path)),
          ),
        ),
      );
    },
    skip: Platform.isWindows
        ? 'symbolic link permissions vary on Windows'
        : false,
  );

  test('purge keeps copies of a run that is still alive', () async {
    final live = copies();
    final path = await live.prepare('a1', 'report.pdf');
    File(path).writeAsStringSync('pdf');

    await copies().purgeStale();

    expect(File(path).existsSync(), isTrue);
    await live.close();
  });

  test('purge keeps other planka files in the temp directory', () async {
    final legacy = File(p.join(temp.path, 'planka-42-report.pdf'))
      ..writeAsStringSync('pdf');
    final log = File(p.join(temp.path, 'planka-server.log'))
      ..writeAsStringSync('log');

    await copies().purgeStale();

    expect(legacy.existsSync(), isFalse);
    expect(log.existsSync(), isTrue);
  });

  test('purge removes legacy copies left in the temp directory', () async {
    // Earlier versions wrote copies here, shared with other local users on Linux.
    final legacy = File(p.join(temp.path, 'planka-1-report.pdf'))
      ..writeAsStringSync('pdf');
    final unrelated = File(p.join(temp.path, 'notes.txt'))
      ..writeAsStringSync('keep');

    await copies().purgeStale();

    expect(legacy.existsSync(), isFalse);
    expect(unrelated.existsSync(), isTrue);
  });

  test('every launch removes legacy copies that predate it', () async {
    await copies().purgeStale();
    // An older build that was still running wrote this after the last launch.
    final late = File(p.join(temp.path, 'planka-1-late.pdf'))
      ..writeAsStringSync('pdf');

    await copies().purgeStale();

    expect(late.existsSync(), isFalse);
  });

  test('prepare waits for the legacy scan before it creates a copy', () async {
    final legacy = File(p.join(temp.path, 'planka-1-report.pdf'))
      ..writeAsStringSync('pdf');
    // The scan itself blocks here, before it removes the legacy copy. Nothing
    // else is gated, so a prepare that skipped the scan would return at once.
    final gate = Completer<void>();
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      deleteEntry: (entry) async {
        await gate.future;
        entry.deleteSync();
      },
    );

    final scan = copy.purgeLegacy();
    var created = false;
    final prepared = copy.prepare('a2', 'report.pdf').then((path) {
      created = true;
      return path;
    });
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(legacy.existsSync(), isTrue);
    expect(created, isFalse);

    gate.complete();
    final path = await prepared;
    await scan;

    expect(legacy.existsSync(), isFalse);
    expect(File(path).existsSync(), isTrue);
    await copy.close();
  });

  test(
    'an unowned legacy copy is skipped with its redacted path',
    () async {
      final me = int.parse(
        Process.runSync('id', ['-u']).stdout.toString().trim(),
      );
      const distinctiveName = 'planka-8173-private-meeting-notes.pdf';
      final foreign = File(p.join(temp.path, distinctiveName))
        ..writeAsStringSync('pdf');
      final deleted = <String>[];
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        // A shared temp dir without the sticky bit lets this user unlink a file
        // another user owns, so nothing refuses the delete. Only ownership keeps
        // the file.
        ownerUid: (path) async => path == foreign.path ? me + 1 : me,
        deleteEntry: (entry) async {
          deleted.add(entry.path);
          entry.deleteSync();
        },
      );
      addTearDown(copy.close);

      late String copyPath;
      final logs = await _captureLogs(() async {
        copyPath = await copy.prepare('a2', 'report.pdf');
      });

      expect(deleted, isNot(contains(foreign.path)));
      expect(foreign.existsSync(), isTrue);
      expect(File(copyPath).existsSync(), isTrue);
      expect(logs.join('\n'), contains('legacy copy is not owned'));
      expect(logs.join('\n'), contains('[PATH]'));
      expect(logs.join('\n'), isNot(contains(foreign.path)));
      expect(logs.join('\n'), isNot(contains(distinctiveName)));
    },
    skip: Platform.isWindows ? 'POSIX owners do not apply on Windows' : false,
  );

  test(
    'attachment cleanup diagnostics redact absolute local paths',
    () async {
      final privatePath = Directory(
        p.join(support.path, 'personal-diagnostic-path'),
      )..createSync();
      Process.runSync('chmod', ['777', privatePath.path]);
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => privatePath,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => privatePath,
      );
      addTearDown(copy.close);

      final logs = await _captureLogs(() async {
        await expectLater(
          copy.purgeStale(),
          throwsA(isA<FileSystemException>()),
        );
      });
      final diagnostic = logs.join('\n');

      expect(diagnostic, contains('[PATH]'));
      expect(diagnostic, isNot(contains(privatePath.path)));
      expect(diagnostic, isNot(contains('personal-diagnostic-path')));
    },
    skip: Platform.isWindows ? 'POSIX paths do not apply on Windows' : false,
  );

  test(
    'attachment cleanup diagnostics redact absolute paths containing spaces',
    () async {
      final supportPath = Directory(
        p.join(support.path, 'personal diagnostic folder'),
      )..createSync();
      File(
        p.join(supportPath.path, 'opened_attachments'),
      ).writeAsStringSync('not a directory');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => supportPath,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => supportPath,
      );
      addTearDown(copy.close);

      final logs = await _captureLogs(() async {
        await expectLater(
          copy.purgeStale(),
          throwsA(isA<FileSystemException>()),
        );
      });
      final diagnostic = logs.join('\n');

      expect(diagnostic, contains('[PATH]'));
      expect(diagnostic, isNot(contains(supportPath.path)));
      expect(diagnostic, isNot(contains('personal diagnostic folder')));
      expect(diagnostic, contains("path = '[PATH]'"));
    },
  );

  test(
    'a legacy copy skipped while open is removed at the next launch',
    () async {
      final held = File(p.join(temp.path, 'planka-1-report.pdf'))
        ..writeAsStringSync('pdf');
      final first = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        deleteEntry: (entry) => throw sharingViolation(entry.path),
      );

      await first.purgeStale();
      expect(held.existsSync(), isTrue);

      await copies().purgeStale();

      expect(held.existsSync(), isFalse);
    },
  );

  test(
    'a legacy copy that cannot be removed stops new copies',
    () async {
      final legacy = File(p.join(temp.path, 'planka-1-report.pdf'))
        ..writeAsStringSync('pdf');
      // Entries cannot be removed from a directory the owner cannot write to.
      Process.runSync('chmod', ['500', temp.path]);
      addTearDown(() => Process.runSync('chmod', ['700', temp.path]));
      final copy = copies();

      await expectLater(copy.purgeStale(), throwsA(isA<FileSystemException>()));
      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(isA<FileSystemException>()),
      );
      expect(legacy.existsSync(), isTrue);
    },
    skip: Platform.isWindows || _isRoot()
        ? 'needs a non-root POSIX user to make a directory read-only'
        : false,
  );

  test(
    'a legacy copy still open in another app is skipped, not fatal',
    () async {
      final held = File(p.join(temp.path, 'planka-1-report.pdf'))
        ..writeAsStringSync('pdf');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        deleteEntry: (entry) => throw sharingViolation(entry.path),
      );

      await copy.purgeStale();
      final path = await copy.prepare('a2', 'report.pdf');

      expect(held.existsSync(), isTrue);
      expect(File(path).existsSync(), isTrue);
      await copy.close();
    },
  );

  test('a stale run still open in another app is skipped, not fatal', () async {
    final stale = staleRun('held');
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      deleteEntry: (entry) => throw sharingViolation(entry.path),
    );

    await copy.purgeStale();
    final path = await copy.prepare('a1', 'report.pdf');

    expect(
      File(
        p.join(
          runRoot().path,
          'removing-${p.basename(stale.path)}',
          'planka-a0-old.pdf',
        ),
      ).existsSync(),
      isTrue,
    );
    expect(File(path).existsSync(), isTrue);
    await copy.close();
  });

  test(
    'a run whose delete fails part way is removed at the next launch',
    () async {
      final stale = staleRun('partial');
      final failing = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        deleteEntry: (entry) async {
          // A recursive delete that removes the marker, then fails with a
          // permission error before it reaches the rest of the run.
          File(p.join(entry.path, '.ready')).deleteSync();
          throw FileSystemException(
            'delete failed',
            entry.path,
            OSError('Permission denied', 13),
          );
        },
      );

      await expectLater(
        failing.purgeStale(),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        failing.prepare('a1', 'report.pdf'),
        throwsA(isA<FileSystemException>()),
      );
      final removing = Directory(
        p.join(runRoot().path, 'removing-${p.basename(stale.path)}'),
      );
      expect(stale.existsSync(), isFalse);
      expect(removing.existsSync(), isTrue);

      final copy = copies();
      await copy.purgeStale();

      expect(removing.existsSync(), isFalse);
      final path = await copy.prepare('a1', 'report.pdf');
      expect(File(path).existsSync(), isTrue);
      await copy.close();
    },
  );

  test('purge continues through exited runs after one delete fails', () async {
    staleRun('delete-first');
    staleRun('delete-second');
    final attempted = <String>[];
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      deleteEntry: (entry) async {
        attempted.add(entry.path);
        if (attempted.length == 1) {
          throw FileSystemException('delete denied', entry.path);
        }
        await entry.delete(recursive: entry is Directory);
      },
    );

    await expectLater(copy.purgeRuns(), throwsA(isA<FileSystemException>()));

    expect(attempted, hasLength(2));
    expect(Directory(attempted.first).existsSync(), isTrue);
    expect(Directory(attempted.last).existsSync(), isFalse);
  });

  test(
    'a support directory redirected into the shared temp dir is not used',
    () async {
      final shared = Directory(p.join(support.path, 'shared-tmp'))
        ..createSync();
      final redirected = Directory(p.join(shared.path, 'planka_app'))
        ..createSync();
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => redirected,
        temporaryDirectory: () async => shared,
        fallbackSupportDirectory: (support) async => Directory(
          p.join(home.path, '.local', 'share', p.basename(support.path)),
        ),
      );

      final path = await copy.prepare('a1', 'report.pdf');

      expect(p.isWithin(home.path, path), isTrue);
      expect(p.isWithin(shared.path, path), isFalse);
      expect(File(path).existsSync(), isTrue);
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a support directory that links into the shared temp dir is not used',
    () async {
      final shared = Directory(p.join(support.path, 'shared-tmp'))
        ..createSync();
      final link = Link(p.join(support.path, 'linked'))
        ..createSync(shared.path);
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(link.path),
        temporaryDirectory: () async => shared,
        fallbackSupportDirectory: (support) async => Directory(
          p.join(home.path, '.local', 'share', p.basename(support.path)),
        ),
      );

      final path = await copy.prepare('a1', 'report.pdf');

      expect(p.isWithin(home.path, path), isTrue);
      expect(p.isWithin(shared.path, path), isFalse);
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  // A directory other users can write to, one level under the test support dir.
  Directory otherWritable(String name, {String mode = '777'}) {
    final dir = Directory(p.join(support.path, name))..createSync();
    Process.runSync('chmod', [mode, dir.path]);
    return dir;
  }

  test(
    'a support directory under a world-writable directory is not used',
    () async {
      final shared = otherWritable('world-writable');
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(p.join(shared.path, 'data')),
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
      );

      final path = await copy.prepare('a1', 'report.pdf');

      expect(p.isWithin(home.path, path), isTrue);
      expect(p.isWithin(shared.path, path), isFalse);
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  // 0775 is the usual shared-group mode; 0770 has no other-write bit at all.
  for (final mode in ['770', '775']) {
    test(
      'a support directory under a group-writable ($mode) directory is not used',
      () async {
        final shared = otherWritable('group-writable-$mode', mode: mode);
        final home = Directory(p.join(support.path, 'home'))..createSync();
        final copy = AttachmentCopies.forTesting(
          supportDirectory: () async => Directory(p.join(shared.path, 'data')),
          temporaryDirectory: () async => temp,
          fallbackSupportDirectory: (_) async => home,
        );

        final path = await copy.prepare('a1', 'report.pdf');

        expect(p.isWithin(home.path, path), isTrue);
        expect(p.isWithin(shared.path, path), isFalse);
        await copy.close();
      },
      skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
    );
  }

  // 0755 is owner-writable, so the owner controls its entries. 0555 has no
  // owner-write bit, but its owner can restore it at any time.
  for (final mode in ['755', '555']) {
    test(
      'a support directory under a directory another user owns ($mode) is not used',
      () async {
        final me = int.parse(
          Process.runSync('id', ['-u']).stdout.toString().trim(),
        );
        // Not group or world writable, so the mode check alone would accept it.
        final foreign = otherWritable('foreign-owned-$mode', mode: mode);
        final foreignReal = foreign.resolveSymbolicLinksSync();
        final home = Directory(p.join(support.path, 'home'))..createSync();
        final copy = AttachmentCopies.forTesting(
          supportDirectory: () async => Directory(p.join(foreign.path, 'data')),
          temporaryDirectory: () async => temp,
          fallbackSupportDirectory: (_) async => home,
          ownerUid: (path) async => path == foreignReal ? me + 1 : me,
        );

        final path = await copy.prepare('a1', 'report.pdf');

        expect(p.isWithin(home.path, path), isTrue);
        expect(p.isWithin(foreign.path, path), isFalse);
        await copy.close();
      },
      skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
    );
  }

  test(
    'a support directory that is also the temp directory is used when owner-only',
    () async {
      // macOS can return one directory for both the cache and the temp dir.
      final dir = Directory(p.join(support.path, 'cache-and-temp'))
        ..createSync();
      Process.runSync('chmod', ['700', dir.path]);
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => dir,
        temporaryDirectory: () async => dir,
      );

      final path = await copy.prepare('a1', 'report.pdf');

      expect(p.isWithin(dir.path, path), isTrue);
      expect(mode(p.dirname(path)), 0x1c0); // 0o700
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a support directory that is a shared temp directory is not used',
    () async {
      // The same layout as the temp directory, but readable by others: shared.
      final shared = Directory(p.join(support.path, 'shared-temp'))
        ..createSync();
      Process.runSync('chmod', ['755', shared.path]);
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => shared,
        temporaryDirectory: () async => shared,
        fallbackSupportDirectory: (_) async => home,
      );

      final path = await copy.prepare('a1', 'report.pdf');

      expect(p.isWithin(home.path, path), isTrue);
      expect(p.isWithin(shared.path, path), isFalse);
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a shared path that links into private storage is used by its resolved path',
    () async {
      final private = Directory(p.join(support.path, 'private-store'))
        ..createSync();
      Process.runSync('chmod', ['700', private.path]);
      final shared = otherWritable('linked-parent');
      final link = Link(p.join(shared.path, 'link'))..createSync(private.path);
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(link.path),
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
      );

      final path = await copy.prepare('a1', 'report.pdf');

      // The copy must sit under the private directory itself, not through the
      // shared link, so nothing done later can be redirected by it.
      expect(p.isWithin(private.resolveSymbolicLinksSync(), path), isTrue);
      expect(p.isWithin(shared.path, path), isFalse);
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'copies from a shared support directory are purged once it is private again',
    () async {
      // The support directory sits under a parent that can be shared, so its
      // own mode is not what makes it shared.
      final parent = Directory(p.join(support.path, 'parent'))..createSync();
      final xdg = Directory(p.join(parent.path, 'xdg'))..createSync();
      final home = Directory(p.join(support.path, 'home'))..createSync();
      Process.runSync('chmod', ['700', xdg.path]);
      AttachmentCopies launch() => AttachmentCopies.forTesting(
        supportDirectory: () async => xdg,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
      );

      // First launch: the parent is shared, so the copy goes home.
      Process.runSync('chmod', ['777', parent.path]);
      final first = launch();
      final path = await first.prepare('a1', 'report.pdf');
      File(path).writeAsStringSync('pdf');
      await first.close();
      expect(p.isWithin(home.path, path), isTrue);

      // Second launch: the parent is private again. The copy from the first
      // launch must still be removed.
      Process.runSync('chmod', ['755', parent.path]);
      await launch().purgeStale();

      expect(File(path).existsSync(), isFalse);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'copies in a support directory are purged after it becomes shared',
    () async {
      final xdg = Directory(p.join(support.path, 'xdg'))..createSync();
      Process.runSync('chmod', ['700', xdg.path]);
      final home = Directory(p.join(support.path, 'home'))..createSync();
      AttachmentCopies launch() => AttachmentCopies.forTesting(
        supportDirectory: () async => xdg,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
      );

      // First launch: the support directory is private, so the copy goes there.
      final first = launch();
      final path = await first.prepare('a1', 'report.pdf');
      File(path).writeAsStringSync('pdf');
      await first.close();
      expect(p.isWithin(xdg.resolveSymbolicLinksSync(), path), isTrue);

      // Second launch: the support directory is shared now. Its copy from the
      // first launch is still removed.
      Process.runSync('chmod', ['777', xdg.path]);
      await launch().purgeStale();

      expect(File(path).existsSync(), isFalse);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a copies root that became writable by others is restored and purged',
    () async {
      final xdg = Directory(p.join(support.path, 'xdg'))..createSync();
      Process.runSync('chmod', ['700', xdg.path]);
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final first = AttachmentCopies.forTesting(
        supportDirectory: () async => xdg,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
      );
      final path = await first.prepare('a1', 'report.pdf');
      File(path).writeAsStringSync('pdf');
      await first.close();
      final root = Directory(
        p.join(xdg.resolveSymbolicLinksSync(), 'opened_attachments'),
      );
      Process.runSync('chmod', ['777', root.path]);

      await AttachmentCopies.forTesting(
        supportDirectory: () async => xdg,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
      ).purgeStale();

      expect(File(path).existsSync(), isFalse);
      expect(mode(root.path), 0x1c0); // 0o700
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a copies root another user owns is not purged',
    () async {
      final xdg = Directory(p.join(support.path, 'xdg'))..createSync();
      Process.runSync('chmod', ['700', xdg.path]);
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final first = AttachmentCopies.forTesting(
        supportDirectory: () async => xdg,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
      );
      final path = await first.prepare('a1', 'report.pdf');
      File(path).writeAsStringSync('pdf');
      await first.close();
      final root = p.join(xdg.resolveSymbolicLinksSync(), 'opened_attachments');
      final me = int.parse(
        Process.runSync('id', ['-u']).stdout.toString().trim(),
      );

      final later = AttachmentCopies.forTesting(
        supportDirectory: () async => xdg,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
        ownerUid: (path) async => path == root ? me + 1 : me,
      );

      // Refused, and the copy stays: the root belongs to another user.
      await expectLater(later.purgeRuns(), throwsA(isA<FileSystemException>()));
      expect(File(path).existsSync(), isTrue);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  // A directory outside the copies root with a run in it that no purge may touch.
  Directory victimDirectory() {
    final victim = Directory(p.join(support.path, 'victim'))..createSync();
    final run = Directory(p.join(victim.path, 'run-victim'))..createSync();
    File(p.join(run.path, '.lock')).createSync();
    File(p.join(run.path, '.ready')).createSync();
    File(p.join(run.path, 'keep.pdf')).writeAsStringSync('keep');
    return victim;
  }

  String victimPdf(Directory victim) =>
      p.join(victim.path, 'run-victim', 'keep.pdf');

  test(
    'a copies root that is a link fails the purge, and its target is untouched',
    () async {
      final victim = victimDirectory();
      Link(runRoot().path).createSync(victim.path);

      await expectLater(
        copies().purgeRuns(),
        throwsA(isA<FileSystemException>()),
      );

      expect(File(victimPdf(victim)).readAsStringSync(), 'keep');
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a lock that is a link is never opened, so its target keeps its contents',
    () async {
      final run = staleRun('planted');
      final target = File(p.join(support.path, 'target.txt'))
        ..writeAsStringSync('keep');
      File(p.join(run.path, '.lock')).deleteSync();
      Link(p.join(run.path, '.lock')).createSync(target.path);

      // The run cannot be removed safely, so the purge reports it.
      await expectLater(
        copies().purgeStale(),
        throwsA(isA<FileSystemException>()),
      );

      expect(target.readAsStringSync(), 'keep');
      expect(run.existsSync(), isTrue);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a purge lock that is a link is replaced, not written through',
    () async {
      staleRun('lockfile');
      final target = File(p.join(support.path, 'target.txt'))
        ..writeAsStringSync('keep');
      Link(
        p.join(runRoot().path, '.attachment_purge.lock'),
      ).createSync(target.path);

      await copies().purgeStale();

      expect(target.readAsStringSync(), 'keep');
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a run planted as a link to another directory is not purged',
    () async {
      final victim = victimDirectory();
      runRoot().createSync(recursive: true);
      Link(
        p.join(runRoot().path, 'run-planted'),
      ).createSync(p.join(victim.path, 'run-victim'));

      await expectLater(
        copies().purgeStale(),
        throwsA(isA<FileSystemException>()),
      );

      expect(File(victimPdf(victim)).readAsStringSync(), 'keep');
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a run holding a link is reported, and left alone',
    () async {
      final run = staleRun('linked');
      final target = File(p.join(support.path, 'target.txt'))
        ..writeAsStringSync('keep');
      Link(p.join(run.path, 'open-0')).createSync(target.path);

      await expectLater(
        copies().purgeStale(),
        throwsA(isA<FileSystemException>()),
      );

      expect(run.existsSync(), isTrue);
      expect(target.readAsStringSync(), 'keep');
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a copies root swapped for a link during the purge stops the purge',
    () async {
      staleRun('one');
      staleRun('two');
      final victim = victimDirectory();
      var swapped = false;
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        deleteEntry: (entry) async {
          entry.deleteSync(recursive: true);
          if (swapped) return;
          // Another user replaces the root after the first run is removed.
          swapped = true;
          final root = runRoot();
          root.renameSync(p.join(support.path, 'moved-root'));
          Link(root.path).createSync(victim.path);
        },
      );

      await expectLater(copy.purgeRuns(), throwsA(isA<FileSystemException>()));
      expect(swapped, isTrue);
      expect(File(victimPdf(victim)).readAsStringSync(), 'keep');
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  // A copies directory with a copy in it, under a parent another user can write
  // to. The directory itself is group-writable too, so a chmod would be needed.
  Future<({Directory parent, Directory data, Directory home, String path})>
  sharedParentWithCopy() async {
    final parent = Directory(p.join(support.path, 'parent'))..createSync();
    final data = Directory(p.join(parent.path, 'data'))..createSync();
    Process.runSync('chmod', ['700', data.path]);
    final home = Directory(p.join(support.path, 'home'))..createSync();
    final first = AttachmentCopies.forTesting(
      supportDirectory: () async => data,
      temporaryDirectory: () async => temp,
      fallbackSupportDirectory: (_) async => home,
    );
    final path = await first.prepare('a1', 'report.pdf');
    File(path).writeAsStringSync('pdf');
    await first.close();
    Process.runSync('chmod', ['770', data.path]);
    Process.runSync('chmod', ['777', parent.path]);
    return (parent: parent, data: data, home: home, path: path);
  }

  test(
    'a copies directory under a shared parent fails the purge and is not chmodded',
    () async {
      final s = await sharedParentWithCopy();

      await expectLater(
        AttachmentCopies.forTesting(
          supportDirectory: () async => s.data,
          temporaryDirectory: () async => temp,
          fallbackSupportDirectory: (_) async => s.home,
        ).purgeRuns(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains(s.parent.path),
          ),
        ),
      );

      expect(File(s.path).existsSync(), isTrue);
      // The check above the directory runs before the directory is touched.
      expect(mode(s.data.path), 0x1f8); // 0o770, unchanged
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a copies directory under a shared parent with copies stops new copies',
    () async {
      final s = await sharedParentWithCopy();
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => s.data,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => s.home,
      );

      await expectLater(copy.purgeStale(), throwsA(isA<FileSystemException>()));
      // No copy is made in the fallback while the old copies are still there.
      await expectLater(
        copy.prepare('a2', 'other.pdf'),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(s.path).existsSync(), isTrue);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a shared parent with no copies in it is not an error',
    () async {
      final parent = Directory(p.join(support.path, 'parent'))..createSync();
      final data = Directory(p.join(parent.path, 'data'))..createSync();
      Process.runSync('chmod', ['700', data.path]);
      Process.runSync('chmod', ['777', parent.path]);

      await AttachmentCopies.forTesting(
        supportDirectory: () async => data,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async =>
            Directory(p.join(support.path, 'home')),
      ).purgeStale();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'creating a copies directory names a parent that became shared',
    () async {
      final parent = Directory(p.join(support.path, 'raced-parent'))
        ..createSync();
      final base = Directory(p.join(parent.path, 'data'));
      final me = int.parse(
        Process.runSync('id', ['-u']).stdout.toString().trim(),
      );
      var shared = false;
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => base,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => base,
        ownerUid: (path) async {
          if (path == parent.path && !shared) {
            shared = true;
            Process.runSync('chmod', ['777', parent.path]);
          }
          return me;
        },
      );

      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(
          isA<FileSystemException>()
              .having((e) => e.message, 'message', contains(parent.path))
              .having((e) => e.path, 'path', parent.path),
        ),
      );
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a copies directory moved behind a link during its chmod fails the purge',
    () async {
      final s = await sharedParentWithCopy();
      // The parent is private when the check runs, so the chmod is reached.
      Process.runSync('chmod', ['755', s.parent.path]);
      // Another user's link, standing where the shared parent is, to a second
      // directory with the same name, so the path still resolves.
      final victim = Directory(p.join(support.path, 'victim'))..createSync();
      final victimData = Directory(p.join(victim.path, 'data'))..createSync();
      Process.runSync('chmod', ['755', victimData.path]);
      final dataReal = s.data.resolveSymbolicLinksSync();

      await expectLater(
        AttachmentCopies.forTesting(
          supportDirectory: () async => s.data,
          temporaryDirectory: () async => temp,
          fallbackSupportDirectory: (_) async => s.home,
          runProcess: (executable, arguments) async {
            if (executable == 'chmod' && arguments.last == dataReal) {
              // The swap happens during the chmod, after the check above it.
              s.parent.renameSync(p.join(support.path, 'parent-moved'));
              Link(s.parent.path).createSync(victim.path);
              return ProcessResult(0, 0, '', '');
            }
            return Process.run(executable, arguments);
          },
        ).purgeRuns(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('changed during its chmod'),
          ),
        ),
      );

      expect(mode(victimData.path), 0x1ed); // 0o755, never chmodded
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a candidate swapped for a link after it is resolved fails the purge',
    () async {
      final xdg = Directory(p.join(support.path, 'xdg'))..createSync();
      Process.runSync('chmod', ['700', xdg.path]);
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final first = AttachmentCopies.forTesting(
        supportDirectory: () async => xdg,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => home,
      );
      final path = await first.prepare('a1', 'report.pdf');
      File(path).writeAsStringSync('pdf');
      await first.close();

      final victim = victimDirectory();
      var swapped = false;
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => xdg,
        temporaryDirectory: () async => temp,
        // Called after the candidates are resolved and before any is purged.
        fallbackSupportDirectory: (_) async {
          if (!swapped) {
            swapped = true;
            xdg.renameSync(p.join(support.path, 'xdg-moved'));
            Link(xdg.path).createSync(victim.path);
          }
          return home;
        },
      );

      await expectLater(copy.purgeRuns(), throwsA(isA<FileSystemException>()));
      expect(swapped, isTrue);
      expect(File(victimPdf(victim)).readAsStringSync(), 'keep');
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'legacy copies are removed even when run copies cannot be',
    () async {
      final s = await sharedParentWithCopy();
      final legacy = File(p.join(temp.path, 'planka-1-report.pdf'))
        ..writeAsStringSync('pdf');

      await expectLater(
        AttachmentCopies.forTesting(
          supportDirectory: () async => s.data,
          temporaryDirectory: () async => temp,
          fallbackSupportDirectory: (_) async => s.home,
        ).purgeStale(),
        throwsA(isA<FileSystemException>()),
      );

      expect(legacy.existsSync(), isFalse);
      expect(File(s.path).existsSync(), isTrue);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a fallback that cannot be resolved fails the purge',
    () async {
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        homeDirectory: () => null,
      );

      await expectLater(
        copy.purgeRuns(),
        throwsA(
          isA<AttachmentCopiesRefusal>()
              .having(
                (e) => e.reason,
                'reason',
                AttachmentCopiesRefusalReason.homeUnavailable,
              )
              .having(
                (e) => e.message,
                'message',
                contains('HOME environment variable is not set'),
              ),
        ),
      );
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'with HOME unset, prepare names HOME and not the support folder',
    () async {
      final shared = otherWritable('no-home');
      final supportPath = p.join(shared.path, 'data');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(supportPath),
        temporaryDirectory: () async => temp,
        homeDirectory: () => null,
      );

      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(
          isA<AttachmentCopiesRefusal>()
              .having(
                (e) => e.reason,
                'reason',
                AttachmentCopiesRefusalReason.purgeFailure,
              )
              .having(
                (e) => e.message,
                'message',
                contains('HOME environment variable is not set'),
              )
              .having((e) => e.message, 'message', isNot(contains(supportPath)))
              .having((e) => e.path, 'path', isNull),
        ),
      );
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test('a missing iOS backup plugin is reported as a file refusal', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final originalPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = originalPlatform);
    const channel = MethodChannel('app.planka/envelope_cache_backup');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw MissingPluginException('plugin is unavailable'),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
    );

    await expectLater(
      copy.prepare('a1', 'report.pdf'),
      throwsA(
        isA<AttachmentCopiesRefusal>()
            .having(
              (e) => e.reason,
              'reason',
              AttachmentCopiesRefusalReason.backupExclusion,
            )
            .having(
              (e) => e.message,
              'message',
              contains('could not be excluded from backup'),
            ),
      ),
    );
  });

  test(
    'a run whose chmod fails at creation leaves no partial run behind',
    () async {
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        runProcess: (executable, arguments) async {
          // Only the chmod of a new run fails; every other one succeeds.
          final failed =
              executable == 'chmod' && arguments.last.contains('run-');
          return ProcessResult(
            0,
            failed ? 1 : 0,
            '',
            'chmod: Operation not permitted',
          );
        },
      );

      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(isA<FileSystemException>()),
      );

      final leftover = runRoot().existsSync()
          ? runRoot().listSync().where(
              (e) => p.basename(e.path).startsWith('run-'),
            )
          : const <FileSystemEntity>[];
      expect(leftover, isEmpty);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  // Runs [body] with debugPrint captured, and returns the lines it logged.
  Future<List<String>> captureLogs(Future<void> Function() body) async {
    final original = debugPrint;
    final logs = <String>[];
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    try {
      await body();
    } finally {
      debugPrint = original;
    }
    return logs;
  }

  test(
    'fallback selection logs the rejected support and selected base',
    () async {
      final shared = otherWritable('logged-shared');
      final fallback = Directory(p.join(support.path, 'logged-fallback'))
        ..createSync();
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(p.join(shared.path, 'data')),
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => fallback,
      );
      late String path;

      final logs = await captureLogs(() async {
        path = await copy.prepare('a1', 'report.pdf');
        await copy.close();
      });

      expect(p.isWithin(fallback.path, path), isTrue);
      final diagnostic = logs.join('\n');
      expect(diagnostic, contains('support base rejected'));
      expect(diagnostic, contains('fallback base selected'));
      expect(diagnostic, contains('[PATH]'));
      expect(diagnostic, isNot(contains(shared.path)));
      expect(diagnostic, isNot(contains(fallback.path)));
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a partial run whose removal also fails still raises the creation error',
    () async {
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        runProcess: (executable, arguments) async {
          final failed =
              executable == 'chmod' && arguments.last.contains('run-');
          if (!failed) return Process.run(executable, arguments);
          return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
        },
        // The partial run cannot be removed either.
        deleteEntry: (entry) async {
          throw FileSystemException(
            'delete denied',
            entry.path,
            const OSError('Permission denied', 13),
          );
        },
      );

      final logs = await captureLogs(() async {
        await expectLater(
          copy.prepare('a1', 'report.pdf'),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('Operation not permitted'),
            ),
          ),
        );
      });
      // The failed removal is logged with the cleanup it belongs to.
      expect(
        logs,
        anyElement(
          allOf(
            contains('attachment copies cleanup failed'),
            contains('delete denied'),
          ),
        ),
      );
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a partial run whose lock fails to close logs the close, and raises the creation error',
    () async {
      var lockDenied = false;
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        lockExclusive: (_) async {
          lockDenied = true;
          throw FileSystemException('lock denied', support.path);
        },
        // Only the close of the run's own lock fails, not the purge lock's.
        closeLock: (lock) async {
          await lock.close();
          if (lockDenied) {
            throw FileSystemException('close failed', support.path);
          }
        },
      );

      late Object raised;
      final logs = await captureLogs(() async {
        try {
          await copy.prepare('a1', 'report.pdf');
        } catch (e) {
          raised = e;
        }
      });

      expect(raised, isA<FileSystemException>());
      expect((raised as FileSystemException).message, 'lock denied');
      expect(
        logs,
        anyElement(
          allOf(
            contains('attachment copies cleanup failed'),
            contains('close failed'),
          ),
        ),
      );
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a run another user owns is reported, not skipped',
    () async {
      final me = int.parse(
        Process.runSync('id', ['-u']).stdout.toString().trim(),
      );
      final run = staleRun('foreign');
      final runReal = run.resolveSymbolicLinksSync();
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        ownerUid: (path) async => path == runReal ? me + 1 : me,
      );

      await expectLater(
        copy.purgeStale(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('not owned by this user'),
          ),
        ),
      );
      expect(run.existsSync(), isTrue);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a failure to close the purge lock does not hide the purge error',
    () async {
      staleRun('close');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        deleteEntry: (entry) async {
          throw FileSystemException(
            'delete denied',
            entry.path,
            const OSError('Permission denied', 13),
          );
        },
        closeLock: (lock) async {
          await lock.close();
          throw FileSystemException('close failed', support.path);
        },
      );

      final logs = await captureLogs(() async {
        await expectLater(
          copy.purgeRuns(),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              'delete denied',
            ),
          ),
        );
      });
      expect(
        logs,
        anyElement(
          allOf(
            contains('attachment copies cleanup failed'),
            contains('close failed'),
          ),
        ),
      );
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a purge whose lock fails to close does not stop later purges',
    () async {
      final failing = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        closeLock: (lock) async {
          await lock.close();
          throw FileSystemException('close failed', support.path);
        },
      );

      await expectLater(
        failing.purgeLegacy(),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        failing.prepare('a1', 'report.pdf'),
        throwsA(isA<FileSystemException>()),
      );
      // A later purge in this process must still run rather than wait forever.
      await copies().purgeRuns().timeout(const Duration(seconds: 10));
    },
  );

  test('legacy purge continues after a deletion failure', () async {
    final first = File(p.join(temp.path, 'planka-8175-first.pdf'))
      ..writeAsStringSync('first');
    final second = File(p.join(temp.path, 'planka-8176-second.pdf'))
      ..writeAsStringSync('second');
    String? failedPath;
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      deleteEntry: (entry) async {
        if (failedPath == null) {
          failedPath = entry.path;
          throw FileSystemException('delete denied', entry.path);
        }
        await entry.delete();
      },
    );

    await expectLater(copy.purgeLegacy(), throwsA(isA<FileSystemException>()));

    expect(failedPath, isNotNull);
    expect(File(failedPath!).existsSync(), isTrue);
    final other = failedPath == first.path ? second : first;
    expect(other.existsSync(), isFalse);
  });

  test(
    'legacy purge continues after an owner lookup failure',
    () async {
      final first = File(p.join(temp.path, 'planka-8177-first.pdf'))
        ..writeAsStringSync('first');
      final second = File(p.join(temp.path, 'planka-8178-second.pdf'))
        ..writeAsStringSync('second');
      final me = int.parse(
        Process.runSync('id', ['-u']).stdout.toString().trim(),
      );
      String? failedPath;
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        ownerUid: (path) async {
          if (failedPath == null &&
              (path == first.path || path == second.path)) {
            failedPath = path;
            throw FileSystemException('could not read owner', path);
          }
          return me;
        },
      );

      await expectLater(
        copy.purgeLegacy(),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.message,
            'message',
            'could not read owner',
          ),
        ),
      );

      expect(failedPath, isNotNull);
      expect(File(failedPath!).existsSync(), isTrue);
      final other = failedPath == first.path ? second : first;
      expect(other.existsSync(), isFalse);
    },
    skip: Platform.isWindows ? 'POSIX owners do not apply on Windows' : false,
  );

  test(
    'copies are refused when neither support nor fallback directory is private',
    () async {
      final shared = otherWritable('world-writable');
      final legacy = File(p.join(temp.path, 'planka-8174-report.pdf'))
        ..writeAsStringSync('pdf');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(p.join(shared.path, 'data')),
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async =>
            Directory(p.join(shared.path, 'home')),
      );

      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains(shared.path),
          ),
        ),
      );
      expect(legacy.existsSync(), isFalse);
      expect(shared.listSync(), isEmpty);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'an opened_attachments link into the shared temp dir is refused',
    () async {
      Link(runRoot().path).createSync(temp.path);

      await expectLater(
        copies().prepare('a1', 'report.pdf'),
        throwsA(isA<FileSystemException>()),
      );
      expect(temp.listSync(), isEmpty);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  for (final mode in ['700', '600']) {
    test(
      'a failed chmod $mode refuses to return a copy path',
      () async {
        final copy = AttachmentCopies.forTesting(
          supportDirectory: () async => support,
          temporaryDirectory: () async => temp,
          runProcess: (executable, arguments) async {
            // Only the chmod for this mode fails; every other one succeeds.
            final failed = arguments.first == mode;
            return ProcessResult(
              0,
              failed ? 1 : 0,
              '',
              'chmod: Operation not permitted',
            );
          },
        );

        await expectLater(
          copy.prepare('a1', 'report.pdf'),
          throwsA(isA<FileSystemException>()),
        );
      },
      skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
    );
  }

  test(
    'purge keeps an update APK that a pending install still needs',
    () async {
      // downloadUpdate writes the release APK to the same temp directory.
      final update = File(p.join(temp.path, 'planka-1.10.6.apk'))
        ..writeAsStringSync('apk');

      await copies().purgeStale();

      expect(update.existsSync(), isTrue);
    },
  );

  test('launch removes an earlier run before any copy is opened', () async {
    final earlier = copies();
    await earlier.prepare('a1', 'report.pdf');
    await earlier.close();
    final stale = runRoot().listSync().single;

    final container = ProviderContainer(
      overrides: [attachmentCopiesProvider.overrideWithValue(copies())],
    );
    addTearDown(container.dispose);

    await purgeStaleCopiesAtLaunch(container);

    expect(stale.existsSync(), isFalse);
  });

  test('a failed launch purge is logged and blocks the next copy', () async {
    staleRun('launch-delete-failure');
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      deleteEntry: (entry) async => throw FileSystemException(
        'delete failed',
        entry.path,
        OSError('Permission denied', 13),
      ),
    );
    final container = ProviderContainer(
      overrides: [attachmentCopiesProvider.overrideWithValue(copy)],
    );
    addTearDown(container.dispose);
    addTearDown(copy.close);

    final logs = await _captureLogs(() => purgeStaleCopiesAtLaunch(container));

    expect(logs.join('\n'), contains('attachment copies purge failed:'));
    await expectLater(
      copy.prepare('a1', 'report.pdf'),
      throwsA(
        isA<AttachmentCopiesRefusal>()
            .having(
              (error) => error.reason,
              'reason',
              AttachmentCopiesRefusalReason.purgeFailure,
            )
            .having(
              (error) => error.message,
              'message',
              contains('Attachment copies could not be removed'),
            ),
      ),
    );
  });

  test('purge still removes a legacy copy whose name ends in .apk', () async {
    final legacy = File(p.join(temp.path, 'planka-42-1.0.apk'))
      ..writeAsStringSync('apk');

    await copies().purgeStale();

    expect(legacy.existsSync(), isFalse);
  });

  test(
    'prepare ignores a legacy copy removed before delete completes',
    () async {
      final legacy = File(p.join(temp.path, 'planka-42-report.pdf'))
        ..writeAsStringSync('pdf');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        deleteEntry: (entry) async {
          await entry.delete();
          throw PathNotFoundException(
            entry.path,
            OSError('No such file or directory', 2),
            'already removed',
          );
        },
      );
      addTearDown(copy.close);

      final preparedPath = await copy.prepare('a1', 'new-report.pdf');

      expect(p.isWithin(support.path, preparedPath), isTrue);
      expect(legacy.existsSync(), isFalse);
    },
  );

  test('purge never follows a legacy link out of the temp directory', () async {
    final target = File(p.join(support.path, 'target.txt'))
      ..writeAsStringSync('keep');
    Link(p.join(temp.path, 'planka-1-link.pdf')).createSync(target.path);

    await copies().purgeStale();

    expect(target.existsSync(), isTrue);
  });

  test('purge with no copies yet does nothing', () async {
    await copies().purgeStale();

    expect(support.existsSync(), isTrue);
  });

  test(
    'a stale run that cannot be removed stops new copies',
    () async {
      final stale = staleRun('stale');
      final root = stale.parent;
      // The purge lock is created before the root goes read-only, so the purge
      // fails at the removal, not when it opens its lock.
      File(p.join(root.path, '.attachment_purge.lock')).createSync();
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

  test('purge skips a run that has no published marker yet', () async {
    // The run is still being created: its lock file may be unlocked.
    final run = Directory(p.join(runRoot().path, runName('new')))
      ..createSync(recursive: true);
    File(p.join(run.path, '.lock')).createSync();
    final copy = File(p.join(run.path, 'planka-a1-report.pdf'))
      ..writeAsStringSync('pdf');

    await copies().purgeStale();

    expect(copy.existsSync(), isTrue);
  });

  test('purge skips a run whose lock another process holds', () async {
    final stale = staleRun('held');
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      lockExclusive: (_) async => throw FileSystemException(
        'lock failed',
        '',
        OSError('Resource temporarily unavailable', contendedErrno()),
      ),
    );

    await copy.purgeStale();

    expect(stale.existsSync(), isTrue);
  });

  test(
    'Windows lock violation is treated as contention',
    () async {
      final stale = staleRun('windows-held');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        lockExclusive: (_) async => throw FileSystemException(
          'lock failed',
          '',
          OSError('The file is locked', 33),
        ),
      );

      await copy.purgeStale();

      expect(stale.existsSync(), isTrue);
    },
    skip: Platform.isWindows ? false : 'Windows lock errno applies on Windows',
  );

  test('a close error does not replace a contended run lock error', () async {
    final stale = staleRun('held-close-error');
    var lockContended = false;
    var closeFailed = false;
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      lockExclusive: (_) async {
        lockContended = true;
        throw FileSystemException(
          'lock failed',
          '',
          OSError('Resource temporarily unavailable', contendedErrno()),
        );
      },
      closeLock: (lock) async {
        await lock.close();
        if (lockContended && !closeFailed) {
          closeFailed = true;
          throw FileSystemException('close failed');
        }
      },
    );
    final logs = await captureLogs(copy.purgeStale);

    expect(stale.existsSync(), isTrue);
    expect(closeFailed, isTrue);
    expect(logs.join('\n'), contains('close failed'));
  });

  test('purge skips a run whose real lock another process holds', () async {
    final stale = staleRun('locked');
    // A child process takes the run's lock the way a live app does, and keeps
    // it until stdin closes.
    final holder = await startLockHolder(p.join(stale.path, '.lock'));
    addTearDown(holder.kill);
    final locked = await holder.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    expect(locked, 'locked');

    await copies().purgeStale();
    expect(stale.existsSync(), isTrue);

    await holder.stdin.close();
    expect(await holder.exitCode, 0);

    await copies().purgeStale();
    expect(stale.existsSync(), isFalse);
  });

  // A run another process has not finished publishing for a day is abandoned.
  // The mtime is set with touch -t, which GNU and BSD both accept.
  String touchStamp(Duration ago) {
    final t = DateTime.now().subtract(ago);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}${two(t.hour)}${two(t.minute)}';
  }

  test(
    'purge leaves unrelated removing and old run folders alone',
    () async {
      final root = runRoot()..createSync(recursive: true);
      final removingBackup = Directory(p.join(root.path, 'removing-run-backup'))
        ..createSync();
      final removingFile = File(p.join(removingBackup.path, 'keep.txt'))
        ..writeAsStringSync('keep');
      final oldBackup = Directory(p.join(root.path, 'run-backup'))
        ..createSync();
      final oldFile = File(p.join(oldBackup.path, 'keep.txt'))
        ..writeAsStringSync('keep');
      Process.runSync('touch', [
        '-t',
        touchStamp(const Duration(days: 2)),
        oldBackup.path,
      ]);

      await copies().purgeStale();

      expect(removingBackup.existsSync(), isTrue);
      expect(removingFile.readAsStringSync(), 'keep');
      expect(oldBackup.existsSync(), isTrue);
      expect(oldFile.readAsStringSync(), 'keep');
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'an unpublished run left by a stopped launch is removed once it is old',
    () async {
      final root = runRoot()..createSync(recursive: true);
      final old = Directory(p.join(root.path, runName('unpublished-old')))
        ..createSync();
      File(p.join(old.path, '.lock')).createSync();
      Process.runSync('touch', [
        '-t',
        touchStamp(const Duration(days: 2)),
        old.path,
      ]);

      await copies().purgeStale();

      expect(old.existsSync(), isFalse);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test('an unpublished run that is still young is left alone', () async {
    final root = runRoot()..createSync(recursive: true);
    final young = Directory(p.join(root.path, runName('unpublished-new')))
      ..createSync();
    File(p.join(young.path, '.lock')).createSync();

    await copies().purgeStale();

    expect(young.existsSync(), isTrue);
  });

  // Both owner lookups on a run: the purge's check, then the chmod's check.
  for (final lookup in [1, 2]) {
    test(
      'a run that vanishes during owner lookup $lookup does not fail the purge',
      () async {
        final root = runRoot()..createSync(recursive: true);
        final gone = Directory(p.join(root.path, runName('vanish')))
          ..createSync();
        File(p.join(gone.path, '.lock')).createSync();
        Process.runSync('touch', [
          '-t',
          touchStamp(const Duration(days: 2)),
          gone.path,
        ]);
        final me = int.parse(
          Process.runSync('id', ['-u']).stdout.toString().trim(),
        );
        var lookups = 0;
        final copy = AttachmentCopies.forTesting(
          supportDirectory: () async => support,
          temporaryDirectory: () async => temp,
          // Another process removes the run after the listing. The lookup then
          // fails, as stat does for a missing path.
          ownerUid: (path) async {
            if (path == gone.path && ++lookups == lookup) {
              gone.deleteSync(recursive: true);
              throw FileSystemException('could not read the owner', path);
            }
            return me;
          },
        );

        await copy.purgeStale();

        expect(gone.existsSync(), isFalse);
      },
      skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
    );
  }

  test(
    'a failing owner lookup on a run that is still there fails the purge',
    () async {
      final root = runRoot()..createSync(recursive: true);
      final stuck = Directory(p.join(root.path, runName('lookup-fails')))
        ..createSync();
      File(p.join(stuck.path, '.lock')).createSync();
      File(p.join(stuck.path, '.ready')).createSync();
      final me = int.parse(
        Process.runSync('id', ['-u']).stdout.toString().trim(),
      );
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        ownerUid: (path) async {
          if (path == stuck.path) {
            throw FileSystemException('could not read the owner', path);
          }
          return me;
        },
      );

      await expectLater(
        copy.purgeStale(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('could not read the owner'),
          ),
        ),
      );
      expect(stuck.existsSync(), isTrue);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a support directory another launch creates first is accepted',
    () async {
      final raced = p.join(support.path, 'race');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(p.join(raced, 'data')),
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async =>
            Directory(p.join(support.path, 'home', 'data')),
        runProcess: _racing(raced, mode: '700'),
      );

      final path = await copy.prepare('a1', 'report.pdf');

      expect(p.isWithin(raced, path), isTrue);
      expect(mode(raced), 0x1c0); // 0o700
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a fallback directory another launch creates first is accepted',
    () async {
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final raced = p.join(home.path, 'race');
      final shared = otherWritable('shared-for-race', mode: '777');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(p.join(shared.path, 'data')),
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => Directory(p.join(raced, 'data')),
        runProcess: _racing(raced, mode: '700'),
      );

      final path = await copy.prepare('a1', 'report.pdf');

      expect(p.isWithin(raced, path), isTrue);
      expect(mode(raced), 0x1c0); // 0o700
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a directory another launch creates readable by others is refused',
    () async {
      final raced = p.join(support.path, 'race');
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(p.join(raced, 'data')),
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async =>
            Directory(p.join(support.path, 'home', 'data')),
        // The racing launch's mode leaves group and other bits set.
        runProcess: _racing(raced, mode: '755'),
      );

      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(isA<FileSystemException>()),
      );
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'an old unrelated directory under the copies root is left alone',
    () async {
      final root = runRoot()..createSync(recursive: true);
      final unrelated = Directory(p.join(root.path, 'keep-me'))..createSync();
      final notes = File(p.join(unrelated.path, 'notes.txt'))
        ..writeAsStringSync('mine');
      Process.runSync('chmod', ['775', unrelated.path]);
      Process.runSync('touch', [
        '-t',
        touchStamp(const Duration(days: 2)),
        unrelated.path,
      ]);

      await copies().purgeStale();

      expect(unrelated.existsSync(), isTrue);
      expect(notes.readAsStringSync(), 'mine');
      // Cleanup changes no mode on a folder it does not recognise.
      expect(mode(unrelated.path), 0x1fd); // 0o775
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a fallback directory created for the copies is owner-only, whatever the umask',
    () async {
      final home = Directory(p.join(support.path, 'home'))..createSync();
      final fallback = Directory(p.join(home.path, '.cache', 'fresh'));
      final shared = Directory(p.join(support.path, 'shared'))..createSync();
      Process.runSync('chmod', ['775', shared.path]);
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => Directory(p.join(shared.path, 'data')),
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async => fallback,
      );

      final path = await copy.prepare('a1', 'report.pdf');

      expect(mode(fallback.path), 0x1c0); // 0o700
      expect(p.isWithin(fallback.path, path), isTrue);
      await copy.close();
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'an old unpublished run that holds a link is reported, not skipped',
    () async {
      final root = runRoot()..createSync(recursive: true);
      final stuck = Directory(p.join(root.path, runName('unpublished-link')))
        ..createSync();
      File(p.join(stuck.path, '.lock')).createSync();
      Link(p.join(stuck.path, 'open-0')).createSync(temp.path);
      Process.runSync('touch', [
        '-t',
        touchStamp(const Duration(days: 2)),
        stuck.path,
      ]);

      await expectLater(
        copies().purgeStale(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('runs could not be removed'),
          ),
        ),
      );
      expect(stuck.existsSync(), isTrue);
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test('purge waits for a purge another process is running', () async {
    // A real file lock held by another process: the child takes the same kind
    // of lock as the app and releases it when stdin closes.
    // The run purge takes the lock inside the copies root, so the holder must
    // hold that one, not the one in the support directory.
    runRoot().createSync(recursive: true);
    final holder = await startLockHolder(
      p.join(runRoot().path, '.attachment_purge.lock'),
    );
    addTearDown(holder.kill);
    final locked = await holder.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    expect(locked, 'locked');

    final stale = staleRun('contended');
    final copy = copies();
    var finished = false;
    final purge = copy.purgeStale().then((_) => finished = true);

    // Long enough that a purge which ignored the lock would have finished.
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(finished, isFalse);
    // The run is still there while another process holds the root's lock.
    expect(stale.existsSync(), isTrue);

    await holder.stdin.close();
    expect(await holder.exitCode, 0);
    await purge;

    expect(stale.existsSync(), isFalse);
    final path = await copy.prepare('a1', 'report.pdf');
    expect(File(path).existsSync(), isTrue);
    await copy.close();
  });

  test(
    'two purges of the same stale run in one process do not fail each other',
    () async {
      final stale = staleRun('raced');
      late AttachmentCopies second;
      late Future<void> secondPurge;
      final first = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        deleteEntry: (entry) async {
          // The second purge is started from inside the first, so it queues
          // behind it in this process. Contention across processes, on the root
          // lock, is covered by 'purge waits for a purge another process is
          // running'.
          secondPurge = second.purgeStale();
          await Future<void>.delayed(const Duration(milliseconds: 200));
          await entry.delete(recursive: true);
        },
      );
      second = copies();

      await expectLater(first.purgeStale(), completes);
      await expectLater(secondPurge, completes);

      expect(stale.existsSync(), isFalse);
      final opened = copies();
      final path = await opened.prepare('a1', 'report.pdf');
      expect(File(path).existsSync(), isTrue);
      await opened.close();
    },
  );

  test('purge stops on a lock error that is not contention', () async {
    final stale = staleRun('broken');
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      lockExclusive: (_) async => throw FileSystemException(
        'lock failed',
        '',
        OSError('Bad file descriptor', 9), // EBADF
      ),
    );

    await expectLater(copy.purgeStale(), throwsA(isA<FileSystemException>()));
    await expectLater(
      copy.prepare('a1', 'report.pdf'),
      throwsA(
        isA<FileSystemException>()
            .having((e) => e.message, 'message', contains('lock failed'))
            // The error has no path, so the refusal names the cause, not a
            // blank path.
            .having(
              (e) => e.message,
              'message',
              contains('the cause above is fixed'),
            )
            .having(
              (e) => e.message,
              'message',
              isNot(contains('until  is fixed')),
            )
            .having((e) => e.path, 'path', isNull),
      ),
    );
    expect(stale.existsSync(), isTrue);
  });

  test('purge fails when a stale run lock returns EACCES', () async {
    final stale = staleRun('permission-denied');
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      lockExclusive: (_) async => throw FileSystemException(
        'lock failed',
        '',
        OSError('Permission denied', 13), // EACCES
      ),
    );

    await expectLater(
      copy.purgeStale(),
      throwsA(
        isA<FileSystemException>().having(
          (error) => error.message,
          'message',
          contains('Attachment copies could not be removed'),
        ),
      ),
    );
    await expectLater(
      copy.prepare('a1', 'report.pdf'),
      throwsA(isA<FileSystemException>()),
    );
    expect(stale.existsSync(), isTrue);
  });

  test('an identical cause from two cleanups is named once', () async {
    staleRun('broken-twice');
    File(p.join(temp.path, 'planka-1-report.pdf')).writeAsStringSync('pdf');
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      // The run purge fails on its lock, and the legacy scan fails on a
      // delete, both with the same message.
      lockExclusive: (_) async => throw FileSystemException(
        'lock failed',
        '',
        OSError('Bad file descriptor', 9),
      ),
      deleteEntry: (_) async => throw FileSystemException(
        'lock failed',
        '',
        OSError('Bad file descriptor', 9),
      ),
    );

    await expectLater(copy.purgeStale(), throwsA(isA<FileSystemException>()));
    await expectLater(
      copy.prepare('a1', 'report.pdf'),
      throwsA(
        isA<FileSystemException>().having(
          (e) => RegExp('lock failed').allMatches(e.message).length,
          'times the cause is named',
          1,
        ),
      ),
    );
  });

  test('on iOS the copies root is excluded from backup', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('app.planka/envelope_cache_backup');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final excluded = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'excludeFromBackup');
      excluded.add(call.arguments as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final copy = copies();
    await copy.prepare('a1', 'report.pdf');

    expect(excluded, [p.join(support.path, 'opened_attachments')]);
    await copy.close();
  });

  test('on iOS a failed backup exclusion refuses the copy', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('app.planka/envelope_cache_backup');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'backup_exclusion_failed');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await expectLater(
      copies().prepare('a1', 'report.pdf'),
      throwsA(
        isA<AttachmentCopiesRefusal>()
            .having(
              (e) => e.reason,
              'reason',
              AttachmentCopiesRefusalReason.backupExclusion,
            )
            .having((e) => e.message, 'message', contains('backup')),
      ),
    );

    final root = Directory(p.join(support.path, 'opened_attachments'));
    expect(root.existsSync() ? root.listSync() : <FileSystemEntity>[], isEmpty);
  });

  test(
    'legacy copies are removed when the mkdir executable is missing',
    () async {
      final sharedSupport = Directory(p.join(support.path, 'shared'))
        ..createSync();
      final legacy = File(p.join(temp.path, 'planka-8179-report.pdf'))
        ..writeAsStringSync('pdf');
      Process.runSync('chmod', ['770', sharedSupport.path]);
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => sharedSupport,
        temporaryDirectory: () async => temp,
        fallbackSupportDirectory: (_) async =>
            Directory(p.join(support.path, 'private-fallback')),
        runProcess: (executable, arguments) async {
          if (executable == 'mkdir') {
            throw ProcessException(executable, arguments, 'no such program');
          }
          return Process.run(executable, arguments);
        },
      );

      await expectLater(
        copy.purgeStale(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('mkdir 700 failed'),
          ),
        ),
      );
      expect(legacy.existsSync(), isFalse);
    },
    skip: Platform.isLinux || Platform.isMacOS
        ? false
        : 'POSIX modes apply only on Linux and macOS',
  );

  test('purge logs an unexpected cause with its stack trace', () async {
    File(p.join(temp.path, 'planka-1-report.pdf')).writeAsStringSync('pdf');
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      deleteEntry: (_) async => throw StateError('unexpected purge failure'),
    );

    final logs = await captureLogs(() async {
      await expectLater(copy.purgeStale(), throwsA(isA<FileSystemException>()));
    });

    expect(logs.join('\n'), contains('unexpected purge failure'));
    expect(logs.join('\n'), contains('#0'));
  });

  test(
    'a chmod that cannot run refuses the copy as a file error',
    () async {
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => support,
        temporaryDirectory: () async => temp,
        runProcess: (executable, arguments) async {
          if (executable == 'chmod') {
            throw ProcessException(executable, arguments, 'no such program');
          }
          return Process.run(executable, arguments);
        },
      );

      await expectLater(
        copy.prepare('a1', 'report.pdf'),
        throwsA(isA<FileSystemException>()),
      );
    },
    skip: Platform.isLinux || Platform.isMacOS
        ? false
        : 'POSIX modes apply only on Linux and macOS',
  );

  test(
    'non-POSIX copies work through a symlinked support directory',
    () async {
      final linkParent = Directory.systemTemp.createTempSync(
        'attachment-support-link',
      );
      addTearDown(() => linkParent.deleteSync(recursive: true));
      final supportParentLink = Link(p.join(linkParent.path, 'support-parent'))
        ..createSync(p.dirname(support.path));
      final linkedSupport = Directory(
        p.join(supportParentLink.path, p.basename(support.path)),
      );
      final copy = AttachmentCopies.forTesting(
        supportDirectory: () async => linkedSupport,
        temporaryDirectory: () async => temp,
        usesPosixModes: () => false,
      );
      addTearDown(copy.close);

      final path = await copy.prepare('a1', 'report.pdf');

      expect(p.isWithin(linkedSupport.path, path), isTrue);
      expect(File(path).existsSync(), isTrue);
    },
    skip: Platform.isWindows
        ? 'symbolic link permissions vary on Windows'
        : false,
  );

  test('copies on iOS and Android never launch chmod', () async {
    final launched = <String>[];
    final copy = AttachmentCopies.forTesting(
      supportDirectory: () async => support,
      temporaryDirectory: () async => temp,
      usesPosixModes: () => false,
      runProcess: (executable, arguments) async {
        launched.add(executable);
        return ProcessResult(0, 0, '', '');
      },
    );

    final path = await copy.prepare('a1', 'report.pdf');

    expect(File(path).existsSync(), isTrue);
    expect(launched, isEmpty);
    await copy.close();
  });
}

bool _isRoot() =>
    !Platform.isWindows &&
    Process.runSync('id', ['-u']).stdout.toString().trim() == '0';
