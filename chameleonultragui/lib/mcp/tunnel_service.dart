// Cloudflare Quick Tunnel driver for the embedded MCP server.
//
// The phone sits behind NAT and has no public IP, so an external MCP client
// cannot reach the local HTTP server on port 8788. A cloudflared quick tunnel
// gives us a public https://<random>.trycloudflare.com URL that forwards back
// to 127.0.0.1:8788 -- no account, no server, no config required.
//
// Android 10+ (targetSdk >= 29) forbids exec() from an app's private data dir,
// but nativeLibraryDir (/data/app/.../lib/arm64) IS executable. So the static
// Go binary is shipped in jniLibs as `libcloudflared.so` and exec'd from there
// via a small MethodChannel that hands us the path.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum TunnelState { stopped, starting, running, error }

class TunnelService extends ChangeNotifier {
  static final TunnelService instance = TunnelService._();
  TunnelService._();

  static const MethodChannel _channel = MethodChannel('chameleon_mcp/tunnel');

  Process? _process;
  StreamSubscription? _outSub;
  StreamSubscription? _errSub;

  TunnelState _state = TunnelState.stopped;
  String? _url;
  String? _error;
  String _log = '';

  TunnelState get state => _state;
  String? get url => _url;
  String? get error => _error;
  String get log => _log;
  bool get isRunning => _state == TunnelState.running;
  bool get isBusy => _state == TunnelState.starting;
  int _retryCount = 0;
  static const int _maxRetries = 3;

  Future<String> _nativePath(String method) async {
    try {
      return await _channel.invokeMethod<String>(method) ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> start({int port = 8788, bool isRetry = false}) async {
    if (_process != null) return;
    if (!isRetry) _retryCount = 0;
    _setState(TunnelState.starting);
    _error = null;
    _url = null;
    _log = '';

    try {
      final libDir = await _nativePath('nativeLibraryDir');
      final filesDir = await _nativePath('filesDir');
      final exe = '$libDir/libcloudflared.so';

      if (libDir.isEmpty || !await File(exe).exists()) {
        throw 'cloudflared binary not found (arm64 only)';
      }

      // cloudflared wants a writable HOME for its cache; app private dir works.
      final writable = filesDir.isNotEmpty ? filesDir : '/data/local/tmp';

      // The bundled cloudflared is patched to read its DNS config from our own
      // app-private file instead of Android's /etc/resolv.conf (which points at
      // ::1/netd and is unreachable from a normal app sandbox). Write a real
      // public-resolver config there so SRV/edge discovery succeeds.
      final resolvPath = '/data/data/io.chameleon.ultra/files/resolv.conf';
      try {
        await File(resolvPath).writeAsString(
          'nameserver 223.5.5.5\n'
          'nameserver 119.29.29.29\n'
          'nameserver 1.1.1.1\n'
          'options timeout:2 attempts:3\n',
        );
      } catch (_) {
        // If the hardcoded path differs on this device, fall back to filesDir.
        try {
          await File('$writable/resolv.conf').writeAsString(
            'nameserver 223.5.5.5\nnameserver 119.29.29.29\n',
          );
        } catch (_) {}
      }

      final env = <String, String>{
        'HOME': writable,
        'TMPDIR': writable,
        'PATH': '/system/bin:/usr/bin:/bin',
      };

      // --protocol http2 avoids QUIC/UDP edge dialing, which is often blocked
      // or times out on mobile networks and in restricted environments.
      _process = await Process.start(
        exe,
        [
          'tunnel',
          '--no-autoupdate',
          '--protocol', 'http2',
          '--url', 'http://127.0.0.1:$port',
        ],
        environment: env,
        workingDirectory: writable,
      );

      final urlRe = RegExp(r'https://[a-zA-Z0-9-]+\.trycloudflare\.com');

      void consume(String line) {
        _appendLog(line);
        final m = urlRe.firstMatch(line);
        if (m != null && _url == null) {
          _url = m.group(0);
          _setState(TunnelState.running);
        }
        final low = line.toLowerCase();
        if (_url == null &&
            (low.contains('error') ||
                low.contains('failed') ||
                low.contains('fatal'))) {
          _error = line.length > 160 ? line.substring(0, 160) : line;
          _setState(TunnelState.error);
        }
      }

      final decoder = const Utf8Decoder();
      final splitter = const LineSplitter();
      _outSub = _process!.stdout
          .transform(decoder)
          .transform(splitter)
          .listen(consume);
      _errSub = _process!.stderr
          .transform(decoder)
          .transform(splitter)
          .listen(consume);

      _process!.exitCode.then((code) async {
        _outSub?.cancel();
        _errSub?.cancel();
        _outSub = null;
        _errSub = null;
        _process = null;
        _url = null;

        // 429 = Cloudflare rate-limited quick tunnel provisioning. Retry with
        // backoff instead of giving up -- it is usually transient.
        if (_log.contains('429') && _retryCount < _maxRetries) {
          _retryCount++;
          _error = 'Cloudflare 限流(429)，${_retryCount * 3}秒后重试…';
          _setState(TunnelState.starting);
          await Future.delayed(Duration(seconds: _retryCount * 3));
          if (_state == TunnelState.starting) {
            start(port: port, isRetry: true);
          }
          return;
        }

        // Prefer the last meaningful log line over a bare exit code.
        final lines = _log
            .split('\n')
            .where((l) => l.trim().isNotEmpty)
            .toList();
        _error = lines.isNotEmpty
            ? (lines.last.length > 160
                ? lines.last.substring(0, 160)
                : lines.last)
            : 'cloudflared exited with code $code';
        _setState(TunnelState.error);
      });
    } catch (e) {
      _process = null;
      _error = e.toString();
      _setState(TunnelState.error);
    }
  }

  void stop() {
    _process?.kill();
    _process = null;
    _url = null;
    _error = null;
    _outSub?.cancel();
    _errSub?.cancel();
    _outSub = null;
    _errSub = null;
    _setState(TunnelState.stopped);
  }

  void toggle() {
    if (_state == TunnelState.running || _state == TunnelState.starting) {
      stop();
    } else {
      start();
    }
  }

  void _appendLog(String line) {
    _log = '$line\n$_log';
    if (_log.length > 4000) _log = _log.substring(0, 4000);
    notifyListeners();
  }

  void _setState(TunnelState s) {
    _state = s;
    notifyListeners();
  }
}
