import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

/// One answer from [UpdateServerModel].
class ModelReply {
  const ModelReply(
    this.statusCode, {
    this.headers = const <String, String>{},
    this.body = const <int>[],
  });

  final int statusCode;

  /// Keyed by lower-case header name.
  final Map<String, String> headers;
  final List<int> body;
}

/// A request the model took that was neither a check nor a download: a
/// report the client sent.
class ModelPost {
  const ModelPost(this.path, this.body);

  final String path;

  /// The JSON object that was sent, or an empty map when the body was
  /// not one.
  final Map<String, Object?> body;

  @override
  String toString() => '$path $body';
}

/// A stand-in for the update server, small enough to read in one sitting.
///
/// It answers the two requests an update check makes — the check itself and
/// the patch download — and models the per-device check limit: the first
/// check a device makes in a window is answered; a further one inside the
/// window is told it was rate-limited and how many seconds are left.
///
/// It can also stand aside: [scriptedReplies] answers a check with whatever
/// a test puts there, for the failures that reach a client in the server's
/// place, and [downloadStatus] makes a download fail.
///
/// The transport is not part of the model. [LoopbackUpdateServer] puts it
/// behind a real socket; [InProcessHttp] puts it behind `HttpOverrides`, so a
/// widget test can drive a whole update cycle on the test clock.
class UpdateServerModel {
  UpdateServerModel({
    DateTime Function()? now,
    this.window = const Duration(minutes: 10),
    this.limitPerDevice = true,
  }) : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  /// How long a device waits between answered checks.
  final Duration window;

  /// Off models a server with the limit disabled: every check is answered.
  bool limitPerDevice;

  /// Set to answer EVERY check as rate-limited, advertising this wait
  /// verbatim (an empty string advertises none). Models a server that keeps
  /// declining, or one whose advertised wait the client cannot use.
  String? declineAllAdvertising;

  /// Extra headers sent with an offer, keyed by lower-case name. Lets a
  /// test check that an offer is read as an offer whatever else the answer
  /// carries.
  Map<String, String> extraOfferHeaders = const <String, String>{};

  /// Replies sent to the next checks in place of the model's own — one
  /// each, in order — without the device's turn being used. For what a
  /// client can receive when a check fails on its way: a gateway's error, a
  /// body no update server would send. Recorded in [outcomes] as
  /// `scripted`.
  final List<ModelReply> scriptedReplies = <ModelReply>[];

  /// What reaches the client in place of the model's answer to the next
  /// checks — one each, in order. The model answers as it would have:
  /// the outcome is recorded and the device's turn is used. For an answer
  /// lost on its way back: a gateway's error for a check the server did
  /// take.
  final List<ModelReply> lostAnswerReplies = <ModelReply>[];

  /// What a patch download is answered with. Anything but 200 models a
  /// download that fails.
  int downloadStatus = HttpStatus.ok;

  /// Where the offer says the patch lives. Set by the transport.
  String baseUrl = '';

  /// The published patch, or null when there is nothing to offer.
  List<int>? patch = utf8.encode('model-patch-payload');
  String patchId = 'patch-1';

  /// Every check received, in order, and how each one was answered:
  /// `offer`, `no_patch`, `rate_limited` or `scripted`.
  final List<Uri> updateRequests = <Uri>[];
  final List<String> outcomes = <String>[];

  /// Patch downloads received.
  int patchRequests = 0;

  /// Everything else received, in order: the reports the client sent.
  final List<ModelPost> posts = <ModelPost>[];

  /// Set to park a response on the wire: the answer is decided when the
  /// request arrives (so a parked check has already used the device's turn)
  /// and sent once the completer completes.
  Completer<void>? holdUpdates;
  Completer<void>? holdPatch;

  final Map<String, DateTime> _lastAnswered = <String, DateTime>{};
  DateTime? _checkedEarlier;

  /// Models a check this device made before the app run under test — the
  /// app was closed and opened again, say — [ago] before now. The window
  /// that check opened is still running, so the first check of this run
  /// falls inside it.
  void deviceCheckedEarlier(Duration ago) =>
      _checkedEarlier = _now().subtract(ago);

  /// The counters as one line, so a failed expectation prints the whole
  /// picture rather than its first wrong number.
  String summary({required int installs}) =>
      'updates=${updateRequests.length} outcomes=$outcomes '
      'downloads=$patchRequests installs=$installs';

  Future<ModelReply> handle(
    String method,
    Uri uri, {
    List<int> body = const <int>[],
  }) async {
    if (uri.path.endsWith('/api/v1/updates')) return _check(uri);
    if (uri.path.endsWith('/patch')) {
      patchRequests++;
      await holdPatch?.future;
      if (downloadStatus != HttpStatus.ok) return ModelReply(downloadStatus);
      return ModelReply(HttpStatus.ok, body: patch ?? const <int>[]);
    }
    // Telemetry and anything else: recorded, accepted, nothing to say.
    posts.add(ModelPost(uri.path, _jsonObject(body)));
    return const ModelReply(HttpStatus.ok);
  }

  static Map<String, Object?> _jsonObject(List<int> body) {
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is Map<String, Object?>) return decoded;
    } catch (_) {}
    return const <String, Object?>{};
  }

  Future<ModelReply> _check(Uri uri) async {
    updateRequests.add(uri);
    final ModelReply reply;
    if (scriptedReplies.isNotEmpty) {
      outcomes.add('scripted');
      reply = scriptedReplies.removeAt(0);
    } else if (lostAnswerReplies.isNotEmpty) {
      _decide(uri);
      reply = lostAnswerReplies.removeAt(0);
    } else {
      reply = _decide(uri);
    }
    await holdUpdates?.future;
    return reply;
  }

  ModelReply _decide(Uri uri) {
    final declined = declineAllAdvertising;
    if (declined != null) {
      outcomes.add('rate_limited');
      return ModelReply(
        HttpStatus.noContent,
        headers: <String, String>{
          'x-codepush-status': 'rate_limited',
          if (declined.isNotEmpty) 'retry-after': declined,
        },
      );
    }
    if (limitPerDevice) {
      final device = uri.queryParameters['device_hash'] ?? '';
      final now = _now();
      final last = _lastAnswered[device] ?? _checkedEarlier;
      if (last != null && now.difference(last) < window) {
        outcomes.add('rate_limited');
        final left = window - now.difference(last);
        // Rounded up: waiting the advertised seconds must not land early.
        final seconds = (left.inMicroseconds + 999999) ~/ 1000000;
        return ModelReply(
          HttpStatus.noContent,
          headers: <String, String>{
            'x-codepush-status': 'rate_limited',
            'retry-after': '$seconds',
          },
        );
      }
      _lastAnswered[device] = now;
    }
    final bytes = patch;
    if (bytes == null) {
      outcomes.add('no_patch');
      return const ModelReply(
        HttpStatus.noContent,
        headers: <String, String>{'x-codepush-status': 'no_patch'},
      );
    }
    outcomes.add('offer');
    return ModelReply(
      HttpStatus.ok,
      headers: <String, String>{
        'content-type': 'application/json',
        ...extraOfferHeaders,
      },
      body: utf8.encode(jsonEncode(<String, Object?>{
        'patch_available': true,
        'patch_id': patchId,
        'patch_hash': sha256.convert(bytes).toString(),
        'patch_url': '$baseUrl/patch',
      })),
    );
  }
}

/// [UpdateServerModel] behind a real loopback socket.
class LoopbackUpdateServer {
  LoopbackUpdateServer._(this.model, this._http);

  static Future<LoopbackUpdateServer> start(UpdateServerModel model) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    model.baseUrl = 'http://127.0.0.1:${http.port}';
    http.listen((HttpRequest request) async {
      // A test may drop the client mid-answer; a write to a dead connection
      // must not fail the test zone.
      try {
        // A report carries a body; a check and a download carry none, and
        // are handed over as they arrive.
        final body = request.method == 'POST'
            ? await request
                .fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk))
            : const <int>[];
        final reply =
            await model.handle(request.method, request.uri, body: body);
        request.response.statusCode = reply.statusCode;
        reply.headers.forEach(request.response.headers.set);
        if (reply.body.isNotEmpty) request.response.add(reply.body);
        await request.response.close();
      } catch (_) {}
    });
    return LoopbackUpdateServer._(model, http);
  }

  final UpdateServerModel model;
  final HttpServer _http;

  String get url => model.baseUrl;

  Future<void> close() => _http.close(force: true);
}

/// [UpdateServerModel] behind `HttpOverrides`: every `HttpClient` the code
/// under test creates is answered in-process, with no socket.
///
/// A real socket makes no progress under a widget test's fake clock, and a
/// retry that is due in ten minutes cannot be waited for in real time;
/// in-process answers let the test advance the clock to the second.
class InProcessHttp extends HttpOverrides {
  InProcessHttp(this.model) {
    model.baseUrl = 'http://127.0.0.1:1';
  }

  final UpdateServerModel model;

  /// Set to park a request before it reaches the server. Completing it with
  /// an error models a connection that never got through: the request fails
  /// and the server never sees it.
  Completer<void>? holdConnection;

  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client(this);
}

class _Client implements HttpClient {
  _Client(this._http);

  final InProcessHttp _http;

  @override
  Duration? connectionTimeout;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) => _open('GET', url);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => _open('POST', url);

  Future<HttpClientRequest> _open(String method, Uri url) async {
    await _http.holdConnection?.future;
    return _Request(method, url, _http.model);
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request implements HttpClientRequest {
  _Request(this.method, this.uri, this._model);

  @override
  final String method;

  @override
  final Uri uri;

  final UpdateServerModel _model;

  @override
  final HttpHeaders headers = _Headers(const <String, String>{});

  @override
  int contentLength = -1;

  final List<int> _body = <int>[];

  @override
  void add(List<int> data) => _body.addAll(data);

  @override
  Future<HttpClientResponse> close() async =>
      _Response(await _model.handle(method, uri, body: _body));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(this._reply);

  final ModelReply _reply;

  @override
  int get statusCode => _reply.statusCode;

  @override
  int get contentLength => _reply.body.length;

  @override
  HttpHeaders get headers => _Headers(_reply.headers);

  /// An in-process answer cannot stall, so the client's stall guard has
  /// nothing to do here. It is bypassed rather than run because a stream
  /// built by `Stream.timeout` does not deliver its end inside a widget
  /// test's fake-clock zone: the read would wait for it for the rest of the
  /// test.
  @override
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>> sink)? onTimeout,
  }) =>
      this;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.fromIterable(<List<int>>[_reply.body]).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Headers implements HttpHeaders {
  _Headers(this._values);

  final Map<String, String> _values;

  @override
  List<String>? operator [](String name) {
    final value = _values[name.toLowerCase()];
    return value == null ? null : <String>[value];
  }

  @override
  String? value(String name) => _values[name.toLowerCase()];

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The engine side of the update flow, for a host test.
///
/// It supplies a patch directory, which is where the client keeps the device
/// id it sends with every check. An install leaves the patch file in that
/// directory, as the engine does: the client treats an offer as already
/// installed only while the file is there.
class FakeEngine {
  FakeEngine(this.patchDir);

  final Directory patchDir;

  /// Installs asked for, and installs completed.
  int installsStarted = 0;
  int installs = 0;
  int launchSuccessReports = 0;

  /// Rollbacks asked for — whether or not there was a patch to remove.
  int rollbacks = 0;

  /// Set to park an install inside the engine — past the client's last
  /// network step — until the completer completes.
  Completer<void>? holdInstall;

  /// Set to park a rollback inside the engine in the same way.
  Completer<void>? holdRollback;

  Future<Object?> handle(MethodCall call) async {
    switch (call.method) {
      case 'CodePush.getPatchDir':
        return patchDir.path;
      case 'CodePush.getEngineAbi':
        return 'abi';
      case 'CodePush.installPatch':
        installsStarted++;
        await holdInstall?.future;
        installs++;
        _patchFile.writeAsStringSync('x');
        return true;
      case 'CodePush.reportLaunchSuccess':
        launchSuccessReports++;
        return true;
      case 'CodePush.rollback':
        rollbacks++;
        await holdRollback?.future;
        // Answered as the client expects of an engine: true when a patch
        // was removed, false when there was none.
        final installed = _patchFile.existsSync();
        if (installed) _patchFile.deleteSync();
        return installed;
    }
    return null;
  }

  File get _patchFile => File('${patchDir.path}/patch.vmcode');
}
