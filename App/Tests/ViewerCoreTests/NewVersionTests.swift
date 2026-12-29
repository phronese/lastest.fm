import Foundation
import Testing
import ViewerCore

@Suite struct NewVersionTests {
    private let page = "https://github.com/phronese/lastest.fm/releases/tag/v0.2.0"

    private func answer(_ tag: String, _ url: String? = nil) -> Data {
        Data(#"{"tag_name": "\#(tag)", "html_url": "\#(url ?? page)", "draft": false}"#.utf8)
    }

    @Test func newerVersionIsFound() {
        #expect(NewVersion.read(answer("v0.2.0"), current: "0.1.0") == NewVersion(number: "0.2.0", page: URL(string: page)!))
        #expect(NewVersion.read(answer("0.10"), current: "0.9.3")?.number == "0.10")
    }

    @Test(arguments: ["v0.1.0", "v0.1", "v0.0.9", "beta", "v0.2.0-beta", "v", "v1.2.3.4.5", "v-1.0.0"])
    func anythingElseIsNot(tag: String) {
        #expect(NewVersion.read(answer(tag), current: "0.1.0") == nil)
    }

    @Test func otherPagesAndAnswersAreIgnored() {
        #expect(NewVersion.read(answer("v0.2.0", "https://example.com/v0.2.0"), current: "0.1.0") == nil)
        #expect(NewVersion.read(Data(#"{"message": "Not Found"}"#.utf8), current: "0.1.0") == nil)
        #expect(NewVersion.read(Data(), current: "0.1.0") == nil)
    }

    @Test func aSmallFixCanAddAFourthNumber() {
        #expect(NewVersion.read(answer("v0.1.3.1"), current: "0.1.3")?.number == "0.1.3.1")
        #expect(NewVersion.read(answer("v0.1.4"), current: "0.1.3.1")?.number == "0.1.4")
        #expect(NewVersion.read(answer("v0.1.3"), current: "0.1.3.1") == nil)
        #expect(NewVersion.read(answer("v0.1.3.1"), current: "0.1.3.1") == nil)
        #expect(NewVersion.read(answer("v0.1.3.1.1"), current: "0.1.3.1") == nil)
    }
}
