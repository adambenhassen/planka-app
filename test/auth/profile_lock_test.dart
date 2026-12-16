import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/profile_lock.dart';

/// The lock is tried in child processes, so the kernel decides whether the
/// profile is held. A second instance in this test process would share its
/// locks.
const _child = 'test/auth/profile_lock_child.dart';

Future<String> _try(String profile) async {
  final result = await Process.run('dart', ['run', _child, profile, 'try']);
  return result.stdout.toString().trim();
}

bool _permissionsAreEnforced() {
  final root = Directory.systemTemp.createTempSync('planka_permission_check');
  final file = File('${root.path}/unreadable')..writeAsStringSync('test');
  try {
    if (Process.runSync('chmod', ['000', file.path]).exitCode != 0) {
      return false;
    }
    try {
      file.openSync().closeSync();
      return false;
    } on FileSystemException {
      return true;
    }
  } finally {
    Process.runSync('chmod', ['600', file.path]);
    root.deleteSync(recursive: true);
  }
}

void main() {
  test(
    'a second process cannot take a profile lock while the first holds it, and can once the first exits',
    () async {
      final root = await Directory.systemTemp.createTemp('planka_profile_lock');
      addTearDown(() => root.deleteSync(recursive: true));
      final profile = '${root.path}/.planka_app';

      final holder = await Process.start('dart', [
        'run',
        _child,
        profile,
        'hold',
      ]);
      addTearDown(() => holder.kill());
      await holder.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line.trim() == 'HELD')
          .timeout(const Duration(minutes: 2));

      expect(await _try(profile), 'LOCKED');

      holder.kill();
      await holder.exitCode;

      expect(await _try(profile), 'ACQUIRED');
    },
    timeout: const Timeout(Duration(minutes: 5)),
    skip: !Platform.isLinux,
  );

  test(
    'a second lock instance in this process cannot acquire the same profile',
    () async {
      final root = await Directory.systemTemp.createTemp('planka_profile_lock');
      addTearDown(() => root.deleteSync(recursive: true));
      final profile = Directory('${root.path}/.planka_app');

      expect(await FileProfileLock(profile).acquire(), isTrue);
      expect(await FileProfileLock(profile).acquire(), isFalse);
    },
    skip: !Platform.isLinux,
  );

  test(
    'an unopenable lock file reports a filesystem error',
    () async {
      final root = await Directory.systemTemp.createTemp('planka_profile_lock');
      final profile = Directory('${root.path}/.planka_app')..createSync();
      final lockFile = File('${profile.path}/.lock')..createSync();
      final chmod = Process.runSync('chmod', ['000', lockFile.path]);
      expect(chmod.exitCode, 0);
      addTearDown(() {
        Process.runSync('chmod', ['600', lockFile.path]);
        root.deleteSync(recursive: true);
      });
      final logged = <String>[];

      await expectLater(
        FileProfileLock(profile, log: logged.add).acquire(),
        throwsA(isA<FileSystemException>()),
      );
      expect(logged.join('\n'), contains('FileSystemException(13)'));
      expect(logged.join('\n'), isNot(contains(root.path)));
    },
    skip: !Platform.isLinux || !_permissionsAreEnforced(),
  );

  test('a close error does not replace the original lock error', () async {
    final root = await Directory.systemTemp.createTemp('planka_profile_lock');
    addTearDown(() => root.deleteSync(recursive: true));
    final logged = <String>[];

    await expectLater(
      FileProfileLock(
        Directory('${root.path}/.planka_app'),
        log: logged.add,
        lockHandle: (_) async =>
            throw const FileSystemException('original lock failure'),
        closeHandle: (handle) async {
          await handle.close();
          throw const FileSystemException('close failure');
        },
      ).acquire(),
      throwsA(
        isA<FileSystemException>().having(
          (error) => error.message,
          'message',
          'original lock failure',
        ),
      ),
    );
    expect(logged.join('\n'), contains('close lock file failed'));
  });
}
