import XCTest
@testable import Paranoid

/// Build 152: the Explorer tab's page (network, latest blocks and transactions, search).
final class ExplorerPageTests: XCTestCase {
    private let sampleID = String(repeating: "ab", count: 32)
    func testReadsTheExplorersAnswers() throws {
        let network = try XCTUnwrap(ExplorerPageData.network(["tip": 443558, "hashrate": ["estimateHs": 1172113589481.8], "avgBlockSeconds": 28.275,
                                                              "last24h": ["transactions": 3366], "circulatingMicro": "14234582607500", "rewardMicro": 16000000]))
        XCTAssertEqual(network.height, 443558); XCTAssertEqual(network.dayTransactions, 3366); XCTAssertEqual(network.circulatingMicro, 14_234_582_607_500)
        let block = try XCTUnwrap(ExplorerPageData.block(["height": 443558, "hash": sampleID, "timestamp": 1798691577, "miner": "not an address", "txCount": 1,
                                                          "rewardMicro": 14400000, "feesMicro": "5000", "confirmations": 1]))
        XCTAssertEqual(block.miner, ""); XCTAssertEqual(block.feesMicro, 5000); XCTAssertEqual(block.rewardMicro, 14_400_000)
        let tx = try XCTUnwrap(ExplorerPageData.transaction(["txid": sampleID, "height": 443558, "coinbase": true, "inputOwner": NSNull(), "outputSumMicro": "14400000", "feeMicro": 0]))
        XCTAssertTrue(tx.mining); XCTAssertEqual(tx.amountMicro, 14_400_000); XCTAssertEqual(tx.sender, "")
    }
    func testLeavesOutRowsThatDontMakeSense() {
        XCTAssertNil(ExplorerPageData.block(["height": 1, "hash": "short", "timestamp": 1798691577]))
        XCTAssertNil(ExplorerPageData.block(["height": -1, "hash": sampleID, "timestamp": 1798691577]))
        XCTAssertNil(ExplorerPageData.block(["height": 1, "hash": sampleID, "timestamp": 5]))
        XCTAssertNil(ExplorerPageData.transaction(["txid": "zz", "height": 1]))
        XCTAssertNil(ExplorerPageData.network(["tip": 0]))
        XCTAssertNil(ExplorerPageData.number(true)); XCTAssertNil(ExplorerPageData.number(1e300)); XCTAssertNil(ExplorerPageData.number("-4"))
    }
    func testSearchKnowsWhatWasTyped() {
        XCTAssertEqual(ExplorerPageData.search(" 443,500 "), .block(443500))
        XCTAssertEqual(ExplorerPageData.search(sampleID.uppercased()), .transaction(sampleID))
        XCTAssertEqual(ExplorerPageData.search(""), .none)
        XCTAssertEqual(ExplorerPageData.search("hello"), .none)
        XCTAssertEqual(ExplorerPageData.search("12345678901"), .none)
    }
    func testHashRateReadsInPlainUnits() {
        XCTAssertTrue(ExplorerPageData.hashRate(1_172_113_589_481.8).hasSuffix(" TH/s"))
        XCTAssertEqual(ExplorerPageData.hashRate(0), "—"); XCTAssertEqual(ExplorerPageData.hashRate(.infinity), "—")
    }
    func testPublicPagesNameNoWalletAndStayOffInParano1dMode() async {
        for name in ["network", "blocks", "txs", "block"] {
            XCTAssertFalse(ParanoidNetwork.revealsWallet(URL(string: "https://parano1dworld.com/api/explorer/" + name)!), name)
        }
        for name in ["address", "tx", "output/ab"] {
            XCTAssertTrue(ParanoidNetwork.revealsWallet(URL(string: "https://parano1dworld.com/api/explorer/" + name)!), name)
        }
        let key = NodeEndpoints.paranoidKey
        let before = UserDefaults.standard.object(forKey: key)
        defer { if let before { UserDefaults.standard.set(before, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.set(true, forKey: key)
        do { _ = try await ExplorerPageData.fetch("network"); XCTFail("asked a server in Parano1d mode") } catch {}
    }
    func testFullExplorerLinks() {
        XCTAssertEqual(ExplorerPages.home.absoluteString, "https://parano1dworld.com/#Explorer")
        XCTAssertEqual(ExplorerPages.block(443500).absoluteString, "https://parano1dworld.com/#Explorer/block/443500")
    }
}
