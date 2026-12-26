import CloudKit
import StoreKit
import Combine
import TunerCore

@MainActor
final class PurchaseManager: ObservableObject {
    @Published private(set) var products: [String: Product] = [:]
    @Published private(set) var ownership = CosmeticOwnership(verifiedIDs: [], claimed: nil)
    @Published private(set) var gift: GiftState = .ineligible
    @Published private(set) var entitlementCheckComplete = false
    /// Purchases verified before are missing without a refund, so StoreKit may still be starting.
    @Published private(set) var awaitingPurchases = false
    @Published private(set) var isLoadingProducts = false
    @Published private(set) var productLoadComplete = false
    @Published private(set) var isPurchasing = false
    @Published private(set) var message: String?

    var isPro: Bool { ownership.isPro }
    var busy: Bool { isPurchasing || !entitlementCheckComplete || gift == .claiming }

    private let store = ProGiftStore()
    private var transactionListener: Task<Void, Never>?
    private var accountListener: Task<Void, Never>?
    private var productLoadTask: Task<[Product], Error>?
    private var giftTask: Task<Void, Never>?
    private var revision = 0
    private var accountRevision = 0
    private var owner: UInt64?
    private var checkoutID: String?
    private var checkoutUpdated = false
    private var pendingIDs = Set<String>()
    private var verifiedIDs: Set<String> = []
    private var revokedIDs: Set<String> = []
    private var recheckTask: Task<Void, Never>?
    private var recheckFinished = false
    private static let giftKey = "confirmedProAccessory"
    private static let knownKey = "verifiedProducts"

    init() {
        transactionListener = Task { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let transaction) = result, let self {
                    // An update ends the wait for approval, even while a retry of the same product is open.
                    if pendingIDs.remove(transaction.productID) != nil { message = nil }
                    if transaction.productID == checkoutID {
                        checkoutUpdated = true
                        continue
                    }
                    await deliver(transaction)
                }
            }
        }
        accountListener = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged) {
                guard let self else { return }
                accountRevision += 1
                UserDefaults.standard.removeObject(forKey: Self.giftKey)
                setGift(owner == nil ? .ineligible : .checking)
                await refreshEntitlements()
            }
        }
    }

    deinit {
        transactionListener?.cancel()
        accountListener?.cancel()
        giftTask?.cancel()
        recheckTask?.cancel()
    }

    func purchase(_ productID: String) async {
        guard !busy, let product = products[productID], !verifiedIDs.contains(productID) else { return }
        if productID == CosmeticOwnership.proProductID && isPro { return }
        let hat = Accessory.allCases.first { $0.productID == productID }
        if let hat {
            guard gift.permitsPayment, !ownership.owns(hat) else { return }
        }
        message = nil
        isPurchasing = true
        defer { isPurchasing = false; checkoutID = nil }
        if let hat, !(await hatPaymentAllowed(hat)) {
            await refreshEntitlements()
            return
        }
        checkoutID = productID
        checkoutUpdated = false
        do {
            switch try await product.purchase() {
            case .success(.verified(let transaction)):
                checkoutID = nil
                pendingIDs.remove(productID)
                await deliver(transaction)
            case .success(.unverified):
                message = "The App Store could not verify this purchase. Try restoring purchases."
            case .pending:
                // An approval delivered during this checkout has already settled the product.
                if !checkoutUpdated {
                    pendingIDs.insert(productID)
                    message = "Your purchase is awaiting approval."
                }
            case .userCancelled: break
            @unknown default: message = "Purchase status is unknown. Try restoring purchases."
            }
        } catch {
            message = "The purchase could not be completed. Check your App Store connection and try again."
        }
        // Updates for this product were held back during checkout; pick up any that completed elsewhere.
        guard !pendingIDs.contains(productID) else { return }
        checkoutID = nil
        await refreshEntitlements()
        for await case .verified(let transaction) in Transaction.unfinished where verifiedIDs.contains(transaction.productID) {
            await transaction.finish()
        }
    }

    private func deliver(_ transaction: Transaction) async {
        guard CosmeticOwnership.productIDs.contains(transaction.productID) else { return }
        await refreshEntitlements()
        if transaction.revocationDate != nil || verifiedIDs.contains(transaction.productID) {
            await transaction.finish()
        }
    }

    func refreshStoreState() async {
        await refreshEntitlements()
        if let productLoadTask {
            _ = await productLoadTask.result
            return
        }
        isLoadingProducts = true
        productLoadComplete = false
        let task = Task { try await Product.products(for: CosmeticOwnership.productIDs) }
        productLoadTask = task
        defer {
            productLoadTask = nil
            isLoadingProducts = false
            productLoadComplete = true
        }
        do {
            products = Dictionary(uniqueKeysWithValues: try await task.value.map { ($0.id, $0) })
            message = nil
        } catch {
            message = "The App Store could not be reached. Check your connection and try again."
        }
    }

    func restorePurchases() async {
        guard !busy else { return }
        message = nil
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            try await AppStore.sync()
            // Restore is the user's request to trust the App Store's entitlements as they are now.
            pendingIDs.removeAll()
            let restored = await refreshEntitlements(afterSync: true)
            message = restored.isEmpty ? "No purchases were found." : "Purchases restored."
        } catch {
            message = "Purchases could not be restored. Please try again."
        }
    }

    /// Returns the purchases it read, even when a newer refresh supersedes it.
    @discardableResult
    func refreshEntitlements(afterSync: Bool = false) async -> Set<String> {
        revision += 1
        let request = revision
        let (ids, originalID) = await readEntitlements()
        // After a sync the App Store's answer is final; otherwise only a refund proves a loss.
        let revoked = afterSync ? CosmeticOwnership.productIDs.subtracting(ids) : await readRevocations()
        guard revision == request else { return ids }
        verifiedIDs = ids
        revokedIDs = revoked.subtracting(ids)
        recheckMissingPurchases()
        let previous = owner
        owner = originalID
        entitlementCheckComplete = true
        giftTask?.cancel()
        guard let originalID else {
            UserDefaults.standard.removeObject(forKey: Self.giftKey)
            setGift(.ineligible)
            return ids
        }
        if gift == .claiming && previous == originalID {
            setGift(.claiming)
            return ids
        }
        let cached = (previous == originalID ? gift.choice : nil) ?? cachedChoice(for: originalID)
        setGift(cached.map(GiftState.claimed) ?? .checking)
        giftTask = Task { [weak self, store] in
            do {
                let choice = try await store.fetch(originalID: originalID)
                guard let self, revision == request, !Task.isCancelled else { return }
                remember(choice, for: originalID)
                setGift(choice.map(GiftState.claimed) ?? .available)
            } catch {
                guard let self, revision == request, !Task.isCancelled else { return }
                let missing: GiftState = if case ProGiftStore.StoreError.signedOut = error { .signedOut } else { .unavailable }
                setGift(cached.map(GiftState.claimed) ?? missing)
            }
        }
        return ids
    }

    /// StoreKit can answer "no purchases" while it is still starting, such as on a slow or
    /// low-power launch. Ask again a few times before accepting that known purchases are gone.
    private func recheckMissingPurchases() {
        let known = Set(UserDefaults.standard.stringArray(forKey: Self.knownKey) ?? [])
        let missing = known.subtracting(verifiedIDs).subtracting(revokedIDs)
        UserDefaults.standard.set(verifiedIDs.union(missing).sorted(), forKey: Self.knownKey)
        awaitingPurchases = !missing.isEmpty && !recheckFinished
        guard awaitingPurchases, recheckTask == nil else { return }
        recheckTask = Task { [weak self] in
            for delay in [1, 3, 10] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                if awaitingPurchases { await refreshEntitlements() }
                if !awaitingPurchases { break }
            }
            guard let self else { return }
            recheckFinished = true
            awaitingPurchases = false
        }
    }

    private func readRevocations() async -> Set<String> {
        var ids = Set<String>()
        for await case .verified(let transaction) in Transaction.all where transaction.revocationDate != nil {
            ids.insert(transaction.productID)
        }
        return ids
    }

    private func readEntitlements() async -> (ids: Set<String>, proOwner: UInt64?) {
        var ids = Set<String>()
        var proOwner: UInt64?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, transaction.revocationDate == nil,
                  CosmeticOwnership.productIDs.contains(transaction.productID),
                  transaction.productID != checkoutID, !pendingIDs.contains(transaction.productID) else { continue }
            ids.insert(transaction.productID)
            if transaction.productID == CosmeticOwnership.proProductID { proOwner = transaction.originalID }
        }
        return (ids, proOwner)
    }

    /// Reads the App Store and iCloud directly before charging for a hat, so stale or
    /// superseded state can never sell a hat the user may still claim for free.
    private func hatPaymentAllowed(_ hat: Accessory) async -> Bool {
        let (ids, proOwner) = await readEntitlements()
        guard !ids.contains(hat.productID) else { return false }
        guard let proOwner else { return true }
        do {
            guard let choice = try await store.fetch(originalID: proOwner) else { return false }
            return choice != hat
        } catch {
            return false
        }
    }

    /// A server-confirmed choice is shown at launch only for the same Pro purchase and
    /// iCloud identity token. It never opens a claim: claiming needs a fresh fetch.
    private func cachedChoice(for originalID: UInt64) -> Accessory? {
        guard let identity = Self.identity,
              let saved = UserDefaults.standard.dictionary(forKey: Self.giftKey),
              saved["owner"] as? String == String(originalID),
              saved["identity"] as? Data == identity else { return nil }
        return (saved["accessory"] as? String).flatMap(Accessory.init)
    }

    private func remember(_ choice: Accessory?, for originalID: UInt64) {
        guard let choice, let identity = Self.identity else {
            UserDefaults.standard.removeObject(forKey: Self.giftKey)
            return
        }
        UserDefaults.standard.set(
            ["owner": String(originalID), "accessory": choice.rawValue, "identity": identity],
            forKey: Self.giftKey
        )
    }

    /// Without an identity token two iCloud accounts look the same, so nothing is cached.
    private static var identity: Data? {
        FileManager.default.ubiquityIdentityToken
            .flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
    }

    private func setGift(_ state: GiftState) {
        gift = state
        ownership = CosmeticOwnership(verifiedIDs: verifiedIDs, claimed: state.choice, revokedIDs: revokedIDs)
    }

    func claim(_ accessory: Accessory) async {
        guard !busy, gift == .available, let owner, !ownership.owns(accessory) else { return }
        let account = accountRevision
        setGift(.claiming)
        message = nil
        // Read the App Store directly: a superseded refresh could leave `owner` naming a
        // previous Pro purchase, whose one-time gift must not be spent.
        let (ids, current) = await readEntitlements()
        guard self.owner == owner, account == accountRevision, gift == .claiming else { return }
        guard current == owner, !ids.contains(accessory.productID) else {
            setGift(.checking)
            await refreshEntitlements()
            return
        }
        do {
            let winner = try await store.claim(accessory, originalID: owner)
            guard self.owner == owner, account == accountRevision, gift == .claiming else { return }
            remember(winner, for: owner)
            setGift(gift.confirming(winner))
            message = "Your included accessory is \(winner.name)."
        } catch {
            guard self.owner == owner, account == accountRevision, gift == .claiming else { return }
            setGift(.unavailable)
        }
    }
}

extension Accessory {
    var name: String {
        switch self {
        case .topHat: "Top Hat"
        case .cowboy: "Cowboy Hat"
        case .beanie: "Red Beanie"
        }
    }
}
