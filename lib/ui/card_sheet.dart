import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_filex/open_filex.dart';

import '../api/models.dart';
import '../attachment_copies.dart';
import '../api/planka_api.dart';
import 'custom_fields_manager_sheet.dart';
import '../auth/auth_providers.dart';
import '../l10n/gen/app_localizations.dart';
import '../security_redaction.dart';
import 'error_handling.dart';
import 'card_sheet_edit_guard.dart';
import 'widgets/confirm_dialog.dart';
import 'widgets/move_card_dialog.dart';
import '../state/board_state.dart';
import 'card_sections/activity.dart';
import 'card_sections/attachments.dart';
import 'card_sections/comments.dart';
import 'card_sections/custom_fields.dart';
import 'card_sections/due_date.dart';
import 'card_sections/header.dart';
import 'card_sections/labels.dart';
import 'card_sections/members.dart';
import 'card_sections/stopwatch.dart';
import 'card_sections/task_lists.dart';

Future<void> showCardSheet(
  BuildContext context,
  String boardId,
  String cardId,
) {
  final navigator = Navigator.of(context);
  final materialL10n = MaterialLocalizations.of(context);
  final dismissalGuard = CardSheetDismissalGuard(navigator);
  final sheetController = DraggableScrollableController();
  final route = _GuardedModalBottomSheetRoute(
    dismissalGuard: dismissalGuard,
    builder: (_) => NotificationListener<Notification>(
      onNotification: (notification) {
        if (notification case ScrollStartNotification(
          :final depth,
          :final metrics,
        ) when depth == 0) {
          dismissalGuard.captureDragPosition(
            extent: sheetController.size,
            scrollOffset: metrics.pixels,
          );
        } else if (notification case ScrollEndNotification(
          :final depth,
        ) when depth == 0) {
          dismissalGuard.finishDrag();
        } else if (notification case DraggableScrollableNotification(
          :final depth,
          :final extent,
          :final minExtent,
        ) when depth == 0 && extent <= minExtent) {
          dismissalGuard.requestDismiss();
        }
        return false;
      },
      child: DraggableScrollableSheet(
        controller: sheetController,
        expand: false,
        initialChildSize: 0.9,
        minChildSize: 0.5,
        maxChildSize: 1,
        shouldCloseOnMinExtent: false,
        builder: (context, scrollController) {
          dismissalGuard.attachSheetControllers(
            sheetController: sheetController,
            scrollController: scrollController,
          );
          return CardSheet(
            boardId: boardId,
            cardId: cardId,
            scrollController: scrollController,
            dismissalGuard: dismissalGuard,
          );
        },
      ),
    ),
    capturedThemes: InheritedTheme.capture(
      from: context,
      to: navigator.context,
    ),
    barrierLabel: materialL10n.scrimLabel,
    barrierOnTapHint: materialL10n.scrimOnTapHint(
      materialL10n.bottomSheetLabel,
    ),
    isScrollControlled: true,
    isDismissible: true,
    enableDrag: false,
    useSafeArea: true,
  );
  return navigator.push(route).then<void>((_) => sheetController.dispose());
}

class _GuardedModalBottomSheetRoute extends ModalBottomSheetRoute<dynamic> {
  _GuardedModalBottomSheetRoute({
    required this.dismissalGuard,
    required super.builder,
    super.capturedThemes,
    super.barrierLabel,
    super.barrierOnTapHint,
    required super.isScrollControlled,
    super.isDismissible,
    super.enableDrag,
    super.useSafeArea,
  });

  final CardSheetDismissalGuard dismissalGuard;

  @override
  bool didPop(dynamic result) {
    if (dismissalGuard.consumeAllowedPop() || !dismissalGuard.isDirty) {
      return super.didPop(result);
    }
    dismissalGuard.requestDismiss(result);
    return false;
  }
}

/// Hands a downloaded copy to the platform's default app. A seam for tests: the
/// plugin call cannot run under flutter_test.
final attachmentOpenerProvider =
    Provider<Future<OpenResult> Function(String path)>((ref) => OpenFilex.open);

class CardSheet extends ConsumerStatefulWidget {
  const CardSheet({
    super.key,
    required this.boardId,
    required this.cardId,
    this.scrollController,
    this.dismissalGuard,
  });

  final String boardId;
  final String cardId;
  final ScrollController? scrollController;
  final CardSheetDismissalGuard? dismissalGuard;

  @override
  ConsumerState<CardSheet> createState() => _CardSheetState();
}

class _CardSheetState extends ConsumerState<CardSheet> {
  late final CardSheetDismissalGuard _dismissalGuard;
  late final bool _ownsDismissalGuard;
  final _contentKey = GlobalKey();

  String get boardId => widget.boardId;
  String get cardId => widget.cardId;

  bool _isTapInsideSheet(Offset position) {
    final renderObject = _contentKey.currentContext?.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return false;
    final topLeft = renderObject.localToGlobal(Offset.zero);
    return (topLeft & renderObject.size).contains(position);
  }

  @override
  void initState() {
    super.initState();
    _ownsDismissalGuard = widget.dismissalGuard == null;
    _dismissalGuard = widget.dismissalGuard ?? CardSheetDismissalGuard();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dismissalGuard.attach(context);
  }

  @override
  void dispose() {
    _dismissalGuard.detach();
    if (_ownsDismissalGuard) _dismissalGuard.dispose();
    super.dispose();
  }

  /// Closes the sheet, then runs [run] detached, surfacing any failure via a
  /// snackbar on the messenger captured before the pop (this sheet's context is
  /// gone by the time the mutation resolves).
  void _popAndRun(BuildContext context, Future<void> Function() run) {
    final messenger = ScaffoldMessenger.of(context);
    final errorColor = Theme.of(context).colorScheme.error;
    _dismissalGuard.close();
    _runDetached(messenger, errorColor, run);
  }

  /// Downloads an attachment to an owner-only copy (cookie-authenticated,
  /// root-level download route) and opens it with the platform default app.
  Future<void> _openAttachment(
    BuildContext context,
    AppLocalizations l10n,
    PlankaApi api,
    PlankaAttachment a,
  ) async {
    // Read before the first await: dismissing the sheet disposes this ref, and
    // the download can outlive the sheet.
    final messenger = ScaffoldMessenger.of(context);
    final errorColor = Theme.of(context).colorScheme.error;
    final copies = ref.read(attachmentCopiesProvider);
    final opener = ref.read(attachmentOpenerProvider);
    final String path;
    try {
      path = await copies.prepare(a.id, a.name);
    } on FileSystemException catch (e) {
      // The owner needs the location and the step that makes opening available.
      final cause = e is AttachmentCopiesRefusal
          ? e.reason.name
          : e.runtimeType;
      final diagnosticPaths = <String>{
        if (e.path != null && e.path!.isNotEmpty) e.path!,
        if (e is AttachmentCopiesRefusal) ...e.diagnosticPaths,
      };
      final diagnostic = attachmentCopiesDiagnostic(
        e.message,
        paths: diagnosticPaths,
      );
      final osError = attachmentCopiesDiagnostic(
        e.osError,
        paths: diagnosticPaths,
      );
      debugPrint(
        'attachment copies refused: $cause: $diagnostic; osError: $osError',
      );
      final refusedPath = e.path;
      final refusalMessage = switch (e) {
        AttachmentCopiesRefusal(
          reason: AttachmentCopiesRefusalReason.purgeFailure,
          path: final String path,
        ) =>
          l10n.cardAttachmentCopyPurgeRefusedPath(path),
        AttachmentCopiesRefusal(
          reason: AttachmentCopiesRefusalReason.purgeFailure,
        ) =>
          l10n.cardAttachmentCopyPurgeRefused,
        AttachmentCopiesRefusal(
          reason: AttachmentCopiesRefusalReason.homeUnavailable,
        ) =>
          l10n.cardAttachmentCopyRefusedHome,
        AttachmentCopiesRefusal(
          reason: AttachmentCopiesRefusalReason.backupExclusion,
          path: final String path,
        ) =>
          l10n.cardAttachmentCopyRefusedBackup(path),
        _ =>
          refusedPath == null || refusedPath.isEmpty
              ? l10n.cardAttachmentCopyRefused
              : l10n.cardAttachmentCopyRefusedPath(refusedPath),
      };
      final refusalDetails = switch (e) {
        AttachmentCopiesRefusal(
          reason: AttachmentCopiesRefusalReason.homeUnavailable,
        ) =>
          '',
        AttachmentCopiesRefusal(
          reason: AttachmentCopiesRefusalReason.backupExclusion,
        ) =>
          '',
        AttachmentCopiesRefusal(:final diagnostic) =>
          attachmentCopiesDiagnostic(diagnostic, paths: diagnosticPaths),
        _ => attachmentCopiesDiagnostic(e.message, paths: diagnosticPaths),
      };
      final dialogMessage = refusalDetails.isEmpty
          ? refusalMessage
          : '$refusalMessage\n\n$refusalDetails';
      if (!context.mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text(dialogMessage), backgroundColor: errorColor),
        );
        return;
      }
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          content: SingleChildScrollView(child: SelectableText(dialogMessage)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(
                MaterialLocalizations.of(dialogContext).okButtonLabel,
              ),
            ),
          ],
        ),
      );
      return;
    }
    await api.download(
      '/attachments/${a.id}/download/${Uri.encodeComponent(a.name)}',
      path,
    );
    final result = await opener(path);
    if (result.type != ResultType.done) {
      throw ApiException(
        null,
        l10n.cardOpenAttachmentFailed(a.name, result.message),
      );
    }
  }

  /// Opens the move dialog; if the card left this board, closes the sheet too
  /// since it no longer has anything to show.
  Future<void> _showMoveDialog(BuildContext context) async {
    final hadUnsavedChanges = _dismissalGuard.isDirty;
    if (hadUnsavedChanges) {
      if (!await _dismissalGuard.confirmBeforeAction() || !mounted) {
        return;
      }
      final actionContext = _dismissalGuard.navigatorContext;
      _dismissalGuard.close();
      // Let the sheet's exit start before placing the move dialog over the
      // page beneath it. The action itself still owns its existing mutation.
      await Future<void>.delayed(Duration.zero);
      if (!actionContext.mounted) return;
      await showMoveCardDialog(actionContext, boardId, cardId);
      return;
    }
    final moved = await showMoveCardDialog(context, boardId, cardId);
    if (moved && context.mounted) _dismissalGuard.close();
  }

  /// Confirms, then optimistically deletes the card and closes the sheet.
  Future<void> _confirmDelete(
    BuildContext context,
    BoardNotifier notifier,
  ) async {
    final l10n = AppLocalizations.of(context);
    if (_dismissalGuard.isDirty) {
      final messenger = ScaffoldMessenger.of(context);
      final errorColor = Theme.of(context).colorScheme.error;
      if (!await _dismissalGuard.confirmBeforeAction() || !mounted) return;

      final actionContext = _dismissalGuard.navigatorContext;
      _dismissalGuard.close();
      await Future<void>.delayed(Duration.zero);
      if (!actionContext.mounted) return;

      final confirmed = await confirmDialog(
        actionContext,
        title: l10n.cardDeleteTitle,
        message: l10n.cardDeleteMessage,
        confirmLabel: l10n.actionDelete,
      );
      if (!confirmed || !actionContext.mounted) return;
      _runDetached(messenger, errorColor, () => notifier.deleteCard(cardId));
      return;
    }

    _dismissalGuard.temporarilySuppressBlur(true);
    final confirmed = await confirmDialog(
      context,
      title: l10n.cardDeleteTitle,
      message: l10n.cardDeleteMessage,
      confirmLabel: l10n.actionDelete,
    );
    _dismissalGuard.temporarilySuppressBlur(false);
    if (!confirmed || !context.mounted) return;
    _popAndRun(context, () => notifier.deleteCard(cardId));
  }

  void _runDetached(
    ScaffoldMessengerState messenger,
    Color errorColor,
    Future<void> Function() run,
  ) {
    run().catchError((Object e) {
      final message = e is ApiException ? e.message : redactDiagnostic(e);
      messenger.showSnackBar(
        SnackBar(content: Text(message), backgroundColor: errorColor),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final board = ref.watch(boardProvider(boardId));
    final state = board.isLoading || board.hasError ? null : board.value;
    final card = state?.cards[cardId];
    if (state == null || card == null) {
      return SizedBox(height: 200, child: Center(child: Text(l10n.cardGone)));
    }
    final notifier = ref.read(boardProvider(boardId).notifier);
    final account = ref.watch(currentAccountProvider);
    final cardTaskLists = state.taskListsOf(cardId);
    final comments = state.commentsOf(cardId);
    final commentsLoad = ref.watch(cardCommentsProvider((boardId, cardId)));

    Widget section(String title, Widget child) => Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 8),
          child,
        ],
      ),
    );

    final content = ListView(
      key: _contentKey,
      controller: widget.scrollController,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        Row(
          children: [
            const SizedBox(width: 48),
            Expanded(
              child: Center(
                child: Container(
                  width: 32,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.outlineVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
            IconButton(
              icon: Icon(
                card.isSubscribed == true
                    ? Icons.notifications_active
                    : Icons.notifications_none,
              ),
              tooltip: card.isSubscribed == true
                  ? l10n.cardUnwatch
                  : l10n.cardWatch,
              onPressed: () => guardMutation(
                context,
                notifier.setSubscribed(cardId, card.isSubscribed != true),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.copy_outlined),
              tooltip: l10n.cardDuplicate,
              onPressed: () =>
                  guardMutation(context, notifier.duplicateCard(cardId)),
            ),
            IconButton(
              icon: const Icon(Icons.drive_file_move_outlined),
              tooltip: l10n.cardMove,
              onPressed: () => _showMoveDialog(context),
            ),
            if (state.lists.any((l) => l.type == PlankaListType.archive))
              IconButton(
                icon: const Icon(Icons.archive_outlined),
                tooltip: l10n.cardArchive,
                onPressed: () =>
                    _closeAndRun(context, () => notifier.archiveCard(cardId)),
              ),
            if (state.lists.any((l) => l.type == PlankaListType.trash))
              IconButton(
                icon: const Icon(Icons.delete_sweep_outlined),
                tooltip: l10n.cardMoveToTrash,
                onPressed: () => _closeAndRun(
                  context,
                  () => notifier.moveCardToTrash(cardId),
                ),
              ),
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: l10n.cardDelete,
              onPressed: () => _confirmDelete(context, notifier),
            ),
          ],
        ),
        CardHeaderSection(
          card: card,
          onRename: (name) =>
              guardMutation(context, notifier.renameCard(cardId, name)),
          onDescriptionChanged: (desc) =>
              guardMutation(context, notifier.setDescription(cardId, desc)),
          isTapInsideSheet: _isTapInsideSheet,
          dismissalGuard: _dismissalGuard,
        ),
        CardDueDateSection(
          card: card,
          onChanged: (d) =>
              guardMutation(context, notifier.setDueDate(cardId, d)),
          onCompletedToggle: (v) =>
              guardMutation(context, notifier.setDueCompleted(cardId, v)),
        ),
        section(
          l10n.sectionStopwatch,
          CardStopwatchSection(
            stopwatch: card.stopwatch,
            onStart: (total) => guardMutation(
              context,
              notifier.setStopwatch(
                cardId,
                startedAt: DateTime.now().toUtc(),
                total: total,
              ),
            ),
            onPause: (total) => guardMutation(
              context,
              notifier.setStopwatch(cardId, total: total),
            ),
            onReset: () =>
                guardMutation(context, notifier.clearStopwatch(cardId)),
          ),
        ),
        section(
          l10n.sectionLabels,
          CardLabelsSection(
            boardLabels: state.labels,
            activeLabelIds: state.labelsOf(cardId).map((l) => l.id).toSet(),
            onToggle: (labelId) =>
                guardMutation(context, notifier.toggleLabel(cardId, labelId)),
            onCreate: (name, color) => guardMutation(
              context,
              notifier.createLabel(color, name: name.isEmpty ? null : name),
            ),
            onEditLabel: (id, name) =>
                guardMutation(context, notifier.editLabel(id, name: name)),
            onDeleteLabel: (id) =>
                guardMutation(context, notifier.deleteLabel(id)),
          ),
        ),
        section(
          l10n.sectionMembers,
          CardMembersSection(
            boardUsers: state.users,
            memberUserIds: state.membersOf(cardId).map((u) => u.id).toSet(),
            onToggle: (userId) =>
                guardMutation(context, notifier.toggleMember(cardId, userId)),
          ),
        ),
        // Immediately before the checklists, where the web client puts them.
        // A board with no custom fields adds no section at all.
        for (final group in state.customFieldGroupsOf(cardId))
          section(
            state.customFieldGroupName(group),
            CardCustomFieldsSection(
              entries: [
                for (final field in state.customFieldsOf(group))
                  (field, state.customFieldValueOf(cardId, group.id, field.id)),
              ],
              onChanged: (field, content) => guardMutation(
                context,
                notifier.setCustomFieldValue(
                  cardId,
                  groupId: group.id,
                  fieldId: field.id,
                  content: content,
                ),
              ),
              dismissalGuard: _dismissalGuard,
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.tune, size: 18),
            label: Text(l10n.customFieldsTitle),
            onPressed: () => showCustomFieldsManagerSheet(
              context,
              boardId: boardId,
              cardId: cardId,
            ),
          ),
        ),
        section(
          l10n.sectionChecklists,
          CardTaskListsSection(
            taskLists: cardTaskLists,
            tasks: state.tasks,
            users: state.boardMembers,
            isTaskCompleted: state.isTaskCompleted,
            linkedCardNameOf: (t) => t.linkedCardId == null
                ? null
                : state.cards[t.linkedCardId]?.name,
            onToggleTask: (taskId, v) =>
                guardMutation(context, notifier.setTaskCompleted(taskId, v)),
            onSetAssignee: (taskId, userId) => guardMutation(
              context,
              notifier.setTaskAssignee(taskId, userId),
            ),
            onOpenLinkedCard: (linkedCardId) =>
                showCardSheet(context, boardId, linkedCardId),
            onAddTask: (taskListId, name) =>
                guardMutation(context, notifier.createTask(taskListId, name)),
            onAddTaskList: (name) =>
                guardMutation(context, notifier.createTaskList(cardId, name)),
            onRenameTaskList: (id, name) =>
                guardMutation(context, notifier.renameTaskList(id, name)),
            onDeleteTaskList: (id) =>
                guardMutation(context, notifier.deleteTaskList(id)),
            onRenameTask: (id, name) =>
                guardMutation(context, notifier.renameTask(id, name)),
            onDeleteTask: (id) =>
                guardMutation(context, notifier.deleteTask(id)),
          ),
        ),
        section(
          l10n.sectionAttachments,
          CardAttachmentsSection(
            attachments: state.attachmentsOf(cardId),
            token: account?.token,
            serverUrl: account?.serverUrl,
            accountId: account?.id,
            coverAttachmentId: card.coverAttachmentId,
            onSetCover: (id) =>
                guardMutation(context, notifier.setCover(cardId, id)),
            onOpen: (a) => guardMutation(
              context,
              _openAttachment(context, l10n, ref.read(apiProvider), a),
            ),
            onUpload: (path, name) => guardMutation(
              context,
              notifier.uploadAttachment(cardId, filePath: path, name: name),
            ),
            onDelete: (id) =>
                guardMutation(context, notifier.deleteAttachment(id)),
          ),
        ),
        section(
          l10n.sectionComments,
          commentsLoad.when(
            skipLoadingOnRefresh: false,
            loading: () => const Padding(
              padding: EdgeInsets.all(8),
              child: Center(child: CircularProgressIndicator()),
            ),
            error: (_, _) => Text(
              l10n.commentsLoadError,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            data: (_) => CardCommentsSection(
              comments: comments,
              users: state.users,
              currentUserId: account?.userId ?? '',
              onSend: (text) =>
                  guardMutation(context, notifier.createComment(cardId, text)),
              onEdit: (id, text) =>
                  guardMutation(context, notifier.editComment(id, text)),
              onDelete: (id) =>
                  guardMutation(context, notifier.deleteComment(id)),
              dismissalGuard: _dismissalGuard,
            ),
          ),
        ),
        section(
          l10n.sectionActivity,
          CardActivitySection(cardId: cardId, users: state.users),
        ),
      ],
    );

    return ValueListenableBuilder<bool>(
      valueListenable: _dismissalGuard.hasUnsavedChanges,
      builder: (context, hasUnsavedChanges, child) => PopScope<dynamic>(
        canPop: !hasUnsavedChanges,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) _dismissalGuard.requestDismiss(result);
        },
        child: child!,
      ),
      child: content,
    );
  }

  Future<void> _closeAndRun(
    BuildContext context,
    Future<void> Function() run,
  ) async {
    if (!await _dismissalGuard.confirmBeforeAction() || !context.mounted) {
      return;
    }
    _popAndRun(context, run);
  }
}
