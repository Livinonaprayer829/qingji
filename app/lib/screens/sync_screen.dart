import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../providers.dart';
import '../repository.dart';
import 'auth_screen.dart';

class SyncScreen extends ConsumerStatefulWidget {
  const SyncScreen({super.key});
  @override
  ConsumerState<SyncScreen> createState() => _SyncScreenState();
}

class _SyncScreenState extends ConsumerState<SyncScreen> {
  AppData? _cloud;
  bool _loading = false;

  /// 最近一次同步的错误原文（常驻显示，方便截图定位；不做"一闪就没"的 toast）
  String? _err;

  /// 每 2 秒刷新一次"自动同步状态"那一行
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 2), (_) {
      if (mounted) setState(() {});
    });
    _err = ref.read(appDataProvider.notifier).lastSyncError;
    _loadCloud();
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  bool get _signedIn => Supabase.instance.client.auth.currentSession != null;

  Future<void> _loadCloud() async {
    if (!_signedIn) return;
    setState(() => _loading = true);
    final cloud = await ref.read(repositoryProvider).fetchCloud();
    if (mounted) {
      setState(() {
        _cloud = cloud;
        _loading = false;
      });
    }
  }

  void _toast(String s) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(s)));
  }

  Future<bool?> _confirm(String title, String msg) async {
    return showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(title),
        content: Text(msg),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确定')),
        ],
      ),
    );
  }

  Future<void> _incremental() async {
    setState(() => _loading = true);
    try {
      final notifier = ref.read(appDataProvider.notifier);
      await notifier.syncIncremental();
      await _loadCloud();
      if (!mounted) return;

      final pushErr = notifier.lastPushError;
      final loansErr = notifier.lastLoansError;
      final localCount = ref.read(appDataProvider).transactions.length;

      if (pushErr != null) {
        // 本地已经拿到数据了，只是没推上云 —— 把真实原因说清楚
        setState(() => _err = pushErr);
        _toast('本地已更新（$localCount 条），但上传云端失败：$pushErr');
      } else if (loansErr != null) {
        final missing =
            loansErr.contains('does not exist') || loansErr.contains('relation');
        setState(() => _err = loansErr);
        _toast(missing
            ? '记账已同步;借还失败:云端 loans 表未创建,请在 Supabase 执行建表 SQL'
            : '记账已同步;借还失败: $loansErr');
      } else {
        setState(() => _err = null);
        _toast('同步完成（本地 $localCount 条）');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _err = e.toString());
        _toast('同步失败: $e');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _forceUpload() async {
    final ok = await _confirm(
        '强制覆盖上传', '将本机的所有数据全量推送到云端(覆盖云端同 id 的记录)。继续?');
    if (ok != true) return;
    setState(() => _loading = true);
    try {
      await ref.read(appDataProvider.notifier).forceUpload();
      await _loadCloud();
      if (mounted) _toast('已覆盖上传');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _download() async {
    final ok =
        await _confirm('从云端下载', '将丢弃本地未同步的数据,以云端为准。确定?');
    if (ok != true) return;
    setState(() => _loading = true);
    try {
      await ref.read(appDataProvider.notifier).downloadFromCloud();
      if (mounted) _toast('已从云端下载');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _signOut() async {
    final ok = await _confirm('退出登录',
        '退出后本地数据保留,可在离线模式下继续使用,或重新登录合并。');
    if (ok != true) return;
    await ref.read(appDataProvider.notifier).signOut();
    if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    final session = Supabase.instance.client.auth.currentSession;
    final data = ref.watch(appDataProvider);
    final signedIn = session != null;
    final localCount = data.transactions.length;
    final cloudCount = _cloud?.transactions.length ?? (signedIn ? -1 : 0);

    const accent = Color(0xFF66FFCC);
    const cardBg = Color(0xFF12332A);
    const danger = Color(0xFFE3A0FF);

    return Scaffold(
      appBar: AppBar(title: const Text('数据 · 同步')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            color: cardBg,
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16)),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    Icon(signedIn ? Icons.cloud : Icons.cloud_off,
                        color: signedIn ? accent : Colors.grey, size: 32),
                    const SizedBox(width: 12),
                    Text(signedIn ? '已连接云端' : '未登录',
                        style: const TextStyle(
                            fontSize: 18,
                            color: Colors.white,
                            fontWeight: FontWeight.w600)),
                    const Spacer(),
                    if (signedIn)
                      const Chip(
                        label: Text('空闲'),
                        backgroundColor: Colors.white24,
                        labelStyle: TextStyle(color: Colors.white),
                      ),
                  ]),
                  if (signedIn)
                    Padding(
                      padding: const EdgeInsets.only(top: 6, left: 44),
                      child: Text(session.user.email ?? '',
                          style: const TextStyle(color: Colors.white70)),
                    ),
                  const SizedBox(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('本地 $localCount 条记录',
                          style: const TextStyle(color: Colors.white)),
                      Text(signedIn ? '云端 $cloudCount 条' : '云端 - 条',
                          style: const TextStyle(color: Colors.white)),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                        color: Colors.white12,
                        borderRadius: BorderRadius.circular(10)),
                    child: Row(children: [
                      Icon(Icons.sync, color: accent),
                      const SizedBox(width: 8),
                      const Expanded(
                          child: Text(
                              '修改记录/设置/资料后会自动同步到云端(登录状态下)',
                              style: TextStyle(color: Colors.white))),
                    ]),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          if (signedIn) ...[
            ElevatedButton.icon(
              onPressed: _loading ? null : _incremental,
              icon: const Icon(Icons.sync),
              label: const Text('立即同步 (增量)'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF2F8F6F),
                foregroundColor: Colors.white,
                minimumSize: const Size(double.infinity, 52),
              ),
            ),
            const SizedBox(height: 10),
            OutlinedButton(
              onPressed: _loading ? null : _forceUpload,
              style: OutlinedButton.styleFrom(
                foregroundColor: danger,
                side: const BorderSide(color: Color(0xFF6E4A8E)),
                minimumSize: const Size(double.infinity, 52),
              ),
              child: const Text('强制覆盖上传'),
            ),
            const SizedBox(height: 10),
            OutlinedButton(
              onPressed: _loading ? null : _download,
              style: OutlinedButton.styleFrom(
                foregroundColor: danger,
                side: const BorderSide(color: Color(0xFF6E4A8E)),
                minimumSize: const Size(double.infinity, 52),
              ),
              child: const Text('从云端下载'),
            ),
            const SizedBox(height: 10),
            // 自动同步状态：实时通道有没有收到事件、上次自动同步多久前
            Builder(builder: (_) {
              final n = ref.read(appDataProvider.notifier);
              final last = n.lastAutoSyncAt;
              final ago = last == null
                  ? '尚未'
                  : '${DateTime.now().difference(last).inSeconds} 秒前';
              return Text(
                (n.realtimeConnected
                        ? '实时通道：已连接 · 收到变更 ${n.realtimeEventCount} 次'
                        : '实时通道：未连接（用 5 秒轮询兜底）') +
                    ' · 自动同步 $ago · 上次拉取 ${n.lastPullMs}ms/${n.lastPullRows} 条',
                style: TextStyle(
                  fontSize: 11.5,
                  color: n.realtimeConnected
                      ? const Color(0xFF2F8F6F)
                      : Colors.grey.shade600,
                ),
              );
            }),
            if (_err != null) ...[
              const SizedBox(height: 4),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF2F2),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFFCDD2)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '最近一次同步错误（可截图给阿行）',
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFFD32F2F)),
                    ),
                    const SizedBox(height: 4),
                    SelectableText(
                      _err!,
                      style: const TextStyle(
                          fontSize: 11.5, color: Color(0xFFB71C1C)),
                    ),
                  ],
                ),
              ),
            ],
            TextButton(
              onPressed: _loading ? null : _signOut,
              style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFFFF6B6B)),
              child: const Text('退出登录'),
            ),
          ] else ...[
            const SizedBox(height: 8),
            ElevatedButton(
              onPressed: _loading
                  ? null
                  : () async {
                      // 真正跳转到登录页(此前这里只做了 pop,点了像"没反应")
                      await Navigator.of(context).push(
                        MaterialPageRoute(
                            builder: (_) => const AuthScreen()),
                      );
                      // 从登录页返回后:刷新登录状态,已登录则重新拉取云端数据
                      if (!mounted) return;
                      setState(() {});
                      if (_signedIn) await _loadCloud();
                    },
              child: const Text('去登录'),
              style: ElevatedButton.styleFrom(
                  minimumSize: const Size(double.infinity, 52)),
            ),
          ],
        ],
      ),
    );
  }
}