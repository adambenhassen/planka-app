# Desktop threat model

Scope: the desktop builds (Linux, and the macOS and Windows builds that already
share its code), the credential store they use, and the Linux release tarball
added with the Linux build. Android and iOS use the OS keystore and keychain
and are covered only where the shared code touches them. Planka server
security is out of scope; the server is treated as semi-trusted, because the
owner chose which server to connect to.

## Assets

- **Planka access token** per account. It is a bearer token, valid until it
  is revoked on the server. Anyone who holds it can act as that user.
- **Account record**: server URL, token, user id and display name, stored as
  one JSON value under the key `accounts`.
- **Board data**: the envelope cache under the application support directory.
  Backup exclusion is iOS only, so desktop caches are included in OS backups.
  The cache is not encrypted.
- **Card attachments**: downloaded to the temporary directory and opened with
  the desktop's default application.

## Actors and boundaries

- The owner's user account, and any process that runs as it (other apps,
  browser extensions, malware).
- Other local users on a shared machine.
- Root, and any backup or sync tool that copies the home directory.
- The Planka server, which supplies card content and attachments.
- The release channel: the tarball is published to the GitHub release and
  downloaded by users.

## Credential store

On desktop, `FileKeyValueStore` keeps each value in a file under
`$HOME/.planka_app/`. The directory is set to `700` and each file to `600`,
after the write, by shelling out to `chmod`. The keychain is not used on
desktop because unsigned local builds cannot use it. On Linux the account
store uses the Secret Service keyring through `flutter_secure_storage_linux`
(libsecret) when one is reachable. It moves existing file values into the
keyring on first use and falls back to the file store when no keyring is
reachable or a keyring call fails, including when a call fails because the
keyring is locked (MAIN-5211).

## Threats and handling

| # | Threat | Handling | Residual risk |
| - | ------ | -------- | ------------- |
| 1 | Another local user reads the token. | `700` directory and `600` file. | `chmod` is best-effort: a failure is ignored, so the file keeps its default mode. On first creation the file exists with the umask default until `chmod` runs. Windows has no `chmod`; it relies on the profile's ACLs. |
| 2 | Another process running as the same user reads the token. | On Linux while Secret Service calls succeed, the token is in the keyring, not in a file (MAIN-5211). If a keyring call fails (for example, because the service is unavailable or locked), the app falls back to plaintext file storage. Elsewhere, none: the token is plaintext on disk. | Accepted for all desktop builds. The owner's user account is the trust boundary. On Linux, a process running as the same user can still ask an unlocked keyring for the token. |
| 3 | The token leaks through home backups, dotfile sync or a copied home directory. | None in the app. | Accepted. The owner controls those tools. |
| 4 | `HOME` is unset, so the store falls back to `Directory.systemTemp` (`/tmp` on Linux). A local attacker who pre-creates `/tmp/.planka_app`, or a symlink at that path, can read the token or redirect the write. | When `HOME` and `USERPROFILE` are both unset or empty, the store reads and writes nothing, so the temp directory is never used. Sign-in reports that the account cannot be saved and keeps no session. | Low likelihood on a normal desktop session, where `HOME` is set. High impact if the fallback were used: token disclosure to another local user. |
| 5 | The token appears in logs, errors or the UI. | `registerSecret(token)` adds the token to the redaction set, and `redactDiagnostic` applies it at diagnostic and UI boundaries. | Redaction covers the boundaries it is applied to. It does not cover data the app writes without passing through them. |
| 6 | Card attachments and board data are readable by other local users. | Attachments are written to the temporary directory, and cached board data to the application support directory, with default permissions. The cache is not encrypted and is included in desktop backups. | Depends on the owner's home and temp directory modes. Attachment copies are not deleted after they are opened. Follow-up: set `600` on written attachments and clear them after opening. Both are app code changes. |
| 7 | A malicious attachment from the server runs when the owner opens it. | The file is opened only on an explicit user action, through `xdg-open` (`open_filex` has no Linux plugin). | Accepted. The desktop's default handler decides what runs. |
| 8 | The release tarball is replaced or tampered with. | GitHub release permissions. The release publishes `SHA256SUMS` (the `checksums` job), the publish gate refuses a release without it, with an empty or malformed one, whose assets differ from the artifacts it lists, or whose downloaded assets fail `sha256sum -c`, and the README says how to check a download. | A party who can edit the release can replace `SHA256SUMS` too. Signatures are out of scope (MAIN-5212). |
| 9 | The native runner adds attack surface. | `linux/runner/main.cc` and `my_application.cc` are the stock Flutter runner. They open no sockets, spawn no processes and add no IPC. Network traffic is the Dart HTTP and socket.io client to the configured server. | None added. |
| 10 | A release with a CI step that can publish is misused. | The release job needs `contents: write`, the same as the other platforms. The Linux job adds no new permission. | Unchanged from the existing release gate. |

## What this change adds

MAIN-435 adds a Linux distribution of the same file-based store. It does not
change how credentials are stored, and it adds no Linux-specific code path in
Dart. The new exposure is the Linux platform itself: shared machines are more
common on Linux, and the release publishes `SHA256SUMS` for the tarball (threat 8).

## Accepted risks and follow-ups

Accepted on MAIN-435 (merged as d84488f): threats 2, 3, 6 and 7 on the current
file store, which is the same store macOS and Windows already use.

Follow-ups, each as its own issue and not part of MAIN-435:

- MAIN-5208: refuse to store accounts when `HOME` is unset (threat 4).
- MAIN-5209: keep opened attachment copies private and delete them (threat 6).
- MAIN-5210: keep the board and image caches private on desktop (threat 6).
- MAIN-5211: use libsecret on Linux when a session keyring is available (threat 2).
- MAIN-5212: publish `SHA256SUMS` with every release (threat 8).
