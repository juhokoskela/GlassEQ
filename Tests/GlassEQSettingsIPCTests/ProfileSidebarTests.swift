import GlassEQCore
import GlassEQSettingsIPC
import SwiftUI
import Testing
@testable import GlassEQSettingsUI

@MainActor
@Suite
struct ProfileSidebarTests {
    @Test(arguments: ["hd600", "room"])
    func comparisonShowsItsSelectedProfileWhenTheLibraryIsFiltered(search: String) throws {
        _ = NSApplication.shared
        let room = EQProfile(name: "Listening Room", mode: .parametric, filters: [])
        let headphones = EQProfile(name: "Sennheiser HD 600", mode: .parametric, filters: [])
        var snapshot = SettingsSnapshotDTO.disconnected
        snapshot.profiles = [room, headphones]
        snapshot.selectedProfileID = room.id
        snapshot.activeProfileID = room.id
        snapshot.draftProfile = room
        let model = GlassEQSettingsViewModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        let host = NSHostingView(rootView: SidebarFixture(controller: controller))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        func descendant<T: NSView>(of type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            return view.subviews.lazy.compactMap { descendant(of: type, in: $0) }.first
        }

        host.layoutSubtreeIfNeeded()
        let field = try #require(descendant(of: NSSearchField.self, in: host))
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(search, replacementRange: editor.selectedRange())
        host.layoutSubtreeIfNeeded()
        let filteredTable = try #require(descendant(of: NSTableView.self, in: host))
        #expect((filteredTable.selectedRow >= 0) == (search == "room"))

        snapshot.runtime.programmeComparison.isActive = true
        model.accept(runtimeState: snapshot.runtime)
        host.layoutSubtreeIfNeeded()
        let table = try #require(descendant(of: NSTableView.self, in: host))
        #expect(field.stringValue == (search == "room" ? "room" : ""))
        #expect(table.selectedRow >= 0)
        #expect(controller.selectedProfileID == room.id)
    }
}

private struct SidebarFixture: View {
    let controller: SettingsController
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationSplitView {
            ProfileSidebar(controller: controller, searchFocused: $searchFocused)
        } detail: {
            Color.clear
        }
    }
}
