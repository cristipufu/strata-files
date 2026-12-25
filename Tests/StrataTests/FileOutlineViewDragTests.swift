import AppKit
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles

/// The list knows when a drag is over it, from entering until it leaves, drops or ends, so its folders spring open
/// instead of expanding on hover.
@MainActor struct FileOutlineViewDragTests {
    @Test func nativeDragEndReleasesOnlyTheFinishedSequence() throws {
        let env = try IndependentEnvironment(), copies = env.services.copies
        let tree = try TestTree("a", "b")
        let active = FileDrag(tree.url("a")), held = DragFacts.of(active)
        let destinations: [NSView] = [
            FileOutlineView(copies: copies), FileCollectionView(copies: copies), ColumnTableView(copies: copies),
            GalleryRootView(), SidebarOutlineView(), SidebarOutlineView(draggedCopies: copies),
            PaneTabStrip(frame: .zero), TabDropParentRow(frame: .zero)
        ]
        for view in destinations {
            let drag = FileDrag(tree.url("b"))
            weak let ended = DragFacts.of(drag)
            #expect(ended != nil)
            view.draggingEnded(drag)
            #expect(ended == nil, "\(type(of: view))")
            #expect(DragFacts.of(active) === held)
        }
        DragFacts.end(active)
        #expect(tree.snapshot() == ["a", "b"])
    }

    @Test func aDragIsOverTheListFromEnteringUntilItLeavesDropsOrEnds() throws {
        let tree = try TestTree("Servers/", "Containers/", "Clipboard/")
        let copies = CopyProviders([], remoteCopies: RemoteCopyStore(root: tree.url("Servers"), server: { _ in nil }),
                                   containerCopies: ContainerCopyStore(root: tree.url("Containers")), clipboardRoot: tree.url("Clipboard"))
        let list = FileOutlineView(copies: copies)
        let drag = FileDrag([URL(fileURLWithPath: "/strata-drag-fixture/a.txt")], offering: [.copy, .move])
        #expect(!list.isReceivingDrag)
        _ = list.draggingEntered(drag)
        #expect(list.isReceivingDrag)
        let reads = DragFacts.of(drag)
        list.draggingExited(drag)
        #expect(!list.isReceivingDrag)
        #expect(DragFacts.of(drag) === reads)
        _ = list.draggingEntered(drag)
        _ = list.performDragOperation(drag)
        #expect(!list.isReceivingDrag)
        _ = list.draggingEntered(drag)
        list.draggingEnded(drag)
        #expect(!list.isReceivingDrag)
        withExtendedLifetime(tree) {}
    }
}
