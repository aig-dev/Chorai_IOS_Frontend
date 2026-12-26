import XCTest
@testable import CoreFlow

final class NoteLinkTests: XCTestCase {
    let origin = URL(string:"https://product.chorai.app")!

    func testOrdinaryUniversalLinksAndOwnerReceiptsStaySeparate() throws {
        for prefix in ["/share/n/", "/notes/"] {
            let url = origin.appendingPathComponent(String(prefix.dropFirst()) + "ast_1")
            XCTAssertEqual(NoteLink.incoming(url, origin: origin), "ast_1")
        }
        let personal = try XCTUnwrap(NoteLink.destination(id:"ast_1", isPublic:false, isOwner:true, origin:origin))
        XCTAssertTrue(personal.ownerOnly)
        XCTAssertEqual(personal.url.fragment, "/note/ast_1")
        XCTAssertNil(NoteLink.incoming(personal.url, origin:origin))
        XCTAssertNil(NoteLink.destination(id:"ast_1", isPublic:false, isOwner:false, origin:origin))
        let reader = try XCTUnwrap(NoteLink.destination(id:"ast_1", isPublic:true, isOwner:false, origin:origin))
        XCTAssertEqual(reader.url.path, "/share/n/ast_1")
    }

    func testRejectsOtherHostsTokensCredentialsInvitesAndMalformedIDs() {
        for value in ["https://chorai.app/join#code=x","https://product.chorai.app.invalid/notes/a",
                      "https://other@product.chorai.app/notes/a","http://product.chorai.app/notes/a",
                      "https://product.chorai.app:444/notes/a"] +
            ["/notes/a/extra","/notes/a/","/share/n/%2fa","/share/n/a?token=x","/share/n/a#token",
             "/#/connect/request_X","/notes/local-x","/notes/..","/notes//a","/notes/" + String(repeating:"a",count:65)]
            .map({ origin.absoluteString + $0 }) {
            XCTAssertNil(NoteLink.incoming(URL(string:value)!, origin:origin), value)
        }
    }

    func testDeliveryWaitsForVerifiedSessionAndDropsCrossAccountLink() {
        var pending = PendingNoteLink(id:"ast_1", actorID:nil)
        XCTAssertNil(pending.take(verifiedActorID:nil))
        XCTAssertEqual(pending.take(verifiedActorID:"owner"), "ast_1")
        XCTAssertNil(pending.take(verifiedActorID:"owner"))
        var existing = PendingNoteLink(id:"ast_2", actorID:"owner")
        XCTAssertNil(existing.take(verifiedActorID:"other"))
        XCTAssertNil(existing.take(verifiedActorID:"owner"))
    }
}
