/// The openings of a ledger started so far. One that was replaced, or stopped by the lock, can still
/// hold its ledger for a moment, and one replaced early may never have waited for those before it.
/// So each new opening is given all the earlier ones to wait for, not just the last (#318).
@MainActor
package final class LedgerOpenings {
  private var all: Task<Void, Never>?

  package init() {}

  /// Starts `opening` with a task that ends when every opening before it has.
  package func start(
    _ opening: @escaping @MainActor (_ earlier: Task<Void, Never>?) async -> Void
  ) -> Task<Void, Never> {
    let earlier = all
    let started = Task { await opening(earlier) }
    all = Task {
      await earlier?.value
      await started.value
    }
    return started
  }
}
