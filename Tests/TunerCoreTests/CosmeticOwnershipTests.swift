import XCTest
@testable import TunerCore

final class CosmeticOwnershipTests: XCTestCase {
    func testFreeAndUnknownPurchasesOnlyAllowClassic() {
        let unknown: Set<String> = ["beetle.classic", "beetle.unknown", "accessory.unknown", "stagpro.expired"]
        for ids in [Set<String>(), unknown] {
            let ownership = CosmeticOwnership(verifiedIDs: ids, claimed: .cowboy)
            XCTAssertFalse(ownership.isPro)
            XCTAssertFalse(ownership.hasDirectPro)
            XCTAssertEqual(Beetle.allCases.filter { ownership.owns($0) }, [.classic])
            XCTAssertTrue(Accessory.allCases.allSatisfy { !ownership.owns($0) })
            let selection = ownership.shown(beetle: .jade, accessory: .cowboy, last: (.classic, nil), gift: .ineligible)
            XCTAssertEqual(selection.0, .classic)
            XCTAssertNil(selection.1)
        }
    }

    func testEachCosmeticUnlocksProAndOnlyThatItemWithoutAGift() {
        let products: [(String, Beetle?, Accessory?)] = [
            ("beetle.jade", .jade, nil),
            ("beetle.ember", .ember, nil),
            ("beetle.glacier", .glacier, nil),
            ("accessory.topHat", nil, .topHat),
            ("accessory.cowboy", nil, .cowboy),
            ("accessory.beanie", nil, .beanie)
        ]
        for (id, beetle, accessory) in products {
            let staleChoice: Accessory = accessory == .beanie ? .cowboy : .beanie
            let ownership = CosmeticOwnership(verifiedIDs: [id], claimed: staleChoice)
            XCTAssertTrue(ownership.isPro, id)
            XCTAssertFalse(ownership.hasDirectPro, id)
            for item in Beetle.allCases {
                XCTAssertEqual(ownership.owns(item), item == .classic || item == beetle, id)
            }
            for item in Accessory.allCases {
                XCTAssertEqual(ownership.owns(item), item == accessory, id)
            }
        }
    }

    func testDirectProUnlocksNoCosmeticsUntilAChoiceIsConfirmed() {
        let before = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: nil)
        XCTAssertTrue(before.isPro)
        XCTAssertTrue(before.hasDirectPro)
        XCTAssertEqual(Beetle.allCases.filter { before.owns($0) }, [.classic])
        XCTAssertTrue(Accessory.allCases.allSatisfy { !before.owns($0) })

        for choice in Accessory.allCases {
            let after = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: choice)
            XCTAssertTrue(after.isPro)
            XCTAssertTrue(after.hasDirectPro)
            XCTAssertEqual(Accessory.allCases.filter { after.owns($0) }, [choice])
            XCTAssertEqual(Beetle.allCases.filter { after.owns($0) }, [.classic])
        }
    }

    func testEveryPurchasedHatFitsEveryOwnedBeetleAndCanBeRemoved() {
        for beetle in Beetle.allCases {
            for hat in Accessory.allCases {
                var ids: Set<String> = [hat.productID]
                if let id = beetle.productID { ids.insert(id) }
                let ownership = CosmeticOwnership(verifiedIDs: ids, claimed: nil)
                let equipped = ownership.shown(beetle: beetle, accessory: hat, last: (.classic, nil), gift: .ineligible)
                XCTAssertEqual(equipped.0, beetle)
                XCTAssertEqual(equipped.1, hat)
                let removed = ownership.shown(beetle: beetle, accessory: nil, last: (.classic, nil), gift: .ineligible)
                XCTAssertEqual(removed.0, beetle)
                XCTAssertNil(removed.1)
            }
        }
    }

    func testRevokingDirectProRemovesOnlyTheGift() {
        let both = CosmeticOwnership(verifiedIDs: ["stagpro", "accessory.topHat"], claimed: .beanie)
        XCTAssertTrue(both.owns(.topHat))
        XCTAssertTrue(both.owns(.beanie))

        let paidOnly = CosmeticOwnership(verifiedIDs: ["accessory.topHat"], claimed: .beanie)
        XCTAssertTrue(paidOnly.isPro)
        XCTAssertFalse(paidOnly.hasDirectPro)
        XCTAssertTrue(paidOnly.owns(.topHat))
        XCTAssertFalse(paidOnly.owns(.beanie))

        let refunded = CosmeticOwnership(verifiedIDs: [], claimed: .beanie)
        XCTAssertFalse(refunded.isPro)
        XCTAssertFalse(refunded.owns(.topHat))
        XCTAssertFalse(refunded.owns(.beanie))
    }

    func testRevokingEitherSourceOfTheSameHatPreservesTheOther() {
        for id in ["stagpro", "accessory.cowboy"] {
            let remaining = CosmeticOwnership(verifiedIDs: [id], claimed: .cowboy)
            XCTAssertTrue(remaining.isPro)
            XCTAssertTrue(remaining.owns(.cowboy))
        }
    }

    func testSavedSelectionsFallBackIndependentlyAndReturnAfterRestore() {
        let savedBeetle = Beetle.glacier
        let savedHat = Accessory.topHat
        let snapshots: [(Set<String>, Beetle, Accessory?)] = [
            (["beetle.glacier", "accessory.topHat"], .glacier, .topHat),
            (["accessory.topHat"], .classic, .topHat),
            (["beetle.glacier"], .glacier, nil),
            ([], .classic, nil),
            (["beetle.glacier", "accessory.topHat"], .glacier, .topHat)
        ]
        for (ids, expectedBeetle, expectedHat) in snapshots {
            let ownership = CosmeticOwnership(verifiedIDs: ids, claimed: nil)
            let selection = ownership.shown(beetle: savedBeetle, accessory: savedHat, last: (.classic, nil), gift: .ineligible)
            XCTAssertEqual(selection.0, expectedBeetle)
            XCTAssertEqual(selection.1, expectedHat)
        }
    }

    func testCompetingClaimCannotReplaceConfirmedWinnerOrUnlockAnotherHat() {
        let confirmed = GiftState.claiming.confirming(.cowboy)
        XCTAssertEqual(confirmed, .claimed(.cowboy))
        let afterCollision = confirmed.confirming(.topHat)
        XCTAssertEqual(afterCollision, .claimed(.cowboy))
        let ownership = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: afterCollision.choice)
        XCTAssertEqual(Accessory.allCases.filter { ownership.owns($0) }, [.cowboy])
        XCTAssertTrue(afterCollision.permitsPayment)
    }

    func testUnresolvedOrUnspentGiftBlocksPaymentWithoutBlockingProOrPaidItems() {
        for state in [GiftState.checking, .unavailable, .signedOut, .available, .claiming] {
            XCTAssertFalse(state.permitsPayment, "\(state)")
            XCTAssertNil(state.choice, "\(state)")
            let ownership = CosmeticOwnership(verifiedIDs: ["stagpro", "accessory.beanie"], claimed: state.choice)
            XCTAssertTrue(ownership.hasDirectPro)
            XCTAssertTrue(ownership.isPro)
            XCTAssertEqual(Accessory.allCases.filter { ownership.owns($0) }, [.beanie])
        }
        XCTAssertTrue(GiftState.ineligible.permitsPayment)
        let recovered = GiftState.checking.confirming(.beanie)
        XCTAssertEqual(recovered.choice, .beanie)
        XCTAssertTrue(recovered.permitsPayment)
    }

    func testUnexplainedMissingPurchasesKeepTheLastVerifiedLookWithoutGrantingAnything() {
        let empty = CosmeticOwnership(verifiedIDs: [], claimed: nil)
        let look = empty.shown(beetle: .ember, accessory: .topHat, last: (.ember, .topHat), gift: .ineligible)
        XCTAssertEqual(look.0, .ember)
        XCTAssertEqual(look.1, .topHat)
        XCTAssertFalse(empty.owns(.ember))
        XCTAssertFalse(empty.isPro)
    }

    func testConfirmedRefundRemovesOnlyTheRefundedItem() {
        let refunded = CosmeticOwnership(verifiedIDs: ["accessory.topHat"], claimed: nil, revokedIDs: ["beetle.ember"])
        let look = refunded.shown(beetle: .ember, accessory: .topHat, last: (.ember, .topHat), gift: .ineligible)
        XCTAssertEqual(look.0, .classic)
        XCTAssertEqual(look.1, .topHat)
        // A later empty answer must not bring the refunded beetle back.
        let empty = CosmeticOwnership(verifiedIDs: [], claimed: nil)
        XCTAssertEqual(empty.shown(beetle: .ember, accessory: .topHat, last: (.classic, .topHat), gift: .ineligible).0, .classic)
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

    func testRefundedHatIsRemovedWhileICloudIsUnreachable() {
        let pro = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: nil, revokedIDs: ["accessory.cowboy"])
        XCTAssertNil(pro.shown(beetle: .classic, accessory: .cowboy, last: (.classic, .cowboy), gift: .unavailable).1)
    }

    func testIncludedHatStaysUntilICloudOrTheAppStoreConfirmsItIsGone() {
        let pro = CosmeticOwnership(verifiedIDs: ["stagpro"], claimed: nil)
        func hat(_ ownership: CosmeticOwnership, _ gift: GiftState) -> Accessory? {
            ownership.shown(beetle: .classic, accessory: .cowboy, last: (.classic, .cowboy), gift: gift).1
        }
        for gift in [GiftState.checking, .unavailable] { XCTAssertEqual(hat(pro, gift), .cowboy, "\(gift)") }
        for gift in [GiftState.available, .signedOut, .claimed(.beanie)] { XCTAssertNil(hat(pro, gift), "\(gift)") }
        XCTAssertNil(hat(CosmeticOwnership(verifiedIDs: [], claimed: nil, revokedIDs: ["stagpro"]), .ineligible))
    }
}
