// Chameleon Ultra GUI - embedded MCP server
// Exposes the connected Chameleon device over the MCP 2024-11-05 protocol.
// Transport: SSE (/sse + /messages?sessionId=) and a synchronous /rpc endpoint
// for tunnels/proxies that buffer or block long-lived SSE streams.
//
// This file deliberately avoids importing main.dart to prevent a circular
// dependency. The caller injects two getters so the server can always read the
// CURRENT communicator (devices connect/disconnect at runtime).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chameleonultragui/bridge/chameleon.dart';
import 'package:chameleonultragui/mcp/mcp_tools.dart';

typedef CommunicatorGetter = ChameleonCommunicator? Function();
typedef ConnectionGetter = bool Function();

class McpServer {
  static final McpServer instance = McpServer._();
  McpServer._();

  static const String protocolVersion = '2024-11-05';
  final int port = 8788;

  HttpServer? _server;
  CommunicatorGetter? _getCommunicator;
  ConnectionGetter? _isConnected;

  /// sessionId -> open SSE response
  final Map<String, HttpResponse> _sseSessions = {};
  int _sessionCounter = 0;

  bool get isRunning => _server != null;

  void start({
    required CommunicatorGetter getCommunicator,
    required ConnectionGetter isConnected,
  }) async {
    _getCommunicator = getCommunicator;
    _isConnected = isConnected;
    if (_server != null) return;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
      _server!.listen(_onRequest, onError: (e) {});
    } catch (_) {
      _server = null;
    }
  }

  void stop() {
    _server?.close(force: true);
    _server = null;
    _sseSessions.clear();
  }

  // ---------------------------------------------------------------------------
  // HTTP routing
  // ---------------------------------------------------------------------------
  void _onRequest(HttpRequest req) {
    // CORS preflight / generic headers
    req.response.headers.add('Access-Control-Allow-Origin', '*');
    req.response.headers.add('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    req.response.headers.add('Access-Control-Allow-Headers', 'Content-Type');

    final path = req.uri.path;
    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      req.response.close();
      return;
    }
    if (path == '/health') {
      _sendJson(req.response, {
        'status': 'ok',
        'service': 'chameleon-mcp',
        'protocol': protocolVersion,
        'connected': _isConnected?.call() ?? false,
      });
      return;
    }
    if (path == '/sse' && req.method == 'GET') {
      _handleSse(req);
      return;
    }
    if (path == '/messages' && req.method == 'POST') {
      _handleMessages(req);
      return;
    }
    if (path == '/rpc' && req.method == 'POST') {
      _handleRpc(req);
      return;
    }
    req.response.statusCode = HttpStatus.notFound;
    req.response.write('Not found');
    req.response.close();
  }

  // ---------------------------------------------------------------------------
  // SSE transport
  // ---------------------------------------------------------------------------
  void _handleSse(HttpRequest req) {
    final resp = req.response;
    resp.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    resp.headers.add('Cache-Control', 'no-cache, no-transform');
    resp.headers.add('Connection', 'keep-alive');
    // Tell reverse proxies (nginx / Cloudflare Tunnel) not to buffer the stream,
    // otherwise the first `endpoint` event is held back until the connection
    // closes and clients time out waiting for it.
    resp.headers.add('X-Accel-Buffering', 'no');
    resp.bufferOutput = false;

    final sessionId = 's${++_sessionCounter}';
    _sseSessions[sessionId] = resp;

    // MCP 2024-11-05: first event tells the client where to POST messages.
    resp.writeln('event: endpoint');
    resp.writeln('data: /messages?sessionId=$sessionId');
    resp.writeln();
    // Force the headers + first event onto the wire immediately. Dart's
    // HttpClientResponse flushes on first write when bufferOutput is false,
    // but an explicit flush removes any doubt for streaming proxies.
    resp.flush();

    // Keepalive so the connection survives proxies; a failed write means the
    // client disconnected, so we drop the session.
    late final Timer timer;
    timer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (!_sseSessions.containsKey(sessionId)) {
        timer.cancel();
        return;
      }
      try {
        resp.writeln(': keepalive');
        resp.writeln();
      } catch (_) {
        timer.cancel();
        _sseSessions.remove(sessionId);
      }
    });
  }

  void _handleMessages(HttpRequest req) async {
    final sessionId = req.uri.queryParameters['sessionId'];
    final body = await utf8.decoder.bind(req).join();
    req.response.statusCode = HttpStatus.accepted;
    req.response.write('Accepted');
    req.response.close();

    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final result = await _dispatch(msg);
    if (result == null) return; // notification, no reply
    final resp = sessionId != null ? _sseSessions[sessionId] : null;
    if (resp == null) return;
    try {
      resp.writeln('event: message');
      resp.writeln('data: ${jsonEncode(result)}');
      resp.writeln();
    } catch (_) {
      _sseSessions.remove(sessionId);
    }
  }

  // ---------------------------------------------------------------------------
  // Synchronous /rpc endpoint (tunnel friendly)
  // ---------------------------------------------------------------------------
  void _handleRpc(HttpRequest req) async {
    final body = await utf8.decoder.bind(req).join();
    Map<String, dynamic> result;
    try {
      final msg = jsonDecode(body) as Map<String, dynamic>;
      result = await _dispatch(msg) ?? {
        'jsonrpc': '2.0',
        'id': msg['id'],
        'result': null,
      };
    } catch (e) {
      result = {'jsonrpc': '2.0', 'id': null, 'error': {'code': -32700, 'message': e.toString()}};
    }
    _sendJson(req.response, result);
  }

  void _sendJson(HttpResponse resp, Object value) {
    final data = utf8.encode(jsonEncode(value));
    resp.headers.contentType = ContentType.json;
    resp.headers.contentLength = data.length;
    resp.add(data);
    resp.close();
  }

  // ---------------------------------------------------------------------------
  // JSON-RPC dispatch
  // ---------------------------------------------------------------------------
  Future<Map<String, dynamic>?> _dispatch(Map<String, dynamic> msg) async {
    final method = msg['method'] as String?;
    final id = msg['id'];
    final isNotification = id == null;

    Map<String, dynamic> result;
    switch (method) {
      case 'initialize':
        result = {
          'protocolVersion': protocolVersion,
          'capabilities': {'tools': {'listChanged': false}},
          'serverInfo': {'name': 'chameleon-mcp', 'version': '1.0.0'},
        };
        break;
      case 'ping':
        result = {};
        break;
      case 'tools/list':
        result = {'tools': _toolsList()};
        break;
      case 'tools/call':
        final params = (msg['params'] ?? {}) as Map<String, dynamic>;
        final name = params['name'] as String? ?? '';
        final args = (params['arguments'] ?? {}) as Map<String, dynamic>;
        result = await _callTool(name, args);
        break;
      default:
        if (isNotification) return null;
        return {
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': -32601, 'message': 'Method not found: $method'},
        };
    }
    if (isNotification) return null;
    return {'jsonrpc': '2.0', 'id': id, 'result': result};
  }

  // ---------------------------------------------------------------------------
  // Tools
  // ---------------------------------------------------------------------------
  // ---- Full tool surface delegated to generated mcp_tools.dart -----------
  List<Map<String, dynamic>> _toolsList() => McpTools.instance.list();

  Future<Map<String, dynamic>> _callTool(String name, Map<String, dynamic> args) async {
    if (name == 'get_connection_status') {
      return {
        'content': [
          {'type': 'text', 'text': '{"connected": ${_isConnected?.call() ?? false}}'}
        ],
        'isError': false,
      };
    }
    final comm = _getCommunicator?.call();
    if (comm == null) {
      return {
        'content': [
          {'type': 'text', 'text': 'No Chameleon device connected. Connect a device in the app first.'}
        ],
        'isError': true,
      };
    }
    return McpTools.instance.call(name, args, comm);
  }
}
