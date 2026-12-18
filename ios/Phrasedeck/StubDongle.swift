import Foundation

/// For UI tests (with -uiTestingStubHelper): a dongle in place of Bluetooth (#202). The scan finds
/// one, pairing reads a Token, and each Send is Typed and counted. With -uiTestingStubSlowDongle a
/// Send types until Stop, which ends it stopped partway.
@MainActor
final class StubDongle: DongleLink {
    static let id = UUID(uuidString: "6B1D0000-0000-4000-8000-000000000001")!

    let probe: StubHelper.Probe
    let slow = ProcessInfo.processInfo.arguments.contains("-uiTestingStubSlowDongle")

    /// The mouse jiggler, which outlives a channel as it does on the dongle.
    private var jigglerOn = false
    /// The firmware it runs; an update's last byte raises it.
    private var firmware: UInt8 = 1
    private var imageLeft = 0

    init(probe: StubHelper.Probe) { self.probe = probe }

    func scan() -> AsyncThrowingStream<[FoundDongle], any Error> {
        AsyncThrowingStream { $0.yield([FoundDongle(id: Self.id, name: Dongle.name)]) }
    }

    func open(_ dongle: UUID) async throws -> any DongleChannel { Channel(dongle: self) }

    @MainActor
    final class Channel: DongleChannel {
        let writeLength = 182
        let tokenText = Data(String(repeating: "5f", count: 16).utf8)
        let results: AsyncThrowingStream<Data, any Error>
        private let notify: AsyncThrowingStream<Data, any Error>.Continuation
        private let dongle: StubDongle

        init(dongle: StubDongle) {
            (results, notify) = AsyncThrowingStream.makeStream()
            self.dongle = dongle
        }

        func write(_ frame: Data) async throws {
            let bytes = [UInt8](frame)
            guard bytes.count >= 2 else { return }
            switch bytes[0] {
            case 0x01:
                dongle.probe.sendCount += 1
                if !dongle.slow { notify.yield(Data([bytes[1], 0x00])) }
            case 0x03:
                notify.yield(Data([bytes[1], 0x01]))
            case 0x04 where bytes.count > 2:
                if bytes[2] < 2 { dongle.jigglerOn = bytes[2] == 1 }
                notify.yield(Data([bytes[1], 0x00, dongle.jigglerOn ? 1 : 0]))
            case 0x05 where bytes.count == 19:
                notify.yield(Data([bytes[1], 0x00, dongle.firmware, 0x00]))
            case 0x05 where bytes.count == 23:
                dongle.imageLeft = Int(bytes[19]) | Int(bytes[20]) << 8
                notify.yield(Data([bytes[1], 0x00]))
            case 0x06:
                dongle.imageLeft -= bytes.count - 2
                if dongle.imageLeft == 0 {
                    dongle.firmware += 1
                    notify.yield(Data([bytes[1], 0x00]))
                }
            default:
                break
            }
        }
    }
}
