import 'dart:collection';

import '../errors/domain_errors.dart';
import 'proxy_trust.dart';

/// Bounded LRU sliding-window rate limiter.
///
/// When [normalizeIpKeys] is `true`, keys are normalized via
/// [normalizeRateLimitIp] so IPv6 `/64` allocations share a single bucket.
class BoundedRateLimiter {
  BoundedRateLimiter({
    required this.maxRequests,
    required this.window,
    this.maxBuckets = 10000,
    this.normalizeIpKeys = false,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    if (maxRequests <= 0) {
      throw ArgumentError.value(maxRequests, 'maxRequests', 'Must be > 0.');
    }
    if (window <= Duration.zero) {
      throw ArgumentError.value(window, 'window', 'Must be > Duration.zero.');
    }
    if (maxBuckets <= 0) {
      throw ArgumentError.value(maxBuckets, 'maxBuckets', 'Must be > 0.');
    }
  }

  final int maxRequests;
  final Duration window;
  final int maxBuckets;
  final bool normalizeIpKeys;
  final DateTime Function() _clock;

  final LinkedHashMap<String, Queue<DateTime>> _buckets =
      LinkedHashMap<String, Queue<DateTime>>();

  /// Number of currently tracked buckets.
  int get bucketCount => _buckets.length;

  String _normalizeKey(String rawKey) =>
      normalizeIpKeys ? normalizeRateLimitIp(rawKey) : rawKey;

  Queue<DateTime>? _pruneExisting(String key, DateTime cutoff) {
    final timestamps = _buckets.remove(key);
    if (timestamps == null) {
      return null;
    }
    while (timestamps.isNotEmpty && !timestamps.first.isAfter(cutoff)) {
      timestamps.removeFirst();
    }
    if (timestamps.isEmpty) {
      return null;
    }
    _buckets[key] = timestamps;
    return timestamps;
  }

  Queue<DateTime> _getOrCreateBucket(String key, DateTime cutoff) {
    final existing = _pruneExisting(key, cutoff);
    if (existing != null) {
      return existing;
    }
    if (_buckets.length >= maxBuckets) {
      _buckets.removeWhere(
        (_, bucket) => bucket.isEmpty || !bucket.last.isAfter(cutoff),
      );
      if (_buckets.length >= maxBuckets) {
        _buckets.remove(_buckets.keys.first);
      }
    }
    final created = Queue<DateTime>();
    _buckets[key] = created;
    return created;
  }

  void _throwIfExceeded(Queue<DateTime> timestamps, DateTime now) {
    if (timestamps.length >= maxRequests) {
      final retryAfter = timestamps.first.add(window).difference(now);
      throw RateLimitError(
        'Rate limit exceeded. Try again later.',
        retryAfter: retryAfter.isNegative ? Duration.zero : retryAfter,
      );
    }
  }

  /// Throws [RateLimitError] when [rawKey] has already reached [maxRequests]
  /// within [window] without recording a new attempt.
  void ensureAllowed(String rawKey) {
    final key = _normalizeKey(rawKey);
    final now = _clock().toUtc();
    final timestamps = _pruneExisting(key, now.subtract(window));
    if (timestamps != null) {
      _throwIfExceeded(timestamps, now);
    }
  }

  /// Records an event against [rawKey] without rejecting it.
  void record(String rawKey) {
    final key = _normalizeKey(rawKey);
    final now = _clock().toUtc();
    final timestamps = _getOrCreateBucket(key, now.subtract(window));
    timestamps.addLast(now);
  }

  /// Clears any tracked history for [rawKey].
  void reset(String rawKey) {
    _buckets.remove(_normalizeKey(rawKey));
  }

  /// Records a request against [rawKey] and throws [RateLimitError] when the
  /// sliding-window limit is exceeded.
  void check(String rawKey) {
    final key = _normalizeKey(rawKey);
    final now = _clock().toUtc();
    final timestamps = _getOrCreateBucket(key, now.subtract(window));
    _throwIfExceeded(timestamps, now);
    timestamps.addLast(now);
  }

  /// Drops all tracked rate-limit buckets.
  void clear() => _buckets.clear();
}
