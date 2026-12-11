import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import 'package:g1_extended/models/feedback.dart';
import 'package:g1_extended/services/feedback_invite.dart';
import 'package:g1_extended/services/feedback_outbox.dart';
import 'package:g1_extended/theme/app_theme.dart';
import 'package:g1_extended/widgets/bento.dart';

/// Feature requests, opinions and bug reports, sent to the maintainer.
///
/// Nothing leaves the phone until Send is pressed, technical details only
/// if the box is ticked, and the exact body is one tap away. Leaving is the
/// biggest button on the screen, by request: the form must be easy to walk
/// away from.
class FeedbackScreen extends StatefulWidget {
  const FeedbackScreen({super.key, this.invited = false});

  /// Opened from the one-time invitation rather than from About.
  final bool invited;

  @override
  State<FeedbackScreen> createState() => _FeedbackScreenState();
}

class _FeedbackScreenState extends State<FeedbackScreen> {
  final _message = TextEditingController();
  final _email = TextEditingController();

  FeedbackType _type = FeedbackType.feature;
  int? _rating;

  /// Off by default: the respectful default is to send only what was typed.
  bool _attachTech = false;
  FeedbackTechInfo _tech = const FeedbackTechInfo();

  /// The id this message goes out under. Taken from the draft when the
  /// form reopens one, so the same text sent twice is still one message.
  String _id = const Uuid().v4();

  bool _tried = false;
  bool _sending = false;

  /// True once the message is in the outbox: it is no longer a draft.
  bool _submitted = false;
  List<OutboxEntry> _waiting = const [];

  @override
  void initState() {
    super.initState();
    _message.addListener(_refresh);
    _email.addListener(_refresh);
    _load();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    final draft = await FeedbackDraft.load();
    final tech = await collectFeedbackTechInfo();
    final waiting = await FeedbackOutbox.singleton.entries();
    if (!mounted) return;
    setState(() {
      _type = draft.type;
      _rating = draft.rating;
      if (_message.text.isEmpty) {
        _message.text = draft.message;
        if (draft.id != null) _id = draft.id!;
      }
      if (_email.text.isEmpty) _email.text = draft.email;
      _tech = tech;
      _waiting = waiting;
    });
  }

  @override
  void dispose() {
    // Whatever was typed and not sent is still there next time.
    if (!_submitted) {
      FeedbackDraft(
        id: _id,
        type: _type,
        message: _message.text,
        rating: _rating,
        email: _email.text,
      ).save();
    }
    _message.dispose();
    _email.dispose();
    super.dispose();
  }

  int get _messageLength => FeedbackPayload.messageLength(_message.text);

  /// Shown once Send was tried, or as soon as the message is too long.
  String? get _messageError =>
      _tried || _messageLength > FeedbackPayload.maxMessageLength
          ? FeedbackPayload.messageError(_message.text)
          : null;
  String? get _emailError => FeedbackPayload.emailError(_email.text);

  FeedbackPayload _preview() => FeedbackPayload(
        id: '(random id)',
        type: _type,
        message: _message.text.trim(),
        rating: _rating,
        email: _email.text.trim().isEmpty ? null : _email.text.trim(),
        tech: _attachTech && !_tech.isEmpty ? _tech : null,
        createdAt: DateTime.now(),
      );

  Future<void> _send() async {
    setState(() => _tried = true);
    if (FeedbackPayload.messageError(_message.text) != null ||
        _emailError != null) {
      return;
    }

    final FeedbackPayload payload;
    try {
      payload = FeedbackPayload.fromForm(
        id: _id,
        type: _type,
        message: _message.text,
        rating: _rating,
        email: _email.text,
        tech: _attachTech ? _tech : null,
      );
    } on ArgumentError catch (e) {
      _snack('${e.message}');
      return;
    }

    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    setState(() => _sending = true);

    final FeedbackSendResult result;
    try {
      result = await FeedbackOutbox.singleton.submit(
        payload,
        // Stored: from here the message is safe in the outbox, whatever the
        // network does. Leaving the form while it is sent must not keep it
        // as a draft too, or reopening the form would offer to send it
        // again.
        onQueued: () async {
          _submitted = true;
          await FeedbackDraft.clear();
          await FeedbackInvite.markDone();
        },
      );
    } on FeedbackOutboxFull catch (e) {
      if (mounted) setState(() => _sending = false);
      _snack('$e Send or delete those first.');
      return;
    }

    switch (result) {
      case FeedbackSendResult.sent:
        messenger.showSnackBar(
            const SnackBar(content: Text('Sent. Thank you.')));
        if (mounted) navigator.pop();
      case FeedbackSendResult.queued:
        messenger.showSnackBar(SnackBar(
          duration: const Duration(seconds: 8),
          content: const Text(
            'Could not reach the server. Your message is saved on this '
            'phone and will go out by itself when the app next opens.',
          ),
          action: SnackBarAction(
            label: 'Retry',
            onPressed: () => _retry(messenger),
          ),
        ));
        if (mounted) navigator.pop();
      case FeedbackSendResult.rejected:
        if (!mounted) return;
        _message.clear();
        _email.clear();
        // The refused one is kept below; whatever is typed next is a new
        // message, with an id of its own.
        _id = const Uuid().v4();
        _submitted = false;
        setState(() {
          _sending = false;
          _tried = false;
          _rating = null;
        });
        await _reloadWaiting();
        _snack('The server refused this message. It is kept below: copy '
            'it or delete it.');
    }
  }

  static Future<void> _retry(ScaffoldMessengerState messenger) async {
    final outcome = await FeedbackOutbox.singleton.flush(includeRejected: true);
    messenger.showSnackBar(SnackBar(
      content: Text(outcome.left == 0
          ? 'Sent. Thank you.'
          : 'Still not sent. ${outcome.left} waiting on this phone.'),
    ));
  }

  Future<void> _retryWaiting() async {
    setState(() => _sending = true);
    final outcome = await FeedbackOutbox.singleton.flush(includeRejected: true);
    if (!mounted) return;
    setState(() => _sending = false);
    await _reloadWaiting();
    _snack(outcome.left == 0
        ? 'Sent. Thank you.'
        : outcome.sent > 0
            ? '${outcome.sent} sent, ${outcome.left} still waiting.'
            : 'Still not sent. Try again later.');
  }

  Future<void> _reloadWaiting() async {
    final waiting = await FeedbackOutbox.singleton.entries();
    if (mounted) setState(() => _waiting = waiting);
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('Feedback')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        children: [
          Text(
            'Ideas, opinions and bugs go to Simon, who maintains the app. '
            'A person reads every message.',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: AppColors.inkMuted, height: 1.4),
          ),
          const SizedBox(height: 20),
          _typePicker(theme),
          const SizedBox(height: 20),
          TextField(
            controller: _message,
            minLines: 5,
            maxLines: 12,
            // No maxLength: it counts what looks like one character, and an
            // emoji made of several code points counted once there and
            // several times by the check before sending. The counter is
            // the check's own count.
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(
              counterText: '$_messageLength/${FeedbackPayload.maxMessageLength}',
              counterStyle: _messageLength > FeedbackPayload.maxMessageLength
                  ? TextStyle(color: theme.colorScheme.error)
                  : null,
              labelText: 'Message',
              hintText: switch (_type) {
                FeedbackType.feature => 'What should the app do?',
                FeedbackType.opinion => 'What works, what grates?',
                FeedbackType.bug =>
                  'What did you do, what happened, what did you expect?',
              },
              alignLabelWithHint: true,
              errorText: _messageError,
            ),
          ),
          const SizedBox(height: 12),
          _ratingRow(theme),
          const SizedBox(height: 12),
          TextField(
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: 'Email (optional)',
              helperText: 'Only if you want a reply.',
              errorText: _emailError,
              errorMaxLines: 2,
            ),
          ),
          const SizedBox(height: 12),
          _techSection(theme),
          _whatIsSent(theme),
          if (_waiting.isNotEmpty) _waitingSection(theme),
        ],
      ),
      bottomNavigationBar: _buttons(theme),
    );
  }

  Widget _typePicker(ThemeData theme) {
    Widget tile(FeedbackType type, IconData icon, String label) => Expanded(
          child: SizedBox(
            height: 92,
            child: Semantics(
              selected: _type == type,
              button: true,
              label: type.label,
              child: BentoTile(
                icon: icon,
                label: label,
                active: _type == type,
                padding: const EdgeInsets.all(14),
                onTap: () => setState(() => _type = type),
              ),
            ),
          ),
        );

    return Row(
      children: [
        tile(FeedbackType.feature, Icons.lightbulb_outline, 'Feature'),
        const SizedBox(width: AppMetrics.gutter),
        tile(FeedbackType.opinion, Icons.chat_bubble_outline, 'Opinion'),
        const SizedBox(width: AppMetrics.gutter),
        tile(FeedbackType.bug, Icons.bug_report_outlined, 'Bug'),
      ],
    );
  }

  Widget _ratingRow(ThemeData theme) {
    return Row(
      children: [
        Text('Rating', style: theme.textTheme.bodyMedium),
        const SizedBox(width: 4),
        Text('(optional)', style: theme.textTheme.bodySmall),
        const Spacer(),
        for (var star = 1; star <= 5; star++)
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '$star of 5',
            icon: Icon(
              _rating != null && star <= _rating!
                  ? Icons.star_rounded
                  : Icons.star_outline_rounded,
              color: _rating != null && star <= _rating!
                  ? AppColors.ink
                  : AppColors.inkFaint,
            ),
            // Tapping the current rating again clears it.
            onPressed: () =>
                setState(() => _rating = _rating == star ? null : star),
          ),
      ],
    );
  }

  Widget _techSection(ThemeData theme) {
    final rows = <(String, String?)>[
      ('App', _tech.app),
      ('Android', _tech.android),
      ('Glasses firmware', _tech.firmware),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: _attachTech,
          onChanged: (value) => setState(() => _attachTech = value ?? false),
          title: const Text('Attach technical details'),
          subtitle: const Text(
            'Three lines, shown below before anything is sent. No phone '
            'model, no serial number.',
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 180),
          child: !_attachTech
              ? const SizedBox(width: double.infinity)
              : Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 4),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppColors.tile,
                    borderRadius:
                        BorderRadius.circular(AppMetrics.tileRadius),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final (label, value) in rows)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                width: 132,
                                child: Text(label,
                                    style: theme.textTheme.bodySmall),
                              ),
                              Expanded(
                                child: Text(
                                  value ?? 'not known, not sent',
                                  style: TextStyle(
                                    fontFamily: AppTheme.technicalFont,
                                    fontSize: 13,
                                    color: value == null
                                        ? AppColors.inkFaint
                                        : AppColors.ink,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  Widget _whatIsSent(ThemeData theme) {
    final json =
        const JsonEncoder.withIndent('  ').convert(_preview().toJson());

    return Theme(
      // No divider lines around the expansion: the page has none elsewhere.
      data: theme.copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 8),
        title: Text('Exactly what is sent', style: theme.textTheme.bodyMedium),
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.tile,
              borderRadius: BorderRadius.circular(AppMetrics.tileRadius),
            ),
            child: SelectableText(
              json,
              style: const TextStyle(
                fontFamily: AppTheme.technicalFont,
                fontSize: 12,
                color: AppColors.ink,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            'To simonlabbe.fr, which mails it to Simon and keeps it for 12 '
            'months. Before sending, the phone spends about a second on a '
            'throwaway puzzle from the server so that robots cannot flood '
            'the inbox; the answer is a number that says nothing about you '
            'or this phone. Your IP address is used for an hourly limit and '
            'not stored with the message.',
            style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
          ),
        ],
      ),
    );
  }

  Widget _waitingSection(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 16),
        Text('Waiting on this phone', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        for (final entry in _waiting)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              entry.payload.message.split('\n').first,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(entry.rejected
                ? 'Refused by the server. Copy the text or delete it.'
                : entry.attempts == 0
                    ? 'Not sent yet.'
                    : 'Not sent yet, ${entry.attempts} '
                        '${entry.attempts == 1 ? 'try' : 'tries'}. '
                        'Retried when the app opens.'),
            trailing: PopupMenuButton<String>(
              tooltip: 'Options',
              onSelected: (action) async {
                if (action == 'copy') {
                  await Clipboard.setData(
                      ClipboardData(text: entry.payload.message));
                  _snack('Message copied.');
                } else {
                  await FeedbackOutbox.singleton.remove(entry.payload.id);
                  await _reloadWaiting();
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'copy', child: Text('Copy text')),
                PopupMenuItem(value: 'delete', child: Text('Delete')),
              ],
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _sending ? null : _retryWaiting,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('Retry now'),
          ),
        ),
      ],
    );
  }

  /// Simon's rule: the way out is bigger than the way in. Leaving is a
  /// full-width button; Send is a compact one above it, still plainly
  /// legible.
  Widget _buttons(ThemeData theme) {
    return SafeArea(
      minimum: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              onPressed: _sending ? null : _send,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.ink,
                side: const BorderSide(color: AppColors.inkFaint),
                padding:
                    const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                textStyle: const TextStyle(fontSize: 15),
              ),
              icon: _sending
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send_outlined, size: 18),
              label: Text(_sending ? 'Sending…' : 'Send'),
            ),
          ),
          const SizedBox(height: 10),
          FilledButton(
            onPressed: () => Navigator.of(context).maybePop(),
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(56),
              textStyle:
                  const TextStyle(fontSize: 17, fontWeight: FontWeight.w500),
            ),
            child: Text(widget.invited ? 'No thanks' : 'Not now'),
          ),
        ],
      ),
    );
  }
}
