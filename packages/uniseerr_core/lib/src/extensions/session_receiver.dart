import 'dart:convert';
import 'dart:math';

import '../errors/domain_errors.dart';
import 'cookies.dart';

/// A preflight ticket is valid for one user, provider and running receiver.
/// Restart, disconnect and successful replacement invalidate older writes.
final class SessionReceiver {
  SessionReceiver(this.store);

  final ProviderCookieStore store;
  static final _random = Random.secure();
  static const Duration _ticketLifetime = Duration(minutes: 3);
  ({String value, DateTime expires})? _ticket;
  DateTime _lastUsed = DateTime.now();
  int _generation = 0;

  int get generation => _generation;
  DateTime get lastUsed => _lastUsed;

  bool isEvictable(DateTime now) {
    final ticket = _ticket;
    if (ticket != null) {
      return !ticket.expires.isAfter(now);
    }
    return now.difference(_lastUsed) >= _ticketLifetime;
  }

  void _invalidate() {
    _ticket = null;
    _lastUsed = DateTime.now();
    _generation++;
  }

  Future<Map<String, Object?>> status() async {
    final cookies = await store.load();
    final now = DateTime.now();
    _lastUsed = now;
    if (_ticket != null && !_ticket!.expires.isAfter(now)) {
      _ticket = null;
    }
    final ticket = _ticket ??= (
      value: base64Url.encode(List.generate(24, (_) => _random.nextInt(256))),
      expires: now.add(_ticketLifetime),
    );
    return {
      'saved': cookies.isNotEmpty,
      'configured': cookies.isNotEmpty,
      'cookieCount': cookies.length,
      'sessionProtocol': 'verified-v1',
      'revision': ticket.value,
    };
  }

  void check(Object? revision) {
    final ticket = _ticket;
    final now = DateTime.now();
    if (ticket == null ||
        ticket.value != revision ||
        !ticket.expires.isAfter(now)) {
      throw const ConflictError(
        'Session changed. Check the receiver and retry.',
      );
    }
    _lastUsed = now;
  }

  Future<void> replace(Object? revision, List<ProviderCookie> cookies) async {
    check(revision);
    await store.save(
      cookies,
      beforeCommit: () {
        check(revision);
        _invalidate();
      },
    );
  }

  Future<void> revoke() async {
    _invalidate();
    await store.clear();
  }
}
