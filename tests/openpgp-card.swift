// swiftc a-Shell/OpenPGPCard.swift tests/openpgp-card.swift -o /tmp/openpgp-card-test
import Foundation

@main
struct CardTest {
    static func main() throws {
        let aid = Data([0xd2, 0x76, 0, 1, 0x24, 1, 3, 4, 0, 6, 0x12, 0x34, 0x56, 0x78, 0, 0])
        func status(_ response: Data, select: UInt16 = 0x9000, read: UInt16 = 0x9000) throws -> String {
            var selected = false
            return try OpenPGPCard.status { ins, p1, p2, data in
                switch (ins, p1, p2, data) {
                case (0xa4, 4, 0, aid.prefix(6)):
                    selected = true
                    return (select, Data())
                case (0xca, 0, 0x4f, nil) where selected && select == 0x9000:
                    return (read, response)
                default:
                    fatalError("Unexpected card command")
                }
            }
        }
        let summary = try status(aid)
        precondition(summary == """
        OpenPGP card (CryptoTokenKit, read-only)
        Application ID ...: D2760001240103040006123456780000
        Version ..........: 3.4
        Manufacturer ID ..: 0006
        Serial number ....: 12345678
        """)
        var malformedVersion = aid
        malformedVersion[7] = 0xff
        for bad in [Data(), aid.dropLast(), Data(repeating: 0, count: 16), malformedVersion] {
            let result = try? status(bad)
            precondition(result == nil)
        }
        let noApplet = try? status(aid, select: 0x6a82)
        let denied = try? status(aid, read: 0x6982)
        precondition(noApplet == nil && denied == nil)
        print("PASS OpenPGP card status")
    }
}
