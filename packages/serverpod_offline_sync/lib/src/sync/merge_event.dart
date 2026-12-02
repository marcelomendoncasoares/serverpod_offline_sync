import 'dart:async';

import 'package:uuid/uuid.dart';

import '../hlc/hlc.dart';

/// Called with each [OfflineSyncMergeEvent] of a sync session.
typedef OfflineSyncOnMergeSuccess =
    FutureOr<void> Function(OfflineSyncMergeEvent event);

/// Changes a sync session committed for one space.
///
/// Each event reports one batch in one direction, relative to the node that
/// observes it: [receivedHlc] after this node commits a batch from the peer,
/// or [sentHlc] after the peer acknowledges committing a batch from this node.
/// A batch that changes nothing for a space reports nothing for it.
///
/// The event stays at space level. A replayed or stale change can merge without
/// changing any row, and projection can change rows the batch never named, so
/// an observer that needs row details reads the committed state.
final class OfflineSyncMergeEvent {
  /// Creates an event for one space and one batch.
  const OfflineSyncMergeEvent({
    required this.syncingUserId,
    required this.spaceUuid,
    required this.peerNodeId,
    required this.syncedHlc,
    this.receivedHlc,
    this.sentHlc,
    this.affectedTables = const {},
  });

  /// User whose sync session is running.
  ///
  /// On the server, this is the authenticated user, never an ID the client
  /// claims. For received changes, it is the user who uploaded them, not
  /// necessarily the author of every change.
  final UuidValue syncingUserId;

  /// Public UUID of the personal or shared space the batch changed.
  final UuidValue spaceUuid;

  /// Node ID the peer announced when the session started.
  ///
  /// It identifies the remote replica, not an authenticated user.
  final UuidValue peerNodeId;

  /// Highest HLC this session has committed for the space in either direction.
  ///
  /// It never decreases within a session, but it is not a unique event ID.
  final Hlc syncedHlc;

  /// Highest HLC of the received batch for this space, which this node has
  /// committed; `null` when the event reports sent changes.
  final Hlc? receivedHlc;

  /// Highest HLC this node sent for the space in a batch the peer acknowledged
  /// committing; `null` when the event reports received changes.
  final Hlc? sentHlc;

  /// Domain tables whose rows or visibility may have changed on this node.
  ///
  /// The set can include tables whose rows did not end up changing. It is empty
  /// for sent changes and for received changes that only update sync metadata.
  final Set<String> affectedTables;

  @override
  String toString() =>
      'OfflineSyncMergeEvent(syncingUserId: $syncingUserId, '
      'spaceUuid: $spaceUuid, peerNodeId: $peerNodeId, '
      'syncedHlc: $syncedHlc, receivedHlc: $receivedHlc, sentHlc: $sentHlc, '
      'affectedTables: $affectedTables)';
}
