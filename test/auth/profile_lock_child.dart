// Child process for profile_lock_test. It takes the profile lock. With "hold" it
// keeps the lock until it is killed. With "try" it reports and exits.
import 'dart:io';

import '../../lib/auth/profile_lock.dart';

Future<void> main(List<String> args) async {
  final lock = FileProfileLock(Directory(args[0]));
  if (!await lock.acquire()) {
    stdout.writeln('LOCKED');
    return;
  }
  if (args[1] == 'hold') {
    stdout.writeln('HELD');
    await Future<void>.delayed(const Duration(minutes: 10));
    return;
  }
  stdout.writeln('ACQUIRED');
}
