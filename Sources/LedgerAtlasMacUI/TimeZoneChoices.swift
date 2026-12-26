import Foundation

/// The time zones a picker offers.
///
/// Foundation's list of known zones leaves out names macOS itself hands out: a Mac set to India
/// says `Asia/Kolkata`, and the list has only `Asia/Calcutta`. A picker whose value isn't among
/// its choices shows nothing at all, so the Mac's own zone and the current choice are always
/// offered.
package enum TimeZoneChoices {
  package static func identifiers(
    including selected: String? = nil, current: String = TimeZone.current.identifier,
    known: [String] = TimeZone.knownTimeZoneIdentifiers
  ) -> [String] {
    var choices = Set(known)
    choices.insert(current)
    if let selected, !selected.isEmpty { choices.insert(selected) }
    return choices.sorted()
  }
}
