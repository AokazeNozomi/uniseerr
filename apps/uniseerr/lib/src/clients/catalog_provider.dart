import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';

/// Apply portal policy after decoding the canonical extension result.
class CatalogProvider {
  CatalogProvider(this.extension);
  final CatalogExtension extension;

  Future<List<CatalogItem>> list(
    String operation,
    Map<String, Object?> input,
    bool allowAdult,
  ) async {
    final items = await extension.items(operation, input);
    return items
        .map(CatalogItem.fromJson)
        .where(
          (item) => AdultPolicy.canView(
            isAdult: item.isAdult,
            serverAllowAdult: allowAdult,
            userAllowAdult: allowAdult,
          ),
        )
        .toList();
  }

  Future<CatalogDetail> detail(
    Map<String, Object?> input,
    bool allowAdult,
  ) async {
    final items = await extension.items('detail', input);
    if (items.isEmpty) throw const NotFoundError('Media not found.');
    if (items.length != 1) {
      throw const UpstreamError(
        'Catalog provider returned multiple items for detail lookup.',
      );
    }
    final item = CatalogDetail.fromJson(items.single);
    if (!AdultPolicy.canView(
      isAdult: item.isAdult,
      serverAllowAdult: allowAdult,
      userAllowAdult: allowAdult,
    )) {
      throw const ForbiddenError('Adult content is restricted.');
    }
    return item;
  }

  void close() => extension.close();
}
