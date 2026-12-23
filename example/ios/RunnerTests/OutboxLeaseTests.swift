import Foundation
import Testing

@testable import faro

@Suite("OutboxLease")
struct OutboxLeaseTests {
  private let lease = OutboxLease()
  private let background = UUID()
  private let ui = UUID()

  @Test("only one engine delivers at a time")
  func exclusive() {
    #expect(lease.claim(background).granted)
    #expect(!lease.claim(ui).granted)

    lease.release(ui)
    #expect(!lease.claim(ui).granted)

    lease.release(background)
    #expect(lease.claim(ui).granted)
    #expect(!lease.claim(background).granted)
  }

  @Test("the generation is stable for a single engine")
  func singleEngine() {
    #expect(lease.claim(ui).generation == 1)
    lease.release(ui)
    #expect(lease.claim(ui).generation == 1)
  }

  @Test("a waiting engine changes the generation of the holder")
  func waitingEngine() {
    let before = lease.claim(background).generation
    _ = lease.claim(ui)
    #expect(lease.claim(background).generation != before)
  }

  @Test("a destroyed engine gives up the lease and its batches")
  func destroyedEngine() {
    _ = lease.claim(background)
    let before = lease.claim(ui).generation
    lease.remove(background)

    let claim = lease.claim(ui)
    #expect(claim.granted)
    #expect(claim.generation != before)
  }

  @Test("an engine destroyed before its first claim may have saved batches")
  func destroyedBeforeClaim() {
    let before = lease.claim(ui).generation
    lease.remove(background)

    let claim = lease.claim(ui)
    #expect(claim.granted)
    #expect(claim.generation != before)
  }
}
