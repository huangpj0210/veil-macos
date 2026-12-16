import SwiftUI
import VeilUI

/// The four members a team starts from (MA-50): what each is called, what it
/// is for, and what it is told. Made once, in the language of the moment;
/// afterwards they are ordinary members the user can change.
enum TeamPresets {
    struct Member: Sendable, Identifiable {
        var id: String
        var name: String.LocalizationValue
        var duty: String.LocalizationValue
        var handbook: String.LocalizationValue
        var glyph: String
        var color: String
    }

    /// Starter four members created by "Create starter team" (MA-50).
    static let all: [Member] = [
        Member(id: "lead", name: "team.preset.lead.name", duty: "team.preset.lead.duty", handbook: "team.preset.lead.handbook",
               glyph: MemberAvatarStyle(form: .drop, eyes: .focus).token, color: "#5496E5"),
        Member(id: "developer", name: "team.preset.developer.name", duty: "team.preset.developer.duty", handbook: "team.preset.developer.handbook",
               glyph: MemberAvatarStyle(form: .cat).token, color: "#E9B43B"),
        Member(id: "tester", name: "team.preset.tester.name", duty: "team.preset.tester.duty", handbook: "team.preset.tester.handbook",
               glyph: MemberAvatarStyle(form: .cloud).token, color: "#59BBA4"),
        Member(id: "reviewer", name: "team.preset.reviewer.name", duty: "team.preset.reviewer.duty", handbook: "team.preset.reviewer.handbook",
               glyph: MemberAvatarStyle(form: .tile).token, color: "#8569ED"),
    ]

    /// MA-97: Seven editable role templates offered when creating a new member.
    static let templates: [Member] = all + [
        Member(id: "macos_engineer", name: "team.preset.macos_engineer.name", duty: "team.preset.macos_engineer.duty",
               handbook: "team.preset.macos_engineer.handbook",
               glyph: MemberAvatarStyle(form: .peak, eyes: .sparkle).token, color: "#3B82F6"),
        Member(id: "frontend_engineer", name: "team.preset.frontend_engineer.name", duty: "team.preset.frontend_engineer.duty",
               handbook: "team.preset.frontend_engineer.handbook",
               glyph: MemberAvatarStyle(form: .star, eyes: .grin).token, color: "#EC4899"),
        Member(id: "backend_engineer", name: "team.preset.backend_engineer.name", duty: "team.preset.backend_engineer.duty",
               handbook: "team.preset.backend_engineer.handbook",
               glyph: MemberAvatarStyle(form: .planet, eyes: .focus).token, color: "#10B981"),
    ]
}
