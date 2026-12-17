import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class GithubReleaseResponse {
  const GithubReleaseResponse({
    required this.statusCode,
    required this.bytes,
    this.etag,
    this.fromCache = false,
    this.rateLimited = false,
    this.retryAfterSeconds,
  });

  final int statusCode;
  final Uint8List bytes;
  final String? etag;
  final bool fromCache;
  final bool rateLimited;
  final int? retryAfterSeconds;

  String get bodyText => utf8.decode(bytes);
}

class GithubReleaseHttpClient {
  GithubReleaseHttpClient({
    HttpClient Function()? clientFactory,
    this.connectTimeout = const Duration(seconds: 15),
    this.readTimeout = const Duration(seconds: 30),
    this.maxBytes = 4 * 1024 * 1024,
    this.maxRedirects = 5,
    this.maxCacheEntries = 64,
  }) : _clientFactory = clientFactory ?? HttpClient.new;

  final HttpClient Function() _clientFactory;
  final Duration connectTimeout;
  final Duration readTimeout;
  final int maxBytes;
  final int maxRedirects;
  final int maxCacheEntries;

  final _cache = <String, ({String etag, Uint8List bytes})>{};
  final _inFlight = <String, Future<GithubReleaseResponse>>{};

  static bool isLoopbackHost(String host) =>
      host == '127.0.0.1' || host == 'localhost' || host == '::1';

  static String rateLimitMessage(int statusCode, int? retryAfterSeconds) =>
      'GitHub 请求受限或触发限流（HTTP $statusCode）'
      '${retryAfterSeconds == null ? '' : '，请约 $retryAfterSeconds 秒后重试'}';

  Future<GithubReleaseResponse> get(
    Uri uri, {
    required String accept,
    required String userAgent,
    bool useCache = true,
  }) async {
    final key = '$accept\n$uri';
    final existing = _inFlight[key];
    if (existing != null) return existing;
    final future = _fetch(
      uri,
      accept: accept,
      userAgent: userAgent,
      useCache: useCache,
    );
    _inFlight[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[key], future)) {
        unawaited(_inFlight.remove(key));
      }
    }
  }

  Future<GithubReleaseResponse> _fetch(
    Uri uri, {
    required String accept,
    required String userAgent,
    required bool useCache,
  }) async {
    final cacheKey = '$accept\n$uri';
    final cached = useCache ? _cache[cacheKey] : null;
    final client = _clientFactory()..connectionTimeout = connectTimeout;
    try {
      var current = uri;
      for (var hop = 0; hop <= maxRedirects; hop++) {
        HttpClientRequest? request;
        try {
          request = await client.getUrl(current).timeout(connectTimeout);
          request.followRedirects = false;
          request.headers.set(HttpHeaders.acceptHeader, accept);
          request.headers.set(HttpHeaders.userAgentHeader, userAgent);
          if (cached != null && hop == 0) {
            request.headers.set(HttpHeaders.ifNoneMatchHeader, cached.etag);
          }
          final response = await request.close().timeout(connectTimeout);
          if (_isRedirect(response.statusCode)) {
            if (hop == maxRedirects) {
              throw const HttpException('重定向次数过多');
            }
            final location = response.headers.value(HttpHeaders.locationHeader);
            if (location == null || location.isEmpty) {
              throw const HttpException('重定向缺少目标地址');
            }
            final next = current.resolve(location);
            if (next.scheme != 'https' && next.scheme != 'http') {
              throw const HttpException('不支持的重定向协议');
            }
            if (current.scheme == 'https' && next.scheme != 'https') {
              throw const HttpException('禁止从 HTTPS 降级重定向到 HTTP');
            }
            await response
                .drain<void>()
                .timeout(const Duration(seconds: 2), onTimeout: () {})
                .catchError((_) {});
            current = next;
            continue;
          }
          if (response.statusCode == HttpStatus.notModified && cached != null) {
            await response
                .drain<void>()
                .timeout(const Duration(seconds: 2), onTimeout: () {})
                .catchError((_) {});
            return GithubReleaseResponse(
              statusCode: HttpStatus.ok,
              bytes: cached.bytes,
              etag: cached.etag,
              fromCache: true,
            );
          }
          final builder = BytesBuilder(copy: false);
          await for (final chunk in response.timeout(readTimeout)) {
            if (builder.length + chunk.length > maxBytes) {
              request.abort();
              throw const FormatException('GitHub 响应过大');
            }
            builder.add(chunk);
          }
          final bytes = builder.takeBytes();
          final etag = response.headers.value(HttpHeaders.etagHeader);
          final rateLimited =
              response.statusCode == HttpStatus.tooManyRequests ||
              response.statusCode == HttpStatus.forbidden;
          final retryAfter = int.tryParse(
            response.headers.value(HttpHeaders.retryAfterHeader) ?? '',
          );
          if (useCache &&
              response.statusCode == HttpStatus.ok &&
              etag != null &&
              etag.isNotEmpty) {
            _cache.remove(cacheKey);
            _cache[cacheKey] = (etag: etag, bytes: bytes);
            while (_cache.length > maxCacheEntries) {
              _cache.remove(_cache.keys.first);
            }
          }
          return GithubReleaseResponse(
            statusCode: response.statusCode,
            bytes: bytes,
            etag: etag,
            rateLimited: rateLimited,
            retryAfterSeconds: retryAfter,
          );
        } on TimeoutException {
          request?.abort();
          rethrow;
        }
      }
      throw const HttpException('重定向次数过多');
    } finally {
      client.close(force: true);
    }
  }

  static bool _isRedirect(int statusCode) =>
      statusCode == HttpStatus.movedPermanently ||
      statusCode == HttpStatus.found ||
      statusCode == HttpStatus.seeOther ||
      statusCode == HttpStatus.temporaryRedirect ||
      statusCode == HttpStatus.permanentRedirect;
}
