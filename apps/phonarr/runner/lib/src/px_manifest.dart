import 'package:meta/meta.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Immutable, validated manifest read from `Payload/source.json` inside a `.px`
/// extension package.
@immutable
final class PxManifest {
  const PxManifest._({
    required this.id,
    required this.name,
    required this.version,
    required this.baseUrl,
    required this.allowedHosts,
    required this.jpProxyPolicy,
    required this.contentRating,
    required this.languages,
    required this.capabilities,
  });

  /// Constructs and strictly validates a [PxManifest].
  factory PxManifest({
    required String id,
    required String name,
    required String version,
    required String baseUrl,
    required List<String> allowedHosts,
    JpProxyPolicy jpProxyPolicy = JpProxyPolicy.never,
    required String contentRating,
    List<String> languages = const <String>[],
    List<String> capabilities = const <String>[],
  }) {
    final validatedId = validateSafeIdentifier(id, fieldName: 'id');
    final validatedName = _requireNonEmptyText(name, 'name');
    final validatedVersion = _requireNonEmptyText(version, 'version');
    final normalizedHosts = normalizeAllowedHosts(allowedHosts);
    final validatedBaseUri = validateAllowedPublicHttpUrl(
      baseUrl,
      allowedHosts: normalizedHosts,
    );
    final validatedRating = _requireNonEmptyText(
      contentRating,
      'contentRating',
    );
    final validatedLanguages = List<String>.unmodifiable(
      languages.map((entry) => _requireNonEmptyText(entry, 'languages')),
    );
    final validatedCapabilities = List<String>.unmodifiable(
      capabilities.map((entry) => _requireNonEmptyText(entry, 'capabilities')),
    );

    return PxManifest._(
      id: validatedId,
      name: validatedName,
      version: validatedVersion,
      baseUrl: validatedBaseUri.toString(),
      allowedHosts: normalizedHosts,
      jpProxyPolicy: jpProxyPolicy,
      contentRating: validatedRating,
      languages: validatedLanguages,
      capabilities: validatedCapabilities,
    );
  }

  /// Parses and strictly validates a manifest JSON object.
  factory PxManifest.fromJson(Map<String, Object?> json) {
    final id = _requireStringField(json, 'id');
    final name = _requireStringField(json, 'name');
    final version = _requireStringField(json, 'version');
    final baseUrl = _requireStringField(json, 'baseUrl');
    final allowedHosts = _requireStringListField(json, 'allowedHosts');
    final contentRating = _requireStringField(json, 'contentRating');

    final rawProxyPolicy = json['jpProxyPolicy'];
    final JpProxyPolicy jpProxyPolicy;
    if (rawProxyPolicy == null) {
      jpProxyPolicy = JpProxyPolicy.never;
    } else if (rawProxyPolicy is String) {
      try {
        jpProxyPolicy = JpProxyPolicy.fromWireValue(rawProxyPolicy);
      } on FormatException catch (error) {
        throw ValidationError(error.message);
      }
    } else {
      throw const ValidationError(
        'Manifest field "jpProxyPolicy" must be a string.',
      );
    }

    final languages = _optionalStringListField(json, 'languages');
    final capabilities = _optionalStringListField(json, 'capabilities');

    return PxManifest(
      id: id,
      name: name,
      version: version,
      baseUrl: baseUrl,
      allowedHosts: allowedHosts,
      jpProxyPolicy: jpProxyPolicy,
      contentRating: contentRating,
      languages: languages,
      capabilities: capabilities,
    );
  }

  final String id;
  final String name;
  final String version;
  final String baseUrl;
  final List<String> allowedHosts;
  final JpProxyPolicy jpProxyPolicy;
  final String contentRating;
  final List<String> languages;
  final List<String> capabilities;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'version': version,
    'baseUrl': baseUrl,
    'allowedHosts': allowedHosts,
    'jpProxyPolicy': jpProxyPolicy.wireValue,
    'contentRating': contentRating,
    'languages': languages,
    'capabilities': capabilities,
  };

  static String _requireNonEmptyText(String value, String fieldName) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      throw ValidationError('Manifest field "$fieldName" must not be empty.');
    }
    return trimmed;
  }

  static String _requireStringField(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! String) {
      throw ValidationError('Manifest field "$key" must be a string.');
    }
    return value;
  }

  static List<String> _requireStringListField(
    Map<String, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value is! List) {
      throw ValidationError('Manifest field "$key" must be a list of strings.');
    }
    return _readStringList(value, key);
  }

  static List<String> _optionalStringListField(
    Map<String, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value == null) {
      return const <String>[];
    }
    if (value is! List) {
      throw ValidationError('Manifest field "$key" must be a list of strings.');
    }
    return _readStringList(value, key);
  }

  static List<String> _readStringList(List<Object?> raw, String key) {
    final result = <String>[];
    for (final item in raw) {
      if (item is! String) {
        throw ValidationError(
          'Manifest field "$key" must contain only strings.',
        );
      }
      result.add(item);
    }
    return result;
  }
}
