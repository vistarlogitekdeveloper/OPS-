import 'package:dio/dio.dart';

import '../storage/secure_token_store.dart';

/// Whether the server refused the session: a 401 or 403 in the API's own JSON.
/// Anything else (no answer, a deploy, a proxy, the page of a Wi-Fi network)
/// says nothing about it.
bool refusesSession(Object error) {
  if (error is! DioException) return false;
  final status = error.response?.statusCode;
  return (status == 401 || status == 403) && error.response?.data is Map;
}

/// Attaches the access token to every outgoing request and, on 401, transparently
/// refreshes the pair and retries the original request once. Concurrent 401s share
/// a single in-flight refresh. A refresh without an answer fails the request as a
/// network error and keeps the session, so the next request tries it again.
class AuthInterceptor extends Interceptor {
  AuthInterceptor({
    required this.tokenStore,
    required this.refreshClient,
    required this.onTokensCleared,
  });

  final SecureTokenStore tokenStore;

  /// A Dio without this interceptor — used to call `/auth/refresh` without recursing.
  final Dio refreshClient;

  /// Called when the refresh is refused so the app can surface a login prompt.
  final Future<void> Function() onTokensCleared;

  Future<TokenPair?>? _refreshing;

  @override
  Future<void> onRequest(RequestOptions options, RequestInterceptorHandler handler) async {
    if (_shouldSkipAuth(options)) return handler.next(options);
    final pair = await tokenStore.read();
    if (pair != null) {
      options.headers['Authorization'] = 'Bearer ${pair.access}';
    }
    handler.next(options);
  }

  @override
  Future<void> onError(DioException err, ErrorInterceptorHandler handler) async {
    final response = err.response;
    final request = err.requestOptions;

    final isAuthError = response?.statusCode == 401;
    final alreadyRetried = request.extra['__opsapp_retry__'] == true;
    final isRefreshCall = request.path.contains('/auth/refresh');

    if (!isAuthError || alreadyRetried || isRefreshCall || _shouldSkipAuth(request)) {
      return handler.next(err);
    }

    final TokenPair? refreshed;
    try {
      refreshed = await _refreshTokens();
    } catch (e) {
      // Not the 401 itself: a screen would show it as the server's last word.
      return handler.next(DioException.connectionError(
        requestOptions: request,
        reason: 'the session could not be renewed: $e',
        error: e,
      ));
    }
    if (refreshed == null) {
      await onTokensCleared();
      return handler.next(err);
    }

    request.headers['Authorization'] = 'Bearer ${refreshed.access}';
    request.extra['__opsapp_retry__'] = true;
    // Multipart bodies are single-use streams — the first attempt consumed it.
    // Clone it so the retry re-sends the file bytes instead of an empty body.
    if (request.data is FormData) {
      request.data = (request.data as FormData).clone();
    }
    try {
      final retry = await refreshClient.fetch(request);
      return handler.resolve(retry);
    } on DioException catch (e) {
      return handler.next(e);
    }
  }

  Future<TokenPair?> _refreshTokens() =>
      _refreshing ??= _refresh().whenComplete(() => _refreshing = null);

  /// The new pair, or null when the session is over. Throws when the server did
  /// not say.
  Future<TokenPair?> _refresh() async {
    final current = await tokenStore.read();
    if (current == null) return null;
    TokenPair? pair;
    try {
      final res = await refreshClient.post<Map<String, dynamic>>(
        '/auth/refresh',
        data: {'refreshToken': current.refresh},
      );
      pair = TokenPair(
        access: res.data!['accessToken'] as String,
        refresh: res.data!['refreshToken'] as String,
      );
    } on DioException catch (e) {
      if (!refusesSession(e)) rethrow;
    }
    // Signed out, or someone else signed in, while it was asked: the answer is
    // not about the session there is now.
    if ((await tokenStore.read())?.refresh != current.refresh) {
      throw StateError('the session changed meanwhile');
    }
    pair == null ? await tokenStore.clear() : await tokenStore.write(pair);
    return pair;
  }

  static bool _shouldSkipAuth(RequestOptions options) {
    return options.extra['__opsapp_skip_auth__'] == true;
  }
}
