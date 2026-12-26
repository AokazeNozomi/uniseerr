import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'integration_service.dart';

/// Delivery state contains no credentials. Bind it to the configured destination
/// so replacing an instance cannot inherit another server's verification.
final class VerifiedProviderSync {
  VerifiedProviderSync(
    this.database,
    this.integrations,
    this.userId,
    this.providerId, {
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final UniseerrDatabase database;
  final IntegrationService integrations;
  final int userId;
  final String providerId;
  final DateTime Function() _clock;

  String _key(ServiceInstanceRecord target) {
    final origin = sha256.convert(utf8.encode(target.baseUrl));
    return 'provider-sync/$userId/$providerId/${target.id}/$origin';
  }

  bool _secure(ServiceInstanceRecord target) {
    final uri = Uri.tryParse(target.baseUrl);
    if (uri == null ||
        uri.userInfo.isNotEmpty ||
        uri.host.isEmpty ||
        (target.apiKey ?? '').trim().isEmpty) {
      return false;
    }
    return uri.scheme == 'https' ||
        (uri.scheme == 'http' &&
            (uri.host == 'localhost' ||
                InternetAddress.tryParse(uri.host)?.isLoopback == true));
  }

  Map<String, Object?> status(ServiceInstanceRecord target) {
    final state = database.getSetting(_key(target));
    final originals = state?.startsWith('originals/') == true;
    final timestamp = originals ? state!.substring(10) : state;
    final verified = timestamp != null && DateTime.tryParse(timestamp) != null;
    return {
      'instanceId': target.id,
      'instanceName': target.name,
      'kind': target.kind.wireValue,
      'synced': verified,
      if (verified) 'syncedAt': timestamp,
      if (verified && originals) 'downloads': true,
      if (!verified)
        'message': switch (state) {
          'revoking' => 'Disconnect pending',
          'failed' => 'Verification failed',
          'unreachable' => 'Could not check receiver',
          'incompatible' => 'Update the receiving app',
          _ =>
            _secure(target)
                ? 'Not synced'
                : 'Requires HTTPS or loopback and an API key',
        },
    };
  }

  bool pending(ServiceInstanceRecord target) =>
      database.getSetting(_key(target)) == 'revoking';

  Future<void> deliver(
    ServiceInstanceRecord target,
    List<ProviderCookie> cookies, {
    bool originals = false,
    bool rethrowBeforeSend = true,
  }) async {
    if (!_secure(target)) {
      if (originals && rethrowBeforeSend) {
        throw const ForbiddenError('Use HTTPS and configure an API key.');
      }
      return;
    }
    final key = _key(target);
    if (pending(target) && !await revoke(target)) return;
    final previous = database.getSetting(key);
    var sent = false;
    final client = integrations.createFulfillmentClient(target);
    try {
      final response = await client.providerSession(userId, providerId);
      final revision = response['revision'];
      if (originals && response['downloadProtocol'] != 'originals-v1') {
        if (rethrowBeforeSend) {
          throw const ServiceUnavailableError(
            'Update the receiver to enable downloads.',
          );
        }
        database.setSetting(
          key,
          _mayHaveSession(previous) ? 'failed' : 'incompatible',
        );
        return;
      }
      if (response['sessionProtocol'] != 'verified-v1' ||
          revision is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{32}$').hasMatch(revision)) {
        database.setSetting(
          key,
          _mayHaveSession(previous) ? 'failed' : 'incompatible',
        );
        return;
      }
      // Record possible delivery before sending, even if the response is lost.
      database.setSetting(key, 'failed');
      sent = true;
      await client.syncProviderSession(
        userId: userId,
        providerId: providerId,
        sessionPayload: {
          'sessionProtocol': originals ? 'originals-v1' : 'verified-v1',
          'revision': revision,
          'cookies': cookies.map((cookie) => cookie.toJson()).toList(),
        },
      );
      final timestamp = _clock().toUtc().toIso8601String();
      database.setSetting(key, originals ? 'originals/$timestamp' : timestamp);
    } on Object {
      if (originals && rethrowBeforeSend && !sent) rethrow;
      database.setSetting(
        key,
        sent || _mayHaveSession(previous) ? 'failed' : 'unreachable',
      );
    } finally {
      client.close();
    }
  }

  bool _mayHaveSession(String? state) =>
      state != null && state != 'incompatible' && state != 'unreachable';

  Future<bool> revoke(ServiceInstanceRecord target) async {
    final key = _key(target);
    final state = database.getSetting(key);
    if (state == null) return true;
    if (!_mayHaveSession(state)) {
      database.deleteSetting(key);
      return true;
    }
    database.setSetting(key, 'revoking');
    if (!target.enabled || !_secure(target)) return false;
    final client = integrations.createFulfillmentClient(target);
    try {
      await client.clearProviderSession(userId: userId, providerId: providerId);
      database.deleteSetting(key);
      return true;
    } on Object {
      return false;
    } finally {
      client.close();
    }
  }
}
