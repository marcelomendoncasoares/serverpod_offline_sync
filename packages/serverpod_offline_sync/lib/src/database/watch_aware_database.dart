import 'package:meta/meta.dart';
import 'package:serverpod_database/serverpod_database.dart';

import '../generated/data/deleted.dart';
import '../generated/data/row.dart';
import 'recorder.dart';

/// Forwards the calls Offline Sync passes through without tracking, and keeps
/// watches correct when those calls write Offline Sync metadata.
///
/// Offline Sync records the tables its own writes change, so watches can skip
/// metadata events that leave their results unchanged. Writes through this
/// database are not recorded: a write to `CrdtDataRow` or `CrdtDataDeleted`
/// marks its transaction as uncertain, which makes every watch query again.
/// Offline Sync's own metadata writes use the wrapped database directly.
@internal
class WatchAwareDatabase implements Database {
  /// Shares the watch bookkeeping of every wrapper over [_delegate].
  WatchAwareDatabase(this._delegate, this._context) {
    _context.bindWatchEffects(_delegate);
  }

  final Database _delegate;
  final OfflineSyncDatabaseContext _context;

  @override
  DatabaseAnalyzer get analyzer => _delegate.analyzer;

  @override
  DatabaseDialect get dialect => _delegate.dialect;

  @override
  DatabaseSerializationManager get serializationManager =>
      _delegate.serializationManager;

  @override
  Future<List<T>> find<T extends TableRow>({
    Expression? where,
    int? limit,
    int? offset,
    Column? orderBy,
    List<Column>? orderByList,
    Transaction? transaction,
    Include? include,
    LockMode? lockMode,
    LockBehavior? lockBehavior,
  }) => _delegate.find<T>(
    where: where,
    limit: limit,
    offset: offset,
    orderBy: orderBy,
    orderByList: orderByList,
    transaction: transaction,
    include: include,
    lockMode: lockMode,
    lockBehavior: lockBehavior,
  );

  @override
  Future<T?> findFirstRow<T extends TableRow>({
    Expression? where,
    int? offset,
    Column? orderBy,
    List<Column>? orderByList,
    Transaction? transaction,
    Include? include,
    LockMode? lockMode,
    LockBehavior? lockBehavior,
  }) => _delegate.findFirstRow<T>(
    where: where,
    offset: offset,
    orderBy: orderBy,
    orderByList: orderByList,
    transaction: transaction,
    include: include,
    lockMode: lockMode,
    lockBehavior: lockBehavior,
  );

  @override
  Future<T?> findById<T extends TableRow>(
    Object id, {
    Transaction? transaction,
    Include? include,
    LockMode? lockMode,
    LockBehavior? lockBehavior,
  }) => _delegate.findById<T>(
    id,
    transaction: transaction,
    include: include,
    lockMode: lockMode,
    lockBehavior: lockBehavior,
  );

  @override
  Future<void> lockRows<T extends TableRow>({
    required Expression where,
    required LockMode lockMode,
    required Transaction transaction,
    LockBehavior lockBehavior = LockBehavior.wait,
  }) => _delegate.lockRows<T>(
    where: where,
    lockMode: lockMode,
    transaction: transaction,
    lockBehavior: lockBehavior,
  );

  @override
  Future<List<T>> insert<T extends TableRow>(
    List<T> rows, {
    Transaction? transaction,
    bool ignoreConflicts = false,
    bool noReturn = false,
  }) => _write(
    rows.firstOrNull?.table,
    transaction,
    () => _delegate.insert<T>(
      rows,
      transaction: transaction,
      ignoreConflicts: ignoreConflicts,
      noReturn: noReturn,
    ),
  );

  @override
  Future<T> insertRow<T extends TableRow>(
    T row, {
    Transaction? transaction,
  }) => _write(
    row.table,
    transaction,
    () => _delegate.insertRow<T>(row, transaction: transaction),
  );

  @override
  Future<List<T>> upsert<T extends TableRow>(
    List<T> rows, {
    required List<Column> conflictColumns,
    List<Column>? updateColumns,
    Expression? updateWhere,
    Transaction? transaction,
    bool noReturn = false,
  }) => _write(
    rows.firstOrNull?.table,
    transaction,
    () => _delegate.upsert<T>(
      rows,
      conflictColumns: conflictColumns,
      updateColumns: updateColumns,
      updateWhere: updateWhere,
      transaction: transaction,
      noReturn: noReturn,
    ),
  );

  @override
  Future<T?> upsertRow<T extends TableRow>(
    T row, {
    required List<Column> conflictColumns,
    List<Column>? updateColumns,
    Expression? updateWhere,
    Transaction? transaction,
  }) => _write(
    row.table,
    transaction,
    () => _delegate.upsertRow<T>(
      row,
      conflictColumns: conflictColumns,
      updateColumns: updateColumns,
      updateWhere: updateWhere,
      transaction: transaction,
    ),
  );

  @override
  Future<List<T>> update<T extends TableRow>(
    List<T> rows, {
    List<Column>? columns,
    Transaction? transaction,
    bool noReturn = false,
  }) => _write(
    rows.firstOrNull?.table,
    transaction,
    () => _delegate.update<T>(
      rows,
      columns: columns,
      transaction: transaction,
      noReturn: noReturn,
    ),
  );

  @override
  Future<T> updateRow<T extends TableRow>(
    T row, {
    List<Column>? columns,
    Transaction? transaction,
  }) => _write(
    row.table,
    transaction,
    () => _delegate.updateRow<T>(row, columns: columns, transaction: transaction),
  );

  @override
  Future<T?> updateById<T extends TableRow>(
    Object id, {
    required List<ColumnValue> columnValues,
    Transaction? transaction,
  }) => _write(
    serializationManager.getTableForType(T),
    transaction,
    () => _delegate.updateById<T>(
      id,
      columnValues: columnValues,
      transaction: transaction,
    ),
  );

  @override
  Future<List<T>> updateWhere<T extends TableRow>({
    required List<ColumnValue> columnValues,
    required Expression where,
    int? limit,
    int? offset,
    Column? orderBy,
    List<Column>? orderByList,
    Transaction? transaction,
    bool noReturn = false,
  }) => _write(
    serializationManager.getTableForType(T),
    transaction,
    () => _delegate.updateWhere<T>(
      columnValues: columnValues,
      where: where,
      limit: limit,
      offset: offset,
      orderBy: orderBy,
      orderByList: orderByList,
      transaction: transaction,
      noReturn: noReturn,
    ),
  );

  @override
  Future<List<T>> delete<T extends TableRow>(
    List<T> rows, {
    Column? orderBy,
    List<Column>? orderByList,
    Transaction? transaction,
    bool noReturn = false,
  }) => _write(
    rows.firstOrNull?.table,
    transaction,
    () => _delegate.delete<T>(
      rows,
      orderBy: orderBy,
      orderByList: orderByList,
      transaction: transaction,
      noReturn: noReturn,
    ),
  );

  @override
  Future<T> deleteRow<T extends TableRow>(
    T row, {
    Transaction? transaction,
  }) => _write(
    row.table,
    transaction,
    () => _delegate.deleteRow<T>(row, transaction: transaction),
  );

  @override
  Future<List<T>> deleteWhere<T extends TableRow>({
    required Expression where,
    Column? orderBy,
    List<Column>? orderByList,
    Transaction? transaction,
    bool noReturn = false,
  }) => _write(
    serializationManager.getTableForType(T),
    transaction,
    () => _delegate.deleteWhere<T>(
      where: where,
      orderBy: orderBy,
      orderByList: orderByList,
      transaction: transaction,
      noReturn: noReturn,
    ),
  );

  @override
  Future<int> count<T extends TableRow>({
    Expression? where,
    int? limit,
    bool useCache = true,
    Transaction? transaction,
  }) => _delegate.count<T>(
    where: where,
    limit: limit,
    useCache: useCache,
    transaction: transaction,
  );

  @override
  Stream<List<T>> watch<T extends TableRow>({
    Expression? where,
    int? limit,
    int? offset,
    Column? orderBy,
    List<Column>? orderByList,
    Include? include,
    Duration? throttle = const Duration(milliseconds: 30),
    Iterable<Table>? alsoTriggerOnTables,
  }) => _delegate.watch<T>(
    where: where,
    limit: limit,
    offset: offset,
    orderBy: orderBy,
    orderByList: orderByList,
    include: include,
    throttle: throttle,
    alsoTriggerOnTables: alsoTriggerOnTables,
  );

  @override
  Future<DatabaseResult> unsafeQuery(
    String query, {
    int? timeoutInSeconds,
    Transaction? transaction,
    QueryParameters? parameters,
  }) => _sql(
    query,
    transaction,
    () => _delegate.unsafeQuery(
      query,
      timeoutInSeconds: timeoutInSeconds,
      transaction: transaction,
      parameters: parameters,
    ),
  );

  @override
  Future<int> unsafeExecute(
    String query, {
    int? timeoutInSeconds,
    Transaction? transaction,
    QueryParameters? parameters,
  }) => _sql(
    query,
    transaction,
    () => _delegate.unsafeExecute(
      query,
      timeoutInSeconds: timeoutInSeconds,
      transaction: transaction,
      parameters: parameters,
    ),
  );

  @override
  Future<DatabaseResult> unsafeSimpleQuery(
    String query, {
    int? timeoutInSeconds,
    Transaction? transaction,
  }) => _sql(
    query,
    transaction,
    () => _delegate.unsafeSimpleQuery(
      query,
      timeoutInSeconds: timeoutInSeconds,
      transaction: transaction,
    ),
  );

  @override
  Future<int> unsafeSimpleExecute(
    String query, {
    int? timeoutInSeconds,
    Transaction? transaction,
  }) => _sql(
    query,
    transaction,
    () => _delegate.unsafeSimpleExecute(
      query,
      timeoutInSeconds: timeoutInSeconds,
      transaction: transaction,
    ),
  );

  @override
  Stream<DatabaseResult> unsafeWatch(
    String query, {
    QueryParameters? parameters,
    Duration? throttle = const Duration(milliseconds: 30),
    Iterable<String>? triggerOnTables,
  }) => _delegate.unsafeWatch(
    query,
    parameters: parameters,
    throttle: throttle,
    triggerOnTables: triggerOnTables,
  );

  /// Offline Sync starts its transactions through
  /// [OfflineSyncDatabaseContext.runTransaction], which tracks their effects.
  @override
  Future<R> transaction<R>(
    TransactionFunction<R> transactionFunction, {
    TransactionSettings? settings,
  }) => _delegate.transaction(transactionFunction, settings: settings);

  @override
  Future<bool> testConnection() => _delegate.testConnection();

  /// Bounds uncertainty for direct metadata writes to their operation lifetime.
  /// Other typed writes already have unfiltered native notification paths.
  Future<R> _write<R>(
    Table? table,
    Transaction? transaction,
    Future<R> Function() write,
  ) => _run(
    transaction,
    write,
    uncertain:
        table?.unqualifiedTableName == CrdtDataRow.t.tableName ||
        table?.unqualifiedTableName == CrdtDataDeleted.t.tableName,
  );

  /// Conservatively recognizes direct metadata SQL without parsing statements.
  /// Reads, comments, and literals may also cause a temporary uncertain effect.
  /// Indirect metadata writers must explicitly disable filtering in the context.
  Future<R> _sql<R>(
    String query,
    Transaction? transaction,
    Future<R> Function() execute,
  ) {
    final normalized = query.toLowerCase();
    return _run(
      transaction,
      execute,
      uncertain:
          normalized.contains(CrdtDataRow.t.tableName.toLowerCase()) ||
          normalized.contains(CrdtDataDeleted.t.tableName.toLowerCase()),
    );
  }

  Future<R> _run<R>(
    Transaction? transaction,
    Future<R> Function() execute, {
    required bool uncertain,
  }) async {
    if (!uncertain) return execute();
    final effects = _context.watchEffects;
    if (transaction != null) {
      effects.unknown(transaction);
      return execute();
    }

    // Standalone calls finish their autocommit (or driver-owned transaction)
    // before returning. Seal first: the native event can arrive before then.
    final operation = Object();
    effects
      ..begin(operation)
      ..unknown(operation)
      ..seal(operation);
    try {
      return await execute();
    } finally {
      // Errors such as SQLite OR FAIL can retain earlier row changes. Publishing
      // uncertainty is safe even when the statement changed nothing or rolled back.
      effects.committed(operation);
    }
  }
}
