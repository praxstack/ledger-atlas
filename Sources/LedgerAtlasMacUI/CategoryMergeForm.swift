import LedgerCore
import LedgerStore
import SwiftUI

/// Files everything in one category under another, after saying how much that is.
struct CategoryMergeForm: View {
  let category: LedgerCategory
  let snapshot: LedgerStore.LedgerReadSnapshot
  let onMerge: (LedgerCategoryMergePlan) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var targetID = ""

  var body: some View {
    let tree = CategoryTree(snapshot.categories)
    let reading = CategoryMerging.reading(category.id, into: targetID, in: snapshot)
    LedgerFormSheet(
      "Merge “\(category.name)”", confirm: "Merge category", canConfirm: reading.plan != nil,
      save: {
        guard let plan = reading.plan else { return }
        onMerge(plan)
        dismiss()
      }
    ) {
      Picker("Into", selection: $targetID) {
        Text("Choose category…").tag("")
        ForEach(tree.validParents(for: category.kind, movingID: category.id), id: \.id) {
          Text(tree.label(for: $0.id) ?? $0.name).tag($0.id)
        }
      }
      LedgerFormNote(reading.message)
    }
  }
}
