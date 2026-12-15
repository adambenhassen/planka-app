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
}
