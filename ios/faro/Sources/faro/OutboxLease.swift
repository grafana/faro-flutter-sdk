import Foundation

/// Lets one Flutter engine at a time deliver the offline batches that all
/// engines in the process save to the same folder. Dart isolates of different
/// engines share no memory, so the lease has to live here.
final class OutboxLease {
  static let shared = OutboxLease()

  private let lock = NSLock()
  private var engines = Set<UUID>()
  private var holder: UUID?
  private var lastClaimant: UUID?
  private var generation = 0

  /// Claims the lease for `engine`. An engine that already holds it keeps it.
  /// `generation` changes when another engine may have changed the batches.
  func claim(_ engine: UUID) -> (granted: Bool, generation: Int) {
    lock.lock()
    defer { lock.unlock() }

    engines.insert(engine)
    // A denied claim counts too: that engine has saved batches the holder has
    // not seen.
    if lastClaimant != engine {
      lastClaimant = engine
      generation += 1
    }
    if holder == nil {
      holder = engine
    }
    return (holder == engine, generation)
  }

  /// Ends a delivery pass. Does nothing when `engine` does not hold the lease.
  func release(_ engine: UUID) {
    lock.lock()
    defer { lock.unlock() }

    if holder == engine {
      holder = nil
    }
  }

  /// Forgets a destroyed engine, so the remaining engines take over what it
  /// saved.
  func remove(_ engine: UUID) {
    lock.lock()
    defer { lock.unlock() }

    if holder == engine {
      holder = nil
    }
    if engines.remove(engine) != nil {
      generation += 1
    }
    if lastClaimant == engine {
      lastClaimant = nil
    }
  }
}
