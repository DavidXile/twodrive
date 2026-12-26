import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:twodrive_dav/app_theme.dart';
import 'package:twodrive_dav/client.dart';
import 'package:twodrive_dav/main.dart';
import 'package:twodrive_dav/profile_dialog.dart';

const icloudProvider = <String, dynamic>{
  'id': 'icloud',
  'label': 'iCloud Drive',
  'login_action': 'configure',
  'fields': [
    {
      'key': 'apple_id',
      'label': 'Apple 账号',
      'transient': true,
      'omit_from_profile': true,
    },
    {
      'key': 'password',
      'label': '密码',
      'transient': true,
      'omit_from_profile': true,
      'secret': true,
    },
    {'key': 'icloud_state', 'label': '登录目录', 'advanced': true},
  ],
  'actions': [
    {
      'id': 'configure',
      'credential_fields': ['apple_id', 'password'],
      'input_fields': ['icloud_state'],
    },
  ],
};

const appleServiceUnavailable = 'Apple 登录服务当前线路暂时不可用（HTTP 503）。请检查网络后重试。';

class StartupClient extends StorageClient {
  StartupClient() {
    available = true;
    selected = 'b';
    profiles = [
      for (final id in ['a', 'b', 'new'])
        {
          'id': id,
          'kind': 'google',
          'name': 'Drive $id',
          'revision': 'rev-$id',
          'startup_ready': id != 'new',
          'mount_path': 'D:\\TwoDrive\\$id',
        },
    ];
    status = {
      'multi_connection': true,
      'connections': <Json>[],
      'mounts': <Json>[],
      'mount_support': {'supported': true},
      'capabilities': {'mount': true},
    };
  }
  final calls = <Json>[];
  String? failResume;
  bool authorizationExpired = false;
  bool failAppleOnce = false;
  Completer<void>? appleResponse;
  String? failMount;
  Completer<void>? gate;
  @override
  Future<Json> request(
    String op, [
    Json args = const {},
    int? requestId,
  ]) async {
    if (!['status', 'profiles', 'list'].contains(op)) {
      calls.add({'op': op, ...args});
    }
    if (op == 'profiles') {
      return {
        'profiles': profiles,
        'providers': providers,
        'selected': status['profile'] ?? 'b',
      };
    }
    if (op == 'status') return status;
    if (op == 'list') return {'entries': <Json>[]};
    if (op == 'resume' || op == 'connect') {
      final id = args['id'];
      if (op == 'resume') expect(args['revision'], 'rev-$id');
      if (gate != null) await gate!.future;
      if (failResume == id) {
        if (authorizationExpired) {
          throw AuthorizationExpired('iCloud 授权已失效，请重新授权');
        }
        throw StateError('授权需要处理');
      }
      status = {
        ...status,
        'connected': true,
        'profile': id,
        'connections': [
          ...status['connections'] as List,
          {'id': id},
        ],
      };
      return {};
    }
    if (op == 'mount') {
      final id = args['profile'];
      expect(args['revision'], 'rev-$id');
      final starting =
          calls.lastWhere(
            (v) =>
                (v['op'] == 'resume' || v['op'] == 'connect') && v['id'] == id,
          )['op'] ==
          'resume';
      expect(args['startup'], starting ? true : isNull);
      if (failMount == id) throw StateError('目录已被占用');
      status = {
        ...status,
        'mounts': [
          ...status['mounts'] as List,
          {'profile': id, 'revision': 'rev-$id', 'path': 'D:\\TwoDrive\\$id'},
        ],
      };
      return {};
    }
    if (op == 'disconnect') {
      final remaining = (status['connections'] as List)
          .where((p) => p['id'] != args['id'])
          .toList();
      status = {
        ...status,
        'connected': remaining.isNotEmpty,
        'profile': remaining.isEmpty ? null : remaining.first['id'],
        'connections': remaining,
        'mounts': (status['mounts'] as List)
            .where((m) => m['profile'] != args['id'])
            .toList(),
      };
      // Like the engine, disconnect does not remove saved authentication.
      return {};
    }
    if (op == 'cancel') {
      gate!.completeError(StateError('恢复已取消'));
      return {};
    }
    if (op == 'provider_action') {
      if (args['action'] == 'auth_reply') {
        expect(args['attempt'], 'icloud-2fa-attempt');
        expect(args['answer'], '123456');
        failResume = null;
        return {'authenticated': true};
      }
      expect(args, containsPair('reauthorize', true));
      expect(args, containsPair('icloud_state', '/private/test-icloud'));
      expect(args, containsPair('apple_id', 'synthetic@example.invalid'));
      expect(args, containsPair('password', 'synthetic'));
      if (appleResponse != null) await appleResponse!.future;
      if (failAppleOnce) {
        failAppleOnce = false;
        throw StateError(appleServiceUnavailable);
      }
      return {
        'auth': {
          'title': '登录 iCloud Drive',
          'label': '双重认证验证码',
          'secret': true,
          'required': true,
          'attempt': 'icloud-2fa-attempt',
          'reply_action': 'auth_reply',
          'cancel_action': 'auth_cancel',
          'context': {'icloud_state': '/private/test-icloud'},
        },
      };
    }
    if (op == 'quit') return {};
    throw StateError('Unexpected startup request: $op');
  }

  @override
  Future<void> closeTransport() async {}
}

void main() {
  for (final restoreEnabled in [true, false]) {
    for (final autoMount in [true, false]) {
      test(
        'disconnect then restart: restore=$restoreEnabled mount=$autoMount',
        () async {
          final root = await Directory.systemTemp.createTemp(
            'twodrive-disconnect-restart-',
          );
          final first = StartupClient();
          final restarted = StartupClient();
          try {
            final file = File('${root.path}/desktop-settings.json');
            await first.preferences.load(file);
            await first.setAutoMountOnConnect(autoMount);
            await first.setRestoreConnectionsOnStartup(restoreEnabled);
            await first.connect('b');
            expect(first.isProfileConnected('b'), isTrue);
            await first.disconnect('b');
            expect(first.isProfileConnected('b'), isFalse);
            expect(
              first.profiles.singleWhere(
                (p) => p['id'] == 'b',
              )['startup_ready'],
              isTrue,
            );
            restarted.profiles = first.profiles
                .map((p) => Map<String, dynamic>.from(p))
                .toList();
            await restarted.preferences.load(file);
            await restarted.restoreOnStartup();
            expect(
              restarted.calls
                  .where((v) => v['op'] == 'resume')
                  .map((v) => v['id']),
              restoreEnabled ? ['a', 'b'] : isEmpty,
            );
            expect(
              restarted.calls
                  .where((v) => v['op'] == 'mount')
                  .map((v) => v['profile']),
              restoreEnabled && autoMount ? ['a', 'b'] : isEmpty,
            );
            expect(restarted.isProfileConnected('b'), restoreEnabled);
            expect(
              restarted.isProfileMounted('b'),
              restoreEnabled && autoMount,
            );
            expect(restarted.selected, 'b');
            expect(restarted.error, isNull);
            if (!restoreEnabled) {
              await restarted.connect('b');
              expect(restarted.isProfileConnected('b'), isTrue);
              final manualMounts = restarted.calls
                  .where((v) => v['op'] == 'mount')
                  .toList();
              expect(manualMounts, hasLength(autoMount ? 1 : 0));
              if (autoMount) {
                expect(manualMounts.single['profile'], 'b');
                expect(manualMounts.single.containsKey('startup'), isFalse);
              }
            }
          } finally {
            first.dispose();
            restarted.dispose();
            await root.delete(recursive: true);
          }
        },
      );
    }
  }
  test(
    'enabling startup restoration takes effect on the next process only',
    () async {
      final c = StartupClient();
      await c.setRestoreConnectionsOnStartup(false);
      await c.restoreOnStartup();
      await c.setRestoreConnectionsOnStartup(true);
      await c.restoreOnStartup();
      expect(c.calls, isEmpty);
      c.dispose();
    },
  );

  test(
    'persisted disabled automatic mount restores connections without mounts',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'twodrive-startup-pref-',
      );
      final first = StartupClient();
      final restarted = StartupClient();
      try {
        final file = File('${root.path}/desktop-settings.json');
        await first.preferences.load(file);
        await first.setAutoMountOnConnect(false);
        await restarted.preferences.load(file);
        await restarted.restoreOnStartup();
        expect(
          restarted.calls.where((v) => v['op'] == 'resume').map((v) => v['id']),
          ['a', 'b'],
        );
        expect(restarted.connectedProfiles, hasLength(2));
        expect(restarted.calls.where((v) => v['op'] == 'mount'), isEmpty);
        expect(restarted.mounts, isEmpty);
        expect(restarted.selected, 'b');
        expect(restarted.error, isNull);
      } finally {
        first.dispose();
        restarted.dispose();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'normal startup restores four saved clouds even with only two previously online',
    () async {
      final c = StartupClient()
        ..selected = 'onedrive'
        ..profiles = [
          for (final id in ['onedrive', 'icloud', 'baidu', 'google', 'new'])
            {
              'id': id,
              'name': 'Drive $id',
              'revision': 'rev-$id',
              'startup_ready': id != 'new',
            },
        ];
      // The normal path uses saved sessions, not the previous mount subset.
      c.status['connections'] = [
        {'id': 'baidu'},
        {'id': 'google'},
      ];
      await c.restoreOnStartup();
      expect(c.calls.where((v) => v['op'] == 'resume').map((v) => v['id']), [
        'icloud',
        'baidu',
        'google',
        'onedrive',
      ]);
      expect(
        c.calls.where((v) => v['op'] == 'mount').map((v) => v['profile']),
        ['icloud', 'baidu', 'google', 'onedrive'],
      );
      expect(c.mounts.length, 4);
      expect(c.selected, 'onedrive');
      expect(c.error, isNull);
      c.dispose();
    },
  );
  test(
    'startup resumes and mounts all saved accounts once, keeps preferred view and skips new login',
    () async {
      final c = StartupClient();
      final first = c.restoreOnStartup();
      final second = c.restoreOnStartup();
      expect(identical(first, second), true);
      await first;
      expect(c.calls.map((v) => v['op']).toList(), [
        'resume',
        'mount',
        'resume',
        'mount',
      ]);
      expect(c.calls.where((v) => v['op'] == 'resume').map((v) => v['id']), [
        'a',
        'b',
      ]);
      expect(c.connectedProfiles.length, 2);
      expect(c.mounts.map((v) => v['path']), [
        r'D:\TwoDrive\a',
        r'D:\TwoDrive\b',
      ]);
      expect(c.selected, 'b');
      expect(c.error, isNull);
      await c.restoreOnStartup();
      expect(c.calls.length, 4);
      c.dispose();
    },
  );
  test(
    'failed account cannot prevent a healthy account from restoring and mounting',
    () async {
      final c = StartupClient()..failResume = 'a';
      await c.restoreOnStartup();
      expect(c.mounts.single['profile'], 'b');
      expect(c.connectionErrors, {'a': '授权需要处理'});
      expect(c.error, isNull);
      expect(c.selected, 'b');
      expect(c.trayState, 'error');
      expect(c.trayTitle, contains('Drive a 连接失败'));
      c.dispose();
    },
  );
  testWidgets(
    'iCloud renewal opens once, can be reopened, and restores its mount',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = StartupClient()
        ..failResume = 'a'
        ..authorizationExpired = true
        ..providers = [icloudProvider];
      c.profiles.first.addAll({
        'kind': 'icloud',
        'name': 'iCloud Drive',
        'icloud_state': '/private/test-icloud',
      });
      addTearDown(c.dispose);
      await tester.pumpWidget(DavApp(client: c));
      await c.restoreOnStartup();
      await tester.pumpAndSettle();
      expect(find.text('重新授权 iCloud Drive'), findsOneWidget);
      expect(c.trayState, 'error');
      expect(c.trayTitle, contains('iCloud Drive 需要重新授权'));
      expect(c.isProfileMounted('b'), isTrue);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('重新授权 iCloud Drive'), findsNothing);
      expect(c.trayState, 'error');
      await tester.tap(find.text('连接').first);
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey('connection-a'));
      await tester.tap(
        find.descendant(of: card, matching: find.byTooltip('更多操作')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新授权').last);
      await tester.pumpAndSettle();
      expect(find.text('重新授权 iCloud Drive'), findsOneWidget);
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'synthetic@example.invalid');
      await tester.enterText(fields.at(1), 'synthetic');
      await tester.tap(find.text('登录 iCloud Drive'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final answer = find.byKey(const Key('provider-auth-answer'));
      expect(answer, findsOneWidget);
      await tester.enterText(answer, '123456');
      await tester.tap(find.text('下一步'));
      await tester.pumpAndSettle();
      expect(find.text('重新授权 iCloud Drive'), findsNothing);
      expect(c.isProfileMounted('a'), isTrue);
      expect(c.isProfileMounted('b'), isTrue);
      expect(c.trayState, 'connected');
      expect(c.trayTitle, isNot(contains('需要重新授权')));
      expect(c.calls.where((v) => v['op'] == 'save_profile'), isEmpty);
    },
  );
  for (final scale in [1.0, 1.5, 2.0]) {
    testWidgets('iCloud reauthorization fields and error layout at ${scale}x', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final client = StartupClient()
        ..failAppleOnce = true
        ..appleResponse = Completer<void>();
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: ProfileDialog(
            client: client,
            providers: const [icloudProvider],
            reauthorize: true,
            original: const {
              'id': 'a',
              'kind': 'icloud',
              'name': 'iCloud Drive',
              'network_route': 'system',
              'icloud_state': '/private/test-icloud',
            },
          ),
        ),
      );
      final account = find.byKey(const Key('profile-apple_id'));
      final password = find.byKey(const Key('profile-password'));
      final label = find.text('Apple 账号');
      final help = find.text('请使用原 Apple 账号');
      final helpWidget = tester.widget<Text>(help);
      expect(helpWidget.maxLines, 1);
      expect(
        tester.renderObject<RenderParagraph>(help).didExceedMaxLines,
        isFalse,
      );
      expect(tester.getRect(help).bottom, lessThan(tester.getRect(label).top));
      expect(
        tester.getRect(label).bottom,
        lessThan(tester.getRect(account).top),
      );
      await tester.enterText(account, 'synthetic@example.invalid');
      await tester.enterText(password, 'synthetic');
      await tester.tap(find.text('登录 iCloud Drive'));
      await tester.pump();
      expect(tester.widget<TextField>(account).enabled, isFalse);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      client.appleResponse!.complete();
      await tester.pumpAndSettle();
      expect(find.text(appleServiceUnavailable), findsOneWidget);
      expect(tester.widget<TextField>(password).controller!.text, isEmpty);
      expect(
        tester.widget<TextField>(account).controller!.text,
        'synthetic@example.invalid',
      );
      expect(tester.takeException(), isNull);
    });
  }
  test('failed mount retains both connections and reports its owner', () async {
    final c = StartupClient()..failMount = 'a';
    await c.restoreOnStartup();
    expect(c.connectedProfiles.length, 2);
    expect(c.mounts.single['profile'], 'b');
    expect(c.error, contains('Drive a：自动挂载失败'));
    c.dispose();
  });
  test(
    'unsupported mount platform restores connections without bogus mount errors',
    () async {
      final c = StartupClient();
      c.status['mount_support'] = {'supported': false};
      await c.restoreOnStartup();
      expect(c.connectedProfiles.length, 2);
      expect(c.calls.any((v) => v['op'] == 'mount'), false);
      expect(c.error, isNull);
      c.dispose();
    },
  );
  test(
    'quit cancels startup restoration and does not restore the next account',
    () async {
      final c = StartupClient()..gate = Completer<void>();
      final restore = c.restoreOnStartup();
      await Future<void>.value();
      expect(c.busy, true);
      expect(await c.shutdown(), true);
      await restore;
      expect(c.calls.map((v) => v['op']), ['resume', 'cancel', 'quit']);
      expect(c.available, false);
      expect(c.error, isNull);
      c.dispose();
    },
  );
}
