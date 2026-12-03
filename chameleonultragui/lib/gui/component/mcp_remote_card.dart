// Remote MCP access card shown in Settings.
// Toggles the bundled cloudflared quick tunnel so external MCP clients can
// reach the embedded MCP server via a public https://*.trycloudflare.com URL.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:chameleonultragui/mcp/tunnel_service.dart';

class McpRemoteCard extends StatefulWidget {
  const McpRemoteCard({super.key});

  @override
  State<McpRemoteCard> createState() => _McpRemoteCardState();
}

class _McpRemoteCardState extends State<McpRemoteCard> {
  bool _expanded = false;

  Color _statusColor(TunnelState s) {
    switch (s) {
      case TunnelState.running:
        return Colors.green;
      case TunnelState.starting:
        return Colors.orange;
      case TunnelState.error:
        return Colors.red;
      default:
        return Colors.grey;
    }
  }

  String _statusText(TunnelState s) {
    switch (s) {
      case TunnelState.running:
        return '在线';
      case TunnelState.starting:
        return '连接中…';
      case TunnelState.error:
        return '连接失败';
      default:
        return '已关闭';
    }
  }

  void _copy(String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('MCP 地址已复制')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: TunnelService.instance,
      builder: (context, _) {
        final tunnel = TunnelService.instance;
        final colorScheme = Theme.of(context).colorScheme;
        final url = tunnel.url;

        return Card(
          elevation: 1,
          color: colorScheme.surfaceContainerHighest.withOpacity(0.4),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.cloud_outlined, color: colorScheme.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '远程访问 MCP',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '让外部设备在公网调用本机的 NFC 工具',
                            style: TextStyle(
                              fontSize: 11,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: _statusColor(tunnel.state).withOpacity(0.15),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _statusColor(tunnel.state),
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            _statusText(tunnel.state),
                            style: TextStyle(
                              fontSize: 11,
                              color: _statusColor(tunnel.state),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                FilledButton.icon(
                  onPressed: tunnel.isBusy ? null : () => tunnel.toggle(),
                  icon: Icon(tunnel.isRunning
                      ? Icons.power_off
                      : Icons.power_settings_new),
                  label: Text(tunnel.isRunning
                      ? '关闭隧道'
                      : (tunnel.isBusy ? '正在连接…' : '开启远程访问')),
                ),
                if (url != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: colorScheme.surface,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                          color: colorScheme.outlineVariant.withOpacity(0.5)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('MCP 端点 (SSE)',
                            style: TextStyle(
                                fontSize: 11, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 4),
                        Text('$url/sse',
                            style: const TextStyle(
                                fontSize: 12, fontFamily: 'monospace')),
                        const SizedBox(height: 4),
                        Text('同步 RPC: $url/rpc',
                            style: TextStyle(
                                fontSize: 11,
                                color: colorScheme.onSurfaceVariant)),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            TextButton.icon(
                              onPressed: () => _copy('$url/sse'),
                              icon: const Icon(Icons.copy, size: 16),
                              label: const Text('复制 SSE 地址'),
                            ),
                            TextButton.icon(
                              onPressed: () => launchUrl(Uri.parse(url)),
                              icon: const Icon(Icons.open_in_new, size: 16),
                              label: const Text('打开'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
                if (tunnel.state == TunnelState.error &&
                    tunnel.error != null) ...[
                  const SizedBox(height: 8),
                  Text(tunnel.error!,
                      style: const TextStyle(fontSize: 11, color: Colors.red)),
                  if (tunnel.log.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Container(
                      width: double.infinity,
                      constraints: const BoxConstraints(maxHeight: 140),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SingleChildScrollView(
                        child: Text(
                          tunnel.log,
                          style: const TextStyle(
                              fontSize: 10,
                              fontFamily: 'monospace',
                              color: Colors.greenAccent),
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => _copy(tunnel.log),
                      icon: const Icon(Icons.copy, size: 14),
                      label: const Text('复制日志'),
                    ),
                  ],
                ],
                const SizedBox(height: 6),
                InkWell(
                  onTap: () => setState(() => _expanded = !_expanded),
                  child: Row(
                    children: [
                      Text(
                        '使用说明',
                        style: TextStyle(
                            fontSize: 11, color: colorScheme.primary),
                      ),
                      Icon(
                        _expanded
                            ? Icons.expand_less
                            : Icons.expand_more,
                        size: 16,
                        color: colorScheme.primary,
                      ),
                    ],
                  ),
                ),
                if (_expanded)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '1. 确保设备已连接 Chameleon。\n'
                      '2. 点击「开启远程访问」，等待状态变为“在线”。\n'
                      '3. 复制 SSE 地址，在外部 MCP 客户端中填入该地址。\n'
                      '4. 隧道地址每次开启都会变化，关闭后失效。\n'
                      '5. 仅 arm64 设备支持内置隧道。',
                      style: TextStyle(
                          fontSize: 11,
                          height: 1.5,
                          color: colorScheme.onSurfaceVariant),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
