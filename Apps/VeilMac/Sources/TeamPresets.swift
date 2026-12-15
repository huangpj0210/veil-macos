import SwiftUI
import VeilUI

/// The four members a team starts from (MA-50): what each is called, what it
/// is for, and what it is told. Made once, in the language of the moment;
/// afterwards they are ordinary members the user can change.
enum TeamPresets {
    struct Member: Sendable {
        var name: String.LocalizationValue
        var duty: String.LocalizationValue
        var handbook: String.LocalizationValue
        var glyph: String
        var color: String
    }

    static let all: [Member] = [
        Member(name: "team.preset.lead.name", duty: "team.preset.lead.duty", handbook: "team.preset.lead.handbook",
               glyph: MemberAvatarStyle(form: .drop, eyes: .focus).token, color: "#5496E5"),
        Member(name: "team.preset.developer.name", duty: "team.preset.developer.duty", handbook: "team.preset.developer.handbook",
               glyph: MemberAvatarStyle(form: .cat).token, color: "#E9B43B"),
        Member(name: "team.preset.tester.name", duty: "team.preset.tester.duty", handbook: "team.preset.tester.handbook",
               glyph: MemberAvatarStyle(form: .cloud).token, color: "#59BBA4"),
        Member(name: "team.preset.reviewer.name", duty: "team.preset.reviewer.duty", handbook: "team.preset.reviewer.handbook",
               glyph: MemberAvatarStyle(form: .tile).token, color: "#8569ED"),
    ]
}
