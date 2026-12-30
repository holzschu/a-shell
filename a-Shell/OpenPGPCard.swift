import CryptoTokenKit
import Foundation

enum OpenPGPCard {
    enum Failure: Error {
        case noReader, noCard, unavailable, invalidResponse
    }

    // OpenPGP Card specification, AID data object 4F.
    // Only SELECT and GET DATA. No PIN, private operations or caller-supplied APDUs.
    static func status(send: (UInt8, UInt8, UInt8, Data?) throws -> (UInt16, Data)) throws -> String {
        let openPGP = Data([0xd2, 0x76, 0x00, 0x01, 0x24, 0x01])
        let (selected, _) = try send(0xa4, 0x04, 0x00, openPGP)
        guard selected == 0x9000 else { throw Failure.unavailable }
        let (sw, data) = try send(0xca, 0x00, 0x4f, nil)
        guard sw == 0x9000 else { throw Failure.unavailable }
        guard data.count == 16, data.starts(with: openPGP) else { throw Failure.invalidResponse }
        let hex = data.map { String(format: "%02X", $0) }
        guard let major = Int(hex[6]), let minor = Int(hex[7]) else { throw Failure.invalidResponse }
        return """
        OpenPGP card (CryptoTokenKit, read-only)
        Application ID ...: \(hex.joined())
        Version ..........: \(major).\(minor)
        Manufacturer ID ..: \(hex[8...9].joined())
        Serial number ....: \(hex[10...13].joined())
        """
    }

    static func connectedStatus() throws -> String {
        guard let manager = TKSmartCardSlotManager.default else { throw Failure.noReader }
        let names = manager.slotNames
        guard !names.isEmpty else { throw Failure.noReader }
        var failure: Error = Failure.noCard
        for name in names {
            guard let card = manager.slotNamed(name)?.makeSmartCard() else { continue }
            do {
                return try card.withSession {
                    try status { ins, p1, p2, data in
                        try card.send(ins: ins, p1: p1, p2: p2, data: data, le: 0)
                    }
                }
            } catch {
                failure = error
            }
        }
        throw failure
    }
}
