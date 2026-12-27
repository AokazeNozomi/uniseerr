/// Single authoritative policy governing adult content visibility across
/// UniSeerr.
final class AdultPolicy {
  const AdultPolicy._();

  static const Set<String> _adultRatings = <String>{
    'adult',
    'nsfw',
    'r18',
    '18+',
    'rx',
    'erotica',
    'explicit',
  };

  /// Returns `true` only when both the server setting and the user preference
  /// permit adult content.
  static bool effectiveAllowAdult({
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) => serverAllowAdult && userAllowAdult;

  /// Returns `true` when the item may be shown under the effective policy.
  static bool canView({
    required bool isAdult,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) =>
      !isAdult ||
      effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      );

  /// Returns the cache partition scope separating adult and SFW responses.
  static String cacheScope({
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) =>
      effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      )
      ? 'adult'
      : 'sfw';

  /// Classifies raw provider rating labels as adult.
  static bool isAdultRating(String? rawRating) {
    if (rawRating == null) {
      return false;
    }
    final normalized = rawRating.trim().toLowerCase();
    if (normalized.isEmpty) {
      return false;
    }
    if (_adultRatings.contains(normalized)) {
      return true;
    }
    final compact = normalized.replaceAll('-', '').replaceAll(' ', '');
    return compact == 'r18';
  }
}
