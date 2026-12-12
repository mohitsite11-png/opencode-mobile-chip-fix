import PhotosUI
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct InlinePhotoSelectionTests {
  private let first = PhotosPickerItem(itemIdentifier: "first")
  private let second = PhotosPickerItem(itemIdentifier: "second")

  @Test
  func picksGetStableIDsInTapOrder() {
    let selection = InlinePhotoSelection()
    selection.items = [first]
    let added = selection.reconcile().added
    selection.items = [first, second]
    let change = selection.reconcile()

    #expect(added.map(\.item) == [first])
    #expect(change.added.map(\.item) == [second])
    #expect(change.removed.isEmpty)
    #expect(selection.selectedImages.map(\.id) == [added[0].id, change.added[0].id])
  }

  @Test
  func deselectingReportsTheAttachmentToRemove() {
    let selection = InlinePhotoSelection()
    selection.items = [first, second]
    let ids = selection.reconcile().added.map(\.id)

    selection.items = [second]
    let change = selection.reconcile()

    #expect(change.added.isEmpty)
    #expect(change.removed == [ids[0]])
  }

  @Test
  func removingALandedChipDeselectsItsItem() {
    let selection = InlinePhotoSelection()
    selection.items = [first, second]
    let ids = selection.reconcile().added.map(\.id)
    #expect(selection.attachmentsChanged(present: Set(ids)).isEmpty)

    let orphans = selection.attachmentsChanged(present: [ids[1]])

    #expect(orphans.isEmpty)
    #expect(selection.items == [second])
    #expect(selection.reconcile().removed == [ids[0]])
  }

  @Test
  func anItemStillImportingStaysSelected() {
    let selection = InlinePhotoSelection()
    selection.items = [first]
    _ = selection.reconcile()

    #expect(selection.attachmentsChanged(present: []).isEmpty)
    #expect(selection.items == [first])
  }

  @Test
  func anAttachmentLandingAfterItsDeselectionIsAnOrphan() {
    let selection = InlinePhotoSelection()
    selection.items = [first]
    let id = selection.reconcile().added[0].id
    selection.items = []
    _ = selection.reconcile()

    #expect(selection.attachmentsChanged(present: [id]) == [id])
    #expect(selection.attachmentsChanged(present: [id]).isEmpty, "An orphan is reported once")
  }

  @Test
  func sendingClearsTheSelection() {
    let selection = InlinePhotoSelection()
    selection.items = [first, second]
    let ids = selection.reconcile().added.map(\.id)
    _ = selection.attachmentsChanged(present: Set(ids))

    _ = selection.attachmentsChanged(present: [])

    #expect(selection.items.isEmpty)
  }

  @Test
  func failedImportsAreDeselected() {
    let selection = InlinePhotoSelection()
    selection.items = [first, second]
    let ids = selection.reconcile().added.map(\.id)

    selection.drop([ids[1]])

    #expect(selection.items == [first])
  }
}
