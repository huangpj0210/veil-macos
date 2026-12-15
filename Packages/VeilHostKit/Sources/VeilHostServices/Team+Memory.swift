import Foundation
import GRDB
import VeilEngine
import VeilProtocol

extension TeamService {
    static let maxNoteBytes = 16 * 1024

    /// MA-55. Briefs only need the active note, never its undo history.
    func memoryText(memberID: String, projectID: String) throws -> String {
        try pool.read { db in
            try String.fetchOne(db, sql: """
                SELECT text FROM team_memory WHERE member_id = ? AND project_id = ? AND undone = 0
                ORDER BY seq DESC LIMIT 1
                """, arguments: [memberID, projectID]) ?? ""
        }
    }

    func memory(memberID: String, projectID: String, compact: Bool = false, before: Int64 = 0) throws -> VPMemory {
        try pool.read { db in
            try Self.readNote(db, memberID: memberID, projectID: projectID, compact: compact, before: before)
        }
    }

    /// Read the head and requested history in the same SQLite snapshot.
    /// Undo leaves the revision row in place.
    private static func readNote(_ db: Database, memberID: String, projectID: String,
                                 compact: Bool, before: Int64 = 0) throws -> VPMemory {
        var note = VPMemory()
        note.memberID = memberID
        note.projectID = projectID
        note.latestWriteID = try Int64.fetchOne(db, sql: """
            SELECT MAX(seq) FROM team_memory WHERE member_id = ? AND project_id = ?
            """, arguments: [memberID, projectID]) ?? 0
        guard let head = try Row.fetchOne(db, sql: """
            SELECT seq, text, created_at_ms FROM team_memory
            WHERE member_id = ? AND project_id = ? AND undone = 0 ORDER BY seq DESC LIMIT 1
            """, arguments: [memberID, projectID]) else { return note }
        note.revisionID = head["seq"]
        note.text = head["text"]
        note.updatedAtMs = head["created_at_ms"]
        let bound = before > 0 ? min(before, note.revisionID) : note.revisionID
        let rows = try Row.fetchCursor(db, sql: """
            SELECT seq, text, created_at_ms, by_member FROM team_memory
            WHERE member_id = ? AND project_id = ? AND undone = 0 AND seq < ? ORDER BY seq DESC
            """, arguments: [memberID, projectID, bound])
        // Leave room for the current note, envelope, and protobuf field overhead.
        var remaining = 7 * 1024 * 1024
        while let row = try rows.next() {
            if compact && !note.earlier.isEmpty {
                note.moreEarlier = true
                break
            }
            let text: String = row["text"]
            remaining -= text.utf8.count + 64
            guard remaining >= 0 else { note.moreEarlier = true; break }
            note.earlier.append(.with {
                $0.id = row["seq"]
                $0.text = text
                $0.createdAtMs = row["created_at_ms"]
                $0.byMember = row["by_member"]
            })
        }
        return note
    }

    /// No suspension between checking the revision, writing, and notifying
    /// subscribers. Two chats can append to the very same member/project.
    private func editNote(memberID: String, projectID: String, expected: Int64?,
                          edit: (Database, VPMemory) throws -> Bool) throws -> (memory: VPMemory, changed: Bool) {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        let (memory, changed) = try pool.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM team_member WHERE id = ?)", arguments: [memberID]) == true else {
                throw DomainError(VPErrorCode.teamMemberNotFound, ["member": memberID])
            }
            let current = try Self.readNote(db, memberID: memberID, projectID: projectID, compact: true)
            if let expected, current.revisionID != expected { throw DomainError(VPErrorCode.commandConflict) }
            let changed = try edit(db, current)
            if !changed { return (current, false) }
            return (try Self.readNote(db, memberID: memberID, projectID: projectID, compact: true), changed)
        }
        if changed { broadcast(updatedMemories: [memory]) }
        return (memory, changed)
    }

    func put(_ request: VPMemoryPutRequest, byMember: Bool, append: Bool = false) async throws -> (memory: VPMemory, changed: Bool) {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard byMember || request.hasExpectedRevisionID else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "expected_revision_id"])
        }
        if !request.projectID.isEmpty {
            guard let projectID = ProjectID(validating: request.projectID),
                  await processor.read({ $0.projects[projectID] != nil }) else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": request.projectID])
            }
        }
        return try editNote(memberID: request.memberID, projectID: request.projectID,
                            expected: request.hasExpectedRevisionID ? request.expectedRevisionID : nil) { db, current in
            let next = append && !current.text.isEmpty ? current.text + "\n" + text : text
            guard next.utf8.count <= Self.maxNoteBytes else { throw DomainError(VPErrorCode.invalidArgument, ["field": "text"]) }
            guard next != current.text else { return false }
            try db.execute(sql: "INSERT INTO team_memory (member_id, project_id, text, created_at_ms, by_member) VALUES (?, ?, ?, ?, ?)",
                           arguments: [request.memberID, request.projectID, next, VPMap.millis(clock()), byMember])
            return true
        }
    }

    /// The user can only undo the newest active version. Historical timeline
    /// rows cannot silently revert a later edit from another chat.
    func revert(_ request: VPMemoryRevertRequest) throws -> VPMemory {
        guard request.hasExpectedRevisionID else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "expected_revision_id"])
        }
        return try editNote(memberID: request.memberID, projectID: request.projectID,
                            expected: request.expectedRevisionID) { db, current in
            guard current.revisionID != 0 else { return false }
            try db.execute(sql: "UPDATE team_memory SET undone = 1 WHERE seq = ?", arguments: [current.revisionID])
            return true
        }.memory
    }
}
