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
            let selection = ownership.effective(beetle: .jade, accessory: .cowboy)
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
                let equipped = ownership.effective(beetle: beetle, accessory: hat)
                XCTAssertEqual(equipped.0, beetle)
                XCTAssertEqual(equipped.1, hat)
                let removed = ownership.effective(beetle: beetle, accessory: nil)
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
            let selection = ownership.effective(beetle: savedBeetle, accessory: savedHat)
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
        for state in [GiftState.checking, .unavailable, .available, .claiming] {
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
}
