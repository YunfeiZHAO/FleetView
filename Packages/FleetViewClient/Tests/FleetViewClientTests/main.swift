import Foundation

// Test registry for FleetViewClient, the package the iPhone app and the Mac's server share. Like
// the root package's FleetViewAuditTests it is a plain executable over an XCTest-shaped shim
// (TestHarness.swift, a copy of the root's), so it runs with only Command Line Tools:
//
//     swift run --package-path Packages/FleetViewClient FleetViewClientTests

func suite<T: XCTestCase>(_ name: String,
                          _ type: T.Type,
                          _ cases: [(String, (T) -> () throws -> Void)]) -> (String, [Test]) {
    (name, cases.map { label, method in
        Test(label) {
            let instance = T()
            instance.setUp()
            defer { instance.tearDown() }
            try method(instance)()
        }
    })
}

let suites: [(String, [Test])] = [
    suite("Wire — /state and /ping as server and app see them", WireTests.self, [
        ("a full /state round-trips without losing a key", WireTests.testFullStateRoundTripsWithoutLosingAKey),
        ("an older server's /state decodes", WireTests.testStateFromAnOlderServerDecodes),
        ("/ping names the machine; an older one decodes", WireTests.testPingNamesTheMachineAndAnOlderPingStillDecodes),
        ("a real /state round-trips (FV_WIRE_STATE)", WireTests.testARealStateRoundTripsWhenGiven),
    ]),

    suite("Connection — routes, the race, backoff, MacConnection", ConnectionTests.self, [
        ("candidates are LAN first, without repeats", ConnectionTests.testCandidatesAreLANFirstWithoutRepeats),
        ("IPv6 routes are bracketed", ConnectionTests.testIPv6RoutesAreBracketed),
        ("refresh follows the Mac but never forgets an address", ConnectionTests.testRefreshFollowsTheMacButNeverForgetsAnAddress),
        ("the LAN wins at home even when the tailnet answers first", ConnectionTests.testTheLANWinsAtHomeEvenWhenTheTailnetAnswersFirst),
        ("away from home the tailnet wins after grace", ConnectionTests.testAwayFromHomeTheTailnetWinsAfterGraceNotAfterEveryTimeout),
        ("another Mac at the old address is not taken", ConnectionTests.testAnotherMacAtTheOldAddressIsNotTaken),
        ("all failing fast loses fast", ConnectionTests.testAllFailingFastLosesFast),
        ("nothing answering ends at the deadline", ConnectionTests.testNothingAnsweringEndsAtTheDeadline),
        ("a verified route beats an unverified better one", ConnectionTests.testAVerifiedRouteBeatsAnUnverifiedBetterOne),
        ("an older server is still reachable", ConnectionTests.testAnOlderServerIsStillReachable),
        ("backoff doubles to its cap; jitter only shortens", ConnectionTests.testBackoffDoublesToItsCapAndJitterOnlyShortens),
        ("offline after two rounds; recovery is automatic", ConnectionTests.testOfflineIsSaidAfterTwoRoundsAndRecoveryIsAutomatic),
        ("reconnect cuts a backoff wait short", ConnectionTests.testReconnectCutsABackoffWaitShort),
        ("stop says stopped", ConnectionTests.testStopSaysStopped),
    ]),

    suite("APIClient — what goes over the wire", APIClientTests.self, [
        ("every request carries the token", APIClientTests.testEveryRequestCarriesTheToken),
        ("a long poll sends its tag; 304 is not modified", APIClientTests.testALongPollSendsItsTagAndA304IsNotModified),
        ("fresh state decodes with its tag", APIClientTests.testFreshStateDecodesWithItsTag),
        ("401 means pair again", APIClientTests.testA401MeansPairAgain),
        ("a pairing refusal says why and how many tries are left", APIClientTests.testAPairingRefusalSaysWhyAndHowManyTriesAreLeft),
        ("/type posts a JSON body; the GET form keeps its query", APIClientTests.testTypePostsAJSONBody),
        ("/type over GET keeps the query form", APIClientTests.testTypeGetKeepsTheQueryFormForThePageAndTheCLI),
        ("/conversation sends paging params and remembers its tag per URL", APIClientTests.testConversationSendsPagingParamsAndRemembersItsTagPerURL),
        ("/conversation prompts=1 and one image", APIClientTests.testConversationPromptsAndImages),
        ("/key and /action post bodies", APIClientTests.testKeyAndActionPostBodies),
        ("/upload posts raw bytes", APIClientTests.testUploadPostsRawBytes),
        ("/capture and /rewind shapes", APIClientTests.testCaptureAndRewind),
        ("/new asks for a card in the project and decodes its id", APIClientTests.testNewTerminalAsksForACardInTheProjectAndDecodesItsId),
        ("/project/move sends both ids", APIClientTests.testProjectMoveSendsBothIds),
        ("with(base:) shares the ETag memory", APIClientTests.testWithBaseSharesTheETagMemory),
    ]),

    suite("Conversation wire — the bytes pinned across the move into FleetViewClient", ConversationWireTests.self, [
        ("a rich /conversation encodes to the pinned bytes", ConversationWireTests.testRichConversationEncodesToThePinnedBytes),
        ("a shell /conversation encodes to the pinned bytes", ConversationWireTests.testShellConversationEncodesToThePinnedBytes),
        ("the prompts answer encodes to the pinned bytes", ConversationWireTests.testPromptsEncodeToThePinnedBytes),
        ("/state encodes to the pinned bytes", ConversationWireTests.testStateEncodesToThePinnedBytes),
        ("the pinned payloads decode and re-encode identically", ConversationWireTests.testPinnedPayloadsDecodeAndReencodeIdentically),
        ("an answer without the paging fields still decodes", ConversationWireTests.testAPartialAnswerStillDecodes),
        ("/type's answer shapes", ConversationWireTests.testTypeReplyShapes),
        ("a real /conversation round-trips (FV_WIRE_CONV)", ConversationWireTests.testARealConversationRoundTripsWhenGiven),
        ("real prompt text round-trips through ConvMsg (FV_WIRE_STATECOPY)", ConversationWireTests.testRealPromptTextRoundTripsThroughConvMsg),
    ]),

    suite("StreamClient — the /stream client codec", StreamClientTests.self, [
        ("the socket goes to ws/wss on /stream", StreamClientTests.testTheSocketGoesToWsOrWssOnStream),
        ("every event kind the hub sends decodes", StreamClientTests.testDecodeEventReadsEveryKindTheHubSends),
        ("what is not an event is ignored", StreamClientTests.testDecodeEventIgnoresWhatIsNotAnEvent),
        ("the new files/pm events are exactly these bytes", StreamClientTests.testTheNewEventsEncodeToExactlyTheseBytes),
        ("the sub command encodes", StreamClientTests.testSubscribeCommandEncodes),
        ("the /term resize control frame", StreamClientTests.testTermControlFrames),
        ("hello, the first frame, is delivered — not swallowed by connect()", StreamClientTests.testHelloIsDeliveredNotSwallowed),
    ]),

    suite("WebSocket — RFC 6455 framing for /stream and /term", WebSocketTests.self, [
        ("the accept key matches the RFC", WebSocketTests.testAcceptKeyMatchesTheRFC),
        ("upgrade headers are recognised", WebSocketTests.testUpgradeHeadersAreRecognised),
        ("an Origin must match the Host when present", WebSocketTests.testOriginMustMatchTheHostWhenPresent),
        ("the RFC's example frames", WebSocketTests.testRFCExampleFrames),
        ("every length encoding, and bytes one at a time", WebSocketTests.testLengthsAcrossTheirEncodingsAndBytesArrivingOneAtATime),
        ("control frames interleave with fragments", WebSocketTests.testControlFramesInterleaveWithFragments),
        ("close carries its code", WebSocketTests.testCloseCarriesItsCode),
        ("what the server must refuse", WebSocketTests.testWhatTheServerMustRefuse),
    ]),

    suite("Stream — /stream's messages", StreamEventTests.self, [
        ("which status changes ring", StreamEventTests.testWhichChangesRing),
        ("events round-trip and leave out what they do not carry", StreamEventTests.testEventsRoundTripAndLeaveOutWhatTheyDoNotCarry),
    ]),

    suite("Phase-5 wire types — pinned bytes and real files", Phase5WireTests.self, [
        ("PMSummary is pinned", Phase5WireTests.testPMSummaryIsPinned),
        ("PMThread omits items when absent", Phase5WireTests.testPMThreadOmitsItemsWhenAbsent),
        ("PMThreadItem is pinned", Phase5WireTests.testPMThreadItemIsPinned),
        ("PMReply is pinned", Phase5WireTests.testPMReplyIsPinned),
        ("OutboxFile is pinned", Phase5WireTests.testOutboxFileIsPinned),
        ("BrowseListing is pinned", Phase5WireTests.testBrowseListingIsPinned),
        ("SaveReply is pinned", Phase5WireTests.testSaveReplyIsPinned),
        ("ErrorReply is pinned", Phase5WireTests.testErrorReplyIsPinned),
        ("AgentTrigger is pinned", Phase5WireTests.testAgentTriggerIsPinned),
        ("TriggerShapes are pinned", Phase5WireTests.testTriggerShapesArePinned),
        ("TriggerItem is pinned", Phase5WireTests.testTriggerItemIsPinned),
        ("TriggerList is pinned", Phase5WireTests.testTriggerListIsPinned),
        ("FleetTriggerEntry is pinned", Phase5WireTests.testFleetTriggerEntryIsPinned),
        ("FleetTriggerList and log are pinned", Phase5WireTests.testFleetTriggerListAndLogArePinned),
        ("CommitRow is pinned", Phase5WireTests.testCommitRowIsPinned),
        ("CommitsReport is pinned", Phase5WireTests.testCommitsReportIsPinned),
        ("WritersReport is pinned", Phase5WireTests.testWritersReportIsPinned),
        ("RepoReport is pinned", Phase5WireTests.testRepoReportIsPinned),
        ("ArchiveRow is pinned", Phase5WireTests.testArchiveRowIsPinned),
        ("RestoreReply is pinned", Phase5WireTests.testRestoreReplyIsPinned),
        ("RestoreReply carries the 409 matches byte for byte", Phase5WireTests.testRestoreReplyCarriesThe409MatchesByteForByte),
        ("NtfySetting is pinned", Phase5WireTests.testNtfySettingIsPinned),
        ("a real state.json copy decodes with ntfy absent", Phase5WireTests.testARealStateCopyDecodesWithNtfyAbsent),
        ("a real archive.json has the keys the route reads", Phase5WireTests.testARealArchiveFileHasTheKeysTheRouteReads),
        ("a real fleet-triggers.json round-trips", Phase5WireTests.testARealFleetTriggersFileRoundTrips),
    ]),

    suite("Ntfy — the attn hook's POST, fire-and-forget", NtfyTests.self, [
        ("the request shape is pinned", NtfyTests.testTheRequestShapeIsPinned),
        ("server defaults to ntfy.sh and slashes are trimmed", NtfyTests.testServerDefaultsToNtfyShAndTrailingSlashesAreTrimmed),
        ("off means no request", NtfyTests.testOffMeansNoRequest),
        ("post is fire-and-forget", NtfyTests.testPostIsFireAndForget),
        ("post when off sends nothing", NtfyTests.testPostWhenOffSendsNothing),
        ("post hits the topic with the event", NtfyTests.testPostHitsTheTopicWithTheEvent),
        ("a non-2xx is reported to done", NtfyTests.testANon2xxIsReportedToDone),
        ("the /ntfy route mutates only on POST", NtfyTests.testTheNtfyRouteMutatesOnlyOnPost),
    ]),

    suite("Phase-5 API — typed calls over the stub server", Phase5APITests.self, [
        ("manager decodes the summary", Phase5APITests.testManagerDecodesTheSummary),
        ("manager/thread sends the key", Phase5APITests.testManagerThreadSendsTheKey),
        ("manager/ask turns a 4xx into the reply", Phase5APITests.testManagerAskTurnsA4xxIntoTheReply),
        ("files decodes and hands back the tag", Phase5APITests.testFilesDecodesAndHandsBackTheTag),
        ("file sends the id and reads the disposition name", Phase5APITests.testFileSendsTheIdAndReadsTheDispositionName),
        ("browse and read", Phase5APITests.testBrowseAndRead),
        ("save posts raw text and a 409 is a save conflict", Phase5APITests.testSavePostsRawTextAndA409IsASaveConflict),
        ("triggers and cancel", Phase5APITests.testTriggersAndCancel),
        ("fleet triggers", Phase5APITests.testFleetTriggers),
        ("commits, writers, repo", Phase5APITests.testCommitsWritersRepo),
        ("archive and restore", Phase5APITests.testArchiveAndRestore),
        ("ask returns plain text with a long timeout", Phase5APITests.testAskReturnsPlainTextWithALongTimeout),
    ]),
]

exit(TestRunner.run(suites))
