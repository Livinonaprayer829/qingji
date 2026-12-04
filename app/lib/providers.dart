import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'models.dart';
import 'repository.dart';

final repositoryProvider = Provider((ref) => DataRepository());

/// 用户是否选择了"离线模式"(未登录但进入主页)
final offlineModeProvider = StateProvider<bool>((ref) => false);

final appDataProvider =
    NotifierProvider<AppDataNotifier, AppData>(AppDataNotifier.new);

/// 全局默认记账账户(本地偏好,不参与云同步)。
/// 为空时记账页沿用原逻辑(取第一个账户)。
final defaultAccountProvider =
    NotifierProvider<DefaultAccountNotifier, String?>(
        DefaultAccountNotifier.new);

class DefaultAccountNotifier extends Notifier<String?> {
  @override
  String? build() {
    _load();
    return null;
  }

  Future<void> _load() async {
    final id = await ref.read(repositoryProvider).loadDefaultAccountId();
    if (id != null) state = id;
  }

  /// 设为默认账户;传 null 表示取消默认
  Future<void> setAccount(String? id) async {
    state = id;
    await ref.read(repositoryProvider).saveDefaultAccountId(id);
  }
}

class AppDataNotifier extends Notifier<AppData> {
  late final DataRepository _repo;
  bool _syncing = false;

  /// 本地数据是否已加载完成（loadLocal + 归一）
  /// ⚠️ 未完成时禁止同步：那时 state 是空的，会被误判成"新设备"而走全量拉取。
  bool _inited = false;

  /// 自动同步：前台每 5 秒拉一次增量（只拉不推，合并进本地）
  static const _pollInterval = Duration(seconds: 5);
  Timer? _pollTimer;
  bool _autoBusy = false;
  DateTime? _autoBusySince;
  bool _foreground = true;
  late final _LifeObserver _life;

  @override
  AppData build() {
    _repo = ref.read(repositoryProvider);
    // 让仓库在"同步写本地"前能拿到当前内存最新数据，
    // 避免用几十秒前的快照把刚记的一笔覆盖掉（本地 249 / 云端 250）
    _repo.currentLocal = () => state;
    _init();
    Supabase.instance.client.auth.onAuthStateChange.listen((data) {
      if (data.session == null) {
        _onSignedOut();
        return;
      }
      // 只在「真正登录 / 首次恢复会话」时做同步。
      final ev = data.event;
      if (ev == AuthChangeEvent.signedIn ||
          ev == AuthChangeEvent.initialSession) {
        // ⚠️ **必须等本地数据加载完**再同步。
        // `_init()` 是异步的，而 initialSession 事件几乎立刻触发；
        // 如果这时就同步，state 还是空的 → 被判定成"新设备" → 走 12 秒的全量拉取。
        // 这正是冷启动一直慢的根因。等 _init 完成后由它自己发起同步。
        if (!_inited) return;
        _syncFromCloud();
        _setupRealtime();
      }
    });

    // 前台轮询 + 回前台立刻拉一次；切后台停掉，避免耗电和无效请求
    _life = _LifeObserver((fg) {
      _foreground = fg;
      if (fg) {
        _startPolling();
        _autoPull();
      } else {
        _pollTimer?.cancel();
      }
    });
    WidgetsBinding.instance.addObserver(_life);
    _startPolling();
    ref.onDispose(() {
      _pollTimer?.cancel();
      _debounce?.cancel();
      try {
        _channel?.unsubscribe();
      } catch (_) {}
      WidgetsBinding.instance.removeObserver(_life);
    });

    return AppData.empty();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    if (!_foreground) return;
    // 轮询**固定 5 秒**：这是"最多 5 秒内同步"的保证。
    // （之前实时通道一"连上"就把轮询放宽到 30 秒，但通道连上 ≠ 事件能到，
    //   结果就是实测 20 多秒才同步——宁可多发几次增量请求，也不要这种不确定性。）
    _pollTimer = Timer.periodic(_pollInterval, (_) {
      _watchdog();
      _autoPull();
    });
  }

  // ---------------- Realtime 订阅（真·实时） ----------------
  RealtimeChannel? _channel;
  bool _realtimeOk = false;
  Timer? _debounce;

  /// 供同步页展示的运行时状态
  bool get realtimeConnected => _realtimeOk;
  int realtimeEventCount = 0;
  DateTime? lastAutoSyncAt;
  int get lastPullMs => _repo.lastPullMs;
  int get lastPullRows => _repo.lastPullRows;

  /// 订阅云端变更：任一表有变化 → 300ms 防抖后拉一次增量
  void _setupRealtime() {
    if (!_repo.isSignedIn || _channel != null) return;
    try {
      final ch = Supabase.instance.client.channel('qingji-sync');
      for (final table in const [
        'transactions',
        'accounts',
        'categories',
        'loans',
      ]) {
        ch.onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: table,
          callback: (_) => _schedulePull(),
        );
      }
      ch.subscribe((status, error) {
        final ok = status == RealtimeSubscribeStatus.subscribed;
        if (ok != _realtimeOk) {
          _realtimeOk = ok;
          _startPolling(); // 状态变化时重排轮询间隔
        }
        debugPrint('realtime: $status ${error ?? ''}');
      });
      _channel = ch;
    } catch (e) {
      debugPrint('realtime setup failed: $e');
    }
  }

  void _schedulePull() {
    realtimeEventCount++;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), _autoPull);
  }

  /// 本地数据里最大的 updatedAt —— 用作增量拉取的起点（游标还没存过时）
  DateTime? _maxUpdatedAt(AppData d) {
    DateTime? m;
    void take(DateTime t) {
      final cur = m;
      if (cur == null || t.isAfter(cur)) m = t;
    }

    for (final t in d.transactions) {
      take(t.updatedAt);
    }
    for (final l in d.loans) {
      take(l.updatedAt);
    }
    for (final a in d.accounts) {
      take(a.updatedAt);
    }
    for (final c in d.categories) {
      take(c.updatedAt);
    }
    return m;
  }

  /// 自动同步：拉增量 → 合并进本地（**不推送、不覆盖**）
  Future<void> _autoPull() async {
    // 注意：**不要**因为 _syncing（冷启动的全量同步）就跳过轮询。
    // 之前就是这里被 30 秒的初始化同步挡住，导致"新记录 40 秒才出现"。
    // 轮询本身是合并（幂等），和全量同步并发执行也不会有问题。
    if (_autoBusy) {
      debugPrint('[sync] skip busy=true');
      return;
    }
    if (!_repo.isSignedIn) return;
    _autoBusy = true;
    _autoBusySince = DateTime.now();
    // 每轮顺便把未成功送达云端的"删除标记"补推（批量、持久化队列）
    unawaited(_repo.flushPendingDeletions());
    final sw = Stopwatch()..start();
    try {
      // ⚠️ 硬超时：请求卡住时立刻放弃这一轮，绝不阻塞后续轮询
      final delta = await _repo
          .pullChangesIncremental(seedCursorFromLocal: _maxUpdatedAt(state))
          .timeout(const Duration(seconds: 8), onTimeout: () {
        debugPrint('[sync] pull TIMEOUT 8s, skip this round');
        return null;
      });
      if (delta == null) {
        debugPrint('[sync] pull null (${sw.elapsedMilliseconds}ms)');
        return;
      }
      final tomb = _repo.lastTombstonesAdded;
      final beforeTx = state.transactions.length;
      if (delta.isEmpty) {
        if (tomb == 0) {
          debugPrint('[sync] pull empty (${sw.elapsedMilliseconds}ms)');
          return;
        }
        // ⚠️ 只有"删除"发生时会走到这里：活数据是空的，但墓碑多了。
        // 之前这里直接 return，导致界面上的那条永远不消失。
        final cleaned = _repo.withoutDeleted(state);
        state = cleaned;
        await _repo.saveLocal(cleaned);
        debugPrint('[sync] applied DELETES=$tomb '
            'tx ${beforeTx}->${state.transactions.length} '
            '(${sw.elapsedMilliseconds}ms)');
        return;
      }

      // 增量当"云端一侧"合并：本地较新的记录保留，墓碑在这里生效
      var next = _repo.mergeWithCloud(state, delta);
      if (tomb > 0) next = _repo.withoutDeleted(next);
      state = next;
      await _repo.saveLocal(next);
      debugPrint('[sync] applied rows=${delta.transactions.length} del=$tomb '
          'tx $beforeTx->${state.transactions.length} '
          '(${sw.elapsedMilliseconds}ms)');
    } catch (e) {
      debugPrint('[sync] auto pull failed: $e');
    } finally {
      _autoBusy = false;
      lastAutoSyncAt = DateTime.now();
    }
  }

  /// 看门狗：如果某次拉取异常卡住（没有超时保护），强制解锁，避免后续轮询全被挡住
  void _watchdog() {
    final since = _autoBusySince;
    if (_autoBusy && since != null) {
      final held = DateTime.now().difference(since).inSeconds;
      if (held > 20) {
        debugPrint('[sync] WATCHDOG: busy held ${held}s, force unlock');
        _autoBusy = false;
        _autoBusySince = null;
      }
    }
  }

  Future<void> _init() async {
    state = await _repo.loadLocal();
    state = await _repo.migrateIdsToUuid(state);
    // 启动时只做本地归一，不推云端（那会逐条 POST，把启动拖成几十秒）
    state = await _repo.ensureBuiltInAccounts(state, pushToCloud: false);
    state = await _repo.ensureBuiltInCategories(state, pushToCloud: false);
    _inited = true;
    debugPrint('[sync] init done, local tx=${state.transactions.length}');
    if (_repo.isSignedIn) {
      // 修复历史遗留：把本地墓碑补推到云端（早期的批量删除可能没送达）
      unawaited(_repo.pushTombstonesToCloud());
      await _syncFromCloud();
      _setupRealtime();
    }
  }

  Future<void> _tryPush(Future<void> Function() fn) async {
    try {
      await fn();
    } catch (e) {
      // 自动同步失败只记录,不阻断本地流程;用户可在同步页看到手动同步的错误详情。
      debugPrint('auto sync push failed: $e');
    }
  }

  /// 退出登录:仅清掉离线模式标记与 session,本地数据保留(可在离线模式继续使用)
  Future<void> _onSignedOut() async {
    ref.read(offlineModeProvider.notifier).state = false;
    try {
      _channel?.unsubscribe();
    } catch (_) {}
    _channel = null;
    _realtimeOk = false;
    _startPolling();
  }

  /// 登录后从云端拉取;新用户云端为空则 seed 并上传。
  ///
  /// 关键:所有"补齐内置账户/分类 + 旧 id 归一"都必须**在赋值给 state 之前**做完。
  /// 之前是 `state = cloud;` 再补内置账户——而内置账户(支付宝-余额/花呗等)不在云端,
  /// 于是存在一个**短暂的空窗**:列表里这些账户会突然消失。如果这时正好打开它们的
  /// 账户详情页,就会渲染出"该账户已不存在"(返回再进又好了)。
  /// 现在合并成一次赋值,中间态不再暴露给 UI。
  ///
  /// 关键 2:**不要用云端快照整体覆盖本地**,而是按 `updatedAt` 双向合并。
  /// 否则会出现:刚记的一笔已经进 state 并写进本地,但推送还没落地;
  /// 此刻来一次同步 → 云端快照里没有这笔 → 本地被覆盖 → 这笔"消失"
  /// (同步页显示"本地 196 / 云端 197"),等下一次同步才回来。
  Future<void> _syncFromCloud() async {
    if (_syncing) return;
    if (!_inited) return; // 本地数据没加载完，不能判"是否新设备"
    _syncing = true;
    final sw = Stopwatch()..start();
    try {
      debugPrint('[sync] startup begin');
      final localEmpty = state.isEmpty;

      // ⚠️ 关键：**只有本地为空（新设备/重装）才做全量拉取**。
      // 实测 289 条全量跨境要 12.4 秒，而增量只要 1.5 秒 —— 冷启动做全量
      // 是"43 秒/8 秒"这类体感问题的真正大头。平时只需拉"比游标新的行"。
      AppData? cloud;
      AppData? delta;
      if (localEmpty) {
        cloud = await _repo.fetchCloud();
        if (cloud == null) return;
        debugPrint('[sync] startup fetched FULL tx=${cloud.transactions.length} '
            '(${sw.elapsedMilliseconds}ms)');
      } else {
        delta = await _repo
            .pullChangesIncremental(seedCursorFromLocal: _maxUpdatedAt(state))
            .timeout(const Duration(seconds: 10), onTimeout: () => null);
        debugPrint('[sync] startup fetched DELTA rows=${delta?.transactions.length} '
            '(${sw.elapsedMilliseconds}ms)');
      }

      // 全新账号 + 全新设备：造一份示例数据打底
      if (localEmpty && (cloud?.isEmpty ?? true)) {
        state = _repo.seed();
        await _repo.saveLocal(state);
        unawaited(_repo.pushAll(state));
        return;
      }

      // 合并（全量或增量都走同一条合并逻辑，幂等、不覆盖本地更新的记录）
      final incoming = cloud ?? delta;
      var next = state;
      if (incoming != null && !incoming.isEmpty) {
        next = _repo.mergeWithCloud(state, incoming);
        next = _repo.mergeWithCloud(state, next); // 兜住内存里刚写的记录
      }
      // 只有删除的增量：活数据为空但墓碑更新了，必须重新过滤一次
      if (_repo.lastTombstonesAdded > 0) next = _repo.withoutDeleted(next);

      // ① 先交给界面：万一后面的归一出错，也不会出现"本地 0 条"的空列表
      state = next;
      debugPrint('[sync] startup merged tx=${next.transactions.length} '
          '(${sw.elapsedMilliseconds}ms)');

      // ② 归一(旧 id/旧名)→ 补齐内置账户、内置分类
      //    ⚠️ 冷启动时**不做云端清理推送**：那会逐条 POST（每条 1.4 秒），
      //    把 _syncing 拖成几十秒，期间轮询全停。本地归一即可，云端清理交给
      //    之后的后台 pushAll（它只推差异）。
      try {
        next = await _repo.migrateIdsToUuid(next);
        next = await _repo.ensureBuiltInAccounts(next, pushToCloud: false);
        next = await _repo.ensureBuiltInCategories(next, pushToCloud: false);
      } catch (e) {
        debugPrint('sync normalize failed: $e');
      }

      next = _repo.mergeWithCloud(state, next);
      state = next;
      await _repo.saveLocal(state);
      lastSyncError = null;
      debugPrint('[sync] startup done (${sw.elapsedMilliseconds}ms)');

      // ③ 差量回推放到后台，不阻塞（只有全量那一次需要，平时写操作自己会推）
      if (cloud != null) {
        unawaited(() async {
          try {
            await _repo.pushAll(state, onlyDiffAgainst: cloud);
          } catch (e) {
            debugPrint('[sync] background push failed: $e');
          }
        }());
      }
    } catch (e) {
      // 登录后的自动同步失败：**不要静默**，把原文留在同步页
      lastSyncError = e.toString();
      debugPrint('login sync failed: $e');
    } finally {
      _syncing = false;
    }
  }

  /// 写入时刷新 updatedAt,用于 last-write-wins
  Txn _bump(Txn tx) => Txn(
        id: tx.id,
        amount: tx.amount,
        type: tx.type,
        categoryId: tx.categoryId,
        accountId: tx.accountId,
        date: tx.date,
        note: tx.note,
        updatedAt: DateTime.now(),
      );

  Future<void> addTx(Txn tx) async {
    final bumped = _bump(tx);
    state = state.copyWith(transactions: [...state.transactions, bumped]);
    await _repo.saveLocal(state);
    await _tryPush(() => _repo.pushTxn(bumped));
  }

  Future<void> updateTx(Txn tx) async {
    final bumped = _bump(tx);
    state = state.copyWith(
      transactions:
          state.transactions.map((e) => e.id == tx.id ? bumped : e).toList(),
    );
    await _repo.saveLocal(state);
    await _tryPush(() => _repo.pushTxn(bumped));
  }

  Future<void> deleteTx(String id) async {
    // 先记"墓碑"（本地持久化 + 云端 deleted_at）：这样即使另一台设备还留着这条，
    // 下次合并也不会把它并回来（删除优先，删了就不会复活）。
    await _repo.markTxnDeleted(id);
    state = state.copyWith(
      transactions: state.transactions.where((e) => e.id != id).toList(),
    );
    await _repo.saveLocal(state);
  }

  /// 写入时刷新 updatedAt,用于 last-write-wins
  Loan _bumpLoan(Loan l) => Loan(
        id: l.id,
        type: l.type,
        person: l.person,
        amount: l.amount,
        date: l.date,
        dueDate: l.dueDate,
        repaid: l.repaid,
        repaidDate: l.repaidDate,
        note: l.note,
        updatedAt: DateTime.now(),
      );

  Future<void> addLoan(Loan l) async {
    final bumped = _bumpLoan(l);
    state = state.copyWith(loans: [...state.loans, bumped]);
    await _repo.saveLocal(state);
    await _tryPush(() => _repo.pushLoan(bumped));
  }

  Future<void> updateLoan(Loan l) async {
    final bumped = _bumpLoan(l);
    state = state.copyWith(
      loans: state.loans.map((e) => e.id == l.id ? bumped : e).toList(),
    );
    await _repo.saveLocal(state);
    await _tryPush(() => _repo.pushLoan(bumped));
  }

  Future<void> deleteLoan(String id) async {
    await _repo.markLoanDeleted(id);
    state = state.copyWith(
      loans: state.loans.where((e) => e.id != id).toList(),
    );
    await _repo.saveLocal(state);
  }

  /// 增量双向同步:按 updatedAt 合并本地+云端,推送合并结果,写回本地
  Future<AppData?> syncIncremental() async {
    try {
      final merged = await _repo.syncIncremental(state);
      if (merged != null) state = merged;
      lastSyncError = null;
      return merged;
    } catch (e) {
      lastSyncError = e.toString();
      rethrow;
    }
  }

  /// 借还同步最近一次错误(用于同步页提示)。null 表示成功或尚未同步。
  String? get lastLoansError => _repo.lastLoansError;

  /// 最近一次"回推云端"的错误。null = 成功。
  /// 注意：即使它不为 null，本地数据也已经是最新合并结果（上传失败不影响本地）。
  String? get lastPushError => _repo.lastPushError;

  /// 最近一次同步流程本身的错误（拉取/合并/归一 任一步失败）。
  /// 会**常驻**显示在同步页，方便定位问题，不会像 Toast 一样一闪就没。
  String? lastSyncError;

  /// 强制覆盖上传:本地全量推云端
  Future<void> forceUpload() async => _repo.forceUpload(state);

  /// 从云端下载覆盖本地
  Future<void> downloadFromCloud() async {
    final cloud = await _repo.downloadFromCloud();
    if (cloud != null) state = cloud;
  }

  Future<void> signOut() async {
    await Supabase.instance.client.auth.signOut();
    // onAuthStateChange 触发后,_onSignedOut 自动清掉离线标记
  }
}

/// 监听 App 前后台切换：前台才轮询，回到前台立刻同步一次
class _LifeObserver extends WidgetsBindingObserver {
  final void Function(bool foreground) onChange;
  _LifeObserver(this.onChange);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        onChange(true);
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        onChange(false);
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
    }
  }
}