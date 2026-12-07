//
//  CellularURLProtocolTests.swift
//  VerificationTests
//
//  Copyright © 2026 Sinch. All rights reserved.
//

import Alamofire
import Mocker
import XCTest
@testable import Verification

final class CellularURLProtocolTests: XCTestCase {

    // MARK: canInit

    func testHandlesHttpAndHttpsOnly() {
        XCTAssertTrue(CellularURLProtocol.canInit(with: URLRequest(url: URL(string: "https://example.com")!)))
        XCTAssertTrue(CellularURLProtocol.canInit(with: URLRequest(url: URL(string: "http://example.com")!)))
        XCTAssertFalse(CellularURLProtocol.canInit(with: URLRequest(url: URL(string: "ftp://example.com")!)))
        XCTAssertFalse(CellularURLProtocol.canInit(with: URLRequest(url: URL(string: "file:///tmp/a")!)))
    }

    // MARK: Request serialization

    func testRequestHeadForcesIdentityEncodingAndClose() {
        let head = CellularHTTPMessage.requestHead(
            method: "POST", target: "/verification/v1/verifications", host: "api.example.com", port: 443, isHTTPS: true,
            headers: ["Accept-Encoding": "gzip", "Connection": "keep-alive", "Host": "wrong", "Content-Length": "1", "Authorization": "Application key"],
            bodyLength: 42
        )
        XCTAssertEqual(head, [
            "POST /verification/v1/verifications HTTP/1.1",
            "Accept-Encoding: identity",
            "Authorization: Application key",
            "Connection: close",
            "Content-Length: 42",
            "Host: api.example.com",
            "", ""
        ].joined(separator: "\r\n"))
    }

    func testRequestHeadIncludesNonDefaultPortInHost() {
        let head = CellularHTTPMessage.requestHead(
            method: "GET", target: "/", host: "example.com", port: 8080, isHTTPS: false, headers: [:], bodyLength: 0
        )
        XCTAssertTrue(head.contains("Host: example.com:8080\r\n"))
        XCTAssertFalse(head.contains("Content-Length"))
    }

    func testPostWithEmptyBodySendsZeroContentLength() {
        let head = CellularHTTPMessage.requestHead(
            method: "POST", target: "/", host: "example.com", port: 443, isHTTPS: true, headers: [:], bodyLength: 0
        )
        XCTAssertTrue(head.contains("Content-Length: 0\r\n"))
    }

    // MARK: Response parsing

    private func data(_ string: String) -> Data { Data(string.utf8) }

    func testParseHeadReturnsNilUntilHeadersAreComplete() {
        XCTAssertNil(CellularHTTPMessage.parseHead(data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n")))
    }

    func testParseHeadReadsStatusHeadersAndBodyOffset() throws {
        let raw = data("HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nno")
        let head = try XCTUnwrap(CellularHTTPMessage.parseHead(raw))
        XCTAssertEqual(head.statusCode, 403)
        XCTAssertEqual(head.headers["Content-Type"], "text/plain")
        XCTAssertEqual(CellularHTTPMessage.body(of: raw, head: head), data("no"))
    }

    func testParseHeadRejectsMalformedStatusLine() {
        XCTAssertNil(CellularHTTPMessage.parseHead(data("garbage\r\n\r\n")))
    }

    func testContentLengthResponseCompleteOnlyWhenAllBytesArrived() {
        XCTAssertFalse(CellularHTTPMessage.isComplete(data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc")))
        XCTAssertTrue(CellularHTTPMessage.isComplete(data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabcde")))
    }

    func testBodyIsTrimmedToContentLength() throws {
        let raw = data("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabcEXTRA")
        let head = try XCTUnwrap(CellularHTTPMessage.parseHead(raw))
        XCTAssertEqual(CellularHTTPMessage.body(of: raw, head: head), data("abc"))
    }

    func testResponseWithoutFramingWaitsForConnectionClose() {
        XCTAssertFalse(CellularHTTPMessage.isComplete(data("HTTP/1.1 200 OK\r\n\r\nbody")))
    }

    func testChunkedResponseIsDecodedOnceTerminatorArrives() throws {
        let partial = data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n")
        XCTAssertFalse(CellularHTTPMessage.isComplete(partial))

        let raw = data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5;ext=1\r\npedia\r\n0\r\n\r\n")
        XCTAssertTrue(CellularHTTPMessage.isComplete(raw))
        let head = try XCTUnwrap(CellularHTTPMessage.parseHead(raw))
        XCTAssertEqual(CellularHTTPMessage.body(of: raw, head: head), data("Wikipedia"))
    }

    func testHeaderLookupIsCaseInsensitive() {
        XCTAssertEqual(CellularHTTPMessage.headerValue(["content-length": "7"], "Content-Length"), "7")
    }

    // MARK: Session wiring

    private func makeManager(protocolClass: AnyClass? = nil) -> ApiManager {
        return ApiManager(authMethod: AppKeyAuthorizationMethod(appKey: ""), protocolClass: protocolClass)
    }

    func testCellularSessionUsesCellularProtocolByDefault() {
        let classes = makeManager().cellularSession.sessionConfiguration.protocolClasses ?? []
        XCTAssertTrue(classes.contains { $0 == CellularURLProtocol.self })
    }

    func testDefaultSessionDoesNotUseCellularProtocol() {
        let classes = makeManager().session.sessionConfiguration.protocolClasses ?? []
        XCTAssertFalse(classes.contains { $0 == CellularURLProtocol.self })
    }

    func testInjectedProtocolClassTakesPrecedenceOverCellular() {
        let manager = makeManager(protocolClass: MockingURLProtocol.self)
        let classes = manager.cellularSession.sessionConfiguration.protocolClasses ?? []
        XCTAssertTrue(classes.contains { $0 == MockingURLProtocol.self })
        XCTAssertFalse(classes.contains { $0 == CellularURLProtocol.self })
    }
}
