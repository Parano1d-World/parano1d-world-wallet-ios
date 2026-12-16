import XCTest
@testable import Paranoid
final class AddressScannerTests:XCTestCase {
    let address="o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m"
    func testAcceptsOnlyChecksummedAddress(){XCTAssertEqual(ScannedAddress.parse(address),address);XCTAssertEqual(ScannedAddress.parse(" \n"+address+"\n"),address);XCTAssertNil(ScannedAddress.parse(String(address.dropLast())+"x"))}
    func testPastedAddressIsCleaned(){
        let wrapped=String(address.prefix(30))+"\n"+String(address.dropFirst(30))
        XCTAssertEqual(ScannedAddress.parse(wrapped),address)
        XCTAssertEqual(ScannedAddress.parse(address.uppercased()),address)
        XCTAssertEqual(ScannedAddress.parse("\u{200B}"+address+"\u{00A0}"),address)
        XCTAssertNil(ScannedAddress.parse(String(address.prefix(8))+"…"+String(address.suffix(6))))
        XCTAssertNil(ScannedAddress.parse(String(address.prefix(30)).uppercased()+String(address.dropFirst(30))))
        XCTAssertTrue(AddressValidator.problem(String(address.prefix(8))+"…").contains("shortened"))
        XCTAssertTrue(AddressValidator.problem(String(address.dropLast())).contains("59"))
        XCTAssertTrue(AddressValidator.problem("o1"+String(address.dropFirst(2).dropLast())+"o").contains("QR code"))
    }
        func testRejectsURLsAndEmbeddedCommands(){for text in ["https://example.com/"+address,"javascript:alert(1)",address+"?amount=100","parano1d:"+address,String(repeating:"a",count:257)]{XCTAssertNil(ScannedAddress.parse(text))}}
}
