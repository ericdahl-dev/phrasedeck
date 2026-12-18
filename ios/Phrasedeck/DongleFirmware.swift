import Foundation

extension Dongle {
    /// A firmware image for the dongle. The app carries one, built with it (`DongleFirmware.bin`),
    /// and offers it to a dongle that runs an older version.
    struct Firmware: Sendable {
        let version: Int
        let image: Data

        /// Nil unless it's an app image for this dongle: the firmware names itself and its version
        /// in its text, so the panel's image, say, is never offered.
        init?(image: Data) {
            guard image.first == 0xE9,  // every ESP32 app image starts with it
                  let name = image.range(of: Data("phrasedeck-dongle-firmware=".utf8)),
                  let end = image[name.upperBound...].prefix(6).firstIndex(of: UInt8(ascii: ";")),
                  let version = Int(String(decoding: image[name.upperBound..<end], as: UTF8.self)), version > 0
            else { return nil }
            self.version = version
            self.image = image
        }

        /// The app's own copy; nil in a build made without one (a development build, usually).
        static let bundled: Firmware? = Bundle.main.url(forResource: "DongleFirmware", withExtension: "bin")
            .flatMap { try? Data(contentsOf: $0) }.flatMap(Firmware.init(image:))
    }

    // MARK: update frames

    /// Asks which firmware runs.
    static func askFirmware(id: UInt8, token: Data) throws -> Data {
        guard token.count == 16 else { throw Failure.noToken }
        return Data([0x05, id, 0x00]) + token
    }

    /// Starts an update of `size` bytes.
    static func beginUpdate(id: UInt8, size: Int, token: Data) throws -> Data {
        guard token.count == 16 else { throw Failure.noToken }
        let bytes = withUnsafeBytes(of: UInt32(size).littleEndian) { Data($0) }
        return Data([0x05, id, 0x01]) + token + bytes
    }

    /// The next bytes of the image.
    static func imageFrame(id: UInt8, _ bytes: Data) -> Data { Data([0x06, id]) + bytes }

    /// The version that runs, from an ask's Result; nil when the Result doesn't say.
    static func firmwareVersion(_ data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard bytes.count == 4, bytes[1] == 0x00 else { return nil }
        return Int(bytes[2]) | Int(bytes[3]) << 8
    }
}

extension DongleSender {
    /// Which firmware the dongle runs. Firmware from before updates answers `.badFrame`.
    func firmwareVersion(of dongle: UUID, token: String?) async throws -> Int {
        try await alone(with: dongle, token: token) { channel, id, token in
            let results = channel.results
            try await channel.write(Dongle.askFirmware(id: id, token: token))
            let (result, data) = try await Self.result(for: id, in: results, within: resultTimeout(0))
            guard result.code == .typed else { throw Dongle.Failure.result(result.code) }
            guard let version = Dongle.firmwareVersion(data) else { throw Dongle.Failure.noResult }
            return version
        }
    }

    /// Sends a whole firmware image, which takes a minute or more, and returns once every byte is
    /// in and the dongle didn't refuse it; it then restarts. Whether the new firmware runs, only
    /// asking it afterward tells. Any failure thrown leaves the dongle on the firmware it has.
    func update(_ dongle: UUID, to image: Data, token: String?,
                progress: (Double) -> Void) async throws {
        try await alone(with: dongle, token: token) { channel, id, token in
            let results = channel.results
            try await channel.write(Dongle.beginUpdate(id: id, size: image.count, token: token))
            let (begun, _) = try await Self.result(for: id, in: results, within: resultTimeout(0))
            guard begun.code == .typed else { throw Dongle.Failure.result(begun.code) }

            // Listens while the image goes out: the dongle may end the update before its last byte.
            let end = UpdateEnd()
            let listening = Task {
                for try await data in results {
                    if let result = Dongle.result(data), result.id == id { end.code = result.code; return }
                }
            }
            defer { listening.cancel() }

            let size = channel.writeLength - 2
            guard size > 0 else { throw Dongle.Failure.writeTooShort(channel.writeLength) }
            var sent = image.startIndex
            while sent < image.endIndex, end.code == nil {
                if Task.isCancelled {
                    try? await channel.write(Dongle.stop(id: id))
                    throw CancellationError()
                }
                let next = min(sent + size, image.endIndex)
                try await channel.write(Dongle.imageFrame(id: id, image[sent..<next]))
                sent = next
                progress(Double(sent - image.startIndex) / Double(image.count))
            }
            // The dongle checks the image, answers and restarts. No answer, or a lost link, may just
            // be the restart.
            let timeout = Task {
                try await Task.sleep(for: resultTimeout(0))
                listening.cancel()
            }
            _ = try? await listening.value
            timeout.cancel()
            if let code = end.code, code != .typed { throw Dongle.Failure.result(code) }
        }
    }
}

/// How the dongle ended an update, once it has.
@MainActor
private final class UpdateEnd {
    var code: Dongle.Code?
}
