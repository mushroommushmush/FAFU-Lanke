import Foundation
import XCTest
@testable import CampusCore

private final class SessionProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let query = request.url?.query ?? ""
        if query.contains("offline") {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let page: String
        if query.contains("expired") { page = "<input name='txtUserName'><input name='TextBox2'>" }
        else if query.contains("maintenance") { page = "<p>维护中</p>" }
        else if query.contains("notice") { page = "<script>alert('登录服务维护中')</script>" }
        else if query.contains("wrong") { page = "<span id='xhxm'>其他同学</span>" }
        else { page = "<span id='xhxm'>测试同学</span>" }
        let response = HTTPURLResponse(url: request.url!, statusCode: query.contains("forbidden") ? 403 : 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/html; charset=utf-8"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(page.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class SessionTests: XCTestCase {
    private func saved(_ account: String = "valid") -> SavedSession {
        SavedSession(baseURL: URL(string: "http://jwgl.fafu.edu.cn/(abcdefghijklmnopqrstuvwx)/")!,
                     student: Student(account: account, name: "测试"), cookies: [])
    }
    private func client() -> AcademicClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SessionProtocol.self]
        return AcademicClient(configuration: config)
    }
    func testSessionRoundTripRetainsCookielessSessionPathWithoutPassword() throws {
        let original = saved()
        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(SavedSession.self, from: data)
        XCTAssertTrue(restored.isValid)
        XCTAssertEqual(restored.baseURL, original.baseURL)
        XCTAssertEqual(restored.student, original.student)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(fields["password"])
    }
    func testRestoredSessionMustValidateAgainstSchoolBeforeOnline() async throws {
        let client = client()
        try await client.restore(saved())
        let student = try await client.validateSession()
        XCTAssertEqual(student.account, "valid")
    }
    func testExpiredSessionDoesNotBecomeAnOnlineAccount() async throws {
        let client = client()
        try await client.restore(saved("expired"))
        do { _ = try await client.validateSession(); XCTFail("Expected an expired session") }
        catch { XCTAssertEqual(error as? CampusError, .sessionExpired) }
    }
    func testDifferentStudentIsRejected() async throws {
        let client = client()
        try await client.restore(saved("wrong"))
        do { _ = try await client.validateSession(); XCTFail("Expected an identity mismatch") }
        catch { XCTAssertEqual(error as? CampusError, .sessionExpired) }
    }
    func testNetworkFailureDoesNotDestroySessionForRetry() async throws {
        let client = client()
        try await client.restore(saved("offline"))
        do { _ = try await client.validateSession(); XCTFail("Expected a network error") }
        catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
        let retained = await client.savedSession()
        XCTAssertEqual(retained?.student.account, "offline")
    }
    func testUnconfirmedResponsesDoNotGrantAccessOrInvalidateSession() async throws {
        for account in ["maintenance", "notice", "forbidden"] {
            let client = client()
            try await client.restore(saved(account))
            do {
                _ = try await client.validateSession()
                XCTFail("An unverified response must not grant access")
            } catch let error as CampusError {
                guard case .message = error else { return XCTFail("Unexpected expiry") }
            }
            let retained = await client.savedSession()
            XCTAssertEqual(retained?.student.account, account)
        }
    }
    func testRecoveryStopsAfterFifteenAttemptsAndNeverRetriesExpiredSession() async throws {
        let client = client()
        try await client.restore(saved("offline"))
        var waits: [Int] = []
        do {
            _ = try await client.restoreValidatedSession { waits.append($0) }
            XCTFail("Offline session unexpectedly succeeded")
        } catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
        XCTAssertEqual(waits, Array(1...14))
        try await client.restore(saved("expired"))
        do {
            _ = try await client.restoreValidatedSession { _ in XCTFail("Retried an expired session") }
            XCTFail("Expired session unexpectedly succeeded")
        } catch { XCTAssertEqual(error as? CampusError, .sessionExpired) }
    }
    func testSignOutDiscardsRestorableState() async throws {
        let client = client()
        try await client.restore(saved())
        await client.signOut()
        let retained = await client.savedSession()
        XCTAssertNil(retained)
    }
    func testRestorationRejectsExternalHost() async {
        let client = client()
        let external = SavedSession(baseURL: URL(string: "https://example.com/")!,
                                    student: Student(account: "sample", name: "测试"), cookies: [])
        do { try await client.restore(external); XCTFail("Expected rejected destination") }
        catch { XCTAssertEqual(error as? CampusError, .invalidDestination) }
    }
    func testCookieScopeAndExpiryAreEnforced() throws {
        let foreign = try XCTUnwrap(HTTPCookie(properties: [.name: "session", .value: "example",
            .domain: "example.com", .path: "/"]))
        XCTAssertNil(SessionCookie(foreign).httpCookie)
        let expired = try XCTUnwrap(HTTPCookie(properties: [.name: "session", .value: "example",
            .domain: AcademicClient.host, .path: "/", .expires: Date(timeIntervalSince1970: 1)]))
        XCTAssertNil(SessionCookie(expired).httpCookie)
        let valid = try XCTUnwrap(HTTPCookie(properties: [.name: "session", .value: "example",
            .domain: AcademicClient.host, .path: "/"]))
        XCTAssertEqual(SessionCookie(valid).httpCookie?.value, "example")
    }
}
