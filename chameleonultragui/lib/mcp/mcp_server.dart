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
import 'dart:typed_data';

import 'package:chameleonultragui/bridge/chameleon.dart';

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
  List<Map<String, dynamic>> _toolsList() => [
        _tool('get_connection_status', 'Check whether a Chameleon device is connected', {}),
        _tool('get_device_info', 'Get firmware version, device type (Ultra/Lite), chip ID and BLE address', {}),
        _tool('get_battery', 'Get battery voltage, percent and condition', {}),
        _tool('get_active_slot', 'Get the currently active slot index (0-7)', {}),
        _tool('get_slot_types', 'Get the card type configured for each of the 8 slots', {}),
        _tool('get_enabled_slots', 'Get the list of enabled slots', {}),
        _tool('get_slot_tag_names', 'Get the custom names of cards in each slot', {}),
        _tool('set_active_slot', 'Activate a slot (0-7) to emulate its card', {
          'slot': _num('Slot index 0-7', 0),
        }),
        _tool('get_reader_mode', 'Check if the device is in reader mode (vs emulator mode)', {}),
        _tool('set_reader_mode', 'Switch device between reader and emulator mode', {
          'reader_mode': _bool('true for reader mode, false for emulator mode'),
        }),
        _tool('scan_tag', 'Scan a 14.43a HF tag and return UID/ATQA/SAK/ATS', {}),
        _tool('read_em410x', 'Read an EM410X LF tag and return its ID', {}),
        _tool('get_emulator_id', 'Get the EM410X ID currently emulated', {}),
        _tool('set_emulator_id', 'Set the EM410X ID to emulate (hex string, e.g. deadbeef)', {
          'hex': _str('Hex ID bytes'),
        }),
        _tool('get_mf1_emulator_settings', 'Get Mifare Classic emulator settings', {}),
        _tool('get_mf1_emulator_block', 'Read Mifare Classic emulator block data', {
          'start_block': _num('Starting block', 0),
          'block_count': _num('Number of blocks', 1),
        }),
        _tool('get_mf1_anticoll', 'Get the Mifare Classic anti-collision data', {}),
      ];

  static Map<String, dynamic> _tool(String name, String desc, Map<String, dynamic> props) => {
        'name': name,
        'description': desc,
        'inputSchema': {
          'type': 'object',
          'properties': props,
          'required': props.keys.toList(),
        },
      };

  static Map<String, dynamic> _num(String desc, int def) => {
        'type': 'integer',
        'description': desc,
      };
  static Map<String, dynamic> _bool(String desc) => {
        'type': 'boolean',
        'description': desc,
      };
  static Map<String, dynamic> _str(String desc) => {
        'type': 'string',
        'description': desc,
      };

  static Map<String, dynamic> _ok(Object data) => {
        'content': [
          {'type': 'text', 'text': data is String ? data : jsonEncode(data)}
        ],
        'isError': false,
      };
  static Map<String, dynamic> _err(String message) => {
        'content': [
          {'type': 'text', 'text': message}
        ],
        'isError': true,
      };

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static List<int> _fromHex(String s) {
    final clean = s.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    final out = <int>[];
    for (int i = 0; i + 1 < clean.length; i += 2) {
      out.add(int.parse(clean.substring(i, i + 2), radix: 16));
    }
    return out;
  }

  static int _intArg(Map<String, dynamic> args, String key, [int def = 0]) {
    final v = args[key];
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? def;
    return def;
  }

  Future<Map<String, dynamic>> _callTool(String name, Map<String, dynamic> args) async {
    final connected = _isConnected?.call() ?? false;
    final comm = _getCommunicator?.call();
    if (name == 'get_connection_status') {
      return _ok({'connected': connected});
    }
    if (comm == null || !connected) {
      return _err('No Chameleon device connected. Connect a device in the app first.');
    }
    try {
      switch (name) {
        case 'get_device_info':
          final fw = await comm.getFirmwareVersion();
          final type = await comm.getDeviceType();
          String chip = '', ble = '';
          try { chip = await comm.getDeviceChipID(); } catch (_) {}
          try { ble = await comm.getDeviceBLEAddress(); } catch (_) {}
          return _ok({
            'device': type.toString().split('.').last,
            'firmware': fw.version,
            'legacy_protocol': fw.legacyProtocol,
            'chip_id': chip,
            'ble_address': ble,
          });
        case 'get_battery':
          final b = await comm.getBatteryCharge();
          return _ok({
            'percent': b.percent,
            'voltage': b.voltage,
            'condition': b.condition?.toString().split('.').last ?? 'unknown',
          });
        case 'get_active_slot':
          return _ok({'slot': await comm.getActiveSlot()});
        case 'get_slot_types':
          final types = await comm.getSlotTagTypes();
          return _ok({
            'slots': [
              for (int i = 0; i < types.length; i++)
                {'slot': i, 'hf': types[i].hf.toString().split('.').last, 'lf': types[i].lf.toString().split('.').last}
            ]
          });
        case 'get_enabled_slots':
          final slots = await comm.getEnabledSlots();
          return _ok({
            'slots': [
              for (int i = 0; i < slots.length; i++)
                {'slot': i, 'hf': slots[i].hf, 'lf': slots[i].lf}
            ]
          });
        case 'get_slot_tag_names':
          final names = await comm.getSlotTagNames();
          return _ok({
            'names': [
              for (int i = 0; i < names.length; i++)
                {'slot': i, 'hf': names[i].hf, 'lf': names[i].lf}
            ]
          });
        case 'set_active_slot':
          final slot = _intArg(args, 'slot');
          if (slot < 0 || slot > 7) return _err('slot must be 0-7');
          await comm.activateSlot(slot);
          return _ok({'activated_slot': slot});
        case 'get_reader_mode':
          return _ok({'reader_mode': await comm.isReaderDeviceMode()});
        case 'set_reader_mode':
          final rm = args['reader_mode'] == true || args['reader_mode'] == 'true';
          await comm.setReaderDeviceMode(rm);
          return _ok({'reader_mode': rm});
        case 'scan_tag':
          final card = await comm.scan14443aTag();
          if (card == null) return _ok({'tag': null});
          return _ok({
            'tag': {
              'uid': _hex(card.uid),
              'atqa': _hex(card.atqa),
              'sak': card.sak,
              'ats': _hex(card.ats),
            }
          });
        case 'read_em410x':
          final card = await comm.readEM410X();
          return _ok({'hex': card == null ? null : _hex(card.uid)});
        case 'get_emulator_id':
          return _ok({'hex': _hex(await comm.getEM410XEmulatorID())});
        case 'set_emulator_id':
          final hex = args['hex'] as String? ?? '';
          final bytes = _fromHex(hex);
          if (bytes.isEmpty) return _err('hex must contain at least one byte');
          await comm.setEM410XEmulatorID(Uint8List.fromList(bytes));
          return _ok({'set': true, 'hex': _hex(bytes)});
        case 'get_mf1_emulator_settings':
          final s = await comm.getMf1EmulatorSettings();
          return _ok({
            'detection_enabled': s.isDetectionEnabled,
            'gen1a': s.isGen1a,
            'gen2': s.isGen2,
            'anti_coll': s.isAntiColl,
            'write_mode': s.writeMode.toString().split('.').last,
          });
        case 'get_mf1_emulator_block':
          final start = _intArg(args, 'start_block', 0);
          final count = _intArg(args, 'block_count', 1);
          final data = await comm.mf1GetEmulatorBlock(start, count);
          return _ok({'hex': _hex(data)});
        case 'get_mf1_anticoll':
          final card = await comm.mf1GetAntiCollData();
          return _ok({'uid': _hex(card.uid), 'atqa': _hex(card.atqa), 'sak': card.sak});
        default:
          return _err('Unknown tool: $name');
      }
    } catch (e) {
      return _err('Tool $name failed: $e');
    }
  }
}
