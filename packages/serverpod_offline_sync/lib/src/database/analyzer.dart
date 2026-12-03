part of 'database.dart';

/// Analyzes like the delegate's analyzer, with [database] pointing back at the
/// [OfflineSyncDatabase] that wraps the delegate.
///
/// A proxy in front of an [OfflineSyncDatabase], such as the database that
/// `serverpod_test` gives its sessions, hides it but forwards
/// [Database.analyzer]. Through this analyzer, `analyzer.database` still
/// reaches the [OfflineSyncDatabase] (see [OfflineSyncDatabaseAccess]).
class _OfflineSyncDatabaseAnalyzer extends DatabaseAnalyzer {
  _OfflineSyncDatabaseAnalyzer(OfflineSyncDatabase database, this._delegate)
    : super(database: database);

  final DatabaseAnalyzer _delegate;

  @override
  Future<DatabaseDefinition> analyze() => _delegate.analyze();

  @override
  Future<String> getCurrentDatabaseName() => _delegate.getCurrentDatabaseName();

  @override
  Future<List<TableDefinition>> getTableDefinitions() =>
      _delegate.getTableDefinitions();

  @override
  Future<List<ColumnDefinition>> getColumnDefinitions({
    required String schemaName,
    required String tableName,
  }) => _delegate.getColumnDefinitions(
    schemaName: schemaName,
    tableName: tableName,
  );

  @override
  Future<List<IndexDefinition>> getIndexDefinitions({
    required String schemaName,
    required String tableName,
  }) => _delegate.getIndexDefinitions(
    schemaName: schemaName,
    tableName: tableName,
  );

  @override
  Future<List<ForeignKeyDefinition>> getForeignKeyDefinitions({
    required String schemaName,
    required String tableName,
  }) => _delegate.getForeignKeyDefinitions(
    schemaName: schemaName,
    tableName: tableName,
  );
}
