import XCTest
@testable import TunerCore

final class CosmeticOwnershipTests: XCTestCase {
    private let paidBeetles: [Beetle] = [.jade, .ember, .glacier]

    private func beetles(_ ownership: CosmeticOwnership) -> [Beetle] { Beetle.allCases.filter { ownership.owns($0) } }
    private func hats(_ ownership: CosmeticOwnership) -> [Accessory] { Accessory.allCases.filter { ownership.owns($0) } }

    func testFreeAndUnknownPurchasesOnlyAllowClassic() {
        let unknown: Set<String> = ["beetle.classic", "beetle.unknown", "accessory.unknown", "stagpro.expired"]
        for ids in [Set<String>(), unknown] {
            let ownership = CosmeticOwnership(verifiedIDs: ids, claimed: .jade)
            XCTAssertFalse(ownership.isPro)
            XCTAssertFalse(ownership.hasDirectPro)
            XCTAssertEqual(beetles(ownership), [.classic])
            XCTAssertEqual(hats(ownership), [])
            let look = ownership.shown(beetle: .jade, accessory: .cowboy, lastBeetle: .jade, gift: .ineligible)
            XCTAssertEqual(look.0, .classic)
            XCTAssertNil(look.1)
        }
    }

    func testEachBeetleUnlocksProAndOnlyItselfWithoutAnIncludedBeetle() {
        for beetle in paidBeetles {
            let other = paidBeetles.first { $0 != beetle }
            let ownership = CosmeticOwnership(verifiedIDs: [beetle.productID!], claimed: other)
            XCTAssertTrue(ownership.isPro)
            XCTAssertFalse(ownership.hasDirectPro)
            XCTAssertEqual(beetles(ownership), [.classic, beetle])
            XCTAssertEqual(hats(ownership), [])
        }
    }

    func testOneHatIsOnlyAHatAndAnyTwoUnlockPro() {
        for hat in Accessory.allCases {
            let one = CosmeticOwnership(verifiedIDs: [hat.productID], claimed: .jade)
            XCTAssertFalse(one.isPro)
            XCTAssertEqual(hats(one), [hat])
            XCTAssertEqual(beetles(one), [.classic])
            for second in Accessory.allCases where second != hat {
                let two = CosmeticOwnership(verifiedIDs: [hat.productID, second.productID], claimed: .jade)
                XCTAssertTrue(two.isPro)
                XCTAssertFalse(two.hasDirectPro)
                XCTAssertEqual(beetles(two), [.classic])
            }
        }
        XCTAssertTrue(CosmeticOwnership(verifiedIDs: Set(Accessory.allCases.map(\.productID)), claimed: nil).isPro)
    }

    func testBuyButtonPromisesProOnlyWhenThatPurchaseUnlocksIt() {
        let none = CosmeticOwnership(verifiedIDs: [], claimed: nil)
        XCTAssertTrue(none.unlocksPro(buying: "beetle.jade"))
        XCTAssertFalse(none.unlocksPro(buying: "accessory.topHat"))
        let oneHat = CosmeticOwnership(verifiedIDs: ["accessory.topHat"], claimed: nil)
        XCTAssertTrue(oneHat.unlocksPro(buying: "accessory.cowboy"))
        XCTAssertFalse(oneHat.unlocksPro(buying: "accessory.topHat"))
        XCTAssertFalse(CosmeticOwnership(verifiedIDs: ["beetle.ember"], claimed: nil).unlocksPro(buying: "beetle.jade"))
    }

    func testStagProAloneIsNoLongerSoldButStillHonoured() {
        XCTAssertFalse(CosmeticOwnership.forSaleIDs.contains(CosmeticOwnership.proProductID))
        XCTAssertEqual(CosmeticOwnership.forSaleIDs.count, 6)
        XCTAssertTrue(CosmeticOwnership.productIDs.contains(CosmeticOwnership.proProductID))
        XCTAssertTrue(CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: nil).isPro)
    }

    func testDirectProIncludesOneChosenBeetleAndNoHats() {
        let before = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: nil)
        XCTAssertTrue(before.isPro)
        XCTAssertTrue(before.hasDirectPro)
        XCTAssertEqual(beetles(before), [.classic])
        XCTAssertEqual(hats(before), [])
        for choice in paidBeetles {
            let after = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: choice)
            XCTAssertTrue(after.isPro)
            XCTAssertEqual(beetles(after), [.classic, choice])
            XCTAssertEqual(hats(after), [])
        }
    }

    func testEveryPurchasedHatFitsEveryOwnedBeetleAndCanBeRemoved() {
        for beetle in Beetle.allCases {
            for hat in Accessory.allCases {
                var ids: Set<String> = [hat.productID]
                if let id = beetle.productID { ids.insert(id) }
                let ownership = CosmeticOwnership(verifiedIDs: ids, claimed: nil)
                let equipped = ownership.shown(beetle: beetle, accessory: hat, lastBeetle: .classic, gift: .ineligible)
                XCTAssertEqual(equipped.0, beetle)
                XCTAssertEqual(equipped.1, hat)
                let removed = ownership.shown(beetle: beetle, accessory: nil, lastBeetle: .classic, gift: .ineligible)
                XCTAssertEqual(removed.0, beetle)
                XCTAssertNil(removed.1)
            }
        }
    }

    func testRefundsRemoveOnlyWhatTheyPaidFor() {
        let both = CosmeticOwnership(verifiedIDs: ["stagpro", "beetle.jade"], claimed: .ember)
        XCTAssertEqual(beetles(both), [.classic, .jade, .ember])
        let withoutPro = CosmeticOwnership(verifiedIDs: ["beetle.jade"], claimed: .ember)
        XCTAssertTrue(withoutPro.isPro)
        XCTAssertEqual(beetles(withoutPro), [.classic, .jade])
        // Refunding one of two hats takes Pro with it and keeps the other hat.
        let oneHatLeft = CosmeticOwnership(verifiedIDs: ["accessory.topHat"], claimed: nil, revokedIDs: ["accessory.cowboy"])
        XCTAssertFalse(oneHatLeft.isPro)
        XCTAssertEqual(hats(oneHatLeft), [.topHat])
    }

    func testSavedSelectionsFallBackIndependentlyAndReturnAfterRestore() {
        let snapshots: [(Set<String>, Beetle, Accessory?)] = [
            (["beetle.glacier", "accessory.topHat"], .glacier, .topHat),
            (["accessory.topHat"], .classic, .topHat),
            (["beetle.glacier"], .glacier, nil),
            ([], .classic, nil),
            (["beetle.glacier", "accessory.topHat"], .glacier, .topHat)
        ]
        for (ids, expectedBeetle, expectedHat) in snapshots {
            let ownership = CosmeticOwnership(verifiedIDs: ids, claimed: nil)
            let look = ownership.shown(beetle: .glacier, accessory: .topHat, lastBeetle: .glacier, gift: .ineligible)
            XCTAssertEqual(look.0, expectedBeetle)
            XCTAssertEqual(look.1, expectedHat)
        }
    }

    func testCompetingClaimCannotReplaceConfirmedWinnerOrUnlockAnotherBeetle() {
        let confirmed = GiftState.claiming.confirming(.ember)
        XCTAssertEqual(confirmed, .claimed(.ember))
        let afterCollision = confirmed.confirming(.jade)
        XCTAssertEqual(afterCollision, .claimed(.ember))
        let ownership = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: afterCollision.choice)
        XCTAssertEqual(beetles(ownership), [.classic, .ember])
        XCTAssertTrue(afterCollision.permitsBeetlePayment)
    }

    func testUnresolvedOrUnspentGiftBlocksBeetlePaymentWithoutBlockingProOrPaidItems() {
        for state in [GiftState.checking, .unavailable, .signedOut, .available, .claiming] {
            XCTAssertFalse(state.permitsBeetlePayment, "\(state)")
            XCTAssertNil(state.choice, "\(state)")
            let ownership = CosmeticOwnership(verifiedIDs: ["stagpro", "beetle.jade", "accessory.beanie"], claimed: state.choice)
            XCTAssertTrue(ownership.isPro)
            XCTAssertEqual(beetles(ownership), [.classic, .jade])
            XCTAssertEqual(hats(ownership), [.beanie])
        }
        XCTAssertTrue(GiftState.ineligible.permitsBeetlePayment)
        XCTAssertTrue(GiftState.checking.confirming(.jade).permitsBeetlePayment)
    }

    func testRefundIsJudgedByPurchaseSoARepurchaseSurvives() {
        var history = PurchaseHistory()
        history.record("beetle.jade", originalID: 1, refunded: true)
        XCTAssertTrue(history.confirmsLoss(of: "beetle.jade", lastVerified: 1))
        XCTAssertTrue(history.confirmsLoss(of: "beetle.jade", lastVerified: nil))
        // Bought again as 2, which this partial history has not listed yet.
        XCTAssertFalse(history.confirmsLoss(of: "beetle.jade", lastVerified: 2))
        history.record("beetle.jade", originalID: 2, refunded: false)
        XCTAssertFalse(history.confirmsLoss(of: "beetle.jade", lastVerified: 1))
        history.record("beetle.jade", originalID: 2, refunded: true)
        XCTAssertTrue(history.confirmsLoss(of: "beetle.jade", lastVerified: 2))
        XCTAssertFalse(history.confirmsLoss(of: "beetle.ember", lastVerified: 3))
    }

    func testIncludedBeetleStaysDrawnUntilICloudOrTheAppStoreConfirmsItIsGone() {
        let pro = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: nil)
        func drawn(_ ownership: CosmeticOwnership, _ gift: GiftState) -> Beetle {
            ownership.shown(beetle: .ember, accessory: nil, lastBeetle: .ember, gift: gift).0
        }
        for gift in [GiftState.checking, .claiming, .unavailable] { XCTAssertEqual(drawn(pro, gift), .ember, "\(gift)") }
        for gift in [GiftState.available, .signedOut, .claimed(.jade)] { XCTAssertEqual(drawn(pro, gift), .classic, "\(gift)") }
        XCTAssertFalse(pro.owns(.ember))
        // A refunded purchase was never the included beetle, and Pro's refund ends the inclusion.
        XCTAssertEqual(drawn(CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: nil, revokedIDs: ["beetle.ember"]), .unavailable), .classic)
        XCTAssertEqual(drawn(CosmeticOwnership(verifiedIDs: [], claimed: nil, revokedIDs: ["stagpro"]), .ineligible), .classic)
    }
}
