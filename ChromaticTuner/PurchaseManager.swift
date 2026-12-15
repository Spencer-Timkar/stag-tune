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
    private var pendingIDs = Set<String>()
    private var verifiedIDs: Set<String> = []
    private static let giftKey = "confirmedProAccessory"

    init() {
        transactionListener = Task { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let transaction) = result, let self {
                    guard transaction.productID != checkoutID else { continue }
                    if pendingIDs.remove(transaction.productID) != nil { message = nil }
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
    }

    func purchase(_ productID: String) async {
        guard !busy, let product = products[productID], !verifiedIDs.contains(productID) else { return }
        if productID == CosmeticOwnership.proProductID && isPro { return }
        if let hat = Accessory.allCases.first(where: { $0.productID == productID }) {
            guard gift.permitsPayment, !ownership.owns(hat) else { return }
        }
        message = nil
        isPurchasing = true
        checkoutID = productID
        defer { isPurchasing = false; checkoutID = nil }
        do {
            switch try await product.purchase() {
            case .success(.verified(let transaction)):
                checkoutID = nil
                pendingIDs.remove(productID)
                await deliver(transaction)
            case .success(.unverified):
                message = "The App Store could not verify this purchase. Try restoring purchases."
            case .pending:
                pendingIDs.insert(productID)
                message = "Your purchase is awaiting approval."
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
            await refreshEntitlements()
            message = isPro ? "Purchases restored." : "No purchases were found."
        } catch {
            message = "Purchases could not be restored. Please try again."
        }
    }

    func refreshEntitlements() async {
        revision += 1
        let request = revision
        var ids = Set<String>()
        var originalID: UInt64?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, transaction.revocationDate == nil,
                  CosmeticOwnership.productIDs.contains(transaction.productID) else { continue }
            guard transaction.productID != checkoutID, !pendingIDs.contains(transaction.productID) else { continue }
            ids.insert(transaction.productID)
            if transaction.productID == CosmeticOwnership.proProductID { originalID = transaction.originalID }
        }
        guard revision == request else { return }
        verifiedIDs = ids
        let previous = owner
        owner = originalID
        entitlementCheckComplete = true
        giftTask?.cancel()
        guard let originalID else {
            UserDefaults.standard.removeObject(forKey: Self.giftKey)
            setGift(.ineligible)
            return
        }
        if gift == .claiming && previous == originalID {
            setGift(.claiming)
            return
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
                setGift(cached.map(GiftState.claimed) ?? .unavailable)
            }
        }
    }

    /// A server-confirmed choice is shown at launch only for the same Pro purchase
    /// and iCloud identity. It never opens a claim: claiming needs a fresh fetch.
    private func cachedChoice(for originalID: UInt64) -> Accessory? {
        guard let saved = UserDefaults.standard.dictionary(forKey: Self.giftKey),
              saved["owner"] as? String == String(originalID),
              saved["identity"] as? Data == Self.identity else { return nil }
        return (saved["accessory"] as? String).flatMap(Accessory.init)
    }

    private func remember(_ choice: Accessory?, for originalID: UInt64) {
        guard let choice else {
            UserDefaults.standard.removeObject(forKey: Self.giftKey)
            return
        }
        UserDefaults.standard.set(
            ["owner": String(originalID), "accessory": choice.rawValue, "identity": Self.identity],
            forKey: Self.giftKey
        )
    }

    private static var identity: Data {
        FileManager.default.ubiquityIdentityToken
            .flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) } ?? Data()
    }

    private func setGift(_ state: GiftState) {
        gift = state
        ownership = CosmeticOwnership(verifiedIDs: verifiedIDs, claimed: state.choice)
    }

    func claim(_ accessory: Accessory) async {
        guard !busy, gift == .available, let owner, !ownership.owns(accessory) else { return }
        let account = accountRevision
        setGift(.claiming)
        message = nil
        await refreshEntitlements()
        guard self.owner == owner, account == accountRevision, gift == .claiming else { return }
        guard !ownership.owns(accessory) else { setGift(.available); return }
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
