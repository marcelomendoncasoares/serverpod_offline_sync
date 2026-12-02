import 'dart:async';
import 'dart:math' show max;

import 'package:serverpod/serverpod.dart';
import 'package:serverpod_offline_sync/serverpod_offline_sync.dart';
import 'package:serverpod_shared/log.dart' show LogConvenience, log;

import 'commit_hints.dart';
import 'message_central_commit_hints.dart';
import 'offline_sync_spaces.dart';
import 'postgres_commit_hints.dart' show PostgresSyncCommitHints;

/// Called on the server with each [OfflineSyncMergeEvent] of a sync session,
/// whichever client runs it.
///
/// [session] is the session that runs the sync, and it stays open only while
/// the callback runs. Work queued for later opens its own session and keeps the
/// identifiers it needs from the event.
typedef OfflineSyncServerOnMergeSuccess =
    FutureOr<void> Function(Session session, OfflineSyncMergeEvent event);

/// The CRDT sync configured per [Serverpod] instance.
///
/// Keyed by the [Serverpod] instance so each pod owns its own [OfflineSyncEngine] (and
/// the [OfflineSyncDatabaseContext] it carries) instead of sharing a single
/// process-wide singleton.
final _offlineSyncByServerpod = Expando<OfflineSyncEngine>('offlineSync');
final _configurationByServerpod = Expando<_OfflineSyncConfiguration>(
  'offlineSyncConfiguration',
);
final _commitHintsByServerpod = Expando<_CommitHintBinding>('offlineSyncHints');
final _hintShutdownRegistered = Expando<bool>('offlineSyncHintShutdown');

/// What the application configured with
/// [OfflineSyncInitialize.configureOfflineSync]. Kept apart from the engine so
/// it survives generated initialization in either order.
class _OfflineSyncConfiguration {
  OfflineSyncServerOnMergeSuccess? onMergeSuccess;
}

class _CommitHintBinding {
  _CommitHintBinding(this.transport, OfflineSyncDatabaseContext context)
    : subscription = transport.changes.listen(
        context.receiveCommittedSpaces,
        onError: (Object error, StackTrace stack) {
          log.warning(
            'Offline sync could not receive commit hints: $error. Recovery '
            'polling still delivers the changes.',
          );
        },
      );

  final OfflineSyncCommitHints transport;
  final StreamSubscription<Map<UuidValue, int>> subscription;

  Future<void> close({bool closeTransport = true}) async {
    await subscription.cancel();
    if (closeTransport) await transport.close();
  }
}

/// Intercepts each Serverpod session database with a CRDT-aware database once
/// [OfflineSyncInitialize.initializeOfflineSync] has configured sync.
///
/// When sync has not been configured for the session's [Serverpod], the
/// original [inner] database is returned unchanged.
Database offlineSyncDatabaseInterceptor(Session session, Database inner) {
  final offlineSync = _offlineSyncByServerpod[session.server.serverpod];
  return offlineSync?.wrapDatabase(inner) ?? inner;
}

/// Extension methods for [Serverpod] to configure the CRDT sync on the server.
extension OfflineSyncInitialize on Serverpod {
  /// Configures the CRDT sync with the given sync tables.
  ///
  /// Must be called during server startup before any sync requests are made.
  /// Will override any previous initialization for this [Serverpod] instance.
  ///
  /// The [Serverpod] instance must be constructed with [offlineSyncDatabaseInterceptor]
  /// as its `databaseInterceptor`. Otherwise each session's [Session.db] stays a
  /// plain database and server-side ORM mutations on synced tables are not
  /// CRDT-tracked.
  ///
  /// [syncBatchSize] controls the maximum number of merge changes carried by
  /// each sync stream chunk.
  ///
  /// [continuousSyncInterval] controls how long a continuous sync session waits
  /// after completing one sync round before checking for local changes again.
  ///
  /// [maxConcurrentMerges] bounds merges using database connections. Merges that
  /// share a user clock or space queue before acquiring a connection. Defaults
  /// to half the configured pool size (at least one), or five for an unlimited
  /// pool. Transaction locks still serialize work across server instances.
  ///
  /// [commitHints] wakes streams on other processes after commits. It defaults
  /// to [MessageCentralSyncCommitHints], which reaches the other processes
  /// when Redis is enabled and only drops its own messages without Redis.
  /// Pass another transport, such as [PostgresSyncCommitHints], to replace it,
  /// or [OfflineSyncCommitHints.none] to turn hints off. This Serverpod
  /// instance owns the transport and closes it on shutdown or replacement.
  /// Durable polling remains enabled for missed hints. A transport must not be
  /// shared by different Serverpod instances.
  void initializeOfflineSync({
    required List<Table> syncTables,
    int syncBatchSize = OfflineSyncEngine.defaultSyncBatchSize,
    Duration continuousSyncInterval = OfflineSyncEngine.defaultContinuousSyncInterval,
    int? maxConcurrentMerges,
    OfflineSyncCommitHints? commitHints,
  }) {
    final selected = commitHints ?? MessageCentralSyncCommitHints(this);
    final hints = identical(selected, OfflineSyncCommitHints.none) ? null : selected;
    final context = OfflineSyncDatabaseContext(
      syncTables: syncTables,
      serializationManager: serializationManager,
      onCommittedSpaces: hints?.publish,
      maxConcurrentMerges:
          maxConcurrentMerges ??
          max(1, (config.database?.maxConnectionCount ?? 10) ~/ 2),
    );
    final previous = _commitHintsByServerpod[this];
    _commitHintsByServerpod[this] = null;
    if (previous != null) {
      unawaited(
        previous
            .close(closeTransport: !identical(previous.transport, hints))
            .catchError((Object error) {
              log.warning(
                'Offline sync could not close the replaced commit hint '
                'transport: $error.',
              );
            }),
      );
    }
    if (hints != null) {
      _commitHintsByServerpod[this] = _CommitHintBinding(hints, context);
      if (_hintShutdownRegistered[this] != true) {
        _hintShutdownRegistered[this] = true;
        experimental.shutdownTasks.addTask('offlineSyncCommitHints', () async {
          final binding = _commitHintsByServerpod[this];
          _commitHintsByServerpod[this] = null;
          await binding?.close();
        });
      }
    }
    _offlineSyncByServerpod[this] = OfflineSyncEngine(
      syncTables: syncTables,
      serializationManager: serializationManager,
      syncBatchSize: syncBatchSize,
      continuousSyncInterval: continuousSyncInterval,
      databaseContext: context,
    );
  }

  /// Configures how the offline sync of this [Serverpod] reacts to sync
  /// sessions.
  ///
  /// The generated `Serverpod` class already calls [initializeOfflineSync], so
  /// call this from the application's startup code:
  ///
  /// ```dart
  /// final pod = Serverpod(args, Protocol(), Endpoints());
  ///
  /// pod.configureOfflineSync(
  ///   onMergeSuccess: (session, event) async {
  ///     if (event is! OfflineSyncReceivedMerge) return;
  ///     await notifyViewers(session, event.spaceUuid);
  ///   },
  /// );
  ///
  /// await pod.start();
  /// ```
  ///
  /// [onMergeSuccess] receives each [OfflineSyncMergeEvent] of every sync
  /// session on this pod, including sessions already running. It runs in
  /// addition to the callback passed to [OfflineSyncSession.sync], not instead
  /// of it. If it throws, the error is logged, and neither the sync session nor
  /// the other callback is affected. The session waits for it before going on,
  /// so keep it short and queue longer work. Delivery is best effort: a lost
  /// connection or a restart can skip events, and a replayed batch can report
  /// one again.
  ///
  /// Arguments left `null` keep their current configuration. Calling this
  /// before or after [initializeOfflineSync] has the same effect.
  void configureOfflineSync({OfflineSyncServerOnMergeSuccess? onMergeSuccess}) {
    final configuration = _configurationByServerpod[this] ??=
        _OfflineSyncConfiguration();
    if (onMergeSuccess != null) configuration.onMergeSuccess = onMergeSuccess;
  }
}

/// Session-bound CRDT services configured for a [Serverpod] instance.
///
/// This facade is ephemeral: each `Session.offlineSync` access creates a small wrapper
/// around the shared [OfflineSyncEngine] instance and the current [Session].
class OfflineSyncSession {
  /// Creates CRDT services bound to a session.
  OfflineSyncSession(this._session, this._sync);

  final Session _session;
  final OfflineSyncEngine _sync;

  /// Returns the server-side space management service.
  OfflineSyncSpaces get spaces => OfflineSyncSpaces(_session);

  /// Runs a CRDT sync session with this [OfflineSyncSession]'s [Session] bound.
  ///
  /// Each [OfflineSyncMergeEvent] goes to the callback configured with
  /// [OfflineSyncInitialize.configureOfflineSync] and then to [onMergeSuccess].
  /// If either throws, the error is logged on the session, and neither the
  /// sync session nor the other callback is affected.
  Stream<OfflineSyncStreamEvent> sync({
    required UuidValue userId,
    required Stream<OfflineSyncStreamEvent> inbound,
    required OfflineSyncPeerMode mode,
    bool once = false,
    OfflineSyncOnMergeSuccess? onMergeSuccess,
  }) {
    final serverpod = _session.server.serverpod;
    return _sync.sync(
      _session,
      userId: userId,
      inbound: inbound,
      once: once,
      mode: mode,
      onMergeSuccess: (event) async {
        // Read for each event, so configuring a running pod reaches every session.
        final configured = _configurationByServerpod[serverpod]?.onMergeSuccess;
        if (configured != null) {
          await _report('configured', () => configured(_session, event), event);
        }
        if (onMergeSuccess != null) {
          await _report('session', () => onMergeSuccess(event), event);
        }
      },
    );
  }

  Future<void> _report(
    String callback,
    FutureOr<void> Function() report,
    OfflineSyncMergeEvent event,
  ) async {
    try {
      await report();
    } on Object catch (error, stackTrace) {
      _session.log(
        'The $callback onMergeSuccess callback failed for $event. The changes '
        'stay committed and the sync session continues.',
        level: LogLevel.error,
        exception: error,
        stackTrace: stackTrace,
      );
    }
  }
}

/// Extension to access CRDT services for [Session] from the [Serverpod] instance.
extension OfflineSyncSessionExtension on Session {
  /// Returns the CRDT services configured for this session.
  OfflineSyncSession get offlineSync {
    final sync = _offlineSyncByServerpod[server.serverpod];
    if (sync == null) {
      throw StateError(
        'The OfflineSyncEngine has not been initialized for this Serverpod instance. '
        'Call pod.initializeOfflineSync(...) during server startup to configure '
        'the CRDT sync.',
      );
    }
    return OfflineSyncSession(this, sync);
  }
}
