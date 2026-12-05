import XCTest
@testable import Paranoid
final class HistoryRowsTests:XCTestCase {
    func testPartialRefreshRetainsOlderTransaction() {
        let a=String(repeating:"a",count:64),b=String(repeating:"b",count:64)
        let result=HistoryRows.merge([["txid":a,"timestamp":1],["txid":b,"timestamp":2]],[["txid":b,"timestamp":3]])
        XCTAssertEqual(result.count,2)
        XCTAssertEqual(result.first?["txid"] as? String,b)
    }
    func testMergeDoesNotDuplicateLocalAndExplorerTransaction() {
        let id=String(repeating:"c",count:64)
        let result=HistoryRows.merge([["txid":id,"height":123]],[["txid":id,"local_status":"Authorized locally"]])
        XCTAssertEqual(result.count,1)
        XCTAssertEqual(result.first?["height"] as? Int,123)
        XCTAssertEqual(result.first?["local_status"] as? String,"Authorized locally")
    }
    func testDoesNotInferNFTSaleFromReceiptOfFunds() {
        XCTAssertEqual(HistoryRows.title(["address_received_micronoid":"1000000","address_spent_micronoid":"0"]),"NOID received")
    }
    func testAssetSelectionSurvivesStorageRelocation() {
        let a=NativeItem(fields:["type":"nft","collection_id":"collection","serial":"42","root":"old","slot_index":"1"])
        let b=NativeItem(fields:["type":"nft","collection_id":"collection","serial":"42","root":"new","slot_index":"9"])
        XCTAssertEqual(a.sendSelectionID,b.sendSelectionID)
        XCTAssertNotEqual(a.id,b.id)
    }
    func testClearTransferSummaryUsesExactAmountAndHonorsPrivacy() {
        let sent: [String:Any] = ["local_kind":"NOID transfer","local_amount":"1000000"]
        XCTAssertEqual(HistoryRows.summary(sent),"Sent 1 NOID")
        XCTAssertEqual(HistoryRows.summary(sent,hideAmounts:true),"Sent NOID")
        let me = "o1" + String(repeating: "q", count: 58)
        let combined: [String:Any] = ["local_kind":"NOID transfer","local_amount":"1000000","recipient":me,"owner":me]
        XCTAssertEqual(HistoryRows.summary(combined),"Combined coins · 1 NOID")
        XCTAssertEqual(HistoryRows.summary(combined,hideAmounts:true),"Combined coins")
        XCTAssertEqual(HistoryRows.summary(["address_received_micronoid":"1000000","address_spent_micronoid":"0"]),"Received 1 NOID")
        // Gross input spend includes change and fees, not the recipient's exact amount.
        // Build 237: a send without saved details shows what left the wallet (amount plus fee), not a bare "NOID sent".
        XCTAssertEqual(HistoryRows.summary(["address_received_micronoid":"9000000","address_spent_micronoid":"10000000"]),"Sent 1 NOID (with fee)")
        // Build 41/240: with the fee known, the amount and the fee are separate.
        let known:[String:Any]=["address_received_micronoid":"9985000","address_spent_micronoid":"14994000","fee_micronoid":NSNumber(value:9000)]
        XCTAssertEqual(HistoryRows.summary(known),"Sent 5 NOID")
        XCTAssertEqual(HistoryRows.sendParts(known)?.amount,5_000_000); XCTAssertEqual(HistoryRows.sendParts(known)?.fee,9_000); XCTAssertEqual(HistoryRows.sendParts(known)?.total,5_009_000)
        XCTAssertNil(HistoryRows.sendParts(["address_received_micronoid":"5000000","address_spent_micronoid":"0","fee_micronoid":NSNumber(value:9000)]))
        XCTAssertNil(HistoryRows.sendParts(["address_received_micronoid":"0","address_spent_micronoid":"9000","fee_micronoid":NSNumber(value:9000)]))
        XCTAssertEqual(HistoryRows.summary(["address_received_micronoid":"9000000","address_spent_micronoid":"10000000"],hideAmounts:true),"Sent NOID")
    }
    func testNativeTransferLabelsDoNotClaimACompletedSale() {
        XCTAssertEqual(HistoryRows.summary(["local_kind":"NFT sent","serial":"42"]),"Sent NFT #42")
        XCTAssertEqual(HistoryRows.summary(["local_kind":"Token sent"]),"Sent native token")
        XCTAssertEqual(HistoryRows.summary(["local_kind":"Native asset transaction"]),"Native asset transaction")
    }
}
