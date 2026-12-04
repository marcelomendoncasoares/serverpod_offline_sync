import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:serverpod/serverpod.dart';
import 'package:serverpod_offline_sync_server/serverpod_offline_sync_server.dart';
import 'package:serverpod_offline_sync_test_server/src/generated/protocol.dart'
    as server;
import 'package:test/test.dart';

import '../test_tools/postgres_migrations.dart';
import '../test_tools/serverpod_test_tools.dart';

void main() {
  for (final postgres in [false, true]) {
    final backend = postgres ? 'postgres' : 'sqlite';
    final directory = Directory(
      '${Directory.systemTemp.path}/recovery_${const Uuid().v4()}',
    );
    if (postgres) setUpAll(() => preparePostgresMigrations(directory));
    tearDownAll(() async {
      if (directory.existsSync()) await directory.delete(recursive: true);
    });
    withServerpod(
      'Given two $backend spaces with conflicting unique names and stale projections,',
      rollbackDatabase: RollbackDatabase.disabled,
      serverDirectory: postgres ? directory : null,
      configOverride: (config) => postgres
          ? config.copyWith(
              database: PostgresDatabaseConfig.embedded(
                dataPath: '${directory.path}/postgres',
                name: 'serverpod_test',
                maxConnectionCount: 8,
              ),
            )
          : config,
      (sessions, _) {
        test(
          'when processes stop after registry commit, during repair and between spaces, '
          'then a concurrent opener recovers committed facts, projected values and visibility.',
          () async {
            final raw = sessions.build();
            final seed = OfflineSyncDatabaseSession.wraps(
              raw,
              syncTables: server.syncTables,
            );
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
            final path = postgres
                ? '${directory.path}/postgres'
                : (await raw.db.unsafeQuery('PRAGMA database_list')).first[2] as String;
            final name = postgres
                ? (await raw.db.unsafeQuery('SELECT current_database()')).first.first
                      as String
                : '';
            Future<_Worker> open(String checkpoint, String operation) => _Worker.start([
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
              (await raw.db.unsafeQuery(
                'SELECT id FROM "unique" WHERE name = \'stale\'',
              )),
              hasLength(2),
            );

            final partial = await open('after-space-commit', 'capture');
            await partial.expectLine('after-space-commit');
            await partial.kill();
            expect(await _staleSpaces(raw), 1);
            expect(
              (await raw.db.unsafeQuery(
                'SELECT id FROM "unique" WHERE name = \'stale\'',
              )),
              hasLength(1),
            );

            final recovering = await open('before-space-commit', 'read');
            await recovering.expectLine('before-space-commit');
            final waiter = await open('none', 'read');
            await waiter.expectLine('opening');
            expect(await _staleSpaces(raw), 1);
            await recovering.kill();
            await waiter.expectLine('visible 4');
            await waiter.expectLine('ready');
            expect(await waiter.process.exitCode, 0);
            expect(await _staleSpaces(raw), 0);
            expect(await _snapshot(raw), expected);
          },
          timeout: const Timeout(Duration(minutes: 4)),
        );
      },
    );
  }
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

  static Future<_Worker> start(List<String> args) async {
    final worker = _Worker(
      await Process.start(Platform.resolvedExecutable, [
        'run',
        'test/integration/test_tools/projection_recovery_worker.dart',
        ...args,
      ]),
    );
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

  Future<void> kill() async {
    expect(process.kill(ProcessSignal.sigkill), isTrue);
    expect(await process.exitCode, isNonZero);
  }
}
