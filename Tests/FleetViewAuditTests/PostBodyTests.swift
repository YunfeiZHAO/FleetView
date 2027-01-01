import FleetViewAudit
import FleetViewClient
import Foundation

/// A POST JSON body as query-shaped params (`WebBodyParams`), the merge the server applies to
/// /type, /key and /action: the body wins over the query, and a GET (no body) is exactly what it
/// always was. `/ntfy` instead reads `bodyParams` — the body's keys alone — so a key in the query
/// string never counts there.
final class PostBodyTests: XCTestCase {

    func testStringsPassThroughAsTheyAre() {
        XCTAssertEqual(WebBodyParams.params(Data(#"{"text":"hi there","empty":""}"#.utf8)),
                       ["text": "hi there", "empty": ""])
    }

    func testBooleansBecomeOneAndZeroNotTrueAndFalse() {
        // The handlers compare against "1"/"0"; JSON true/false must not arrive as "true"/"false".
        XCTAssertEqual(WebBodyParams.params(Data(#"{"enter":true,"wait":false}"#.utf8)),
                       ["enter": "1", "wait": "0"])
    }

    func testWholeNumbersHaveNoDecimalPoint() {
        XCTAssertEqual(WebBodyParams.params(Data(#"{"limit":120,"nth":2}"#.utf8)),
                       ["limit": "120", "nth": "2"])
    }

    func testFractionalNumbersUseTheirShortestForm() {
        XCTAssertEqual(WebBodyParams.params(Data(#"{"after":12.5}"#.utf8)), ["after": "12.5"])
    }

    func testNestedValuesAndArraysAreSkipped() {
        // None of these routes read one; stringifying it would be a surprise in the handler.
        XCTAssertEqual(WebBodyParams.params(Data(#"{"opts":{"a":1},"list":[1,2],"text":"x"}"#.utf8)),
                       ["text": "x"])
    }

    func testAnUnusableBodyIsNil() {
        XCTAssertNil(WebBodyParams.params(Data()))                    // GET: no body at all
        XCTAssertNil(WebBodyParams.params(Data([0xff, 0xfe])))        // not UTF-8
        XCTAssertNil(WebBodyParams.params(Data(#"[1,2]"#.utf8)))      // not an object
        XCTAssertNil(WebBodyParams.params(Data(#""just a string""#.utf8)))
        XCTAssertNil(WebBodyParams.params(Data(#"{"a":1"#.utf8)))     // not valid JSON
    }

    func testTheBodyWinsOverTheQuery() {
        let merged = WebBodyParams.merged(query: ["id": "from-query", "text": "from-query"],
                                          body: Data(#"{"id":"from-body"}"#.utf8))
        XCTAssertEqual(merged, ["id": "from-body", "text": "from-query"])
    }

    func testAnUnusableBodyLeavesTheQueryExactlyAsItWas() {
        // This is what keeps the web page and the CLI unchanged: their GET carries no body.
        let query = ["id": "abc", "text": "hello", "enter": "1"]
        XCTAssertEqual(WebBodyParams.merged(query: query, body: Data()), query)
        XCTAssertEqual(WebBodyParams.merged(query: query, body: Data(#"not json"#.utf8)), query)
    }

    func testTheBodyParamsViewIsTheBodyAlone() {
        // What /ntfy's rule reads: the body's keys without the query's, so a key in the query
        // alone (a cross-site form's action URL) can never mutate. Empty without a usable body,
        // which is exactly a GET.
        XCTAssertEqual(WebBodyParams.bodyParams(Data(#"{"topic":"t","server":"https://n.example"}"#.utf8)),
                       ["topic": "t", "server": "https://n.example"])
        XCTAssertEqual(WebBodyParams.bodyParams(Data()), [:], "no body ⇒ no body keys, like a GET")
        XCTAssertEqual(WebBodyParams.bodyParams(Data(#"not json"#.utf8)), [:])
        XCTAssertEqual(WebBodyParams.bodyParams(Data(#"[1,2]"#.utf8)), [:])
    }
}

/// /ntfy's rule (`NtfyRoute`, in FleetViewClient) fed the body keys the server splits out of a POST
/// (`WebBodyParams`, in the audit engine). It lives here, not in FleetViewClient's own tests,
/// because it is the server's split that makes the rule safe — and the client package cannot see
/// the server's code.
final class NtfyRouteBodyTests: XCTestCase {
    /// A POST whose mutation keys are only in the query string — what a cross-site HTML form can
    /// produce (`<form method=post action="http://mac:8080/ntfy?topic=evil&server=https://evil">`)
    /// — mutates nothing: the server keeps the body's keys apart (WebBodyParams.bodyParams, which
    /// /ntfy no longer merges into the query) and the route's rule reads only those.
    func testTheNtfyRouteIgnoresQueryOnlyPostKeys() {
        // The body a form POST actually sends is empty, or form-urlencoded — not a JSON object,
        // so it yields no body keys either way.
        XCTAssertEqual(WebBodyParams.bodyParams(Data()), [:])
        XCTAssertEqual(WebBodyParams.bodyParams(Data("topic=evil&server=https://evil.example".utf8)), [:])
        XCTAssertNil(NtfyRoute.mutation(method: "POST", body: WebBodyParams.bodyParams(Data())),
                       "keys in the query alone never mutate, however the POST arrives")
        XCTAssertNil(NtfyRoute.mutation(method: "POST", body: WebBodyParams.bodyParams(Data("topic=evil".utf8))))
        // The same keys in a JSON body DO mutate.
        let body = WebBodyParams.bodyParams(Data(#"{"topic":"alerts","server":"https://n.example.com"}"#.utf8))
        XCTAssertEqual(body, ["topic": "alerts", "server": "https://n.example.com"])
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: body),
                       NtfySetting(topic: "alerts", server: "https://n.example.com"))
        XCTAssertNil(NtfyRoute.mutation(method: "GET", body: body))
    }

    /// The body's keys are the only ones that count, and when both channels name a key the body's
    /// value is what lands; a key the body does not name is not taken from the query either
    /// (a form POST controls the query, so it must not smuggle `server` in), and a GET with body
    /// keys still mutates nothing.
    func testTheNtfyBodyWinsOverTheQueryButOnlyOnPost() {
        let query = ["topic": "from-query", "server": "https://query.example"]
        let body = WebBodyParams.bodyParams(Data(#"{"topic":"from-body"}"#.utf8))
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: body), NtfySetting(topic: "from-body"),
                       "the body's topic wins; the query's server is not consulted")
        let both = WebBodyParams.bodyParams(Data(#"{"topic":"from-body","server":"https://body.example"}"#.utf8))
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: both),
                       NtfySetting(topic: "from-body", server: "https://body.example"),
                       "the body wins for every key it names")
        XCTAssertNil(NtfyRoute.mutation(method: "GET", body: both))
        // An unusable body leaves the query standing — the GET-report shape is untouched.
        XCTAssertEqual(WebBodyParams.merged(query: query, body: Data()), query)
        XCTAssertEqual(WebBodyParams.bodyParams(Data()), [:])
    }
}
