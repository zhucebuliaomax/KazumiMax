import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/bean/settings/settings_detail_scaffold.dart';
import 'package:kazumi/l10n/app_localizations.dart';
import 'package:kazumi/pages/settings/sync/sync_settings_page.dart';
import 'package:kazumi/pages/settings/sync/webhook_page.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/webhook_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _Receiver implements HttpClientAdapter {
  final events = <Map>[];
  int status = 200;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    expect(options.method, 'POST');
    expect(options.path, 'https://mediasync.example/webhooks/standard');
    expect(options.contentType, contains('application/json'));
    expect(options.headers['X-Webhook-Secret'], 'test-secret');
    expect(options.headers.containsKey('Authorization'), isFalse);
    expect(options.followRedirects, isFalse);
    final bytes = await stream!.expand((chunk) => chunk).toList();
    final event = jsonDecode(utf8.decode(bytes)) as Map;
    events.add(event);
    return ResponseBody.fromString(
      jsonEncode({'ok': status == 200, 'message': 'receiver result'}),
      status,
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  const config = WebhookConfig(
    true,
    'https://mediasync.example/webhooks/standard',
    'test-secret',
  );
  final service = WebhookService.instance;
  final originalPaths = PathProviderPlatform.instance;
  late Directory temp;
  late _Receiver receiver;
  BangumiItem subject(String name, String info, {int id = 253}) =>
      BangumiItem.fromJson({
        'id': id,
        'type': 2,
        'name': name,
        'info': info,
        'images': <String, String>{},
        'rating': {'score': 0, 'total': 0},
      });

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('kazumi_webhook_test');
    PathProviderPlatform.instance = _Paths(temp.path);
    Hive.init(temp.path);
    await GStorage.init();
  });
  setUp(() async {
    await config.save();
    await GStorage.webhookOutbox.clear();
    DioFactory.reset();
    receiver = _Receiver();
    DioFactory.apiDio.httpClientAdapter = receiver;
  });
  tearDownAll(() async {
    DioFactory.reset();
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    await temp.delete(recursive: true);
  });

  testWidgets(
    'the webhook card is available on desktop and mobile, and the form validates its endpoint',
    (tester) async {
      Widget page(Widget child) => MaterialApp(
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: SettingsPaneScope(
          embedded: true,
          showBackButton: false,
          onBack: () {},
          child: child,
        ),
      );
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      for (final width in [1024.0, 390.0]) {
        tester.view.physicalSize = Size(width, 820);
        await tester.pumpWidget(page(const SyncSettingsPage()));
        await tester.pumpAndSettle();
        expect(find.text('Configure Webhook'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(page(const WebhookPage()));
      await tester.pumpAndSettle();
      expect(find.text(config.url), findsOneWidget);
      await tester.enterText(find.byType(TextFormField).first, 'invalid');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('ending in /webhooks/standard'),
        findsOneWidget,
      );
      expect(WebhookConfig.current.url, config.url);
    },
  );

  test(
    'accepts standard endpoint or origin, extracts URL secret into header configuration',
    () {
      expect(WebhookConfig.parse(true, 'ftp://host', ''), isNull);
      expect(
        WebhookConfig.parse(true, 'https://host/webhooks/plex', ''),
        isNull,
      );
      expect(WebhookConfig.parse(true, '', ''), isNull);
      expect(WebhookConfig.parse(false, '', '')!.enabled, isFalse);
      expect(
        WebhookConfig.parse(true, 'http://host:8080/', '')!.url,
        'http://host:8080/webhooks/standard',
      );
      final parsed = WebhookConfig.parse(
        true,
        'https://host/base/webhooks/standard/?secret=abc',
        '',
      )!;
      expect(parsed.url, 'https://host/base/webhooks/standard');
      expect(parsed.secret, 'abc');
    },
  );

  test(
    'sends distinct standard status, rating and completion events using the Bangumi subject ID',
    () async {
      final movie = subject('电影示例', '剧场版');
      final series = subject('作品 第二季', 'TV / 12话');
      await service.statusChanged(movie, CollectType.planToWatch);
      await service.ratingChanged(series, 8);
      await service.completed(series, '第3集');
      await service.completed(movie, '正片');
      expect(receiver.events, hasLength(4));
      for (final event in receiver.events) {
        expect(event['schema_version'], '1.0');
        expect(event['source'], 'kazumi-max');
        expect(DateTime.parse(event['occurred_at']).isUtc, isTrue);
        expect(event['media']['external_ids'], [
          {'provider': 'bangumi', 'value': '253'},
        ]);
      }
      expect(receiver.events.map((e) => e['event_id']).toSet(), hasLength(4));
      expect(receiver.events.first['status'], 'wishlist');
      expect(receiver.events.first.containsKey('rating'), isFalse);
      expect(receiver.events[1]['rating'], 8);
      expect(receiver.events[1]['media']['type'], 'season');
      expect(receiver.events[1].containsKey('status'), isFalse);
      final completion = receiver.events[2];
      expect(completion['event_type'], 'playback.completed');
      expect(completion['media']['type'], 'episode');
      expect(completion['media']['season_number'], 2);
      expect(completion['media']['episode_number'], 3);
      expect(completion.containsKey('rating'), isFalse);
      expect(completion.containsKey('status'), isFalse);
      expect(receiver.events.last['media']['type'], 'movie');
      expect(
        receiver.events.last['media'].containsKey('episode_number'),
        isFalse,
      );
      expect(GStorage.webhookOutbox.isEmpty, isTrue);
    },
  );

  test(
    'retains the original payload on a rejected delivery and scopes retries to the receiver',
    () async {
      final item = subject('作品', 'TV');
      receiver.status = 422;
      await service.statusChanged(item, CollectType.watching);
      final key = service.pending(config.url).single;
      expect(GStorage.webhookOutbox.get(key)!['error'], contains('422'));
      expect(receiver.events.single['media']['type'], 'show');
      await service.statusChanged(item, CollectType.watched);
      expect(receiver.events, hasLength(1));
      await const WebhookConfig(
        true,
        'https://other.example/webhooks/standard',
        '',
      ).save();
      await service.retry(key);
      expect(receiver.events, hasLength(1));
      receiver.status = 200;
      await GStorage.webhookOutbox.close();
      GStorage.webhookOutbox = await Hive.openBox<Map>('webhookOutbox');
      await config.save();
      await service.retry(key);
      expect(receiver.events.last, receiver.events.first);
      await service.retry(service.pending(config.url).single);
      expect(receiver.events.last['status'], 'complete');
      expect(service.pending(config.url), isEmpty);
    },
  );

  test(
    'resolves an older item without platform metadata before sending',
    () async {
      DioFactory.bangumiDio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            expect(request.uri.path, '/v0/subjects/253');
            handler.resolve(
              Response(
                requestOptions: request,
                statusCode: 200,
                data: {'platform': '剧场版'},
              ),
            );
          },
        ),
      );
      await service.statusChanged(subject('电影', ''), CollectType.abandoned);
      expect(receiver.events.single['media']['type'], 'movie');
      expect(receiver.events.single['status'], 'dropped');
    },
  );

  test(
    'handles missing season and special labels without inventing coordinates',
    () async {
      final item = subject('作品', 'WEB', id: 512);
      await service.completed(item, '第1集');
      final key = service.pending(config.url).single;
      expect(receiver.events, isEmpty);
      expect(GStorage.webhookOutbox.get(key)!['error'], 'coordinates');
      await service.retry(key, season: 2, episode: 1);
      await service.completed(item, '第2集');
      expect(receiver.events.last['media']['season_number'], 2);
      expect(receiver.events.last['media']['episode_number'], 2);
      await service.completed(item, 'SP1');
      expect(receiver.events, hasLength(2));
      expect(
        GStorage.webhookOutbox.get(
          service.pending(config.url).single,
        )!['episode'],
        isNull,
      );
    },
  );

  test(
    'ignores unrepresentable collection actions and disabled events',
    () async {
      final item = subject('作品', 'TV');
      await service.statusChanged(item, CollectType.onHold);
      await service.statusChanged(item, CollectType.none);
      await const WebhookConfig(false, '', '').save();
      await service.completed(item, 'S01E01');
      expect(receiver.events, isEmpty);
      expect(GStorage.webhookOutbox.isEmpty, isTrue);
    },
  );
}
