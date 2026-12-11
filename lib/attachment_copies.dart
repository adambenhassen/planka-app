import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Owner-only copies of card attachments, handed to the platform's default app.
///
/// Copies live in a `700` directory under the application support directory,
/// not the temp dir: on Linux the temp dir is the shared `/tmp`, where other
/// local users can read or pre-create the path. Each copy is `600`. Copies are
/// not deleted after opening, because the default app may still be reading
/// them; [purgeStale] removes them at the next launch.
class AttachmentCopies {
  AttachmentCopies({Future<Directory> Function()? supportDirectory})
    : _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _supportDirectory;

  Future<Directory> _root() async {
    final support = await _supportDirectory();
    return Directory(p.join(support.path, 'opened_attachments'));
  }

  /// Deletes every copy left by earlier runs. Call once at launch, before any
  /// attachment is opened, so this run never deletes a copy it made.
  Future<void> purgeStale() async {
    final root = await _root();
    if (await root.exists()) await root.delete(recursive: true);
  }

  /// Returns a path for a new copy of attachment [id] named [name], with its
  /// directory at `700` and the file at `600`. Throws if the modes cannot be
  /// set, so nothing is downloaded into a readable file.
  Future<String> prepare(String id, String name) async {
    final root = await _root();
    await root.create(recursive: true);
    await _chmod(root.path, '700');
    // Attachment names are user-supplied; strip path separators so they can't
    // escape the copy directory.
    final safeName = name.replaceAll(RegExp(r'[/\\]'), '_');
    final path = p.join(root.path, 'planka-$id-$safeName');
    await File(path).create();
    await _chmod(path, '600');
    return path;
  }

  // Dart's stdlib has no chmod. Unlike the best-effort restrict in
  // FileKeyValueStore, a failure here must stop the download. No-op on Windows,
  // which uses ACLs instead.
  Future<void> _chmod(String path, String mode) async {
    if (Platform.isWindows) return;
    final result = await Process.run('chmod', [mode, path]);
    if (result.exitCode != 0) {
      throw FileSystemException('chmod $mode failed', path);
    }
  }
}
