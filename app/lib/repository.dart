import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'models.dart';

final _uuid = Uuid();

final _uuidRegExp = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  caseSensitive: false,
);

bool isUuid(String s) => _uuidRegExp.hasMatch(s);

class AppData {
  final List<Account> accounts;
  final List<Category> categories;
  final List<Txn> transactions;
  final List<Loan> loans;

  AppData(
      {required this.accounts,
      required this.categories,
      required this.transactions,
      this.loans = const []});

  AppData.empty()
      : accounts = [],
        categories = [],
        transactions = [],
        loans = [];

  bool get isEmpty =>
      accounts.isEmpty &&
      categories.isEmpty &&
      transactions.isEmpty &&
      loans.isEmpty;

  AppData copyWith({
    List<Account>? accounts,
    List<Category>? categories,
    List<Txn>? transactions,
    List<Loan>? loans,
  }) =>
      AppData(
        accounts: accounts ?? this.accounts,
        categories: categories ?? this.categories,
        transactions: transactions ?? this.transactions,
        loans: loans ?? this.loans,
      );
}

class DataRepository {
  /// v2: 主键升级为 uuid 以对齐云端 schema(v1 的 a_cash 之类非 uuid 无法写入云端)
  static const _key = 'daka_data_v2';

  SupabaseClient get _sb => Supabase.instance.client;
  String? get userId => _sb.auth.currentUser?.id;
  bool get isSignedIn => userId != null;

  /// 借还同步最近一次的错误(用于 UI 提示)。
  /// 借还表可能尚未在 Supabase 创建,此前错误被静默吞掉,用户无从排查。
  String? lastLoansError;

  // ---------------- 删除墓碑（tombstone）----------------
  //
  // 合并是"并集"：A 删了一条，B 那边还在，B 一同步就会把它并回来（删除被撤销）。
  // 所以删除必须留个"这条已删除"的记录，且**保留一段时间**，让其他设备也能学到。
  // 规则：任一设备删除后，这条永远保持删除（删除优先，不再复活）。
  static const _tombstoneKey = 'deleted_ids_v1';
  static const _tombstoneTtlDays = 180;

  final Map<String, DateTime> _tombstones = {};
  bool _tombstonesLoaded = false;

  /// 云端"标记删除"失败的 id，下次同步重试（旧的按条重试方式，已被
  /// `flushPendingDeletions()` 的持久化批量队列取代）
  final Set<String> _pendingDeletionPush = {};

  /// 同名去重时被丢弃的账户/分类 id —— 需要在云端真删，
  /// 否则云端会一直残留这些垃圾行（界面虽已过滤，但每次同步都要重新过滤一遍）。
  final Set<String> _pendingAccountDeletes = {};
  final Set<String> _pendingCategoryDeletes = {};

  Future<void> _flushDedupDeletes() async {
    if (!isSignedIn) return;
    if (_pendingAccountDeletes.isEmpty && _pendingCategoryDeletes.isEmpty) return;

    final accIds = List<String>.from(_pendingAccountDeletes);
    final catIds = List<String>.from(_pendingCategoryDeletes);
    for (final id in accIds) {
      try {
        await _sb.from('accounts').delete().eq('id', id);
        _pendingAccountDeletes.remove(id);
      } catch (_) {}
    }
    for (final id in catIds) {
      try {
        await _sb.from('categories').delete().eq('id', id);
        _pendingCategoryDeletes.remove(id);
      } catch (_) {}
    }
  }

  // ---------------- 增量拉取游标（自动同步用） ----------------
  //
  // 定时轮询若每次全量拉（250+ 条），5 秒一次就是几十 MB/小时。
  // 这里只问"比游标更新的行"，没变化时几乎 0 数据。
  static const _cursorKey = 'sync_cursor_v2';
  DateTime? _syncCursor;
  bool _cursorLoaded = false;

  Future<void> _loadCursor() async {
    if (_cursorLoaded) return;
    _cursorLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _syncCursor = DateTime.tryParse(prefs.getString(_cursorKey) ?? '');
    } catch (_) {}
  }

  Future<void> _saveCursor(DateTime t) async {
    _syncCursor = t;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cursorKey, t.toUtc().toIso8601String());
    } catch (_) {}
  }

  /// 拉取"自上次同步以来有变化"的数据（自动同步用，**只拉不推**）。
  ///
  /// 返回的是**增量**，调用方必须用 `mergeWithCloud` 合并，不能直接覆盖本地。
  /// 网络错误/未登录返回 null；没有变化返回的 AppData 全为空列表。
  // 供同步页展示的指标
  int lastPullMs = 0;
  int lastPullRows = 0;
  DateTime? lastPullAt;

  /// [seedCursorFromLocal]：游标为空时用什么时间点作为起点。
  /// 冷启动应传"本地数据里最大的 updatedAt"——这样只需要拉比本地新的行，
  /// **不会退化成全量**（全量跨境 12 秒，增量只要 1.5 秒）。
  Future<AppData?> pullChangesIncremental({DateTime? seedCursorFromLocal}) async {
    if (!isSignedIn) return null;
    final sw = Stopwatch()..start();
    await _ensureTombstones();
    await _loadCursor();
    lastTombstonesAdded = 0;

    // 游标为空时**用本地最新数据的 updatedAt 作为起点**，而不是退化成全量：
    // 本地已经有的 289 条不需要再拉一遍（全量跨境 12 秒，增量只要 1.5 秒）。
    final since = _syncCursor ?? seedCursorFromLocal;
    // 往回多看 10 分钟：两端手机时钟未必完全同步，而写入的 updated_at 是**客户端时间**，
    // 时钟偏慢的那台写进来的行，用严格边界就会被漏掉（表现为"有时同步、有时不动"）。
    // 合并是幂等的，多拉几行无害。
    final from = since?.subtract(const Duration(minutes: 10));

    try {
      final isFull = from == null;
      final iso = from?.toUtc().toIso8601String() ?? '';
      debugPrint('[sync] pull mode=${isFull ? 'FULL' : 'DELTA'} '
          'cursor=${_syncCursor != null ? 'saved' : (seedCursorFromLocal != null ? 'seed' : 'none')}');

      // ⚠️ 四张表**并发**拉：串行时每次要过一遍反代，4 个往返就是 4 倍延迟
      // （实测这是"要 20 多秒"的主因之一）。
      Future<List> sel(String table) async {
        final base = _sb.from(table).select();
        final dynamic res =
            isFull ? await base : await base.gt('updated_at', iso);
        return res as List;
      }

      Future<List> selSafe(String table) async {
        try {
          return await sel(table);
        } catch (_) {
          return const []; // 例如 loans 表还没建
        }
      }

      final results = await Future.wait<List>([
        selSafe('accounts'),
        selSafe('categories'),
        selSafe('transactions'),
        selSafe('loans'),
      ]);
      final acc = results[0];
      final cat = results[1];
      final tx = results[2];
      final loan = results[3];

      DateTime? maxSeen;
      void seen(Object? raw) {
        final t = DateTime.tryParse((raw ?? '').toString());
        if (t == null) return;
        if (maxSeen == null || t.isAfter(maxSeen!)) maxSeen = t;
      }

      final liveTx = <Txn>[];
      for (final e in (tx as List)) {
        final m = Map<String, dynamic>.from(e as Map);
        seen(m['updated_at']);
        final id = (m['id'] ?? '').toString();
        if (m['deleted_at'] != null) {
          _markTombstone(id);
          continue;
        }
        if (id.isNotEmpty && isTombstoned(id)) continue;
        liveTx.add(Txn.fromCloud(m));
      }

      final liveLoans = <Loan>[];
      for (final e in (loan as List)) {
        final m = Map<String, dynamic>.from(e as Map);
        seen(m['updated_at']);
        final id = (m['id'] ?? '').toString();
        if (m['deleted_at'] != null) {
          _markTombstone(id);
          continue;
        }
        if (id.isNotEmpty && isTombstoned(id)) continue;
        liveLoans.add(Loan.fromCloud(m));
      }

      final accs = <Account>[];
      for (final e in (acc as List)) {
        final m = Map<String, dynamic>.from(e as Map);
        seen(m['updated_at']);
        accs.add(Account.fromCloud(m));
      }
      final cats = <Category>[];
      for (final e in (cat as List)) {
        final m = Map<String, dynamic>.from(e as Map);
        seen(m['updated_at']);
        cats.add(Category.fromCloud(m));
      }

      if (_tombstones.isNotEmpty) await _saveTombstones();
      final cursor = maxSeen;
      if (cursor != null) {
        await _saveCursor(cursor);
      } else if (isFull) {
        // 云端一条都没有也要留个起点，否则下次又判成"全量"
        await _saveCursor(DateTime.now());
      }

      lastPullMs = sw.elapsedMilliseconds;
      lastPullRows = liveTx.length + liveLoans.length + accs.length + cats.length;
      lastPullAt = DateTime.now();

      return AppData(
        accounts: accs,
        categories: cats,
        transactions: liveTx,
        loans: liveLoans,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _ensureTombstones() async {
    if (_tombstonesLoaded) return;
    _tombstonesLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_tombstoneKey);
      if (raw == null) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final cutoff = DateTime.now().subtract(const Duration(days: _tombstoneTtlDays));
      map.forEach((id, v) {
        final t = DateTime.tryParse(v.toString());
        if (t != null && t.isAfter(cutoff)) _tombstones[id] = t;
      });
    } catch (_) {}
  }

  Future<void> _saveTombstones() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _tombstoneKey,
        jsonEncode(_tombstones.map((k, v) => MapEntry(k, v.toIso8601String()))),
      );
    } catch (_) {}
  }

  bool isTombstoned(String id) => _tombstones.containsKey(id);

  /// 本轮拉取新识别出的"被删除"记录数。
  /// ⚠️ 只有删除发生时，拉回来的**活数据是空的**（全被墓碑过滤掉），
  /// 如果调用方只看 `delta.isEmpty` 就直接返回，界面永远不会刷新 ——
  /// 表现就是"另一台删了，这台还在"。
  int lastTombstonesAdded = 0;

  /// 按墓碑过滤掉已删除的记录（用于"只有删除"的增量场景）
  AppData withoutDeleted(AppData d) => d.copyWith(
        transactions: d.transactions.where((t) => !isTombstoned(t.id)).toList(),
        loans: d.loans.where((l) => !isTombstoned(l.id)).toList(),
      );

  void _markTombstone(String id) {
    if (id.isEmpty) return;
    if (!_tombstones.containsKey(id)) lastTombstonesAdded++;
    _tombstones[id] = DateTime.now();
  }

  Future<void> _addTombstone(String id) async {
    await _ensureTombstones();
    _tombstones[id] = DateTime.now();
    await _saveTombstones();
  }

  /// 记账：标记删除（本地墓碑 + 云端标 deleted_at）
  Future<void> markTxnDeleted(String id) async {
    await _addTombstone(id);
    await _enqueueDeletion(id, 'transactions');
  }

  /// 借还：标记删除
  Future<void> markLoanDeleted(String id) async {
    await _addTombstone(id);
    await _enqueueDeletion(id, 'loans');
  }

  // ---------------- 删除标记队列（持久化 + 批量重试） ----------------
  //
  // 为什么需要它：每条删除是一次 POST（跨境约 1.4 秒）。连着删很多条时，
  // 部分请求会失败（reset/超时）。如果只在内存里记着"待重试"，
  // App 一重启就丢 ⇒ 云端那些行还活着 ⇒ 别的设备永远看不到删除。
  static const _pendingDelKey = 'pending_delete_ids_v1';
  final Set<String> _pendingTxnDel = {};
  final Set<String> _pendingLoanDel = {};
  bool _pendingDelLoaded = false;

  Future<void> _loadPendingDels() async {
    if (_pendingDelLoaded) return;
    _pendingDelLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingDelKey);
      if (raw == null) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      for (final v in (map['txn'] as List? ?? [])) {
        _pendingTxnDel.add(v.toString());
      }
      for (final v in (map['loan'] as List? ?? [])) {
        _pendingLoanDel.add(v.toString());
      }
    } catch (_) {}
  }

  Future<void> _savePendingDels() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _pendingDelKey,
        jsonEncode({'txn': _pendingTxnDel.toList(), 'loan': _pendingLoanDel.toList()}),
      );
    } catch (_) {}
  }

  Future<void> _enqueueDeletion(String id, String table) async {
    await _loadPendingDels();
    if (table == 'loans') {
      _pendingLoanDel.add(id);
    } else {
      _pendingTxnDel.add(id);
    }
    await _savePendingDels();
    // 尽力立刻推一次（不 await，避免删一条要等 1.4 秒）
    unawaited(flushPendingDeletions());
  }

  /// 把队列里的删除标记**批量**推到云端（一次请求标记多条）。
  /// 由轮询每轮调用（队列为空时是空操作），保证失败后一定会被重试。
  Future<void> flushPendingDeletions() async {
    if (!isSignedIn) return;
    if (_flushingDels) return;
    _flushingDels = true;
    try {
      await _flushPendingDeletionsInner();
    } finally {
      _flushingDels = false;
    }
  }

  bool _flushingDels = false;

  Future<void> _flushPendingDeletionsInner() async {
    await _loadPendingDels();
    if (_pendingTxnDel.isEmpty && _pendingLoanDel.isEmpty) return;

    final now = DateTime.now().toUtc().toIso8601String();
    const chunk = 30;

    Future<void> flushOne(Set<String> pending, String table) async {
      final ids = pending.toList();
      for (var i = 0; i < ids.length; i += chunk) {
        final slice =
            ids.sublist(i, (i + chunk) > ids.length ? ids.length : i + chunk);
        try {
          await _sb
              .from(table)
              .update({'deleted_at': now})
              .inFilter('id', slice)
              .timeout(const Duration(seconds: 12));
          pending.removeAll(slice);
        } catch (e) {
          debugPrint('[sync] flush delete failed ($table, ${slice.length}): $e');
        }
      }
    }

    await flushOne(_pendingTxnDel, 'transactions');
    await flushOne(_pendingLoanDel, 'loans');
    await _savePendingDels();
    debugPrint('[sync] flush deletes done, remain='
        '${_pendingTxnDel.length + _pendingLoanDel.length}');
  }

  /// 把**本地已有的墓碑**批量补推到云端。
  ///
  /// 修复历史问题：早期版本的批量删除如果没成功送达云端，本地墓碑还在，
  /// 但云端那些行仍是"活着"的 ⇒ 其他设备永远看不到删除。
  /// 每次启动调用一次即可（幂等，已删除的行再标记一次无害）。
  Future<void> pushTombstonesToCloud() async {
    if (!isSignedIn) return;
    await _ensureTombstones();
    if (_tombstones.isEmpty) return;

    final ids = _tombstones.keys.toList();
    final now = DateTime.now().toUtc().toIso8601String();
    const chunk = 30;
    var ok = 0;
    for (var i = 0; i < ids.length; i += chunk) {
      final slice =
          ids.sublist(i, (i + chunk) > ids.length ? ids.length : i + chunk);
      for (final table in const ['transactions', 'loans']) {
        try {
          await _sb
              .from(table)
              .update({'deleted_at': now})
              .inFilter('id', slice)
              .timeout(const Duration(seconds: 12));
          ok++;
        } catch (e) {
          debugPrint('[sync] tombstone push failed ($table): $e');
        }
      }
    }
    debugPrint('[sync] tombstones pushed: ${ids.length} ids, $ok batches');
  }

  /// 兼容旧调用
  Future<void> _pushDeletionMark(String id, String table) async {
    await _enqueueDeletion(id, table);
  }

  // ---------------- 全局默认记账账户(本地偏好,不参与云同步) ----------------
  static const _keyDefaultAccount = 'default_account_id';

  Future<String?> loadDefaultAccountId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_keyDefaultAccount);
  }

  Future<void> saveDefaultAccountId(String? id) async {
    final prefs = await SharedPreferences.getInstance();
    if (id == null) {
      await prefs.remove(_keyDefaultAccount);
    } else {
      await prefs.setString(_keyDefaultAccount, id);
    }
  }

  // ---------------- 本地缓存 ----------------
  Future<AppData> loadLocal() async {
    await _ensureTombstones();
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return AppData.empty();
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return AppData(
        accounts: (map['accounts'] as List)
            .map((e) => Account.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList(),
        categories: (map['categories'] as List)
            .map((e) => Category.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList(),
        // 墓碑过滤：删过的东西即使还残留在本地文件里也不再显示
        transactions: (map['transactions'] as List)
            .map((e) => Txn.fromJson(Map<String, dynamic>.from(e as Map)))
            .where((t) => !isTombstoned(t.id))
            .toList(),
        loans: (map['loans'] as List? ?? [])
            .map((e) => Loan.fromJson(Map<String, dynamic>.from(e as Map)))
            .where((l) => !isTombstoned(l.id))
            .toList(),
      );
    } catch (_) {
      return AppData.empty();
    }
  }

  /// 写本地串行队列：记账 / 删除 / 同步 都可能写同一个文件，
  /// 不排队的话"同步用旧快照写盘"会把刚记的一笔覆盖掉（本地少一条）。
  Future<void> _saveChain = Future<void>.value();

  Future<void> saveLocal(AppData data) {
    final run = _saveChain.then((_) => _writeLocalFile(data));
    _saveChain = run.catchError((_) {}); // 链不能因一次失败断掉
    return run;
  }

  Future<void> _writeLocalFile(AppData data) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode({
        'accounts': data.accounts.map((e) => e.toJson()).toList(),
        'categories': data.categories.map((e) => e.toJson()).toList(),
        'transactions': data.transactions.map((e) => e.toJson()).toList(),
        'loans': data.loans.map((e) => e.toJson()).toList(),
      }),
    );
  }

  // ---------------- 本地数据迁移(v1 非 uuid 主键 → uuid) ----------------
  /// v1 遗留的 id 形如 a_cash、c_bank、t_1788608545705391 等,无法写入 Supabase 的 uuid 列。
  /// 该方法在加载本地数据后调用:
  /// 1. 内置账户/分类按名称对齐到固定 uuid(跨设备一致,避免重复)。
  /// 2. 自定义账户/分类/交易/借还的非 uuid id 重新生成 uuid。
  /// 3. 同步替换交易中的 accountId / categoryId 外键。
  /// 4. 将迁移后的数据写回本地。
  Future<AppData> migrateIdsToUuid(AppData data) async {
    // 名称 → 内置 id。除当前内置名外还包含**改名前的旧名**,
    // 这样老数据/云端里叫「支付宝-余额」的账户也会被归一成内置 id,
    // 不会和新的「支付宝（余额）」并存成两条、也不会留下对不上的 id。
    final builtInAccMap = {
      for (final a in builtInAccounts()) a.name: a.id,
      ..._accountNameAliases,
    };
    final builtInCatMap = {for (final c in builtInCategories()) c.name: c.id};

    final accMap = <String, String>{};
    final catMap = <String, String>{};
    var changed = false;

    // accounts
    final accounts = data.accounts.map((a) {
      String newId = a.id;
      if (builtInAccMap.containsKey(a.name)) {
        newId = builtInAccMap[a.name]!;
      } else if (!isUuid(a.id)) {
        newId = _uuid.v4();
      }
      if (newId != a.id) {
        accMap[a.id] = newId;
        changed = true;
      }
      return Account(
        id: newId,
        name: a.name,
        currency: a.currency,
        updatedAt: a.updatedAt,
      );
    }).toList();

    // categories
    final categories = data.categories.map((c) {
      String newId = c.id;
      if (builtInCatMap.containsKey(c.name)) {
        newId = builtInCatMap[c.name]!;
      } else if (!isUuid(c.id)) {
        newId = _uuid.v4();
      }
      if (newId != c.id) {
        catMap[c.id] = newId;
        changed = true;
      }
      return Category(
        id: newId,
        name: c.name,
        icon: c.icon,
        type: c.type,
        updatedAt: c.updatedAt,
      );
    }).toList();

    // transactions: update id and foreign keys
    final txns = data.transactions.map((t) {
      final newAccId = accMap[t.accountId] ?? t.accountId;
      final newCatId = catMap[t.categoryId] ?? t.categoryId;
      final newId = isUuid(t.id) ? t.id : _uuid.v4();
      if (newId != t.id || newAccId != t.accountId || newCatId != t.categoryId) {
        changed = true;
        return Txn(
          id: newId,
          amount: t.amount,
          type: t.type,
          categoryId: newCatId,
          accountId: newAccId,
          date: t.date,
          note: t.note,
          updatedAt: t.updatedAt,
        );
      }
      return t;
    }).toList();

    // loans
    final loans = data.loans.map((l) {
      if (isUuid(l.id)) return l;
      changed = true;
      return Loan(
        id: _uuid.v4(),
        type: l.type,
        person: l.person,
        amount: l.amount,
        date: l.date,
        dueDate: l.dueDate,
        repaid: l.repaid,
        repaidDate: l.repaidDate,
        note: l.note,
        updatedAt: l.updatedAt,
      );
    }).toList();

    if (!changed) return data;
    final migrated = AppData(
      accounts: accounts,
      categories: categories,
      transactions: txns,
      loans: loans,
    );
    await saveLocal(migrated);
    return migrated;
  }

  // ---------------- 内置项识别 ----------------
  /// 判断是否为内置账户(固定 uuid,各用户本地一致,不应上传云端,避免多用户 RLS 冲突)
  bool _isBuiltInAccount(String id) =>
      builtInAccounts().any((a) => a.id == id);

  /// 判断是否为内置分类(固定 uuid,各用户本地一致,不应上传云端,避免多用户 RLS 冲突)
  bool _isBuiltInCategory(String id) =>
      builtInCategories().any((c) => c.id == id);

  // ---------------- 云端读写 ----------------
  /// 从云端拉取当前用户全部数据(RLS 保证只能读到自己的)
  Future<AppData?> fetchCloud() async {
    if (!isSignedIn) return null;
    await _ensureTombstones();
    try {
      // ⚠️ 四张表**并发**拉：串行的话每张要过一个反代往返（约 1.4s），
      // 光这一项就是 5~6 秒，冷启动全卡在这。
      Future<List> selSafe(String table) async {
        try {
          final res = await _sb.from(table).select();
          return res as List;
        } catch (e) {
          if (table == 'loans') lastLoansError = e.toString();
          return const [];
        }
      }

      final results = await Future.wait<List>([
        selSafe('accounts'),
        selSafe('categories'),
        selSafe('transactions'),
        selSafe('loans'),
      ]);
      final acc = results[0];
      final cat = results[1];
      final tx = results[2];
      final loan = results[3];

      // 云端 deleted_at 非空的行 = 在别的设备上删掉的。
      // 把它们记进本地墓碑（这样本机也会删掉），并且**不进 AppData**。
      final liveTx = <Txn>[];
      for (final e in (tx as List)) {
        final m = Map<String, dynamic>.from(e as Map);
        final id = (m['id'] ?? '').toString();
        if (m['deleted_at'] != null) {
          _markTombstone(id);
          continue;
        }
        if (id.isNotEmpty && isTombstoned(id)) continue;
        liveTx.add(Txn.fromCloud(m));
      }

      final liveLoans = <Loan>[];
      for (final e in (loan as List)) {
        final m = Map<String, dynamic>.from(e as Map);
        final id = (m['id'] ?? '').toString();
        if (m['deleted_at'] != null) {
          _markTombstone(id);
          continue;
        }
        if (id.isNotEmpty && isTombstoned(id)) continue;
        liveLoans.add(Loan.fromCloud(m));
      }

      if (_tombstones.isNotEmpty) await _saveTombstones();

      return AppData(
        accounts: (acc as List)
            .map((e) => Account.fromCloud(Map<String, dynamic>.from(e as Map)))
            .toList(),
        categories: (cat as List)
            .map((e) => Category.fromCloud(Map<String, dynamic>.from(e as Map)))
            .toList(),
        transactions: liveTx,
        loans: liveLoans,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> pushAccount(Account a) async {
    final uid = userId;
    if (uid == null) return;
    await _sb.from('accounts').upsert(a.toCloud(uid));
  }

  Future<void> pushCategory(Category c) async {
    final uid = userId;
    if (uid == null) return;
    await _sb.from('categories').upsert(c.toCloud(uid));
  }

  Future<void> pushCategories(List<Category> list) async {
    for (final c in list) {
      if (_isBuiltInCategory(c.id)) continue; // 内置分类不上云,避免多用户固定 id 冲突
      await pushCategory(c);
    }
  }

  Future<void> deleteCategory(String id) async {
    if (_isBuiltInCategory(id)) return; // 内置分类不存在于云端,无需删除
    final uid = userId;
    if (uid == null) return;
    try {
      await _sb.from('categories').delete().eq('id', id);
    } catch (_) {
      // 忽略(可能本地无云端)
    }
  }

  /// 内置标准分类集(使用固定 uuid,跨设备/调用一致,避免重复补齐)
  /// 支出:餐饮/交通/购物/娱乐/其他/早餐/午餐/晚餐/饮料饮食
  /// 收入:工资/奖金/其他收入/生活费
  static List<Category> builtInCategories() => [
        Category(id: 'a1111111-1111-4111-8111-111111111111', name: '餐饮', icon: '🍔', type: TxType.expense),
        Category(id: 'a2222222-2222-4222-8222-222222222222', name: '交通', icon: '🚌', type: TxType.expense),
        Category(id: 'a3333333-3333-4333-8333-333333333333', name: '购物', icon: '🛍️', type: TxType.expense),
        Category(id: 'a4444444-4444-4444-8444-444444444444', name: '娱乐', icon: '🎮', type: TxType.expense),
        Category(id: 'a5555555-5555-4555-8555-555555555555', name: '其他', icon: '📦', type: TxType.expense),
        Category(id: 'a6666666-6666-4666-8666-666666666666', name: '早餐', icon: '🍳', type: TxType.expense),
        Category(id: 'a7777777-7777-4777-8777-777777777777', name: '午餐', icon: '🍱', type: TxType.expense),
        Category(id: 'a8888888-8888-4888-8888-888888888888', name: '晚餐', icon: '🍲', type: TxType.expense),
        Category(id: 'a9999999-9999-4999-8999-999999999999', name: '饮料饮食', icon: '🥤', type: TxType.expense),
        Category(id: 'b1111111-1111-4111-8111-111111111111', name: '工资', icon: '💰', type: TxType.income),
        Category(id: 'b2222222-2222-4222-8222-222222222222', name: '奖金', icon: '🎁', type: TxType.income),
        Category(id: 'b3333333-3333-4333-8333-333333333333', name: '其他收入', icon: '✨', type: TxType.income),
        Category(id: 'b4444444-4444-4444-8444-444444444444', name: '生活费', icon: '💴', type: TxType.income),
      ];

  /// 内置账户的**旧名称** → 固定 id(改名/早期版本可能残留,老数据和云端里会遇到)
  static const _accountNameAliases = <String, String>{
    '支付宝-余额': AlipayAccounts.balanceId,
    '支付宝-花呗': AlipayAccounts.huabeiId,
  };

  /// 内置标准账户集(固定 uuid,跨设备/调用一致)
  /// 现金 / 银行卡 / 支付宝 / 支付宝（余额）/ 支付宝（花呗）/ 微信
  /// 两个支付宝渠道直接作为账户出现在下拉里,不再走二级弹窗。
  static List<Account> builtInAccounts() => [
        Account(id: 'c1111111-1111-4111-8111-111111111111', name: '现金', currency: '¥'),
        Account(id: 'c2222222-2222-4222-8222-222222222222', name: '银行卡', currency: '¥'),
        Account(id: AlipayAccounts.parentId, name: AlipayAccounts.parentName, currency: '¥'),
        Account(id: AlipayAccounts.balanceId, name: AlipayAccounts.balanceName, currency: '¥'),
        Account(id: AlipayAccounts.huabeiId, name: AlipayAccounts.huabeiName, currency: '¥'),
        Account(id: 'c4444444-4444-4444-8444-444444444444', name: '微信', currency: '¥'),
      ];

  Future<void> pushAccounts(List<Account> list) async {
    for (final a in list) {
      if (_isBuiltInAccount(a.id)) continue; // 内置账户不上云,避免多用户固定 id 冲突
      await pushAccount(a);
    }
  }

  Future<void> deleteAccount(String id) async {
    if (_isBuiltInAccount(id)) return; // 内置账户不存在于云端,无需删除
    final uid = userId;
    if (uid == null) return;
    try {
      await _sb.from('accounts').delete().eq('id', id);
    } catch (_) {
      // 忽略(可能本地无云端)
    }
  }

  /// 补齐内置账户:缺失则补齐,同名重复则归并(保留内置固定 id,交易 accountId 一并迁移)
  /// [pushToCloud] 为 false 时只做本地归一，不发任何网络请求
  /// （冷启动用：避免逐条 POST 把初始化拖成几十秒）。
  Future<AppData> ensureBuiltInAccounts(AppData local,
      {bool pushToCloud = true}) async {
    final builtIns = builtInAccounts();
    final builtInIds = {for (final a in builtIns) a.id};
    var accs = List<Account>.from(local.accounts);
    var txns = List<Txn>.from(local.transactions);
    final changedTxns = <Txn>[];
    var changed = false;

    // 0) 先按 **id** 去重:账户改名前后各留一条时,归一后 id 会相同,
    //    此时直接丢掉多余的一条(同 id 所以不用改交易的 accountId)。
    final byId = <String, Account>{};
    var dupById = false;
    for (final a in accs) {
      final prev = byId[a.id];
      if (prev == null) {
        byId[a.id] = a;
        continue;
      }
      dupById = true;
      // 两条里优先保留"名称等于内置名"的那条(即改名后的新名)
      String? builtInName;
      for (final b in builtIns) {
        if (b.id == a.id) builtInName = b.name;
      }
      if (builtInName != null && prev.name != builtInName) byId[a.id] = a;
    }
    if (dupById) {
      accs = byId.values.toList();
      changed = true;
    }

    final groups = <String, List<Account>>{};
    for (final a in accs) groups.putIfAbsent(a.name, () => []).add(a);
    final removedIds = <String>{};
    for (final list in groups.values) {
      if (list.length <= 1) continue;
      final keep =
          list.firstWhere((a) => builtInIds.contains(a.id), orElse: () => list.first);
      for (final dup in list) {
        if (dup.id == keep.id) continue;
        removedIds.add(dup.id);
        txns = txns.map((t) {
          if (t.accountId == dup.id) {
            final nt = t.copyWith(accountId: keep.id);
            changedTxns.add(nt);
            return nt;
          }
          return t;
        }).toList();
        changed = true;
      }
    }
    if (removedIds.isNotEmpty) {
      accs = accs.where((a) => !removedIds.contains(a.id)).toList();
    }

    // 内置账户以 id 为准同步名称(例如改过名的 支付宝-余额 → 支付宝（余额）)。
    // 必须放在下面「按名补齐」之前,否则同一 id 会因改名被再补一条出来。
    for (final b in builtIns) {
      final i = accs.indexWhere((a) => a.id == b.id);
      if (i >= 0 && accs[i].name != b.name) {
        accs[i] = Account(
          id: b.id,
          name: b.name,
          currency: accs[i].currency,
          updatedAt: DateTime.now(),
        );
        changed = true;
      }
    }

    final existing = {for (final a in accs) a.name};
    for (final b in builtIns) {
      if (!existing.contains(b.name)) {
        accs.add(b);
        changed = true;
      }
    }

    if (!changed) return local;
    final merged = local.copyWith(accounts: accs, transactions: txns);
    await saveLocal(merged);
    // 与分类一致：云端清理是尽力而为，不能因为它抛错而让归一结果丢失
    if (isSignedIn && pushToCloud) {
      try {
        await pushAccounts(accs);
        for (final t in changedTxns) await pushTxn(t);
        for (final id in removedIds) await deleteAccount(id);
      } catch (e) {
        debugPrint('cleanup accounts on cloud failed: $e');
      }
    }
    return merged;
  }

  /// 补齐内置分类:
  /// 1) 旧"居家"就地改名"其他"(保留 id,交易关联不断)
  /// 2) 清理同名重复分类(如曾出现的双"其他"):保留内置固定 id 的那条,其余把交易归并到保留条后删除
  /// 3) 把标准集中仍缺失的分类补齐
  /// 已登录时同步推云端（[pushToCloud]=false 时只做本地归一，冷启动用）。
  Future<AppData> ensureBuiltInCategories(AppData local,
      {bool pushToCloud = true}) async {
    final builtIns = builtInCategories();
    final builtInIds = {for (final b in builtIns) b.id};
    var cats = List<Category>.from(local.categories);
    var txns = List<Txn>.from(local.transactions);
    final changedTxns = <Txn>[];
    var changed = false;

    // 1) 居家 -> 其他(保留 id)
    final hi = cats.indexWhere((c) => c.name == '居家');
    if (hi >= 0) {
      cats[hi] = cats[hi].copyWith(name: '其他', icon: '📦');
      changed = true;
    }

    // 2) 同名去重:保留 builtIn id 优先,其余交易归并到保留条并删除
    final groups = <String, List<Category>>{};
    for (final c in cats) groups.putIfAbsent(c.name, () => []).add(c);
    final removedIds = <String>{};
    for (final list in groups.values) {
      if (list.length <= 1) continue;
      final keep =
          list.firstWhere((c) => builtInIds.contains(c.id), orElse: () => list.first);
      for (final dup in list) {
        if (dup.id == keep.id) continue;
        removedIds.add(dup.id);
        txns = txns.map((t) {
          if (t.categoryId == dup.id) {
            final nt = t.copyWith(categoryId: keep.id);
            changedTxns.add(nt);
            return nt;
          }
          return t;
        }).toList();
        changed = true;
      }
    }
    if (removedIds.isNotEmpty) {
      cats = cats.where((c) => !removedIds.contains(c.id)).toList();
    }

    // 3) 补齐缺失的内置分类(基于去重/改名后的状态判断)
    final existing = {for (final c in cats) c.name};
    for (final b in builtIns) {
      if (!existing.contains(b.name)) {
        cats.add(b);
        changed = true;
      }
    }

    if (!changed) return local;
    final merged = local.copyWith(categories: cats, transactions: txns);
    await saveLocal(merged);
    // 清理云端多余分类是"尽力而为"：删不掉也不能让整个同步/归一流程抛错，
    // 否则界面会停在"带重复分类"的旧状态上。
    if (isSignedIn && pushToCloud) {
      try {
        await pushCategories(cats);
        for (final t in changedTxns) {
          await pushTxn(t);
        }
        for (final id in removedIds) {
          await deleteCategory(id);
        }
      } catch (e) {
        debugPrint('cleanup categories on cloud failed: $e');
      }
    }
    return merged;
  }

  Future<void> pushTxn(Txn t) async {
    final uid = userId;
    if (uid == null) return;
    await _sb.from('transactions').upsert(t.toCloud(uid));
  }

  Future<void> deleteTxn(String id) async {
    final uid = userId;
    if (uid == null) return;
    await _sb.from('transactions').delete().eq('id', id);
  }

  Future<void> pushLoan(Loan l) async {
    final uid = userId;
    if (uid == null) return;
    try {
      await _sb.from('loans').upsert(l.toCloud(uid));
      lastLoansError = null;
    } catch (e) {
      lastLoansError = e.toString();
      // 例外:loans 表可能尚未在云端创建,不能影响记账数据同步
    }
  }

  Future<void> deleteLoan(String id) async {
    final uid = userId;
    if (uid == null) return;
    try {
      await _sb.from('loans').delete().eq('id', id);
    } catch (_) {
      // 忽略(可能本地无云端)
    }
  }

  /// 由 provider 注入：读取**当前内存中的最新数据**。
  /// 同步写盘前会用它再合并一次 —— 否则同步用的是几十秒前的快照，
  /// 会把这几秒里刚记的一笔覆盖掉（现象：本地 249 / 云端 250）。
  AppData Function()? currentLocal;

  /// 最近一次全量推送的错误（供同步页展示；null = 成功）
  String? lastPushError;

  /// 带重试的推送：反代偶发 reset（SocketException errno 104）时重试一两次基本都能过。
  /// 每次尝试带 10 秒超时——否则一条卡住会把整批推送（以及后续同步）全拖住。
  Future<T> _withRetry<T>(Future<T> Function() fn) async {
    var attempt = 0;
    while (true) {
      try {
        return await fn().timeout(const Duration(seconds: 10));
      } catch (e) {
        attempt++;
        if (attempt > 2) rethrow;
        await Future.delayed(Duration(milliseconds: 400 * attempt));
      }
    }
  }

  /// 全量推送（新用户首次上传 / 强制覆盖上传）
  /// 注意:内置账户/分类不上云,避免多用户因固定 id 冲突触发 RLS 错误
  ///
  /// 单条失败**不中断整批**：逐条记错、最后汇总，几百条里坏一条不会让同步报废。
  /// 并发降到 **3**：实测 10 并发会被反代直接 reset（errno 104），3 并发稳定。
  ///
  /// [onlyDiffAgainst] 传入云端快照时，**只推"云端没有"或"本地更新"的行**，
  /// 避免每次同步都把 277 条重复 upsert（既慢又容易触发 reset）。
  Future<void> pushAll(AppData data, {AppData? onlyDiffAgainst}) async {
    final cloud = onlyDiffAgainst;
    final cloudAcc =
        cloud == null ? null : {for (final a in cloud.accounts) a.id: a.updatedAt};
    final cloudCat =
        cloud == null ? null : {for (final c in cloud.categories) c.id: c.updatedAt};
    final cloudTx =
        cloud == null ? null : {for (final t in cloud.transactions) t.id: t.updatedAt};
    final cloudLoan =
        cloud == null ? null : {for (final l in cloud.loans) l.id: l.updatedAt};

    bool needsPush(String id, DateTime at, Map<String, DateTime>? existing) {
      if (existing == null) return true;
      final c = existing[id];
      return c == null || at.isAfter(c);
    }

    final errs = <String>[];

    for (final a in data.accounts) {
      if (_isBuiltInAccount(a.id)) continue;
      if (!needsPush(a.id, a.updatedAt, cloudAcc)) continue;
      try {
        await _withRetry(() => pushAccount(a));
      } catch (e) {
        errs.add('账户「${a.name}」: $e');
      }
    }
    for (final c in data.categories) {
      if (_isBuiltInCategory(c.id)) continue;
      if (!needsPush(c.id, c.updatedAt, cloudCat)) continue;
      try {
        await _withRetry(() => pushCategory(c));
      } catch (e) {
        errs.add('分类「${c.name}」: $e');
      }
    }

    // 3 个一批：并发太高会被反代 reset
    const batchSize = 3;
    final txToPush = data.transactions
        .where((t) => needsPush(t.id, t.updatedAt, cloudTx))
        .toList();
    for (var i = 0; i < txToPush.length; i += batchSize) {
      final slice = txToPush.skip(i).take(batchSize).toList();
      final results = await Future.wait(slice.map((t) async {
        try {
          await _withRetry(() => pushTxn(t));
          return null;
        } catch (e) {
          return '流水 ${t.date.year}/${t.date.month}/${t.date.day}: $e';
        }
      }));
      for (final r in results) {
        if (r != null) errs.add(r);
      }
    }

    for (final l in data.loans) {
      if (!needsPush(l.id, l.updatedAt, cloudLoan)) continue;
      try {
        await _withRetry(() => pushLoan(l));
      } catch (e) {
        errs.add('借还「${l.person}」: $e');
      }
    }

    lastPushError = errs.isEmpty ? null : errs.first;

    // 把之前"标记删除"失败的条目批量补推（持久化队列，重启也不会丢）
    await flushPendingDeletions();

    // 清理同名去重遗留在云端的垃圾行（账户/分类）
    await _flushDedupDeletes();

    if (errs.isNotEmpty) {
      throw Exception('共 ${errs.length} 条上传失败，例：${errs.first}');
    }
  }

  // ---------------- 示例数据 ----------------
  /// id 由 uuid 自动生成;交易通过对象引用账户/分类,保证外键有效
  AppData seed() {
    final accounts = builtInAccounts();
    Account byAcc(String n) => accounts.firstWhere((a) => a.name == n);
    final cash = byAcc('现金');
    final bank = byAcc('银行卡');
    final alipay = byAcc('支付宝');

    final categories = builtInCategories();
    Category byName(String n) =>
        categories.firstWhere((c) => c.name == n);
    final food = byName('餐饮');
    final transport = byName('交通');
    final shop = byName('购物');
    final fun = byName('娱乐');
    final other = byName('其他');
    final salary = byName('工资');
    final bonus = byName('奖金');

    final now = DateTime.now();
    final base = DateTime(now.year, now.month, now.day);
    Txn mk(int dayOffset, double amt, TxType t, Category cat, Account acc,
            String note) =>
        Txn(
          amount: amt,
          type: t,
          categoryId: cat.id,
          accountId: acc.id,
          date: base.subtract(Duration(days: dayOffset)),
          note: note,
        );

    final transactions = [
      mk(0, 38.5, TxType.expense, food, alipay, '午餐'),
      mk(0, 12, TxType.expense, transport, cash, '地铁'),
      mk(1, 8000, TxType.income, salary, bank, '本月工资'),
      mk(1, 56, TxType.expense, food, alipay, '晚餐'),
      mk(2, 199, TxType.expense, shop, bank, 'T恤'),
      mk(3, 30, TxType.expense, fun, alipay, '游戏充值'),
      mk(4, 45, TxType.expense, food, cash, '早餐'),
      mk(5, 120, TxType.expense, other, bank, '日用品'),
      mk(6, 500, TxType.income, bonus, alipay, '兼职'),
      mk(8, 28, TxType.expense, food, alipay, '外卖'),
      mk(10, 60, TxType.expense, transport, cash, '打车'),
      mk(12, 88, TxType.expense, shop, bank, '零食'),
    ];

    // 借入借出示例
    Loan mkLoan(LoanType t, String person, double amt, int dayOffset,
            int dueInDays, String note) =>
        Loan(
          type: t,
          person: person,
          amount: amt,
          date: base.subtract(Duration(days: dayOffset)),
          dueDate: base.add(Duration(days: dueInDays)),
          note: note,
        );
    final loans = [
      mkLoan(LoanType.borrowOut, '张三', 500, 5, 30, '周转一下'),
      mkLoan(LoanType.borrowIn, '李四', 200, 10, 15, '上次吃饭垫付'),
      mkLoan(LoanType.borrowOut, '王五', 1000, 20, 60, '借去交房租'),
    ];

    return AppData(
      accounts: accounts,
      categories: categories,
      transactions: transactions,
      loans: loans,
    );
  }

  // ---------------- 同步工具(多设备 last-write-wins) ----------------
  /// 按 updatedAt 合并本地与云端(需触发器保留客户端 updatedAt 才严格生效)
  AppData mergeWithCloud(AppData local, AppData cloud) {
    // accounts
    final localAcc = {for (final a in local.accounts) a.id: a};
    final merged = <Account>[];
    final seenAcc = <String>{};
    for (final c in cloud.accounts) {
      seenAcc.add(c.id);
      final l = localAcc[c.id];
      if (l == null || c.updatedAt.isAfter(l.updatedAt)) {
        merged.add(c);
      } else {
        merged.add(l);
      }
    }
    for (final a in local.accounts) {
      if (!seenAcc.contains(a.id)) merged.add(a);
    }
    // categories
    final localCat = {for (final c in local.categories) c.id: c};
    final mergedCat = <Category>[];
    final seenCat = <String>{};
    for (final c in cloud.categories) {
      seenCat.add(c.id);
      final l = localCat[c.id];
      if (l == null || c.updatedAt.isAfter(l.updatedAt)) {
        mergedCat.add(c);
      } else {
        mergedCat.add(l);
      }
    }
    for (final c in local.categories) {
      if (!seenCat.contains(c.id)) mergedCat.add(c);
    }
    // transactions
    final localTx = {for (final t in local.transactions) t.id: t};
    final mergedTx = <Txn>[];
    final seenTx = <String>{};
    for (final c in cloud.transactions) {
      seenTx.add(c.id);
      final l = localTx[c.id];
      if (l == null || c.updatedAt.isAfter(l.updatedAt)) {
        mergedTx.add(c);
      } else {
        mergedTx.add(l);
      }
    }
    for (final t in local.transactions) {
      if (!seenTx.contains(t.id)) mergedTx.add(t);
    }
    // loans
    final localLoan = {for (final l in local.loans) l.id: l};
    final mergedLoan = <Loan>[];
    final seenLoan = <String>{};
    for (final c in cloud.loans) {
      seenLoan.add(c.id);
      final l = localLoan[c.id];
      if (l == null || c.updatedAt.isAfter(l.updatedAt)) {
        mergedLoan.add(c);
      } else {
        mergedLoan.add(l);
      }
    }
    for (final l in local.loans) {
      if (!seenLoan.contains(l.id)) mergedLoan.add(l);
    }

    // ⚠️ 合并后必须**按名称收敛分类**：
    // 云端可能同时存在「购物(内置固定 id)」和「购物(早期旧 id)」两种记录，
    // 按 id 求并集会把它们都留下 ⇒ 记账页出现一堆重复分类。
    // 这里以"内置 id 优先"为准则合并同名分类，并把流水上的 categoryId 归并过去。
    final (dedupedCats, txAfterCat) = _dedupeCategoriesByName(mergedCat, mergedTx);

    // ⚠️ 账户同理（上一版只处理了分类，导致账户下拉里出现「银行卡/支付宝/现金」各两条）。
    final (dedupedAccs, dedupedTx) = _dedupeAccountsByName(merged, txAfterCat);

    return AppData(
      accounts: dedupedAccs,
      categories: dedupedCats,
      // 墓碑过滤：删掉的东西**永远不参与合并**，否则会被另一台设备"复活"
      transactions: dedupedTx.where((t) => !isTombstoned(t.id)).toList(),
      loans: mergedLoan.where((l) => !isTombstoned(l.id)).toList(),
    );
  }

  /// 账户按**名称**去重（内置 id 优先），并把流水的 accountId 归并到保留条。
  /// 和分类同一套规则：早期版本用随机 id 建过「现金/银行卡/支付宝/微信」，
  /// 后来改成内置固定 id，云端于是同时存在两套 ⇒ 下拉里同名账户出现两次。
  (List<Account>, List<Txn>) _dedupeAccountsByName(
      List<Account> accs, List<Txn> txns) {
    final builtInIds = {for (final a in builtInAccounts()) a.id};
    final groups = <String, List<Account>>{};
    for (final a in accs) {
      groups.putIfAbsent(a.name, () => []).add(a);
    }

    final keepIdByDupId = <String, String>{};
    final kept = <Account>[];
    for (final list in groups.values) {
      final keep = list.firstWhere((a) => builtInIds.contains(a.id),
          orElse: () => list.first);
      kept.add(keep);
      for (final a in list) {
        if (a.id == keep.id) continue;
        keepIdByDupId[a.id] = keep.id;
        // 非内置的重复账户在云端要真删掉（内置账户本来就不在云端）
        if (!builtInIds.contains(a.id)) _pendingAccountDeletes.add(a.id);
      }
    }
    if (keepIdByDupId.isEmpty) return (accs, txns);

    final fixedTx = txns.map((t) {
      final to = keepIdByDupId[t.accountId];
      return to == null ? t : t.copyWith(accountId: to);
    }).toList();
    return (kept, fixedTx);
  }

  /// 分类按**名称**去重（内置 id 优先），并把流水上的 categoryId 归并到保留条。
  /// 返回 (去重后的分类, 归并后的流水)。
  (List<Category>, List<Txn>) _dedupeCategoriesByName(
      List<Category> cats, List<Txn> txns) {
    final builtInIds = {for (final b in builtInCategories()) b.id};
    final groups = <String, List<Category>>{};
    for (final c in cats) {
      groups.putIfAbsent(c.name, () => []).add(c);
    }

    final keepIdByDupId = <String, String>{};
    final kept = <Category>[];
    for (final list in groups.values) {
      final keep = list.firstWhere((c) => builtInIds.contains(c.id),
          orElse: () => list.first);
      kept.add(keep);
      for (final c in list) {
        if (c.id == keep.id) continue;
        keepIdByDupId[c.id] = keep.id;
        if (!builtInIds.contains(c.id)) _pendingCategoryDeletes.add(c.id);
      }
    }
    if (keepIdByDupId.isEmpty) return (cats, txns);

    final fixedTx = txns.map((t) {
      final to = keepIdByDupId[t.categoryId];
      return to == null ? t : t.copyWith(categoryId: to);
    }).toList();
    return (kept, fixedTx);
  }

  /// 增量双向同步:拉云端 → 按 updatedAt 合并 → 推送 → 写回本地
  /// 增量同步：拉云端 → 与本地按 updatedAt 合并 → **先落地到本地** → 再尽力回推。
  ///
  /// 顺序很关键：之前是"合并→推送→写本地"，只要推送抛错（RLS/外键/超时），
  /// 本地就一条也拿不到（表现为同步页"本地 0 条 / 云端 249 条"，怎么点都同步不起来）。
  /// 现在**先 saveLocal 再推**，上传失败只记录 [lastPushError]，不影响本地数据。
  Future<AppData?> syncIncremental(AppData local) async {
    if (!isSignedIn) return null;
    final cloud = await fetchCloud();
    if (cloud == null) return null;
    var merged = mergeWithCloud(local, cloud);

    // ⚠️ 写盘前用"当前内存"再合并一次：拉取+合并要几秒，这期间用户可能刚记了一笔，
    // 用旧快照写盘就会把它冲掉（本地少一条、云端有）。这里补上。
    final latest = currentLocal?.call();
    if (latest != null) merged = mergeWithCloud(latest, merged);

    // ① 先把合并结果落地：这一步成功，本地就一定有数据
    await saveLocal(merged);

    // ② 再尽力回推到云端：失败不阻断，错误留给同步页展示
    //
    // **只推差异**：传入云端快照，pushAll 内部只发"云端没有的 / 本地更新的"行。
    // 以前每次登录/启动都整批上传 277 条，既慢又容易把反代打到 reset。
    try {
      await pushAll(merged, onlyDiffAgainst: cloud);
    } catch (_) {
      // lastPushError 已在 pushAll 里记录
    }
    return merged;
  }

  /// 强制覆盖上传:本地全量推云端
  Future<void> forceUpload(AppData local) async {
    if (!isSignedIn) return;
    await pushAll(local);
  }

  /// 从云端下载覆盖本地
  Future<AppData?> downloadFromCloud() async {
    if (!isSignedIn) return null;
    final cloud = await fetchCloud();
    if (cloud == null) return null;
    await saveLocal(cloud);
    return cloud;
  }
}
