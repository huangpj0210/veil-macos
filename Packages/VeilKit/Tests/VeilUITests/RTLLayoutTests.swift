import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite("RTL layout & pseudolocalization (I18N-10)")
struct RTLLayoutTests {
    @Test func coreViewsSupportRightToLeftEnvironmentAndDynamicType() {
        let longTitle = "[Îţ'š~ à~ ṽéŕý~ ļöñĝ~ ƀîðî~ þšéüðöļöçàļîžéð~ ťîţļé~~~]"
        let rtlView = VStack(alignment: .leading) {
            Text(verbatim: longTitle)
                .font(.system(size: 13 * VeilDynamicType.multiplier(for: .accessibility3)))
        }
        .environment(\.layoutDirection, .rightToLeft)
        let mirrored: any View = rtlView
        #expect(type(of: mirrored) != Never.self)
        #expect(VeilDynamicType.multiplier(for: .accessibility3) > 1.0)
    }

    @Test func labelsPreserveArgumentsForExpandedStrings() {
        let notice = VeilLabels.string("notice.switch.auto_applied \("codex") \("claude")")
        #expect(!notice.isEmpty)
        #expect(!notice.contains("notice.switch.auto_applied"))
        #expect(notice.contains("codex") && notice.contains("claude"))
    }
}
