import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../splash/splash_screen.dart';
import '../application/auth_controller.dart';

/// Stands in for the app while the saved session is checked with the server,
/// and says so when the server cannot be reached.
class SessionCheck extends ConsumerWidget {
  const SessionCheck({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (checking, unreachable) = ref.watch(authControllerProvider
        .select((s) => (s.status == AuthStatus.unknown, s.unreachable)));
    // Not built until then: a screen that opened first (a web link goes straight
    // to one) would load with a session nobody has confirmed, and keep its errors.
    if (!checking) return child;
    if (!unreachable) return const SplashScreen();
    return const Scaffold(
      body: SafeArea(child: Center(child: _Unreachable())),
    );
  }
}

class _Unreachable extends ConsumerWidget {
  const _Unreachable();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final auth = ref.read(authControllerProvider.notifier);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.wifi_off_rounded, size: 48, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text('Cannot reach the server', style: theme.textTheme.titleLarge, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(
              'You are still signed in. The app opens by itself once the server answers.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: auth.retryRestore,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Try again'),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: auth.endRestore,
              child: const Text('Sign in as someone else'),
            ),
          ],
        ),
      ),
    );
  }
}
