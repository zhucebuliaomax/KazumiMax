import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/request/clients/bangumi_client.dart';
import 'package:kazumi/request/config/api_endpoints.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/async_serial_queue.dart';

class WebhookConfig {
  const WebhookConfig(this.enabled, this.url, this.secret);

  final bool enabled;
  final String url;
  final String secret;

  static WebhookConfig get current {
    final saved = GStorage.getSetting(SettingsKeys.webhook);
    return WebhookConfig(
      saved['enabled'] == true,
      saved['url'] as String? ?? '',
      saved['secret'] as String? ?? '',
    );
  }

  static WebhookConfig? parse(bool enabled, String address, String secret) {
    final raw = address.trim();
    if (raw.isEmpty && !enabled) return WebhookConfig(false, '', secret.trim());
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.queryParameters.keys.any((key) => key != 'secret')) {
      return null;
    }
    final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    if (path.isNotEmpty && !path.endsWith('/webhooks/standard')) return null;
    final endpoint = uri.replace(
      path: path.isEmpty ? '/webhooks/standard' : path,
    );
    return WebhookConfig(
      enabled,
      endpoint.toString().split('?').first,
      secret.trim().isNotEmpty
          ? secret.trim()
          : uri.queryParameters['secret'] ?? '',
    );
  }

  Future<void> save() => GStorage.putSetting(SettingsKeys.webhook, {
    'enabled': enabled,
    'url': url,
    'secret': secret,
  });
}

String? webhookStatus(CollectType type) => switch (type) {
  CollectType.watching => 'progress',
  CollectType.planToWatch => 'wishlist',
  CollectType.watched => 'complete',
  CollectType.abandoned => 'dropped',
  _ => null,
};

bool? _isMovie(String metadata) {
  final parts = metadata.split(RegExp(r'\s*[/／·|]\s*'));
  if (parts.any(
    (p) => {'剧场版', '劇場版', '电影', '映画', 'MOVIE'}.contains(p.trim().toUpperCase()),
  )) {
    return true;
  }
  if (parts.any(
    (p) => {'TV', 'WEB', 'OVA', 'OAD', '电视剧'}.contains(p.trim().toUpperCase()),
  )) {
    return false;
  }
  return null;
}

int? _number(String? raw) {
  final number = int.tryParse(raw ?? '');
  if (number != null) return number > 0 ? number : null;
  const digits = '零一二三四五六七八九';
  if (raw == null || raw.isEmpty) return null;
  if (raw.length == 1 && digits.indexOf(raw) > 0) return digits.indexOf(raw);
  final tens = raw.split('十');
  if (tens.length != 2) return null;
  final high = tens.first.isEmpty ? 1 : digits.indexOf(tens.first);
  final low = tens.last.isEmpty ? 0 : digits.indexOf(tens.last);
  return high > 0 && low >= 0 ? high * 10 + low : null;
}

int? _season(String text) {
  final match = RegExp(
    r'第\s*([0-9一二三四五六七八九十]+)\s*[季期]|\bSeason\s+(\d+)\b|\bS(\d+)(?:E\d+)?\b',
    caseSensitive: false,
  ).firstMatch(text);
  return match == null ? null : _number(match[1] ?? match[2] ?? match[3]);
}

int? _episode(String text) {
  // A road index, special, resolution or fractional episode is not an episode ID.
  final match = RegExp(
    r'^(?:S\d+E|EP?\.?\s*|第\s*)?(\d+)(?:\s*[集话話])?$',
    caseSensitive: false,
  ).firstMatch(text.trim());
  return _number(match?[1]);
}

class WebhookService extends ChangeNotifier {
  static final instance = WebhookService._();
  WebhookService._();

  final _queue = AsyncSerialQueue();
  final _random = Random.secure();
  bool busy = false;

  Future<void> statusChanged(BangumiItem item, CollectType type) {
    final value = webhookStatus(type);
    return value == null
        ? Future.value()
        : _record(item, 'status.changed', status: value);
  }

  Future<void> ratingChanged(BangumiItem item, int score) =>
      _record(item, 'rating.changed', rating: score);

  Future<void> completed(BangumiItem item, String episodeLabel) =>
      _record(item, 'playback.completed', episodeLabel: episodeLabel);

  Future<void> _record(
    BangumiItem item,
    String type, {
    String? status,
    int? rating,
    String? episodeLabel,
  }) async {
    try {
      final config = WebhookConfig.current;
      if (!config.enabled || config.url.isEmpty || item.id <= 0) return;
      final title = item.nameCn.trim().isEmpty
          ? item.name.trim()
          : item.nameCn.trim();
      if (title.isEmpty) return;
      final event = {
        'schema_version': '1.0',
        'source': 'kazumi-max',
        'event_id': base64Url.encode(
          List.generate(16, (_) => _random.nextInt(256)),
        ),
        'event_type': type,
        'occurred_at': DateTime.now().toUtc().toIso8601String(),
        'media': {
          'title': String.fromCharCodes(title.runes.take(512)),
          'external_ids': [
            {'provider': 'bangumi', 'value': item.id.toString()},
          ],
        },
        'status': ?status,
        'rating': ?rating,
      };
      final row = {
        'endpoint': config.url,
        'subject': item.id,
        'event': event,
        'info': item.info,
        'season':
            _season(episodeLabel ?? '') ?? _season(title) ?? _season(item.name),
        'label': ?episodeLabel,
      };
      final key = await GStorage.webhookOutbox.add(row);
      await retry(key);
    } catch (_) {
      KazumiLogger().w('Webhook: could not record event');
    }
  }

  List<int> pending(String url) => GStorage.webhookOutbox.keys
      .cast<int>()
      .where((key) => GStorage.webhookOutbox.get(key)?['endpoint'] == url)
      .toList();

  Future<void> discard(int key) => _queue.run(() async {
    await GStorage.webhookOutbox.delete(key);
    notifyListeners();
  });

  Future<void> retry(
    int key, {
    int? season,
    int? episode,
  }) => _queue.run(() async {
    final config = WebhookConfig.current;
    final box = GStorage.webhookOutbox;
    final saved = box.get(key);
    if (saved == null || !config.enabled || saved['endpoint'] != config.url) {
      return;
    }
    final row = Map.of(saved);
    // Preserve the order of changes for a subject when an earlier delivery failed.
    final older = pending(
      config.url,
    ).any((k) => k < key && box.get(k)?['subject'] == row['subject']);
    if (older) {
      await box.put(key, {...row, 'error': 'earlier'});
      notifyListeners();
      return;
    }
    busy = true;
    notifyListeners();
    try {
      if (row['ready'] != true) {
        await _prepareEvent(row, season: season, episode: episode);
        await box.put(key, row);
        if (row['ready'] != true) return;
      }
      final latest = WebhookConfig.current;
      if (!latest.enabled || latest.url != config.url) return;
      final error = await _post(latest, row['event'] as Map);
      if (error == null) {
        await box.delete(key);
      } else {
        await box.put(key, {...row, 'error': error});
      }
    } catch (_) {
      await box.put(key, {...row, 'error': 'network'});
    } finally {
      busy = false;
      notifyListeners();
    }
  });

  Future<void> _prepareEvent(Map row, {int? season, int? episode}) async {
    final event = Map<String, dynamic>.from(row['event'] as Map);
    final media = Map<String, dynamic>.from(event['media'] as Map);
    var movie = _isMovie(row['info'] as String);
    if (movie == null) {
      final detail = await BangumiClient.instance.get(
        ApiEndpoints.formatUrl(
          ApiEndpoints.bangumiAPIDomain + ApiEndpoints.bangumiInfoByID,
          [row['subject']],
        ),
      );
      row['info'] = detail['platform']?.toString() ?? '';
      movie = _isMovie(row['info']);
      if (movie == null) {
        row['error'] = 'platform';
        return;
      }
    }
    if (movie) {
      media['type'] = 'movie';
    } else {
      final seasonKey = SettingKey<int>(
        'webhookSeason.${row['subject']}',
        0,
        group: SettingGroup.sync,
      );
      final storedSeason = GStorage.getSetting(seasonKey);
      final seasonNumber =
          season ??
          row['season'] as int? ??
          (storedSeason > 0 ? storedSeason : null);
      final label = row['label'] as String?;
      if (label != null) {
        final episodeNumber = episode ?? _episode(label);
        if ((seasonNumber ?? 0) <= 0 || (episodeNumber ?? 0) <= 0) {
          row.addAll({
            'error': 'coordinates',
            'season': seasonNumber,
            'episode': episodeNumber,
          });
          return;
        }
        if (season != null) await GStorage.putSetting(seasonKey, season);
        media.addAll({'type': 'episode', 'episode_number': episodeNumber});
      } else {
        media['type'] = seasonNumber == null ? 'show' : 'season';
      }
      if (seasonNumber != null) media['season_number'] = seasonNumber;
    }
    event['media'] = media;
    row.addAll({'ready': true, 'event': event});
  }

  Future<String?> _post(WebhookConfig config, Map event) async {
    final response = await DioFactory.apiDio.post(
      config.url,
      data: event,
      options: Options(
        contentType: Headers.jsonContentType,
        followRedirects: false,
        headers: {
          if (config.secret.isNotEmpty) 'X-Webhook-Secret': config.secret,
        },
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
      ),
    );
    final code = response.statusCode ?? 0;
    Object? body;
    try {
      body = jsonDecode(response.data.toString());
    } on FormatException {
      /* HTTP status still applies. */
    }
    if (code >= 200 && code < 300 && body is Map && body['ok'] == true) {
      return null;
    }
    final message = body is Map ? body['message'] ?? body['detail'] : null;
    if (message is String && message.isNotEmpty) {
      final safe = config.secret.isEmpty
          ? message
          : message.replaceAll(config.secret, '•••');
      return 'HTTP $code · ${String.fromCharCodes(safe.runes.take(240))}';
    }
    return 'HTTP $code';
  }
}
