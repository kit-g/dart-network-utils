import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

typedef Json = Map<String, dynamic>;
typedef Response = (Json, int);

/// Mixin providing HTTP request methods (GET, POST, PUT, PATCH, DELETE) and utilities
/// for sending and handling API requests.
///
/// This mixin is meant to be used with classes that define an `API gateway`
/// and set `default headers`. It uses the `http` package for performing HTTP
/// requests and provides a response processing mechanism.
///
/// Classes mixing in `Requests` must implement:
/// - [gateway]: The API base URL.
/// - [defaultHeaders]: Optional headers to include in each request.
///
/// Features:
/// - Automatic processing of HTTP responses.
/// - Logging of successful and failed requests.
/// - Support for JSON payloads and query parameters for GET, POST, PUT, PATCH, and DELETE.
///
/// Typical usage involves overriding the [gateway] and [defaultHeaders] properties.
///
/// ```dart
/// class MyApiClient with Requests {
///   @override
///   String get gateway => 'api.example.com';
///
///   @override
///   Map<String, String>? get defaultHeaders => {
///     'Authorization': 'Bearer <your_token_here>',
///     'Content-Type': 'application/json',
///   };
/// }
///
/// void main() async {
///   final client = MyApiClient();
///
///   try {
///     // Sending a GET request
///     final response = await client.get('/endpoint');
///     print('Response Data: ${response.$1}, Status Code: ${response.$2}');
///   } catch (e) {
///     print('Error: $e');
///   }
/// }
/// ```
abstract mixin class Requests {
  /// HTTP client to use for making requests.
  http.Client? get client;

  /// API domain with no prefix, e.g.: api.example.com
  String get gateway;

  /// headers to be included in every request
  Map<String, String>? get defaultHeaders;

  /// a callback to be invoked on Upgrade Required rejection, usually HTTP code 426
  Response Function(Json)? onUpgradeRequired;

  /// a callback to be invoked on Unauthorized rejection, usually HTTP code 401
  Response Function(Json)? onUnauthorized;

  /// Whether every failed response is thrown as a [NetworkException] (or as
  /// what [failure] turns it into), so a value returned always means the
  /// request succeeded.
  ///
  /// On, a non-2xx is thrown with the server's status, verb and path, and its
  /// body when that is a JSON object; an HTML or plain-text error page, or a
  /// 2xx whose body can't be read, is thrown without one, so no body reaches
  /// a message. A 401 or 426 goes to [onUnauthorized] or [onUpgradeRequired]
  /// first, whatever its body, with `{}` when it is not a JSON object; the
  /// failure is thrown unless the callback answers with a 2xx.
  ///
  /// Off by default: failures come back as `(json, status)` records for the
  /// caller to decide on, as they always have.
  bool get throwsOnFailure => false;

  /// What a [NetworkException] is thrown as: [exception] itself by default.
  ///
  /// Every [NetworkException] the library throws goes through here: a failed
  /// status (after the 401 or 426 callback has run and not answered with a
  /// 2xx), an error page that isn't JSON, and a 2xx that can't be read. That is
  /// the whole failure path when [throwsOnFailure] is on, which is the mode
  /// this hook is for. Off, a JSON failure still comes back as a record and a
  /// page that isn't JSON still throws its `FormatException`, as they always
  /// have; only the failures thrown as a [NetworkException] reach it.
  ///
  /// Override it to throw a domain type instead (a named refusal, a forced
  /// upgrade) in one place, rather than catching around every call. What it
  /// returns is thrown where the failure happened, so the trace is the
  /// request's; return a new instance each time, since an [Error]'s
  /// `stackTrace` is set only on its first throw.
  ///
  /// The default retry policy (`retryableByDefault`) still judges a mapped
  /// failure by the [NetworkException] it came from (see [originOf]): a
  /// refusal turned into a domain type is not asked again, a 5xx is.
  Exception failure(NetworkException exception) => exception;

  /// How long a request may take before it is aborted: a server, or a
  /// half-open socket, that never answers would otherwise keep its caller
  /// waiting for good. Run out, the request is aborted (an `IOClient`
  /// closes its connection) and the call throws a [TimeoutException]; the
  /// retry after a reauthentication gets the same time of its own. The
  /// server may still have read it before the abort, so what is sent must
  /// be safe to send again.
  ///
  /// Sixty seconds by default. Override it for a client that needs another,
  /// or [Duration.zero] for none.
  Duration get requestTimeout => const Duration(seconds: 60);

  /// [method] on [url], sent as an [http.AbortableRequest] whose abort fires
  /// once [requestTimeout] runs out, through [client] or a client of its own
  /// for this request alone.
  Future<http.Response> _send(String method, Uri url, {Map<String, String>? headers, String? body}) async {
    final limit = requestTimeout;
    final abort = Completer<void>();
    final timer = switch (limit > Duration.zero) {
      true => Timer(limit, abort.complete),
      false => null,
    };
    final request = http.AbortableRequest(method, url, abortTrigger: abort.future);
    request.headers.addAll({...?headers, ...?defaultHeaders});
    if (body != null) request.body = body;
    final sender = client ?? http.Client();
    try {
      return await http.Response.fromStream(await sender.send(request));
    } on http.RequestAbortedException {
      throw TimeoutException('$method ${url.path} gave no answer in $limit', limit);
    } finally {
      timer?.cancel();
      if (client == null) sender.close();
    }
  }

  /// Async callback to attempt reauthentication on 401.
  /// Return `true` if reauthentication succeeded and the request should be retried.
  Future<bool> Function()? onReauthenticate;

  final _logger = Logger('Requests');

  void _logSuccess(String? endpoint, int statusCode, String verb) {
    _logger.info('$verb on ${endpoint ?? "unknown endpoint"}: $statusCode');
  }

  void _logFailure(String? endpoint, int statusCode, String verb, {Json? body}) {
    final payload = switch (body) { Json j => 'with payload: $j', null => 'with no payload' };
    _logger.shout('$verb on ${endpoint ?? "unknown endpoint"}: $statusCode $payload');
  }

  Exception _mapped(NetworkException exception) {
    final mapped = failure(exception);
    if (!identical(mapped, exception)) _origins[mapped] = exception;
    return mapped;
  }

  static bool _isPositive(int statusCode) => 300 > statusCode && statusCode >= 200;

  Response _process(http.Response response, {bool allowRetry = true}) {
    final http.Response(:statusCode, body: r, :request) = response;
    final http.BaseRequest(:Uri url, :method) = request!;
    final path = url.path;

    // A blank body carries no JSON to decode — classify by status instead of
    // letting jsonDecode throw a FormatException. Covers an empty positive
    // response (e.g. 204) as well as an empty error body (e.g. a bare 401 from
    // a retry), which previously surfaced as a cryptic parse failure.
    if (r.trim().isEmpty) {
      if (_isPositive(statusCode)) {
        _logSuccess(path, statusCode, method);
        return ({}, statusCode);
      }
      return _failed(statusCode, method, path, null);
    }

    // decoded on its own, so that nothing a callback throws below is taken
    // for the body failing to parse
    final (Object? decoded, FormatException? malformed) = _decode(r);

    if (_isPositive(statusCode)) {
      return switch ((decoded, malformed)) {
        (Json json, _) => _succeeded(path, statusCode, method, json),
        // a parse failure at the very start of a positive response has
        // always been an empty success
        (_, FormatException(offset: null || 0)) => _succeeded(path, statusCode, method, {}),
        (_, FormatException e) when !throwsOnFailure => throw e,
        _ => _unreadable(statusCode, method, path),
      };
    }

    return switch ((decoded, malformed)) {
      (Json json, _) => _failed(statusCode, method, path, json),
      _ when throwsOnFailure => _failed(statusCode, method, path, null),
      // off, as it always was: a page that isn't JSON rethrows its parse
      // failure, and JSON that isn't an object is thrown without a body
      (_, FormatException e) => throw e,
      _ => _unreadable(statusCode, method, path),
    };
  }

  static (Object?, FormatException?) _decode(String body) {
    try {
      return (jsonDecode(body), null);
    } on FormatException catch (e) {
      return (null, e);
    }
  }

  Response _succeeded(String path, int statusCode, String method, Json json) {
    _logSuccess(path, statusCode, method);
    return (json, statusCode);
  }

  Never _unreadable(int statusCode, String method, String path) {
    _logFailure(path, statusCode, method);
    throw _mapped(NetworkException(statusCode: statusCode, method: method, path: path));
  }

  /// A failed response, [json] null when its body is not a JSON object.
  ///
  /// Off ([throwsOnFailure]), as it always was: one with no object is thrown,
  /// a 401 or 426 goes to its callback when one is set, and anything else
  /// comes back as a record. On: a 401 or 426 goes to its callback, and
  /// unless the callback answers with a 2xx the failure is thrown, with the
  /// server's own status and body.
  Response _failed(int statusCode, String method, String path, Json? json) {
    _logFailure(path, statusCode, method, body: json);
    final hook = switch (statusCode) {
      401 => onUnauthorized,
      426 => onUpgradeRequired,
      _ => null,
    };
    if (!throwsOnFailure) {
      return switch ((json, hook)) {
        (null, _) => throw _mapped(NetworkException(statusCode: statusCode, method: method, path: path)),
        (Json body, Response Function(Json) hook) => hook(body),
        (Json body, null) => (body, statusCode),
      };
    }
    if (hook != null) {
      final answer = hook(json ?? {});
      if (_isPositive(answer.$2)) return answer;
    }
    throw _mapped(NetworkException(statusCode: statusCode, body: json, method: method, path: path));
  }

  Future<Response> _processWithRetry(
    http.Response response,
    Future<http.Response> Function() retry,
  ) async {
    final statusCode = response.statusCode;

    // On 401, try reauthentication and retry once
    if (statusCode == 401 && onReauthenticate != null) {
      _logger.info('Reauthenticating');
      final success = await onReauthenticate!();
      if (success) {
        _logger.info('Reauthentication succeeded; retrying the original request');
        return _process(await retry(), allowRetry: false);
      }
      _logger.warning('Reauthentication failed');
    }

    return _process(response, allowRetry: false);
  }

  Future<Response> get(String endpoint, {Map<String, String>? headers, Map<String, dynamic>? query}) {
    final url = Uri.https(gateway, endpoint, query?.map(_cast));
    Future<http.Response> doRequest() => _send('GET', url, headers: headers);
    return doRequest().then((r) => _processWithRetry(r, doRequest));
  }

  Future<Response> post(String endpoint, {Map<String, String>? headers, Json? body, Map<String, dynamic>? query}) {
    final url = Uri.https(gateway, endpoint, query?.map(_cast));
    Future<http.Response> doRequest() => _send('POST', url, headers: headers, body: jsonEncode(body));
    return doRequest().then((r) => _processWithRetry(r, doRequest));
  }

  Future<Response> put(String endpoint, {Map<String, String>? headers, Json? body}) {
    final url = Uri.https(gateway, endpoint);
    Future<http.Response> doRequest() => _send('PUT', url, headers: headers, body: jsonEncode(body));
    return doRequest().then((r) => _processWithRetry(r, doRequest));
  }

  Future<Response> patch(String endpoint, {Map<String, String>? headers, Json? body}) {
    final url = Uri.https(gateway, endpoint);
    Future<http.Response> doRequest() => _send('PATCH', url, headers: headers, body: jsonEncode(body));
    return doRequest().then((r) => _processWithRetry(r, doRequest));
  }

  Future<Response> delete(String endpoint, {Map<String, String>? headers, Map<String, dynamic>? query}) {
    final url = Uri.https(gateway, endpoint, query?.map(_cast));
    Future<http.Response> doRequest() => _send('DELETE', url, headers: headers);
    return doRequest().then((r) => _processWithRetry(r, doRequest));
  }

  Future<Response> head(String endpoint, {Map<String, String>? headers, Map<String, dynamic>? query}) {
    final url = Uri.https(gateway, endpoint, query?.map(_cast));
    Future<http.Response> doRequest() => _send('HEAD', url, headers: headers);
    return doRequest().then((r) => _processWithRetry(r, doRequest));
  }
}

MapEntry<String, String> _cast(String k, dynamic v) => MapEntry(k, v.toString());

/// A response the server gave that is not a usable answer.
///
/// [toString] names the status, the verb and the endpoint, so a crash report
/// says which call failed and how — without it every report reads
/// "Instance of 'NetworkException'". The [body] is left out of it: an error
/// body can echo what the user sent. Path segments that look like
/// identifiers are templated for the same reason, and so that reports of one
/// endpoint group together.
class NetworkException implements Exception {
  final int statusCode;
  final Map? body;

  /// The HTTP verb, when the request is known.
  final String? method;

  /// The request path, when the request is known.
  final String? path;

  const NetworkException({
    required this.statusCode,
    this.body,
    this.method,
    this.path,
  });

  /// [path] with identifier-like segments replaced by `{id}`.
  String? get endpoint => switch (path) {
        String p => p.split('/').map((s) => _identifier.hasMatch(s) ? '{id}' : s).join('/'),
        null => null,
      };

  // UUIDs, Firebase uids, hex digests, numeric ids — anything long and
  // opaque, or all digits — and ISO-8601 dates and timestamps, which some
  // older ids are and which would put a time in a report's title: either
  // case of T and Z, a comma or dot before the fraction, an hour-only or
  // full offset, and DateTime.toString()'s space as it arrives encoded.
  // Readable route words are short and never digit-only.
  static final _identifier = RegExp(
    r'^(?:[0-9]+|[A-Za-z0-9_-]{20,}|[0-9a-fA-F-]{32,}'
    r'|\d{4}-\d{2}-\d{2}(?:(?:[Tt]|%20| )\d{2}(?::?\d{2}(?::?\d{2}(?:[.,]\d+)?)?)?(?:[Zz]|[+-]\d{2}(?::?\d{2})?)?)?)$',
  );

  /// Whether asking again could get a different answer: a timeout (408), a
  /// too-early (425), a throttle (429) or a server error (5xx). Anything else
  /// is the server's answer — a refusal, or a success it could not express —
  /// and repeating the request may repeat what it already did.
  bool get isTransient => switch (statusCode) {
        408 || 425 || 429 => true,
        _ => statusCode >= 500,
      };

  @override
  String toString() {
    final request = [method, endpoint].whereType<String>().join(' ');
    return switch (request) {
      '' => 'NetworkException($statusCode)',
      _ => 'NetworkException($statusCode $request)',
    };
  }
}

final _origins = Expando<NetworkException>('origin');

/// The [NetworkException] that [Requests.failure] turned [mapped] into, or
/// [mapped] itself when it is one; null for anything else.
NetworkException? originOf(Object mapped) {
  return switch (mapped) {
    NetworkException() => mapped,
    _ => _origins[mapped],
  };
}
