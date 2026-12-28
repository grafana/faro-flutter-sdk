import 'dart:developer';

import 'package:faro/src/native_platform_interaction/faro_native_methods.dart';

/// Lets one engine at a time deliver the batches in a shared outbox folder.
///
/// Saving needs no lease, since each batch is its own file. Delivery does:
/// two engines reading the same folder would send the same batch twice.
abstract interface class OutboxLease {
  /// Claims or keeps the lease before a batch is delivered.
  ///
  /// Returns null while another engine delivers. Otherwise returns a
  /// generation, which changes when another engine may have added or removed
  /// batches. It is 1 as long as the process has had only one engine.
  Future<int?> claim();

  /// Ends a delivery pass, so another engine can deliver.
  Future<void> release();
}

/// The lease on platforms where no second engine shares the folder.
class UnsharedOutboxLease implements OutboxLease {
  /// Creates a lease that is always granted.
  const UnsharedOutboxLease();

  @override
  Future<int?> claim() async => 1;

  @override
  Future<void> release() async {}
}

/// A lease shared by all Flutter engines in an Android or iOS process.
///
/// The native plugin holds it and drops it when the engine is destroyed.
class NativeOutboxLease implements OutboxLease {
  /// Creates a lease backed by [nativeMethods].
  const NativeOutboxLease(this.nativeMethods);

  /// The channel to the native plugin of this engine.
  final FaroNativeMethods nativeMethods;

  @override
  Future<int?> claim() async {
    try {
      final claim = await nativeMethods.claimOutboxLease();
      final generation = claim?['generation'];
      return claim?['granted'] == true && generation is int ? generation : null;
    } catch (error) {
      // Delivering without the lease could send a batch twice. The batches
      // stay on disk and the claim is retried.
      log('Faro: Outbox lease unavailable (${error.runtimeType}).');
      return null;
    }
  }

  @override
  Future<void> release() async {
    try {
      await nativeMethods.releaseOutboxLease();
    } catch (error) {
      log('Faro: Outbox lease not released (${error.runtimeType}).');
    }
  }
}
