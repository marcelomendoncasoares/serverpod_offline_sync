import 'dart:async';
import 'dart:io';

import 'package:serverpod/serverpod.dart';
import 'package:serverpod_database/serverpod_database.dart'
    show
        DatabaseConstructor,
        DatabasePoolManager,
        DatabaseProvider,
        LogQueryFunction,
        LogWarningFunction;
import 'package:serverpod_offline_sync_server/serverpod_offline_sync_server.dart';
import 'package:serverpod_offline_sync_test_server/src/generated/protocol.dart'
    as server;

import '../../../../../benchmark/utils/query_counter.dart';

/// Opens the same migrated database in an independent OS process. A checkpoint
/// pauses at a transaction boundary until the parent terminates the process.
Future<void> main(List<String> args) async {
  final [backend, path, name, checkpoint, operation, user] = args;
  final config = backend == 'sqlite'
      ? SqliteDatabaseConfig(filePath: path)
      : PostgresDatabaseConfig.embedded(dataPath: path, name: name);
  final pool = DatabaseProvider.forDialect(
    config.dialect,
  ).createPoolManager(server.Protocol(), null, config);
  await pool.started;
  try {
    final raw = _WorkerSession(pool);
    final gate = _CheckpointDatabase(raw.db, checkpoint);
    final session = OfflineSyncDatabaseSession(gate, syncTables: server.syncTables);
    final engine = OfflineSyncEngine(
      syncTables: server.syncTables,
      serializationManager: raw.db.serializationManager,
    );
    final space = UuidValue.fromString(user);
    stdout.writeln('opening');
    switch (operation) {
      case 'read':
        final rows = await server.Unique.db.find(session);
        stdout.writeln('visible ${rows.length}');
      case 'write':
        await session.db.transactionForUser(space, (tx) async {
          final rows = await server.Unique.db.find(session, transaction: tx);
          stdout.writeln('visible ${rows.length}');
        });
      case 'capture':
        final capture = await engine.captureChanges(
          _GatedSession(gate),
          checkpointsBySpaceUuid: {space: 0},
        );
        stdout.writeln('captured ${capture.changes.length}');
      default:
        throw ArgumentError.value(operation);
    }
    stdout.writeln('ready');
  } finally {
    await pool.stop();
  }
}

class _GatedSession implements DatabaseSession {
  _GatedSession(this.db);
  @override
  final Database db;
  @override
  Transaction? get transaction => null;
  @override
  LogQueryFunction? get logQuery => null;
  @override
  LogWarningFunction? get logWarning => null;
}

class _WorkerSession implements DatabaseSession {
  _WorkerSession(DatabasePoolManager pool) {
    db = DatabaseConstructor.create(session: this, poolManager: pool);
  }
  @override
  late final Database db;
  @override
  Transaction? get transaction => null;
  @override
  LogQueryFunction? get logQuery => null;
  @override
  LogWarningFunction? get logWarning => null;
}

class _CheckpointDatabase extends QueryCountingDatabase {
  _CheckpointDatabase(super.database, this.checkpoint);
  final String checkpoint;
  final _spaceRepairs = <Transaction>{};

  Future<void> _pause(String stage) async {
    if (stage != checkpoint) return;
    stdout.writeln(stage);
    await stdout.flush();
    // Keep a live event source until the parent kills this process.
    await stdin.drain<void>();
    throw StateError('Control pipe closed before termination.');
  }

  @override
  Future<List<T>> updateWhere<T extends TableRow>({
    required List<ColumnValue> columnValues,
    required Expression where,
    int? limit,
    int? offset,
    Column? orderBy,
    List<Column>? orderByList,
    bool orderDescending = false,
    Transaction? transaction,
    bool noReturn = false,
  }) async {
    final rows = await super.updateWhere<T>(
      where: where,
      columnValues: columnValues,
      limit: limit,
      offset: offset,
      orderBy: orderBy,
      orderByList: orderByList,
      transaction: transaction,
      noReturn: noReturn,
    );
    if (rows.firstOrNull case OfflineSyncSpace(projectionSchemaHash: != null)) {
      _spaceRepairs.add(transaction!);
    }
    return rows;
  }

  @override
  Future<R> transaction<R>(
    TransactionFunction<R> body, {
    TransactionSettings? settings,
  }) async {
    var repairing = false;
    final result = await super.transaction((tx) async {
      final value = await body(tx);
      repairing = _spaceRepairs.remove(tx);
      if (repairing) await _pause('before-space-commit');
      return value;
    }, settings: settings);
    await _pause(repairing ? 'after-space-commit' : 'after-registry-commit');
    return result;
  }
}
