import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opsapp/app.dart';
import 'package:opsapp/core/errors/api_error.dart';
import 'package:opsapp/core/network/api_client.dart';
import 'package:opsapp/core/storage/secure_token_store.dart';
import 'package:opsapp/features/auth/application/auth_controller.dart';
import 'package:opsapp/features/auth/presentation/login_screen.dart';
import 'package:opsapp/features/home/home_screen.dart';
import 'package:opsapp/features/splash/splash_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Knows one access token, [live]; anything else gets the 401 of an expired one.
///
/// `/auth/me` and `/auth/refresh` answer with the steps of [me] and [refresh],
/// the last one for ever: an int is that HTTP status, 'drop' a dropped
/// connection, 'page' the sign-in page of a Wi-Fi network instead of an answer,
/// a Completer an answer that waits for it.
class _Server implements HttpClientAdapter {
  _Server({this.live = 'a1', List<Object>? me, List<Object>? refresh})
      : me = me ?? [200],
        refresh = refresh ?? [200];

  String live;
  List<Object> me;
  List<Object> refresh;

  /// `path token` of every call, in order.
  final calls = <String>[];
  int count(String path) => calls.where((c) => c.startsWith(path)).length;

  static const _user = {
    'id': 'u1',
    'name': 'Site User',
    'email': 'site@example.test',
    'username': 'site',
    'role': 'SITE_USER',
  };

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body, Future<void>? cancel) async {
    final token = '${o.headers['Authorization'] ?? 'none'}'.replaceFirst('Bearer ', '');
    calls.add('${o.path} $token');
    if (o.path == '/auth/refresh') {
      final step = await _next(refresh, (s) => refresh = s);
      if (step == 200) {
        live = 'a${count('/auth/refresh') + 1}';
        return _json(200, {'user': _user, 'accessToken': live, 'refreshToken': 'r-$live'});
      }
      return _answer(o, step);
    }
    if (o.path != '/auth/login' && token != live) return _answer(o, 401);
    if (o.path == '/auth/me') {
      final step = await _next(me, (s) => me = s);
      return step == 200 ? _json(200, {'user': _user}) : _answer(o, step);
    }
    return _json(200, {'ok': true, 'accessToken': live, 'refreshToken': 'r-$live', 'user': _user});
  }

  Future<Object> _next(List<Object> script, void Function(List<Object>) keep) async {
    if (script.length > 1) keep(script.sublist(1));
    final step = script.first;
    return step is Completer<Object> ? step.future : step;
  }

  ResponseBody _answer(RequestOptions o, Object step) {
    if (step == 'drop') {
      throw DioException.connectionError(requestOptions: o, reason: 'XMLHttpRequest onError');
    }
    if (step == 'page' || step == 'blocked') {
      return ResponseBody.fromString('<html>Plant Wi-Fi</html>', step == 'page' ? 200 : 403, headers: {
        Headers.contentTypeHeader: ['text/html'],
      });
    }
    return _json(step as int, {
      'error': {'code': 'X', 'message': 'server says $step'},
    });
  }

  ResponseBody _json(int status, Object data) =>
      ResponseBody.fromString(jsonEncode(data), status, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });

  @override
  void close({bool force = false}) {}
}

ProviderContainer _container(_Server server, {String? access = 'a1'}) {
  SharedPreferences.setMockInitialValues({});
  FlutterSecureStorage.setMockInitialValues({
    if (access != null) ...{'opsapp.auth.access': access, 'opsapp.auth.refresh': 'r1'},
  });
  final c = ProviderContainer();
  addTearDown(c.dispose);
  c.read(unauthenticatedDioProvider).httpClientAdapter = server;
  c.read(apiClientProvider).httpClientAdapter = server;
  return c;
}

Future<String?> _saved(ProviderContainer c) async =>
    (await c.read(secureTokenStoreProvider).read())?.refresh;

/// The real app, past its 2.2 second splash.
Future<ProviderContainer> _open(WidgetTester t, _Server server, {String? access = 'a1'}) async {
  final c = _container(server, access: access);
  await t.pumpWidget(UncontrolledProviderScope(container: c, child: const OpsApp()));
  await t.pump(const Duration(milliseconds: 2300));
  await _settle(t);
  return c;
}

/// Not pumpAndSettle: a loader never settles.
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

final _unreachable = find.text('Cannot reach the server');

void main() {
  group('opening the app', () {
    for (final down in ['drop', 500, 503, 429, 'page', 'blocked']) {
      testWidgets('no answer ($down) keeps the session, and says so', (t) async {
        final c = await _open(t, _Server(me: [down]));
        expect(await _saved(c), 'r1');
        expect(_unreachable, findsOneWidget);
        expect(find.byType(LoginScreen), findsNothing);
        expect(find.byType(HomeScreen), findsNothing);
      });

      testWidgets('no answer to the renewal ($down) keeps it too', (t) async {
        final c = await _open(t, _Server(live: 'other', refresh: [down]));
        expect(await _saved(c), 'r1');
        expect(_unreachable, findsOneWidget);
        expect(find.byType(LoginScreen), findsNothing);
      });
    }

    for (final refusal in [401, 403]) {
      testWidgets('a refusal ($refusal) signs out', (t) async {
        final c = await _open(t, _Server(me: [refusal], refresh: [refusal]));
        expect(await _saved(c), isNull);
        expect(find.byType(LoginScreen), findsOneWidget);
      });

      testWidgets('a refused renewal ($refusal) signs out', (t) async {
        final c = await _open(t, _Server(live: 'other', refresh: [refusal]));
        expect(await _saved(c), isNull);
        expect(find.byType(LoginScreen), findsOneWidget);
      });
    }

    testWidgets('it opens by itself once the server answers', (t) async {
      final server = _Server(me: ['drop']);
      final c = await _open(t, server);
      expect(_unreachable, findsOneWidget);
      server.me = [200];
      await t.pump(const Duration(seconds: 10));
      await _settle(t);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(await _saved(c), 'r1');
      final asked = server.count('/auth/me');
      await t.pump(const Duration(minutes: 1));
      expect(server.count('/auth/me'), asked, reason: 'and stops asking');
    });

    testWidgets('Try again asks at once', (t) async {
      final server = _Server(live: 'other', refresh: ['drop']);
      final c = await _open(t, server);
      server.refresh = [200];
      await t.tap(find.text('Try again'));
      await _settle(t);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(await _saved(c), 'r-${server.live}');
    });

    testWidgets('someone else can sign in instead', (t) async {
      final server = _Server(me: ['drop']);
      final c = await _open(t, server);
      await t.tap(find.text('Sign in as someone else'));
      await _settle(t);
      expect(await _saved(c), isNull);
      expect(find.byType(LoginScreen), findsOneWidget);
      server.me = [200];
      await t.pump(const Duration(minutes: 1));
      expect(find.byType(LoginScreen), findsOneWidget);
    });

    testWidgets('an answer that comes after that changes nothing', (t) async {
      final late = Completer<Object>();
      final server = _Server(live: 'other', refresh: ['drop', late]);
      final c = await _open(t, server);
      await t.pump(const Duration(seconds: 10)); // asks again, and waits
      await t.tap(find.text('Sign in as someone else'));
      await _settle(t);
      late.complete(200);
      await _settle(t);
      expect(await _saved(c), isNull);
      expect(find.byType(LoginScreen), findsOneWidget);
    });

    testWidgets('while it is being checked: a loader, not the sign-in page', (t) async {
      final slow = Completer<Object>();
      await _open(t, _Server(me: [slow]));
      expect(find.byType(SplashScreen), findsOneWidget);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(HomeScreen), findsNothing);
      expect(_unreachable, findsNothing);
      slow.complete(200);
      await _settle(t);
      expect(find.byType(HomeScreen), findsOneWidget);
    });

    testWidgets('without a saved session: the sign-in page, and nothing asked', (t) async {
      final server = _Server();
      await _open(t, server, access: null);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(server.calls, isEmpty);
    });
  });

  group('in use, when the access token has expired', () {
    /// Signed in, then the server stops knowing the token.
    Future<ProviderContainer> signedIn(_Server server) async {
      final c = _container(server);
      c.listen(authControllerProvider, (_, _) {});
      await pumpEventQueue();
      expect(c.read(authControllerProvider).isAuthenticated, isTrue);
      server
        ..live = 'other'
        ..calls.clear();
      return c;
    }

    Future<Object> get(ProviderContainer c, String path) =>
        c.read(apiClientProvider).get<Object?>(path).then<Object>((r) => r.statusCode!, onError: (Object e) => e);

    test('requests at the same time share one renewal', () async {
      final server = _Server();
      final c = await signedIn(server);
      expect(await Future.wait([get(c, '/a'), get(c, '/b'), get(c, '/c')]), [200, 200, 200]);
      expect(server.count('/auth/refresh'), 1);
      expect(await _saved(c), 'r-${server.live}');
    });

    for (final down in ['drop', 500, 503, 429, 'page', 'blocked']) {
      test('a renewal without an answer ($down): the requests fail, the session stays', () async {
        final server = _Server(refresh: [down]);
        final c = await signedIn(server);
        final results = await Future.wait([get(c, '/a'), get(c, '/b'), get(c, '/c')]);
        for (final r in results) {
          final e = ApiError.from(r);
          expect(e.message, 'Could not reach the server. Is the backend running?');
          expect(e.isRetryable, isTrue);
        }
        expect((results.first as DioException).requestOptions.path, '/a');
        expect(server.calls, hasLength(4), reason: 'three requests and one renewal, nothing in a loop');
        expect(server.calls.where((c) => c.endsWith(' none')), ['/auth/refresh none']);
        expect(await _saved(c), 'r1');
        expect(c.read(authControllerProvider).isAuthenticated, isTrue);

        // The next request tries the renewal again.
        server.refresh = [200];
        expect(await get(c, '/a'), 200);
        expect(await _saved(c), 'r-${server.live}');
      });
    }

    for (final refusal in [401, 403]) {
      test('a refused renewal ($refusal) signs out', () async {
        final server = _Server(refresh: [refusal]);
        final c = await signedIn(server);
        final r = await get(c, '/a');
        expect((r as DioException).response?.statusCode, 401);
        expect(await _saved(c), isNull);
        expect(c.read(authControllerProvider).status, AuthStatus.unauthenticated);
      });
    }

    test('signing out while it is asked is not undone by the answer', () async {
      final late = Completer<Object>();
      final server = _Server(refresh: [late]);
      final c = await signedIn(server);
      final a = get(c, '/a');
      await pumpEventQueue();
      await c.read(authControllerProvider.notifier).logout();
      late.complete(200);
      expect(await a, isA<DioException>());
      expect(await _saved(c), isNull);
      expect(c.read(authControllerProvider).status, AuthStatus.unauthenticated);
    });

    test('a late refusal does not sign out who signed in meanwhile', () async {
      final late = Completer<Object>();
      final server = _Server(refresh: [late]);
      final c = await signedIn(server);
      final a = get(c, '/a');
      await pumpEventQueue();
      final auth = c.read(authControllerProvider.notifier);
      await auth.logout();
      expect(await auth.login(username: 'b', password: 'b'), isTrue);
      late.complete(401);
      expect(await a, isA<DioException>());
      expect(await _saved(c), 'r-other');
      expect(c.read(authControllerProvider).isAuthenticated, isTrue);
    });
  });
}
