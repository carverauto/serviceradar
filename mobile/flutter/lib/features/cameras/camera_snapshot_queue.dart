import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'camera_api.dart';
import 'camera_models.dart';

/// Bounded-concurrency queue and in-memory LRU cache for camera snapshots and
/// recording block thumbnails.
///
/// Respects server `Retry-After` intervals per camera so 404/503 responses do
/// not trigger repeated polling loops.
class CameraSnapshotQueue {
  CameraSnapshotQueue({
    required this.api,
    this.maxConcurrent = 4,
    this.maxEntries = 120,
    DateTime Function()? now,
  }) : assert(maxConcurrent > 0),
       assert(maxEntries > 0),
       _now = now ?? DateTime.now;

  final CameraApi api;
  final int maxConcurrent;
  final int maxEntries;
  final DateTime Function() _now;

  final LinkedHashMap<String, _CacheEntry> _cache = LinkedHashMap();
  final Map<String, DateTime> _nextAllowedAt = {};
  final Map<String, CameraSnapshotResult> _lastNonImageResult = {};
  final Map<String, Future<Object?>> _inFlight = {};
  final Queue<_QueuedTask> _pending = Queue();

  int _activeCount = 0;
  int _generation = 0;
  bool _disposed = false;

  int get activeRequestCount => _activeCount;
  int get inFlightCount => _inFlight.length;
  int get cacheSize => _cache.length;

  /// Returns a cached snapshot image if present, promoting it in the LRU.
  CameraSnapshotImage? cachedSnapshot(String cameraId) {
    final entry = _touch(_snapshotKey(cameraId));
    return entry?.snapshot;
  }

  /// Returns a cached block thumbnail if present, promoting it in the LRU.
  Uint8List? cachedBlockThumbnail(String cameraId, String blockId) {
    final entry = _touch(_thumbnailKey(cameraId, blockId));
    return entry?.thumbnail;
  }

  /// Requests a snapshot for [cameraId].
  ///
  /// Honors per-camera `Retry-After` deadlines unless [force] is `true`.
  Future<CameraSnapshotResult> requestSnapshot(
    String cameraId, {
    bool force = false,
  }) {
    if (_disposed) {
      return Future.value(const CameraSnapshotError('Snapshot queue closed.'));
    }

    final key = _snapshotKey(cameraId);
    if (!force) {
      final cached = _touch(key)?.snapshot;
      if (cached != null) return Future.value(cached);

      final blockedUntil = _nextAllowedAt[cameraId];
      final currentTime = _now();
      if (blockedUntil != null && currentTime.isBefore(blockedUntil)) {
        final remaining = blockedUntil.difference(currentTime);
        final last = _lastNonImageResult[cameraId];
        if (last is CameraSnapshotNotAvailable) {
          return Future.value(
            CameraSnapshotNotAvailable(
              reason: last.reason,
              availabilityStatus: last.availabilityStatus,
              retryAfter: remaining,
            ),
          );
        }
        if (last is CameraSnapshotRetired) {
          return Future.value(last);
        }
        if (last is CameraSnapshotError) {
          return Future.value(
            CameraSnapshotError(last.message, retryAfter: remaining),
          );
        }
        return Future.value(
          CameraSnapshotNotAvailable(reason: 'pending', retryAfter: remaining),
        );
      }
    }

    final existing = _inFlight[key];
    if (existing != null) {
      return existing.then((value) => value as CameraSnapshotResult);
    }

    final gen = _generation;
    final completer = Completer<CameraSnapshotResult>();
    final future = completer.future;
    _inFlight[key] = future;

    _enqueue(
      _QueuedTask(
        run: () async {
          try {
            final result = await api.fetchSnapshot(cameraId);
            if (_generation == gen && !_disposed) {
              _recordSnapshotResult(cameraId, key, result);
            }
            if (!completer.isCompleted) completer.complete(result);
          } on Object catch (error) {
            final mapped = error is CameraApiException
                ? CameraSnapshotError(
                    error.userMessage,
                    retryAfter: error.retryAfter ?? const Duration(seconds: 30),
                  )
                : const CameraSnapshotError('Could not load camera snapshot.');
            if (_generation == gen && !_disposed) {
              _recordSnapshotResult(cameraId, key, mapped);
            }
            if (!completer.isCompleted) completer.complete(mapped);
          } finally {
            if (_generation == gen) {
              _inFlight.remove(key);
            }
          }
        },
        cancel: () {
          if (!completer.isCompleted) {
            completer.complete(
              const CameraSnapshotError('Snapshot request cancelled.'),
            );
          }
        },
      ),
    );

    return future;
  }

  /// Requests a JPEG thumbnail for a recorded timeline block.
  Future<Uint8List?> requestBlockThumbnail(String cameraId, String blockId) {
    if (_disposed || blockId.isEmpty) return Future.value(null);

    final key = _thumbnailKey(cameraId, blockId);
    final cached = _touch(key)?.thumbnail;
    if (cached != null) return Future.value(cached);

    final existing = _inFlight[key];
    if (existing != null) {
      return existing.then((value) => value as Uint8List?);
    }

    final gen = _generation;
    final completer = Completer<Uint8List?>();
    final future = completer.future;
    _inFlight[key] = future;

    _enqueue(
      _QueuedTask(
        run: () async {
          try {
            final bytes = await api.fetchBlockThumbnail(cameraId, blockId);
            final validBytes = (bytes != null && bytes.isNotEmpty)
                ? bytes
                : null;
            if (_generation == gen && !_disposed && validBytes != null) {
              _put(key, _CacheEntry.thumbnail(validBytes));
            }
            if (!completer.isCompleted) completer.complete(validBytes);
          } on Object {
            if (!completer.isCompleted) completer.complete(null);
          } finally {
            if (_generation == gen) {
              _inFlight.remove(key);
            }
          }
        },
        cancel: () {
          if (!completer.isCompleted) completer.complete(null);
        },
      ),
    );

    return future;
  }

  /// Clears cached stills, thumbnails, and retry deadlines (for sign-out or
  /// installation switching).
  void clear() {
    _generation++;
    _cache.clear();
    _nextAllowedAt.clear();
    _lastNonImageResult.clear();
    _inFlight.clear();
    while (_pending.isNotEmpty) {
      _pending.removeFirst().cancel();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    clear();
  }

  void _recordSnapshotResult(
    String cameraId,
    String key,
    CameraSnapshotResult result,
  ) {
    switch (result) {
      case CameraSnapshotImage():
        _nextAllowedAt.remove(cameraId);
        _lastNonImageResult.remove(cameraId);
        _put(key, _CacheEntry.snapshot(result));
      case CameraSnapshotNotAvailable(:final retryAfter):
        _lastNonImageResult[cameraId] = result;
        _nextAllowedAt[cameraId] = _now().add(retryAfter);
      case CameraSnapshotRetired():
        _lastNonImageResult[cameraId] = result;
        _nextAllowedAt[cameraId] = _now().add(const Duration(minutes: 5));
      case CameraSnapshotError(:final retryAfter):
        _lastNonImageResult[cameraId] = result;
        _nextAllowedAt[cameraId] = _now().add(retryAfter);
    }
  }

  void _enqueue(_QueuedTask task) {
    _pending.addLast(task);
    _pump();
  }

  void _pump() {
    while (!_disposed && _activeCount < maxConcurrent && _pending.isNotEmpty) {
      final task = _pending.removeFirst();
      _activeCount++;
      task.run().whenComplete(() {
        _activeCount--;
        _pump();
      });
    }
  }

  _CacheEntry? _touch(String key) {
    final entry = _cache.remove(key);
    if (entry != null) {
      _cache[key] = entry;
    }
    return entry;
  }

  void _put(String key, _CacheEntry entry) {
    _cache.remove(key);
    _cache[key] = entry;
    while (_cache.length > maxEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  String _snapshotKey(String cameraId) => 'snap:$cameraId';
  String _thumbnailKey(String cameraId, String blockId) =>
      'thumb:$cameraId:$blockId';
}

class _CacheEntry {
  const _CacheEntry._({this.snapshot, this.thumbnail});

  factory _CacheEntry.snapshot(CameraSnapshotImage snapshot) =>
      _CacheEntry._(snapshot: snapshot);

  factory _CacheEntry.thumbnail(Uint8List thumbnail) =>
      _CacheEntry._(thumbnail: thumbnail);

  final CameraSnapshotImage? snapshot;
  final Uint8List? thumbnail;
}

class _QueuedTask {
  const _QueuedTask({required this.run, required this.cancel});

  final Future<void> Function() run;
  final void Function() cancel;
}
