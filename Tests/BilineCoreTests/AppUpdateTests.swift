import CryptoKit
import Foundation
import XCTest
@testable import BilineCore

final class AppUpdateTests: XCTestCase {
    func testSemanticVersionOrderingAndPrereleaseFiltering() {
        let v010 = UpdateVersion("0.1.0")!
        let v011 = UpdateVersion("v0.1.1")!
        let v020Beta1 = UpdateVersion("0.2.0-beta.1")!
        let v020Beta2 = UpdateVersion("0.2.0-beta.2")!
        let v020 = UpdateVersion("0.2.0")!

        XCTAssertTrue(v010 < v011)
        XCTAssertTrue(v011 < v020Beta1)
        XCTAssertTrue(v020Beta1 < v020Beta2)
        XCTAssertTrue(v020Beta2 < v020)

        XCTAssertFalse(v020Beta1.isEligibleUpgrade(from: v010, includeBeta: false))
        XCTAssertTrue(v020Beta1.isEligibleUpgrade(from: v010, includeBeta: true))
        XCTAssertFalse(v010.isEligibleUpgrade(from: v010, includeBeta: true))
        XCTAssertFalse(v010.isEligibleUpgrade(from: v011, includeBeta: true))
        XCTAssertNil(UpdateVersion("not-a-version"))
    }

    func testSourceResolverEnforcesHTTPSExceptLoopback() throws {
        XCTAssertThrowsError(try UpdateSourceResolver.validateBaseURL("http://example.com"))
        XCTAssertThrowsError(try UpdateSourceResolver.validateBaseURL("ftp://biline.duyifo.com"))
        let httpsBase = try UpdateSourceResolver.validateBaseURL("https://biline.duyifo.com/latest.json")
        XCTAssertEqual(httpsBase?.absoluteString, "https://biline.duyifo.com")
        let loopback = try UpdateSourceResolver.validateBaseURL("http://127.0.0.1:8787/")
        XCTAssertEqual(loopback?.absoluteString, "http://127.0.0.1:8787")

        let feeds = UpdateSourceResolver.feedURLs(configuredBaseURL: "https://biline.duyifo.com")
        XCTAssertEqual(feeds.first?.absoluteString, "https://biline.duyifo.com/latest.json")
        XCTAssertTrue(feeds.contains { $0.absoluteString == "https://github.com/YIFO98/Biline/releases/latest/download/latest.json" })
    }

    func testEd25519AndSHA256VerificationAcceptsValidAndRejectsTampered() throws {
        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let archive = Data("biline-test-zip-bytes-v0.2.0".utf8)
        let sha = UpdateVerifier.sha256Hex(of: archive)
        let payload = UpdateVerifier.canonicalPayload(version: "0.2.0", sha256: sha, size: archive.count)
        let sig = try priv.signature(for: Data(payload.utf8)).base64EncodedString()

        let release = UpdateRelease(
            version: "0.2.0",
            notesZh: "新版测试",
            primaryZipURL: "https://biline.duyifo.com/Biline-0.2.0.zip",
            githubZipURL: "https://github.com/YIFO98/Biline/releases/download/v0.2.0/Biline-0.2.0.zip",
            size: archive.count,
            sha256: sha,
            ed25519: sig
        )
        let directURL = URL(string: "https://biline.duyifo.com/Biline-0.2.0.zip")!

        // Valid signed package passes
        XCTAssertNoThrow(try UpdateVerifier.verify(
            data: archive,
            release: release,
            sourceURL: directURL,
            publicKeyBase64: pubB64
        ))

        // Tampered bytes fail SHA-256
        let tampered = Data("biline-test-zip-bytes-v0.2.X".utf8)
        XCTAssertThrowsError(try UpdateVerifier.verify(
            data: tampered,
            release: release,
            sourceURL: directURL,
            publicKeyBase64: pubB64
        )) { err in
            if case UpdateVerificationError.sha256Mismatch = err {} else {
                XCTFail("Expected sha256Mismatch, got \(err)")
            }
        }

        // Wrong key fails signature
        let wrongPub = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        XCTAssertThrowsError(try UpdateVerifier.verify(
            data: archive,
            release: release,
            sourceURL: directURL,
            publicKeyBase64: wrongPub
        )) { err in
            XCTAssertEqual(err as? UpdateVerificationError, .invalidSignature)
        }

        // Unsigned build rejects third-party mirror, allows official GitHub repo
        let mirrorURL = URL(string: "https://ghfast.top/https://github.com/YIFO98/Biline/releases/download/v0.2.0/Biline-0.2.0.zip")!
        XCTAssertThrowsError(try UpdateVerifier.verify(
            data: archive,
            release: release,
            sourceURL: mirrorURL,
            publicKeyBase64: ""
        )) { err in
            if case UpdateVerificationError.untrustedMirrorForUnsignedBuild = err {} else {
                XCTFail("Expected untrustedMirrorForUnsignedBuild, got \(err)")
            }
        }

        let officialGitHubURL = URL(string: "https://github.com/YIFO98/Biline/releases/download/v0.2.0/Biline-0.2.0.zip")!
        XCTAssertNoThrow(try UpdateVerifier.verify(
            data: archive,
            release: release,
            sourceURL: officialGitHubURL,
            publicKeyBase64: ""
        ))
    }

    func testFeedCheckerFallsBackToGitHubAPIOn404AndChecksSignatures() async throws {
        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let preflight = try UpdateFeedChecker.preflight(
            customBaseURL: "",
            configuredBaseURL: "https://biline.duyifo.com",
            publicKeyBase64: pubB64
        ).get()

        let outcome = try await UpdateFeedChecker.check(
            preflight: preflight,
            currentVersion: "0.1.0",
            includeBeta: false,
            fetchFeed: { _ in throw UpdateTransportError.httpStatus(404) },
            fetchReleasesAPI: { _ in
                let releases = [GitHubReleaseSummary(tagName: "v0.1.0", draft: false, prerelease: false, assets: [])]
                return try JSONEncoder().encode(releases)
            }
        )
        XCTAssertEqual(outcome, .upToDate)

        // Signed newer release returns .available
        let payloadBytes = Data("zip-bytes".utf8)
        let sha = UpdateVerifier.sha256Hex(of: payloadBytes)
        let sig = try priv.signature(for: Data(UpdateVerifier.canonicalPayload(version: "0.2.0", sha256: sha, size: payloadBytes.count).utf8)).base64EncodedString()
        let feed = UpdateFeed(stable: UpdateRelease(
            version: "0.2.0",
            notesZh: "新增功能",
            primaryZipURL: "https://biline.duyifo.com/Biline-0.2.0.zip",
            githubZipURL: "https://github.com/YIFO98/Biline/releases/download/v0.2.0/Biline-0.2.0.zip",
            size: payloadBytes.count,
            sha256: sha,
            ed25519: sig
        ))
        let feedData = try JSONEncoder().encode(feed)
        let availableOutcome = try await UpdateFeedChecker.check(
            preflight: preflight,
            currentVersion: "0.1.0",
            includeBeta: false,
            fetchFeed: { _ in feedData },
            fetchReleasesAPI: { _ in Data("[]".utf8) }
        )
        if case .available(let rel) = availableOutcome {
            XCTAssertEqual(rel.version, "0.2.0")
        } else {
            XCTFail("Expected .available(0.2.0), got \(availableOutcome)")
        }
    }
}
