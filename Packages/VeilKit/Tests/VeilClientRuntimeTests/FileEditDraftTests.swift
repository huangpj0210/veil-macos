import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol

@MainActor @Test func fileEditsAreScopedToWindowThreadPathAndCurrentEditor() {
    let window = FileEditDraftStore()
    let other = FileEditDraftStore()
    let old = UUID(), current = UUID()
    func snapshot(_ path: String, _ content: String) -> FileEditDraftStore.Snapshot {
        .init(path: path, file: VPFileReadResponse(), draft: content, isEditing: true, svgSourceMode: false)
    }
    window.park(threadID: "thread", owner: old, snapshot: snapshot("a", "unsaved"))
    other.park(threadID: "thread", owner: old, snapshot: snapshot("a", "other window"))
    window.park(threadID: "thread", owner: old, snapshot: snapshot("b", "second file"))
    window.clear(threadID: "thread", path: "b", owner: old)
    #expect(window.claim(threadID: "thread", owner: current)?.draft == "unsaved")
    window.park(threadID: "thread", owner: current, snapshot: snapshot("a", "newer"))
    window.clear(threadID: "thread", path: "a", owner: old)
    window.park(threadID: "thread", owner: old, snapshot: snapshot("a", "stale"))
    #expect(window.claim(threadID: "thread", path: "a", owner: current)?.draft == "newer")
    #expect(window.claim(threadID: "another", owner: current) == nil)
    #expect(other.claim(threadID: "thread", owner: current)?.draft == "other window")
    window.clear(threadID: "thread", path: "a", owner: current)
    #expect(window.claim(threadID: "thread", owner: current) == nil)
}
