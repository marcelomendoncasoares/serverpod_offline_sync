@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:serverpod/serverpod.dart';
import 'package:serverpod_offline_sync_server/serverpod_offline_sync_server.dart';
import 'package:serverpod_offline_sync_test_client/migrations/migration_registry.dart'
    as client;
import 'package:serverpod_offline_sync_test_server/src/generated/protocol.dart'
    as server;
import 'package:test/test.dart';

import '../test_tools/postgres_migrations.dart';
import '../test_tools/serverpod_test_tools.dart';

void main() {
  late Directory executableDirectory;
  late String workerExecutable;
  setUpAll(() async {
    executableDirectory = await Directory.systemTemp.createTemp('projection_worker_');
    addTearDown(() => executableDirectory.delete(recursive: true));
    final build = await Process.run(Platform.resolvedExecutable, [
      'build',
      'cli',
      '--target=test/integration/test_tools/projection_recovery_worker.dart',
      '--output=${executableDirectory.path}',
    ]);
    if (build.exitCode != 0) {
      fail('Worker build failed: ${build.stdout} ${build.stderr}');
    }
    workerExecutable =
        '${executableDirectory.path}/bundle/bin/projection_recovery_worker';
  });
  final directory = Directory(
    '${Directory.systemTemp.path}/recovery_${const Uuid().v4()}',
  );
  setUpAll(() => preparePostgresMigrations(directory));
  tearDownAll(() async {
    if (directory.existsSync()) await directory.delete(recursive: true);
  });
  const scenario =
      'when processes stop after registry commit, during repair and between spaces, '
      'then a concurrent opener recovers committed facts, projected values and visibility.';
  withServerpod(
    'Given two PostgreSQL spaces with conflicting unique names and stale projections,',
    rollbackDatabase: RollbackDatabase.disabled,
    serverDirectory: directory,
    configOverride: (config) => config.copyWith(
      apiServer: ServerConfig(
        port: 0,
        publicHost: 'localhost',
        publicPort: 0,
        publicScheme: 'http',
      ),
      database: PostgresDatabaseConfig.embedded(
        dataPath: '${directory.path}/postgres',
        name: 'serverpod_test',
        maxConnectionCount: 8,
      ),
    ),
    (sessions, _) {
      test(
        scenario,
        () => _exerciseRecovery(
          sessions.build(),
          workerExecutable,
          '${directory.path}/postgres',
        ),
      );
    },
  );
  test(
    'Given two SQLite spaces with conflicting unique names and stale projections, $scenario',
    () async {
      final path = '${directory.path}/device.db';
      final raw = await ClientDatabaseSession.open(
        path,
        server.Protocol(),
        clientMigrations: client.MigrationRegistry.migrations,
      );
      addTearDown(raw.close);
      await _exerciseRecovery(raw, workerExecutable, path);
    },
  );
}

Future<void> _exerciseRecovery(
  DatabaseSession raw,
  String workerExecutable,
  String path,
) async {
  final postgres = raw.db.dialect == DatabaseDialect.postgres;
  final backend = postgres ? 'postgres' : 'sqlite';
  final seed = OfflineSyncDatabaseSession.wraps(
    raw,
    syncTables: server.syncTables,
  );
  if (postgres) {
    expect(() => server.Unique.db.watch(seed), throwsUnsupportedError);
  }
  final users = [const Uuid().v7obj(), const Uuid().v7obj()];
  for (final space in users) {
    final local = await seed.db.transactionForUser(
      space,
      (tx) => server.Unique.db.insertRow(
        seed,
        server.Unique(name: 'shared'),
        transaction: tx,
      ),
    );
    final inserted = (await CrdtDataRow.db.findFirstRow(
      raw,
      where: (t) => t.uuidRowId.equals(local.id),
    ))!;
    final other = server.Unique(id: const Uuid().v7obj(), name: 'shared');
    await seed.db.mergeChanges([
      CrdtMergeInsert(
        uuidSpaceId: space,
        tableName: server.Unique.t.tableName,
        uuidRowId: other.id!,
        uuidNodeId: const Uuid().v7obj(),
        hlcDatetime: inserted.hlcDatetime.add(const Duration(seconds: 1)),
        hlcCounter: 0,
        data: other,
      ),
    ], userId: space);
  }
  // Force an uninterrupted rebuild to establish the reference projection.
  await raw.db.unsafeExecute(
    'UPDATE offline_sync_spaces SET "projectionSchemaHash" = NULL',
  );
  await OfflineSyncDatabaseSession.wraps(
    raw,
    syncTables: server.syncTables,
  ).db.initialize();
  final expected = await _snapshot(raw);
  expect(expected['attempts'], hasLength(2));
  expect(expected['domain'], hasLength(4));

  await raw.db.unsafeExecute(
    'UPDATE "unique" SET name = \'stale\' WHERE name <> \'shared\'',
  );
  await raw.db.unsafeExecute(
    'UPDATE crdt_data_rows SET visibility = ${CrdtDataRowVisibility.foreignKeyCascade.index}',
  );
  final missing = (await CrdtSchemaColumn.db.findFirstRow(
    raw,
    where: (t) => t.tbl.name.equals('city') & t.name.equals('name'),
  ))!;
  await CrdtSchemaColumn.db.deleteRow(raw, missing);
  final name = postgres
      ? (await raw.db.unsafeQuery('SELECT current_database()')).first.first as String
      : '';
  Future<_Worker> open(String checkpoint, String operation) =>
      _Worker.start(workerExecutable, [
        backend,
        path,
        name,
        checkpoint,
        operation,
        users.first.toString(),
      ]);

  final reconciled = await open('after-registry-commit', 'read');
  await reconciled.expectLine('after-registry-commit');
  await reconciled.kill();
  expect(
    await CrdtSchemaColumn.db.findFirstRow(
      raw,
      where: (t) => t.tbl.name.equals('city') & t.name.equals('name'),
    ),
    isNotNull,
  );
  expect(await _staleSpaces(raw), 2);

  final interrupted = await open('before-space-commit', 'write');
  await interrupted.expectLine('before-space-commit');
  await interrupted.kill();
  expect(await _staleSpaces(raw), 2);
  expect(
    await raw.db.unsafeQuery(
      'SELECT id FROM "unique" WHERE name = \'stale\'',
    ),
    hasLength(2),
  );

  final partial = await open('after-space-commit', 'capture');
  await partial.expectLine('after-space-commit');
  await partial.kill();
  expect(await _staleSpaces(raw), 1);
  expect(
    await raw.db.unsafeQuery(
      'SELECT id FROM "unique" WHERE name = \'stale\'',
    ),
    hasLength(1),
  );

  final waiter = await open('start-on-command', 'read');
  await waiter.expectLine('connected');
  final recovering = await open('before-space-commit', 'read');
  await recovering.expectLine('before-space-commit');
  waiter.resume();
  await waiter.expectLine('opening');
  expect(await _staleSpaces(raw), 1);
  await recovering.kill();
  await waiter.expectLine('visible 4');
  await waiter.expectLine('ready');
  expect(await waiter.process.exitCode, 0);
  expect(await _staleSpaces(raw), 0);
  expect(await _snapshot(raw), expected);

  if (postgres) {
    // The second opener must re-read the registry after the first
    // commits a missing column, including when both planned to open
    // the same retained database simultaneously.
    final repaired = (await CrdtSchemaColumn.db.findFirstRow(
      raw,
      where: (t) => t.tbl.name.equals('city') & t.name.equals('name'),
    ))!;
    await CrdtSchemaColumn.db.deleteRow(raw, repaired);
    final first = await open('before-registry-commit', 'read');
    await first.expectLine('before-registry-commit');
    final second = await open('none', 'read');
    await second.expectLine('opening');
    await _waitForBlockedRegistryWriter(raw);
    first.resume();
    for (final process in [first, second]) {
      await process.expectLine('visible 4');
      await process.expectLine('ready');
      expect(await process.process.exitCode, 0);
    }
  }
}

Future<void> _waitForBlockedRegistryWriter(DatabaseSession raw) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < const Duration(seconds: 10)) {
    final blocked = await raw.db.unsafeQuery('''
SELECT 1 FROM pg_stat_activity
WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0
''');
    if (blocked.isNotEmpty) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('The second database process never waited on the first registry transaction.');
}

Future<int> _staleSpaces(DatabaseSession raw) =>
    OfflineSyncSpace.db.count(raw, where: (t) => t.projectionSchemaHash.equals(null));

Future<Map<String, Object?>> _snapshot(DatabaseSession raw) async {
  final domain = await server.Unique.db.find(raw, orderBy: (t) => t.id);
  final rows = await CrdtDataRow.db.find(raw, orderBy: (t) => t.id);
  final fields = await CrdtDataField.db.find(raw, orderBy: (t) => t.id);
  final attempts = await CrdtDataAttemptedValue.db.find(raw, orderBy: (t) => t.id);
  final spaces = await OfflineSyncSpace.db.find(raw, orderBy: (t) => t.id);
  return {
    'domain': [for (final row in domain) row.toJson()],
    'facts and visibility': [for (final row in rows) row.toJson()],
    'fields': [for (final field in fields) field.toJson()],
    'attempts': [for (final attempt in attempts) attempt.toJson()],
    'spaces': [for (final space in spaces) space.toJson()],
  };
}

class _Worker {
  _Worker(this.process)
    : lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      ),
      errors = process.stderr.transform(utf8.decoder).join();
  final Process process;
  final StreamIterator<String> lines;
  final Future<String> errors;

  static Future<_Worker> start(String executable, List<String> args) async {
    final worker = _Worker(await Process.start(executable, args));
    addTearDown(() async {
      worker.process.kill(ProcessSignal.sigkill);
      await worker.process.exitCode;
      await worker.lines.cancel();
    });
    return worker;
  }

  Future<void> expectLine(String value) async {
    while (await lines.moveNext().timeout(const Duration(seconds: 45))) {
      if (lines.current == value) return;
    }
    fail(
      'Worker exited with ${await process.exitCode} before "$value": ${await errors}',
    );
  }

  void resume() => process.stdin.writeln('continue');

  Future<void> kill() async {
    expect(process.kill(ProcessSignal.sigkill), isTrue);
    expect(await process.exitCode, isNonZero);
  }
}
