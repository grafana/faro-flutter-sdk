import 'package:faro/src/configurations/offline_storage_config.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('OfflineStorageConfig:', () {
    test('is off by default, with bounded retention', () {
      const config = OfflineStorageConfig();

      expect(config.enabled, isFalse);
      expect(config.maxAge, const Duration(days: 3));
      expect(config.maxBytes, 10 * 1024 * 1024);
    });

    test(
      'defaults to 5000 batches, so the byte limit usually applies first',
      () {
        // Typical batches are about 2 KB, so 10 MiB holds roughly 5000 of them.
        // A lower count would evict long before the byte or age limit.
        const config = OfflineStorageConfig();

        expect(config.maxCount, 5000);
      },
    );
  });
}
