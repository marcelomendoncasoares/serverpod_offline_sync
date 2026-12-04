import 'package:serverpod_database/serverpod_database.dart'
    show DatabaseSerializationManager, Table, TableDefinition;
import 'package:serverpod_offline_sync_server/serverpod_offline_sync_server.dart'
    hide Protocol;
import 'package:serverpod_offline_sync_test_client/serverpod_offline_sync_test_client.dart'
    as app;
import 'package:test/test.dart';
import '../test_tools/client_session.dart';

class _SchemaWithAuditAddress extends DatabaseSerializationManager {
  @override
  Table? getTableForType(Type type) => app.Protocol().getTableForType(type);

  @override
  List<TableDefinition> getTargetTableDefinitions() {
    final schema = app.Protocol().getTargetTableDefinitions();
    final address = schema.singleWhere(
      (t) => t.name == 'address' && t.schema == 'public',
    );
    return [
      ...schema,
      address.copyWith(
        schema: 'audit',
        dartName: 'HistoricalAddress',
        foreignKeys: [],
        indexes: [],
      ),
    ];
  }
}

void main() {
  initTestClientSession(createSessionPerTest: false);
  test('Given a unique foreign key to an untracked person, when initializing, '
      'then the diagnostic identifies the foreign key and both endpoints.', () async {
    final session = OfflineSyncDatabaseSession.wraps(
      await createAdditionalTestSession(),
      syncTables: [app.Address.t],
    );
    await expectLater(
      session.db.initialize(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'constraint',
          contains('address_fk_1: public.address(inhabitantId) -> public.person(id)'),
        ),
      ),
    );
  });
  for (final audit in [false, true]) {
    test(
      'Given a public address and ${audit ? 'a same-named audit table' : 'no audit table'}, '
      'when deleting its inhabitant, then the public address enforces the relation.',
      () async {
        final raw = await createAdditionalTestSession();
        final s = OfflineSyncDatabaseSession.wraps(
          raw,
          syncTables: app.syncTables,
          context: OfflineSyncDatabaseContext(
            syncTables: app.syncTables,
            serializationManager: audit ? _SchemaWithAuditAddress() : app.Protocol(),
          ),
        );
        final ordinaryHash = OfflineSyncEngine.computeSyncTablesHash(
          app.syncTables,
          tableDefinitions: app.Protocol().getTargetTableDefinitions(),
        );
        expect(
          OfflineSyncEngine.computeSyncTablesHash(
            app.syncTables,
            tableDefinitions: _SchemaWithAuditAddress().getTargetTableDefinitions(),
          ),
          ordinaryHash,
        );
        await s.db.initialize();
        final person = await s.db.transactionForUser(
          testCrdtUserId,
          (tx) =>
              app.Person.db.insertRow(s, app.Person(name: 'occupant'), transaction: tx),
        );
        final address = await s.db.transactionForUser(
          testCrdtUserId,
          (tx) => app.Address.db.insertRow(
            s,
            app.Address(street: 'Oak', inhabitantId: person.id),
            transaction: tx,
          ),
        );
        await expectLater(
          s.db.transactionForUser(
            testCrdtUserId,
            (tx) => app.Person.db.deleteRow(s, person, transaction: tx),
          ),
          throwsA(isA<Exception>()),
        );
        expect(
          (await app.Address.db.findById(s, address.id!))!.inhabitantId,
          person.id,
        );
      },
    );
  }
}
