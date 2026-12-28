import '../../security/proxy_trust.dart';

/// Authentication mode governing browser access to a `*arr` receiver service.
enum AuthMode {
  local('local'),
  external('external');

  const AuthMode(this.wireValue);

  final String wireValue;

  /// Parses an `AUTH_MODE` value, throwing [FormatException] for unknown modes.
  static AuthMode parse(String raw) {
    final normalized = raw.trim().toLowerCase();
    for (final mode in AuthMode.values) {
      if (mode.wireValue == normalized) {
        return mode;
      }
    }
    throw FormatException(
      'Invalid AUTH_MODE "$raw". Expected "local" or "external".',
    );
  }
}

/// Configuration contract consumed by [AuthService] on `*arr` receiver servers.
abstract interface class ArrAuthConfig {
  AuthMode get authMode;
  String? get apiKey;
  String? get publicBaseUrl;
  TrustedProxyPolicy get trustedProxyPolicy;
  bool get hasValidTrustedProxyPolicy;
}
