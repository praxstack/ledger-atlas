import SwiftUI

public enum MotionPolicy {
  public static func navigationAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .easeOut(duration: 0.16)
  }

  public static func navigationAnimation(
    from _: AppDestination,
    to _: AppDestination,
    reduceMotion: Bool
  ) -> Animation? {
    navigationAnimation(reduceMotion: reduceMotion)
  }

  /// A bar, ring or chart moving to a new value: a spring that settles without a bounce.
  /// Money itself never animates (DESIGN.md, Motion).
  public static func valueAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .smooth(duration: 0.35)
  }

  /// A control answering a press: quick enough to feel attached to the pointer.
  public static func pressAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .smooth(duration: 0.14)
  }
}

extension EnvironmentValues {
  /// Reduce Motion as the app sees it: the macOS setting, or the app's own switch in Settings.
  @Entry var ledgerReduceMotion = false
}
