import 'package:flutter/material.dart';

import 'package:g1_extended/screens/settings/feedback_screen.dart';
import 'package:g1_extended/services/feedback_invite.dart';
import 'package:g1_extended/services/feedback_outbox.dart';
import 'package:g1_extended/theme/app_theme.dart';
import 'package:g1_extended/widgets/pixel_art.dart';

/// The home screen's two feedback duties, both quiet.
///
/// First, it gives waiting feedback another chance when the app opens or
/// comes back (the outbox decides whether an hour has passed). Second, once
/// in the app's life, after a few days of use, it asks whether the user
/// has a minute — and is marked done the moment it appears, so it never
/// comes back, whatever the answer. Declining is the big button.
class FeedbackInviteCard extends StatefulWidget {
  const FeedbackInviteCard({super.key});

  @override
  State<FeedbackInviteCard> createState() => _FeedbackInviteCardState();
}

class _FeedbackInviteCardState extends State<FeedbackInviteCard>
    with WidgetsBindingObserver {
  bool _show = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FeedbackOutbox.singleton.flushIfDue();
    _maybeInvite();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      FeedbackOutbox.singleton.flushIfDue();
    }
  }

  Future<void> _maybeInvite() async {
    if (!await FeedbackInvite.recordOpen()) return;
    // Shown once means done: no second chance to nag.
    await FeedbackInvite.markDone();
    if (mounted) setState(() => _show = true);
  }

  void _open() {
    setState(() => _show = false);
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const FeedbackScreen(invited: true)),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_show) return const SizedBox.shrink();
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: AppMetrics.gutter),
      child: Material(
        color: AppColors.tile,
        borderRadius: BorderRadius.circular(AppMetrics.tileRadius),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 3),
                    child: PixelArt(rows: PixelArtwork.chat, size: 18),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('A minute for feedback?',
                            style: theme.textTheme.titleMedium),
                        const SizedBox(height: 4),
                        Text(
                          'An idea, an opinion, a bug: it goes to Simon, who '
                          'makes the app. Asked once, never again.',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(height: 1.4),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              FilledButton(
                onPressed: () => setState(() => _show = false),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                ),
                child: const Text('No thanks'),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: _open,
                  style: TextButton.styleFrom(
                    foregroundColor: AppColors.inkMuted,
                  ),
                  child: const Text('Give feedback'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
