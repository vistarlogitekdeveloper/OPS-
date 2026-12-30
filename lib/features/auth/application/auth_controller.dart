import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/network/api_client.dart';
import '../../../core/network/auth_interceptor.dart';
import '../../../core/storage/secure_token_store.dart';
import '../../../core/telemetry/telemetry.dart';
import '../data/auth_api.dart';
import '../data/auth_models.dart';

enum AuthStatus { unknown, unauthenticated, authenticated }

@immutable
class AuthState {
  const AuthState({
    required this.status,
    this.user,
    this.errorMessage,
    this.unreachable = false,
  });

  final AuthStatus status;
  final AuthUser? user;
  final String? errorMessage;

  /// Only while [status] is unknown: the server did not answer when it was
  /// asked about the saved session, which is kept and asked about again.
  final bool unreachable;

  bool get isAuthenticated => status == AuthStatus.authenticated && user != null;

  AuthState copyWith({AuthStatus? status, AuthUser? user, String? errorMessage, bool clearError = false}) {
    return AuthState(
      status: status ?? this.status,
      user: user ?? this.user,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }

  static const unknown = AuthState(status: AuthStatus.unknown);
  static const waiting = AuthState(status: AuthStatus.unknown, unreachable: true);
  static const anonymous = AuthState(status: AuthStatus.unauthenticated);
}

class AuthController extends Notifier<AuthState> {
  late final AuthApi _api;
  late final SecureTokenStore _store;

  Timer? _checkAgain;
  bool _checking = false;

  @override
  AuthState build() {
    _api = ref.watch(authApiProvider);
    _store = ref.watch(secureTokenStoreProvider);

    // React to the interceptor wiping tokens.
    ref.listen<int>(authSessionInvalidatedProvider, (_, _) {
      // An expired session is a sign-out too (not awaited).
      if (state.isAuthenticated) Telemetry.signedOut();
      state = AuthState.anonymous;
    });

    ref.onDispose(() => _checkAgain?.cancel());

    // Kick off boot — restore session if tokens are already on disk.
    Future.microtask(_restore);
    return AuthState.unknown;
  }

  Future<void> _restore() async {
    TokenPair? pair;
    try {
      pair = await _store.read();
    } catch (_) {
      // Secure storage unavailable (e.g. widget test, missing platform stub).
      state = AuthState.anonymous;
      return;
    }
    if (pair == null) {
      state = AuthState.anonymous;
      return;
    }
    await _checkSession();
  }

  /// Asks the server whose session the saved one is. Only a refusal ends it;
  /// without an answer it is kept and asked about again every ten seconds.
  Future<void> _checkSession() async {
    if (_checking || state.status != AuthStatus.unknown) return;
    _checking = true;
    _checkAgain?.cancel();
    try {
      final user = await _api.me();
      // Given up for someone else's sign-in while it was asked.
      if (state.status != AuthStatus.unknown) return;
      // Before the state change, so the screen it leads to is already theirs.
      _identify(user);
      state = AuthState(status: AuthStatus.authenticated, user: user);
    } catch (e) {
      // The same, or refused already by the interceptor (see build).
      if (state.status != AuthStatus.unknown) return;
      if (refusesSession(e)) {
        await endRestore();
        return;
      }
      state = AuthState.waiting;
      _checkAgain = Timer(const Duration(seconds: 10), _checkSession);
    } finally {
      _checking = false;
    }
  }

  /// "Try again", while the server cannot be reached.
  void retryRestore() {
    if (state.status != AuthStatus.unknown) return;
    state = AuthState.unknown;
    _checkSession();
  }

  /// "Sign in as someone else", while the server cannot be reached.
  Future<void> endRestore() async {
    _checkAgain?.cancel();
    try {
      await _store.clear();
    } catch (_) {}
    state = AuthState.anonymous;
  }

  Future<bool> login({required String username, required String password}) async {
    state = state.copyWith(clearError: true);
    try {
      final session = await _api.login(username: username, password: password);
      await _store.write(TokenPair(access: session.accessToken, refresh: session.refreshToken));
      // Before the state change, so the screen it leads to is already theirs.
      _identify(session.user);
      state = AuthState(status: AuthStatus.authenticated, user: session.user);
      return true;
    } on DioException catch (e) {
      // Drop any stale user from a prior session on a failed login.
      state = AuthState(
        status: AuthStatus.unauthenticated,
        errorMessage: _messageFor(e),
      );
      return false;
    } catch (e) {
      state = AuthState(
        status: AuthStatus.unauthenticated,
        errorMessage: 'Unexpected error: $e',
      );
      return false;
    }
  }

  Future<void> logout() async {
    // Not awaited: sign-out never waits for analytics.
    Telemetry.signedOut();
    final pair = await _store.read();
    try {
      if (pair != null) {
        await _api.logout(refreshToken: pair.refresh);
      }
    } catch (_) {
      // Best-effort — clear local state regardless.
    }
    await _store.clear();
    state = AuthState.anonymous;
  }

  /// Usage analytics: who this is (id and role only). Fire and forget.
  void _identify(AuthUser user) =>
      Telemetry.signedIn(userId: user.id, role: user.role.name);

  void clearError() {
    if (state.errorMessage != null) {
      state = state.copyWith(clearError: true);
    }
  }

  static String _messageFor(DioException e) {
    final code = e.response?.statusCode;
    if (code == 401) return 'Incorrect username, email, or password.';
    if (code == 400) return 'Please check the form and try again.';
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout) {
      return 'Could not reach the server. Is the backend running?';
    }
    return 'Login failed (${code ?? e.type.name}). Please try again.';
  }
}

final authControllerProvider =
    NotifierProvider<AuthController, AuthState>(AuthController.new);
