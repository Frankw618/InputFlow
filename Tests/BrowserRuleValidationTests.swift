import XCTest
@testable import Input_Source_Pro

final class BrowserRuleValidationTests: XCTestCase {
    func testIPv6LiteralsNormalizeBracketsCaseAndCompression() throws {
        for value in ["[2001:0DB8:0000:0000:0000:0000:0000:0001]", "2001:db8::1", "  [2001:db8::1]  "] {
            XCTAssertEqual(try BrowserRule.validatedValue(type: .domain, value: value), "2001:db8::1")
            XCTAssertTrue(BrowserRule.validate(type: .domain,
                                              url: URL(string: "https://[2001:db8::1]:8443/path")!, value: value))
            XCTAssertFalse(BrowserRule.validate(type: .domain,
                                               url: URL(string: "https://[2001:db8::2]/")!, value: value))
        }
        for value in ["[::1", "::1]", "[not-an-ip]", "[127.0.0.1]"] {
            XCTAssertThrowsError(try BrowserRule.validatedValue(type: .domain, value: value))
        }
    }

    func testIPAddressSuffixRulesMatchOnlyTheExactAddress() {
        XCTAssertTrue(BrowserRule.validate(type: .domainSuffix, url: URL(string: "http://[::1]/")!, value: "[0:0:0:0:0:0:0:1]"))
        XCTAssertTrue(BrowserRule.validate(type: .domainSuffix, url: URL(string: "http://127.0.0.1/")!, value: "127.0.0.1"))
        XCTAssertFalse(BrowserRule.validate(type: .domainSuffix, url: URL(string: "http://sub.127.0.0.1/")!, value: "127.0.0.1"))
        XCTAssertFalse(BrowserRule.validate(type: .domainSuffix, url: URL(string: "http://127.0.0.1/")!, value: "0.0.1"))
        XCTAssertTrue(BrowserRule.validate(type: .domain, url: URL(string: "http://localhost:8080/")!, value: "localhost"))
    }

    func testOversizedRegexIsRejectedBeforeCompilation() {
        for pattern in [String(repeating: "a", count: 16_385), String(repeating: "中", count: 6_000)] {
            XCTAssertThrowsError(try BrowserRule.validatedValue(type: .urlRegex, value: pattern)) { error in
                guard case RuleValidationError.regexTooLong = error else {
                    return XCTFail("Expected the explicit pattern size error, got \(error)")
                }
            }
        }
    }

    func testOversizedMatchInputIsUnresolvedInsteadOfANonMatch() throws {
        let expression = try NSRegularExpression(pattern: "^https://")
        XCTAssertEqual(expression.boundedMatch("https://example.com/" + String(repeating: "a", count: 65_536)), .failed)
        XCTAssertEqual(expression.boundedMatch("https://example.com/"), .matched)
    }

    func testRegexCacheHasHardCapacityAndInvalidPatternsDoNotEvict() throws {
        let cache = BoundedRegularExpressionCache(capacity: 2)
        let first = try cache.expression(for: "first")
        XCTAssertTrue(try cache.expression(for: "first") === first)
        _ = try cache.expression(for: "second")
        XCTAssertThrowsError(try cache.expression(for: "["))
        XCTAssertTrue(try cache.expression(for: "first") === first)
        _ = try cache.expression(for: "third")
        XCTAssertEqual(cache.count, 2)
        XCTAssertFalse(try cache.expression(for: "first") === first)
        let defaultCache = BoundedRegularExpressionCache()
        for index in 0..<1_000 { _ = try defaultCache.expression(for: "rule-\(index)") }
        XCTAssertEqual(defaultCache.count, 128)
    }

    private final class InternalErrorRegex: NSRegularExpression, @unchecked Sendable {
        override func enumerateMatches(
            in string: String,
            options: NSRegularExpression.MatchingOptions = [],
            range: NSRange,
            using block: (NSTextCheckingResult?, NSRegularExpression.MatchingFlags, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {
            var stop = ObjCBool(false)
            block(nil, .internalError, &stop)
        }
    }

    func testDomainSuffixMatchesExactDomain() {
        XCTAssertTrue(BrowserRule.validate(
            type: .domainSuffix,
            url: URL(string: "https://example.com/settings")!,
            value: "example.com"
        ))
    }

    func testDomainSuffixMatchesSubdomain() {
        XCTAssertTrue(BrowserRule.validate(
            type: .domainSuffix,
            url: URL(string: "https://mail.example.com/inbox")!,
            value: "example.com"
        ))
    }

    func testDomainSuffixRequiresLabelBoundary() {
        XCTAssertFalse(BrowserRule.validate(
            type: .domainSuffix,
            url: URL(string: "https://notexample.com")!,
            value: "example.com"
        ))
    }

    func testDomainSuffixTreatsDotsAsLiteralCharacters() {
        XCTAssertFalse(BrowserRule.validate(
            type: .domainSuffix,
            url: URL(string: "https://exampleXcom")!,
            value: "example.com"
        ))
    }

    func testDomainSuffixNormalizesCaseWhitespaceAndTrailingDots() {
        XCTAssertTrue(BrowserRule.validate(
            type: .domainSuffix,
            url: URL(string: "https://Sub.Example.COM./")!,
            value: "  EXAMPLE.com. "
        ))
    }

    func testDomainMatchesOnlyExactHost() {
        XCTAssertTrue(BrowserRule.validate(
            type: .domain,
            url: URL(string: "https://Example.com")!,
            value: "example.com"
        ))
        XCTAssertFalse(BrowserRule.validate(
            type: .domain,
            url: URL(string: "https://sub.example.com")!,
            value: "example.com"
        ))
    }

    func testURLRegexStillMatchesFullURL() {
        XCTAssertTrue(BrowserRule.validate(
            type: .urlRegex,
            url: URL(string: "https://example.com/projects/123")!,
            value: #"example\.com/projects/\d+"#
        ))
    }

    func testUnicodeAndPunycodeDomainsMatchTheSameWebsite() throws {
        let unicode = "例子.测试"
        let ascii = "xn--fsqu00a.xn--0zwm56d"
        XCTAssertEqual(try BrowserRule.validatedValue(type: .domain, value: unicode), ascii)
        for value in [unicode, ascii] {
            XCTAssertTrue(BrowserRule.validate(type: .domain, url: URL(string: "https://\(unicode)/")!, value: value))
            XCTAssertTrue(BrowserRule.validate(type: .domain, url: URL(string: "https://\(ascii)/")!, value: value))
            XCTAssertTrue(BrowserRule.validate(type: .domainSuffix, url: URL(string: "https://mail.\(ascii)/")!, value: value))
            XCTAssertFalse(BrowserRule.validate(type: .domainSuffix, url: URL(string: "https://not\(ascii)/")!, value: value))
        }
    }

    func testRegexEditsUseTheCurrentPatternWithoutReusingAnotherMatch() {
        let url = URL(string: "https://example.com/english")!
        XCTAssertTrue(BrowserRule.validate(type: .urlRegex, url: url, value: "/english$"))
        XCTAssertFalse(BrowserRule.validate(type: .urlRegex, url: url, value: "/chinese$"))
        XCTAssertFalse(BrowserRule.validate(type: .urlRegex, url: url, value: "["))
        XCTAssertTrue(BrowserRule.validate(type: .urlRegex, url: url, value: "/ENGLISH$"))
    }

    func testRegexProgressStopsWhenItsMatchingBudgetExpires() throws {
        let regex = try NSRegularExpression(pattern: #"^https://example[.]com/(?:(a+)+b|a+!)$"#)
        let string = "https://example.com/" + String(repeating: "a", count: 18) + "!"
        var clockReads = 0
        let outcome = regex.boundedMatch(string, now: {
            clockReads += 1
            return clockReads < 6 ? 0 : 0.03
        })

        XCTAssertEqual(outcome, .timedOut)
        // More than an initial check and a completed-match callback: progress
        // must interrupt the expensive branch before the later one can match.
        XCTAssertGreaterThanOrEqual(clockReads, 6)
        XCTAssertEqual(regex.boundedMatch("https://example.com/aaa!"), .matched)
    }

    func testPathologicalRegexStopsAtARealBestEffortDeadline() throws {
        let regex = try NSRegularExpression(pattern: #"^https://example[.]com/(?:(a+)+b|a+!)$"#)
        let string = "https://example.com/" + String(repeating: "a", count: 22) + "!"
        XCTAssertEqual(regex.boundedMatch(
            string, deadline: ProcessInfo.processInfo.systemUptime + 0.001
        ), .timedOut)
    }

    func testExpiredRegexBudgetAndUTF16MatchingRemainWellDefined() throws {
        let regex = try NSRegularExpression(pattern: "😊$")
        XCTAssertEqual(regex.boundedMatch("text😊"), .matched)
        XCTAssertEqual(regex.boundedMatch("text😊", deadline: 0, now: { 0 }), .timedOut)
        XCTAssertEqual(regex.boundedMatch("other text"), .notMatched)
    }

    func testRegexInternalErrorIsAnIncompleteMatchInsteadOfNoMatch() throws {
        let regex = try InternalErrorRegex(pattern: ".*")
        XCTAssertEqual(regex.boundedMatch("https://example.com"), .failed)
        XCTAssertFalse(BrowserRule.LookupResult.unavailable.isComplete)
    }
}
