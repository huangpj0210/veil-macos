import Testing
import VeilProtocol
@testable import VeilUI

private func line(_ kind: VPDiffLineKind, _ old: UInt32, _ new: UInt32, _ text: String) -> VPDiffLine {
    .with {
        $0.kind = kind
        $0.oldNumber = old
        $0.newNumber = new
        $0.text = text
    }
}

@Suite struct DiffRowsTests {
    @Test func splitPairsRemovalsWithAdditions() {
        let lines = [line(.context, 1, 1, "a"), line(.removed, 2, 0, "b"), line(.removed, 3, 0, "c"), line(.added, 0, 2, "B"),
                     line(.context, 4, 3, "d"), line(.added, 0, 4, "e")]
        let pairs = DiffRows.split(lines)
        #expect(pairs.map { $0.left?.text } == ["a", "b", "c", "d", nil])
        #expect(pairs.map { $0.right?.text } == ["a", "B", nil, "d", "e"])
    }

    @Test func rowsFlattenFilesAndRespectCollapse() {
        let edited = VPDiffFile.with {
            $0.path = "src/app.swift"
            $0.kind = .modify
            $0.hunks = [.with {
                $0.oldStart = 9
                $0.oldCount = 2
                $0.newStart = 9
                $0.newCount = 120
                $0.lines = [line(.context, 9, 9, "x"), line(.added, 0, 10, "y")]
            }]
        }
        let big = VPDiffFile.with { $0.path = "Package.resolved"; $0.bodyOmitted = true; $0.additions = 9000 }
        let picture = VPDiffFile.with { $0.path = "logo.png"; $0.binary = true }
        let rows = DiffRows.rows([edited, big, picture], layout: .unified, collapsed: [])
        #expect(rows.map(\.id) == ["f0", "h0.0", "l0.0.0", "l0.0.1", "f1", "o1", "f2", "b2"])
        if case let .line(_, _, _, path, _, digits) = rows[2] { #expect(path == "src/app.swift" && digits == 3) } else { Issue.record("expected a line row") }
        #expect(Set(rows.map(\.id)).count == rows.count)

        let collapsed = DiffRows.rows([edited, big], layout: .split, collapsed: ["src/app.swift"])
        #expect(collapsed.map(\.id) == ["f0", "f1", "o1"])
        #expect(DiffRows.header(edited.hunks[0]) == "@@ -9,2 +9,120 @@")
    }
}
