import 'dart:io';

Future<void> main(List<String> arguments) async {
  final lock = await File(arguments.single).open(mode: FileMode.append);
  try {
    await lock.lock(FileLock.blockingExclusive);
    stdout.writeln('locked');
    await stdin.drain<void>();
  } finally {
    await lock.unlock();
    await lock.close();
  }
}
