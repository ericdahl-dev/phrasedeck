import Foundation
import Testing
@testable import Phrasedeck

/// Stands in for CoreBluetooth: records every frame, and answers a Send like the dongle does,
/// once all its bytes are in.
@MainActor
final class FakeDongleLink: DongleLink {
    var found: [FoundDongle] = []
    var openError: Dongle.Failure?
    var tokenText = Data(DongleFrameTests.tokenHex.utf8)
    var writeLength = 182
    /// What the dongle notifies once a Send's bytes are all in; empty answers nothing.
    var answer: (UInt8) -> [Data] = { [Data([$0, 0x00])] }
    /// What it notifies for a Stop.
    var stopAnswer: (UInt8) -> [Data] = { [Data([$0, 0x01])] }
    /// Whether the mouse jiggler is on.
    var jigglerOn = false
    /// What it notifies for a Jiggler frame, instead of whether it's on.
    var jigglerAnswer: ((UInt8) -> [Data])?
    /// The firmware that runs; nil answers as firmware from before updates did.
    var firmware: Int? = 1
    /// The firmware that runs once an image is in, as after the dongle's restart.
    var firmwareAfterUpdate: Int? = 2
    /// What it notifies for an update's Begin and for its last byte, instead of 00.
    var updateBeginAnswer: ((UInt8) -> [Data])?
    var updateEndAnswer: ((UInt8) -> [Data])?
    /// What it notifies after the first Image frame: the update ended early.
    var updateFirstFrameAnswer: ((UInt8) -> [Data])?
    /// The image bytes that came in.
    fileprivate(set) var image = Data()
    fileprivate var imageSize = 0
    /// The write at this index fails with the error.
    var failWrite: (index: Int, error: Dongle.Failure)?
    /// The link drops right after the write at this index.
    var dropAfterWrite: Int?
    private(set) var opened = 0
    private(set) var writes: [Data] = []

    func scan() -> AsyncThrowingStream<[FoundDongle], any Error> {
        let found = found
        return AsyncThrowingStream { $0.yield(found) }
    }

    /// When set, `open` waits until `finishOpening()`, as a slow connect does.
    var holdOpen = false
    private var opening: CheckedContinuation<Void, Never>?
    var isOpening: Bool { opening != nil }

    func finishOpening() {
        opening?.resume()
        opening = nil
    }

    /// When set, the first write's response waits until `finishWriting()`, as a slow write does.
    var holdFirstWrite = false
    fileprivate var writing: CheckedContinuation<Void, Never>?
    var isWriting: Bool { writing != nil }

    func finishWriting() {
        writing?.resume()
        writing = nil
    }

    func open(_ dongle: UUID) async throws -> any DongleChannel {
        opened += 1
        if holdOpen { await withCheckedContinuation { opening = $0 } }
        if let openError { throw openError }
        return FakeDongleChannel(link: self)
    }

    /// Lets a Send started in a Task get its Begin out; false if it never does.
    func waitForBegin() async -> Bool {
        for _ in 0..<10_000 where writes.isEmpty { await Task.yield() }
        return !writes.isEmpty
    }

    fileprivate func record(_ frame: Data) throws -> Bool {
        if let failWrite, failWrite.index == writes.count { throw failWrite.error }
        writes.append(frame)
        return dropAfterWrite == writes.count - 1
    }
}

@MainActor
final class FakeDongleChannel: DongleChannel {
    let link: FakeDongleLink
    let results: AsyncThrowingStream<Data, any Error>
    private let notify: AsyncThrowingStream<Data, any Error>.Continuation
    private var expected = 0
    private var received = 0

    init(link: FakeDongleLink) {
        self.link = link
        (results, notify) = AsyncThrowingStream.makeStream()
    }

    var writeLength: Int { link.writeLength }
    var tokenText: Data { link.tokenText }

    func write(_ frame: Data) async throws {
        let drop = try link.record(frame)
        let bytes = [UInt8](frame)
        if link.holdFirstWrite, link.writes.count == 1 {
            link.holdFirstWrite = false
            await withCheckedContinuation { link.writing = $0 }
        }
        switch bytes.first {
        case 0x01:
            expected = Int(bytes[3]) | Int(bytes[4]) << 8
            received = bytes.count - 21
        case 0x02: received += bytes.count - 2
        case 0x03: link.stopAnswer(bytes[1]).forEach { notify.yield($0) }
        case 0x04:
            if bytes[2] < 2 { link.jigglerOn = bytes[2] == 1 }
            let answer = link.jigglerAnswer?(bytes[1]) ?? [Data([bytes[1], 0x00, link.jigglerOn ? 1 : 0])]
            answer.forEach { notify.yield($0) }
            return
        case 0x05:
            guard let firmware = link.firmware else { notify.yield(Data([bytes[1], 0x06])); return }
            if bytes[2] == 0 {
                notify.yield(Data([bytes[1], 0x00, UInt8(firmware & 0xFF), UInt8(firmware >> 8)]))
            } else {
                link.image = Data()
                link.imageSize = bytes[19...22].reversed().reduce(0) { $0 << 8 | Int($1) }
                (link.updateBeginAnswer?(bytes[1]) ?? [Data([bytes[1], 0x00])]).forEach { notify.yield($0) }
            }
            return
        case 0x06:
            await Task.yield()  // a real write waits for its response, so a Result can come in
            if link.image.isEmpty, let answer = link.updateFirstFrameAnswer { answer(bytes[1]).forEach { notify.yield($0) } }
            link.image += frame.dropFirst(2)
            if drop { notify.finish(throwing: Dongle.Failure.lost) }
            if link.image.count == link.imageSize {
                link.firmware = link.firmwareAfterUpdate
                (link.updateEndAnswer?(bytes[1]) ?? [Data([bytes[1], 0x00])]).forEach { notify.yield($0) }
            }
            return
        default: break
        }
        if drop { notify.finish(throwing: Dongle.Failure.lost); return }
        if bytes.first != 0x03, received == expected { link.answer(bytes[1]).forEach { notify.yield($0) } }
    }
}

@MainActor
struct DongleSenderTests {
    let link = FakeDongleLink()
    let dongle = UUID()
    let token = DongleFrameTests.tokenHex

    func sender() -> DongleSender { DongleSender(link: link, resultTimeout: { _ in .milliseconds(300) }) }

    @Test func aShortPhraseIsOneBeginAndTyped() async throws {
        try await sender().send("hi", enter: false, to: dongle, token: token)

        let begin = try #require(link.writes.first)
        #expect(link.writes.count == 1)
        #expect(begin.prefix(5) == Data([0x01, begin[1], 0x00, 0x02, 0x00]))
        #expect(begin.dropFirst(5).prefix(16) == DongleFrameTests.token)
    }

    @Test func aLongPhraseIsSplitToTheChannelsWriteLength() async throws {
        link.writeLength = 100
        try await sender().send(String(repeating: "a", count: 400), enter: true, to: dongle, token: token)

        #expect(link.writes.count == 5)
        #expect(link.writes.allSatisfy { $0.count <= 100 })
    }

    @Test func eachSendHasItsOwnID() async throws {
        let sender = sender()
        try await sender.send("a", enter: false, to: dongle, token: token)
        try await sender.send("b", enter: false, to: dongle, token: token)

        try #require(link.writes.count == 2)
        #expect(link.writes[0][1] != link.writes[1][1])
    }

    /// A Result for another Send doesn't answer this one.
    @Test func resultsForOtherSendsAreIgnored() async throws {
        link.answer = { id in [Data([id &+ 1, 0x04]), Data([id, 0x00])] }

        try await sender().send("hi", enter: false, to: dongle, token: token)
    }

    @Test(arguments: [
        (Data([0x01]), Dongle.Code.stoppedPartway),
        (Data([0x02]), .notStarted),
        (Data([0x03, 0xC3, 0xA9]), .cantType("é")),
        (Data([0x04]), .wrongToken),
        (Data([0x05]), .busy),
        (Data([0x06]), .badFrame),
        (Data([0x07]), .tooLong),
    ])
    func aResultOtherThanTypedIsThrown(rest: Data, code: Dongle.Code) async {
        link.answer = { id in [Data([id]) + rest] }

        await #expect(throws: Dongle.Failure.result(code)) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
    }

    // MARK: before the Begin: Not typed

    @Test func noConnectionIsNotInRangeAndNothingIsWritten() async {
        link.openError = .notInRange

        await #expect(throws: Dongle.Failure.notInRange) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
        #expect(link.writes.isEmpty)
    }

    @Test(arguments: [nil, "", "not hex"])
    func noTokenIsRefusedBeforeConnecting(token: String?) async {
        await #expect(throws: Dongle.Failure.noToken) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
        #expect(link.opened == 0)
    }

    @Test func aPhraseOver8192BytesIsRefusedBeforeConnecting() async {
        await #expect(throws: Dongle.Failure.result(.tooLong)) {
            try await sender().send(String(repeating: "a", count: 8193), enter: false, to: dongle, token: token)
        }
        #expect(link.opened == 0)
    }

    @Test func aWriteLengthTooShortForABeginSendsNothing() async {
        link.writeLength = 20

        await #expect(throws: Dongle.Failure.writeTooShort(20)) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
        #expect(link.writes.isEmpty)
    }

    /// The dongle refused the Begin write itself (not encrypted, say): nothing went in.
    @Test func aRefusedBeginIsNotPaired() async {
        link.failWrite = (0, .notPaired)

        await #expect(throws: Dongle.Failure.notPaired) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
    }

    /// The link dropped between connecting and the Begin, so the Begin was never written.
    @Test func aBeginThatFindsNoLinkIsNotInRange() async {
        link.failWrite = (0, .notInRange)

        await #expect(throws: Dongle.Failure.notInRange) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
    }

    // MARK: after the Begin: Maybe typed

    @Test func aLinkLostDuringTheBeginMayHaveTyped() async {
        link.failWrite = (0, .lost)

        await #expect(throws: Dongle.Failure.lost) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
    }

    @Test func aDataFrameThatFailsMayHaveTyped() async {
        link.failWrite = (1, .notPaired)

        await #expect(throws: Dongle.Failure.lost) {
            try await sender().send(String(repeating: "a", count: 400), enter: false, to: dongle, token: token)
        }
    }

    @Test func aLinkLostBeforeTheResultMayHaveTyped() async {
        link.dropAfterWrite = 0

        await #expect(throws: Dongle.Failure.lost) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
    }

    @Test func noResultInTimeMayHaveTyped() async {
        link.answer = { _ in [] }

        await #expect(throws: Dongle.Failure.noResult) {
            try await sender().send("hi", enter: false, to: dongle, token: token)
        }
    }

    /// Any other error after the Begin (here, the Send's task canceled) may have typed too.
    @Test func anyOtherErrorAfterTheBeginMayHaveTyped() async throws {
        link.answer = { _ in [] }
        let sender = DongleSender(link: link, resultTimeout: { _ in .seconds(10) })
        let send = Task { try await sender.send("hi", enter: false, to: dongle, token: token) }
        try #require(await link.waitForBegin())

        send.cancel()

        await #expect(throws: Dongle.Failure.lost) { try await send.value }
    }

    /// The wait for a Result grows with the Phrase, since typing it takes longer.
    @Test func theResultWaitGrowsWithThePhrase() {
        #expect(DongleSender.defaultResultTimeout(8192) > DongleSender.defaultResultTimeout(2))
        #expect(DongleSender.defaultResultTimeout(0) >= .seconds(5))
    }

    // MARK: Stop and busy

    @Test func stopCancelsTheSendInProgress() async throws {
        link.answer = { _ in [] }
        let sender = DongleSender(link: link, resultTimeout: { _ in .seconds(10) })
        let send = Task { try await sender.send("hi", enter: false, to: dongle, token: token) }
        try #require(await link.waitForBegin())
        #expect(sender.isSending)

        await sender.stop()

        await #expect(throws: Dongle.Failure.result(.stoppedPartway)) { try await send.value }
        let begin = try #require(link.writes.first)
        #expect(link.writes.last == Dongle.stop(id: begin[1]))
        #expect(!sender.isSending)
    }

    /// A Stop while the link is still connecting ends the Send before the Begin: Not typed, nothing written.
    @Test func stopWhileConnectingIsNotTypedAndWritesNothing() async throws {
        link.holdOpen = true
        let sender = sender()
        let send = Task { try await sender.send("hi", enter: false, to: dongle, token: token) }
        for _ in 0..<10_000 where !link.isOpening { await Task.yield() }
        try #require(link.isOpening)

        await sender.stop()
        link.finishOpening()

        await #expect(throws: Dongle.Failure.result(.notStarted)) { try await send.value }
        #expect(link.writes.isEmpty)
    }

    /// A Stop while the Begin is being written goes out right after it, for the same Send.
    @Test func stopDuringTheBeginWriteFollowsIt() async throws {
        link.answer = { _ in [] }
        link.holdFirstWrite = true
        let sender = DongleSender(link: link, resultTimeout: { _ in .seconds(10) })
        let send = Task { try await sender.send("hi", enter: false, to: dongle, token: token) }
        for _ in 0..<10_000 where !link.isWriting { await Task.yield() }
        try #require(link.isWriting)

        let stop = Task { await sender.stop() }
        for _ in 0..<1_000 where link.writes.count < 2 { await Task.yield() }
        link.finishWriting()
        await stop.value

        let begin = try #require(link.writes.first)
        #expect(link.writes.count == 2)
        #expect(link.writes.last == Dongle.stop(id: begin[1]))
        await #expect(throws: Dongle.Failure.result(.stoppedPartway)) { try await send.value }
    }

    @Test func stopWithNothingSendingWritesNothing() async {
        await sender().stop()
        #expect(link.writes.isEmpty)
    }

    /// One Send at a time from this phone: a second tap is busy, and nothing more is written.
    @Test func aSecondSendWhileOneIsTypingIsBusy() async throws {
        link.answer = { _ in [] }
        let sender = DongleSender(link: link, resultTimeout: { _ in .seconds(10) })
        let first = Task { try await sender.send("hi", enter: false, to: dongle, token: token) }
        try #require(await link.waitForBegin())

        await #expect(throws: Dongle.Failure.result(.busy)) {
            try await sender.send("again", enter: false, to: dongle, token: token)
        }
        #expect(link.opened == 1)
        await sender.stop()
        _ = try? await first.value
    }

    // MARK: pairing and status

    @Test func pairingReadsTheTokenAsHex() async throws {
        link.tokenText = Data(DongleFrameTests.tokenHex.uppercased().utf8)

        #expect(try await sender().pair(dongle) == DongleFrameTests.tokenHex)
    }

    /// Past its 2 minutes the Token reads empty.
    @Test func pairingWithoutATokenIsNoToken() async {
        link.tokenText = Data()

        await #expect(throws: Dongle.Failure.noToken) { try await sender().pair(dongle) }
    }

    @Test func pairingPassesOnWhyItCouldNotConnect() async {
        link.openError = .notPaired

        await #expect(throws: Dongle.Failure.notPaired) { try await sender().pair(dongle) }
    }

    @Test func aDongleIsReachableWhenItOpens() async {
        let sender = sender()
        #expect(await sender.isReachable(dongle))

        link.openError = .notInRange
        #expect(await !sender.isReachable(dongle))
    }

    /// A status check during a Send would take its Results: it doesn't open the link again.
    @Test func aStatusCheckDuringASendLeavesTheLinkAlone() async throws {
        link.answer = { _ in [] }
        let sender = DongleSender(link: link, resultTimeout: { _ in .seconds(10) })
        let send = Task { try await sender.send("hi", enter: false, to: dongle, token: token) }
        try #require(await link.waitForBegin())

        #expect(await sender.isReachable(dongle))
        #expect(link.opened == 1)
        await sender.stop()
        _ = try? await send.value
    }

    @Test func scanningPassesOnWhatTheLinkSees() async throws {
        let found = FoundDongle(id: UUID(), name: "Phrasedeck dongle")
        link.found = [found]

        var iterator = sender().scan().makeAsyncIterator()
        #expect(try await iterator.next() == [found])
    }

    // MARK: mouse jiggler

    @Test func theJigglerTurnsOnAndOffAndAnswersWhenAsked() async throws {
        let sender = sender()

        #expect(try await sender.jiggler(.on, of: dongle, token: token))
        #expect(try await sender.jiggler(.ask, of: dongle, token: token))
        #expect(try await !sender.jiggler(.off, of: dongle, token: token))

        #expect(link.writes.map { $0[2] } == [0x01, 0x02, 0x00])
        #expect(!sender.isSending)
    }

    /// Firmware from before the jiggler can't read its frame.
    @Test func olderFirmwareAnswersABadFrame() async {
        link.jigglerAnswer = { [Data([$0, 0x06])] }

        await #expect(throws: Dongle.Failure.result(.badFrame)) {
            try await sender().jiggler(.on, of: dongle, token: token)
        }
    }

    /// It would take the Send's Results: while one types it's busy, and the link is left alone.
    @Test func theJigglerWaitsForASend() async throws {
        link.answer = { _ in [] }
        let sender = DongleSender(link: link, resultTimeout: { _ in .seconds(10) })
        let send = Task { try await sender.send("hi", enter: false, to: dongle, token: token) }
        try #require(await link.waitForBegin())

        await #expect(throws: Dongle.Failure.result(.busy)) {
            try await sender.jiggler(.on, of: dongle, token: token)
        }
        #expect(link.opened == 1)
        await sender.stop()
        _ = try? await send.value
    }

    // MARK: firmware updates

    @Test func theDongleSaysWhichFirmwareRuns() async throws {
        link.firmware = 0x0102

        #expect(try await sender().firmwareVersion(of: dongle, token: token) == 0x0102)
        #expect(link.writes == [Data([0x05, link.writes[0][1], 0x00]) + DongleFrameTests.token])
    }

    /// Firmware from before updates can't read the question: it has to be updated over USB.
    @Test func firmwareFromBeforeUpdatesAnswersABadFrame() async {
        link.firmware = nil

        await #expect(throws: Dongle.Failure.result(.badFrame)) {
            try await sender().firmwareVersion(of: dongle, token: token)
        }
    }

    @Test func anUpdateSendsTheWholeImageInOrderAndReportsProgress() async throws {
        let image = Data((0..<1000).map { UInt8($0 % 251) })
        var progress: [Double] = []
        let sender = sender()

        try await sender.update(dongle, to: image, token: token) { progress.append($0) }

        #expect(link.image == image)
        #expect(link.writes.allSatisfy { $0.count <= 182 })
        #expect(link.writes[0].suffix(4) == Data([0xE8, 0x03, 0x00, 0x00]))
        #expect(progress == progress.sorted())
        #expect(progress.last == 1)
        #expect(!sender.isSending)
    }

    /// The dongle refused the Begin: none of the image goes out.
    @Test func aRefusedUpdateSendsNoImage() async {
        link.updateBeginAnswer = { [Data([$0, 0x05])] }

        await #expect(throws: Dongle.Failure.result(.busy)) {
            try await sender().update(dongle, to: Data(count: 1000), token: token) { _ in }
        }
        #expect(link.writes.count == 1)
    }

    /// The dongle couldn't write its flash: the rest of the image isn't sent.
    @Test func anUpdateTheDongleEndsStopsThere() async {
        link.updateFirstFrameAnswer = { [Data([$0, 0x08])] }

        await #expect(throws: Dongle.Failure.result(.updateFailed)) {
            try await sender().update(dongle, to: Data(count: 100_000), token: token) { _ in }
        }
        #expect(link.image.count < 100_000)
    }

    @Test func aDamagedImageIsRefusedAtTheEnd() async {
        link.updateEndAnswer = { [Data([$0, 0x08])] }

        await #expect(throws: Dongle.Failure.result(.updateFailed)) {
            try await sender().update(dongle, to: Data(count: 1000), token: token) { _ in }
        }
    }

    @Test func aLinkLostDuringAnUpdateEndsIt() async {
        link.failWrite = (3, .lost)

        await #expect(throws: Dongle.Failure.lost) {
            try await sender().update(dongle, to: Data(count: 1000), token: token) { _ in }
        }
    }

    /// The last bytes went out and the link dropped before the dongle's response: it may have them all.
    @Test func aLinkLostOnTheLastBytesIsNotAFailure() async throws {
        link.failWrite = (2, .lost)

        try await sender().update(dongle, to: Data(count: 300), token: token) { _ in }
    }

    /// With no link to write them on, the last bytes never went out.
    @Test func lastBytesThatWereNeverSentAreAFailure() async {
        link.failWrite = (2, .notInRange)

        await #expect(throws: Dongle.Failure.notInRange) {
            try await sender().update(dongle, to: Data(count: 300), token: token) { _ in }
        }
    }

    /// The dongle may have started without the app hearing it: Stop frees it for Sends.
    @Test func anUpdateTheAppGivesUpOnIsStopped() async throws {
        link.updateBeginAnswer = { _ in [] }

        await #expect(throws: Dongle.Failure.noResult) {
            try await sender().update(dongle, to: Data(count: 300), token: token) { _ in }
        }

        let begin = try #require(link.writes.first)
        #expect(link.writes.last == Dongle.stop(id: begin[1]))
    }

    /// With every byte in, a lost link may just be the restart: what runs afterward tells.
    @Test func aLinkLostAfterTheLastByteIsNotAFailure() async throws {
        link.dropAfterWrite = 1
        link.updateEndAnswer = { _ in [] }

        try await sender().update(dongle, to: Data(count: 100), token: token) { _ in }
    }

    @Test func nothingElseGoesOutDuringAnUpdate() async throws {
        link.updateBeginAnswer = { _ in [] }
        let sender = DongleSender(link: link, resultTimeout: { _ in .seconds(1) })
        let update = Task { try await sender.update(dongle, to: Data(count: 100), token: token) { _ in } }
        try #require(await link.waitForBegin())

        await #expect(throws: Dongle.Failure.result(.busy)) {
            try await sender.send("hi", enter: false, to: dongle, token: token)
        }
        update.cancel()
        _ = try? await update.value
    }
}

struct DongleFirmwareTests {
    static func image(_ text: String) -> Data { Data([0xE9, 0x05]) + Data(count: 300) + Data(text.utf8) + Data(count: 50) }

    @Test func theVersionComesFromTheImage() {
        #expect(Dongle.Firmware(image: Self.image("phrasedeck-dongle-firmware=12;"))?.version == 12)
    }

    /// Another board's image, the panel's say, or a file cut short is never offered.
    @Test(arguments: ["", "phrasedeck-dongle-firmware=;", "phrasedeck-dongle-firmware=x;", "phrasedeck-dongle-firmware=12"])
    func anythingElseIsNoFirmware(text: String) {
        #expect(Dongle.Firmware(image: Self.image(text)) == nil)
    }

    @Test func aFileThatIsNoAppImageIsNoFirmware() {
        #expect(Dongle.Firmware(image: Data("phrasedeck-dongle-firmware=12;".utf8)) == nil)
    }
}
