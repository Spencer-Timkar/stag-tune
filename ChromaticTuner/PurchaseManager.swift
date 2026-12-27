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
    private var deliveredRefunds = PurchaseHistory()
    /// Set by Restore: the next refresh to finish treats the App Store's answer as complete.
    private var synced = false
    private var recheckTask: Task<Void, Never>?
    private var recheckFinished = false
    private static let giftKey = "confirmedProBeetle"
    private static let knownKey = "verifiedPurchases"
    private static let proRequestKey = "proApprovalRequest"

    init() {
        transactionListener = Task { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let transaction) = result, let self {
                    // An update ends the wait for approval, even while a retry of the same product is open.
                    if pendingIDs.remove(transaction.productID) != nil { message = nil }
                    if transaction.productID == CosmeticOwnership.proProductID { setProAwaitingApproval(false) }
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
                // Also posted when the same account changes status; its saved choice still holds.
                setGift(owner.map { self.cachedChoice(for: $0).map(GiftState.claimed) ?? .checking } ?? .ineligible)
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
        let beetle = Beetle.allCases.first { $0.productID == productID }
        if let beetle {
            guard gift.permitsBeetlePayment, !ownership.owns(beetle) else { return }
        }
        message = nil
        isPurchasing = true
        defer { isPurchasing = false; checkoutID = nil }
        if let beetle, let reason = await reasonNotToSell(beetle) {
            message = reason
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
                    if productID == CosmeticOwnership.proProductID { setProAwaitingApproval(true) }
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
        if transaction.revocationDate != nil {
            deliveredRefunds.record(transaction.productID, originalID: transaction.originalID, refunded: true)
        }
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
            setProAwaitingApproval(false)
            synced = true
            let restored = await refreshEntitlements()
            message = restored.isEmpty ? "No purchases were found." : "Purchases restored."
        } catch {
            message = "Purchases could not be restored. Please try again."
        }
    }

    /// Returns the purchases it read, even when a newer refresh supersedes it.
    @discardableResult
    func refreshEntitlements() async -> Set<String> {
        revision += 1
        let request = revision
        let current = await readEntitlements().purchases
        let history = await readHistory()
        let ids = Set(current.keys)
        guard revision == request else { return ids }
        // StoreKit can answer "no purchases" while it is still starting. A purchase verified
        // before stays owned until it is refunded or Restore finishes without it.
        let isFinal = synced
        synced = false
        let known = knownPurchases
        let lost = CosmeticOwnership.productIDs.filter {
            current[$0] == nil && (isFinal || history.confirmsLoss(of: $0, lastVerified: known[$0]))
        }
        let missing = known.filter { current[$0.key] == nil && !lost.contains($0.key) }
        let purchases = current.merging(missing) { verified, _ in verified }
        knownPurchases = purchases
        verifiedIDs = Set(purchases.keys)
        revokedIDs = lost
        recheck(missing: !missing.isEmpty)
        let previous = owner
        let originalID = purchases[CosmeticOwnership.proProductID]
        owner = originalID
        entitlementCheckComplete = true
        giftTask?.cancel()
        guard let originalID else {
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

    /// The original transaction ID of each purchase verified on this device and not yet lost.
    private var knownPurchases: [String: UInt64] {
        get {
            (UserDefaults.standard.dictionary(forKey: Self.knownKey) ?? [:])
                .compactMapValues { ($0 as? String).flatMap(UInt64.init) }
        }
        set { UserDefaults.standard.set(newValue.mapValues(String.init), forKey: Self.knownKey) }
    }

    /// Asks StoreKit again a few times when it left out known purchases, so their
    /// current state is confirmed soon after a slow or low-power launch.
    private func recheck(missing: Bool) {
        awaitingPurchases = missing && !recheckFinished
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

    private func readHistory() async -> PurchaseHistory {
        var history = deliveredRefunds
        for await case .verified(let transaction) in Transaction.all {
            history.record(transaction.productID, originalID: transaction.originalID,
                           refunded: transaction.revocationDate != nil)
        }
        return history
    }

    /// Verified purchases with their original transaction IDs, and whether the App Store
    /// also lists a Stag Pro purchase it could not verify.
    private func readEntitlements() async -> (purchases: [String: UInt64], hasUnverifiedPro: Bool) {
        var purchases: [String: UInt64] = [:]
        var hasUnverifiedPro = false
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else {
                if result.unsafePayloadValue.productID == CosmeticOwnership.proProductID { hasUnverifiedPro = true }
                continue
            }
            guard transaction.revocationDate == nil,
                  CosmeticOwnership.productIDs.contains(transaction.productID),
                  transaction.productID != checkoutID, !pendingIDs.contains(transaction.productID) else { continue }
            purchases[transaction.productID] = transaction.originalID
        }
        return (purchases, hasUnverifiedPro)
    }

    /// Reads the App Store and iCloud directly before charging for a beetle, so stale or
    /// superseded state can never sell a beetle the user may still claim for free.
    /// Returns what to tell the user, or nil when the beetle may be sold.
    private func reasonNotToSell(_ beetle: Beetle) async -> String? {
        // An approval that arrives during the read clears this, but the read may predate it.
        let wasProAwaitingApproval = isProAwaitingApproval
        let (purchases, hasUnverifiedPro) = await readEntitlements()
        if let id = beetle.productID, purchases[id] != nil { return "You already own \(beetle.name)." }
        // `owner` still names a Pro purchase that StoreKit has left out of this answer.
        guard let proOwner = purchases[CosmeticOwnership.proProductID] ?? owner else {
            if wasProAwaitingApproval {
                return "Stag Pro is awaiting approval and includes a beetle, so you weren't charged. If it was declined, tap Restore Purchases."
            }
            if hasUnverifiedPro {
                return "The App Store hasn't verified your Stag Pro, which includes a beetle, so you weren't charged. Try Restore Purchases."
            }
            return nil
        }
        do {
            guard let choice = try await store.fetch(originalID: proOwner) else {
                return "Your Stag Pro includes a beetle. Choose it before buying another."
            }
            return choice == beetle ? "You already own \(beetle.name)." : nil
        } catch {
            return "Your included beetle couldn't be checked in iCloud, so you weren't charged. Check your connection and try again."
        }
    }

    /// Remembered across launches because StoreKit does not list purchases awaiting approval.
    /// Ask to Buy requests expire after 24 hours, and a declined one is never reported.
    private var isProAwaitingApproval: Bool {
        guard let since = UserDefaults.standard.dictionary(forKey: Self.proRequestKey)?["since"] as? Date else { return false }
        return Date().timeIntervalSince(since) < 24 * 60 * 60
    }

    private func setProAwaitingApproval(_ waiting: Bool) {
        if waiting {
            UserDefaults.standard.set(["since": Date()], forKey: Self.proRequestKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.proRequestKey)
        }
    }

    /// A server-confirmed choice is shown at launch only for the same Pro purchase and
    /// iCloud identity token. It never opens a claim: claiming needs a fresh fetch.
    private func cachedChoice(for originalID: UInt64) -> Beetle? {
        guard let identity = Self.identity,
              let saved = UserDefaults.standard.dictionary(forKey: Self.giftKey),
              saved["owner"] as? String == String(originalID),
              saved["identity"] as? Data == identity else { return nil }
        return (saved["beetle"] as? String).flatMap(Beetle.init)
    }

    private func remember(_ choice: Beetle?, for originalID: UInt64) {
        guard let choice, let identity = Self.identity else {
            UserDefaults.standard.removeObject(forKey: Self.giftKey)
            return
        }
        UserDefaults.standard.set(
            ["owner": String(originalID), "beetle": choice.rawValue, "identity": identity],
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

    func claim(_ beetle: Beetle) async {
        guard !busy, gift == .available, let owner, let productID = beetle.productID, !ownership.owns(beetle) else { return }
        let account = accountRevision
        setGift(.claiming)
        message = nil
        // Read the App Store directly: a superseded refresh could leave `owner` naming a
        // previous Pro purchase, whose one-time gift must not be spent.
        let current = await readEntitlements().purchases
        guard self.owner == owner, account == accountRevision, gift == .claiming else { return }
        guard current[CosmeticOwnership.proProductID] == owner, current[productID] == nil else {
            if current[CosmeticOwnership.proProductID] == nil {
                message = "The App Store hasn't confirmed your Stag Pro yet. Try again in a moment."
            }
            setGift(.checking)
            await refreshEntitlements()
            return
        }
        do {
            let winner = try await store.claim(beetle, originalID: owner)
            guard self.owner == owner, account == accountRevision, gift == .claiming else { return }
            remember(winner, for: owner)
            setGift(gift.confirming(winner))
            message = "Your included beetle is \(winner.name)."
        } catch {
            guard self.owner == owner, account == accountRevision, gift == .claiming else { return }
            setGift(.unavailable)
        }
    }
}

extension Beetle {
    var name: String { rawValue.capitalized }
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
