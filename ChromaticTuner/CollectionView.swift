import StoreKit
import SwiftUI
import TunerCore

struct CollectionView: View {
    @Environment(\.stagAppearance) private var equipped
    @ObservedObject var purchases: PurchaseManager
    @Binding var equippedBeetle: String
    @Binding var equippedAccessory: String
    @State private var beetle = Beetle.classic
    @State private var accessory: Accessory?
    @State private var hats = false
    @State private var tuned = false
    @State private var confirmation: Accessory?
    @State private var initialized = false

    private enum Item: Hashable {
        case beetle(Beetle), hat(Accessory?)

        var name: String {
            switch self {
            case .beetle(let value): value.rawValue.capitalized
            case .hat(let value): value?.name ?? "None"
            }
        }

        var productID: String? {
            switch self {
            case .beetle(let value): value.productID
            case .hat(let value): value?.productID
            }
        }

        var asset: String? {
            switch self {
            case .beetle(let value): value.rawValue
            case .hat(let value): value?.rawValue
            }
        }

        var hasArt: Bool {
            guard let asset else { return true }
            let required: [String]
            switch self {
            case .beetle(.classic): required = ["StagBody-v2", "StagMandible-v2"]
            case .beetle: required = [asset + "-body", asset + "-jaw"]
            case .hat: required = [asset + "-accessory"]
            }
            return (required + [asset + "-thumb"]).allSatisfy { Bundle.main.url(forResource: $0, withExtension: "png") != nil }
        }
    }

    private static let thumbnails = Dictionary(uniqueKeysWithValues: (beetles + accessories).compactMap { item -> (Item, UIImage)? in
        guard let asset = item.asset,
              let path = Bundle.main.path(forResource: asset + "-thumb", ofType: "png"),
              let image = UIImage(contentsOfFile: path) else { return nil }
        return (item, image)
    })

    private static let beetles = Beetle.allCases.map(Item.beetle)
    private static let accessories = [Item.hat(nil)] + Accessory.allCases.map { Item.hat($0) }
    private var selected: Item { hats ? .hat(accessory) : .beetle(beetle) }
    private var preview: StagAppearance { StagAppearance(beetle: beetle, accessory: accessory) }

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                GeometryReader { geometry in
                    BottomStagGuide(hasSignal: tuned, tuned: tuned)
                        .frame(width: geometry.size.height * 0.82, height: geometry.size.height * 1.75)
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottom)
                }
                .frame(height: 180)
                .clipped()
                .environment(\.stagAppearance, preview)
                .background(preview.gradient)
                .clipShape(RoundedRectangle(cornerRadius: 22))
                Toggle("Show tuned", isOn: $tuned)
                    .frame(minHeight: 44)
                Picker("Collection", selection: $hats) {
                    Text("Beetles").tag(false)
                    Text("Hats").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 12)], spacing: 12) {
                    ForEach(hats ? Self.accessories : Self.beetles, id: \.self) { item in
                        tile(item)
                    }
                }
                if let message = purchases.message { Text(message).font(.footnote) }
                if purchases.productLoadComplete && purchases.products.count < CosmeticOwnership.productIDs.count {
                    Button("Retry App Store Connection") { Task { await purchases.refreshStoreState() } }
                        .frame(minHeight: 44)
                }
                Button("Restore Purchases") { Task { await purchases.restorePurchases() } }
                    .disabled(purchases.busy)
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 18)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                Text(selected.name).font(.headline)
                action(for: selected)
            }
            .frame(minHeight: 100)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        }
        .background(preview.gradient.ignoresSafeArea())
        .foregroundStyle(preview.text)
        .tint(preview.accentText)
        .navigationTitle("Collection")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !initialized else { return }
            initialized = true
            beetle = equipped.beetle
            accessory = equipped.accessory
            hats = purchases.gift == .available
        }
        .task { await purchases.refreshStoreState() }
        .alert("Claim \(confirmation?.name ?? "")?", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { hat in
            Button("Claim free") { Task { await purchases.claim(hat) } }
            Button("Cancel", role: .cancel) {}
        } message: { hat in
            Text("\(hat.name) will be your one included accessory for this iCloud account. This choice cannot be changed.")
        }
    }

    private func tile(_ item: Item) -> some View {
        let status = status(for: item)
        return Button {
            switch item {
            case .beetle(let value): beetle = value
            case .hat(let value): accessory = value
            }
        } label: {
            VStack(spacing: 6) {
                Group {
                    if let image = Self.thumbnails[item] {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else {
                        Image(systemName: "nosign").font(.largeTitle)
                    }
                }
                .frame(height: 58)
                Text(item.name).font(.headline)
                HStack(spacing: 4) {
                    if isEquipped(item) { Image(systemName: "checkmark") }
                    Text(status)
                }
                .font(.subheadline)
                .foregroundStyle(preview.accentText)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(preview.text.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(selected == item ? preview.accent : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .accessibilityValue(status)
        .accessibilityAddTraits(selected == item ? .isSelected : [])
        .disabled(!item.hasArt)
    }

    private func isEquipped(_ item: Item) -> Bool {
        switch item {
        case .beetle(let value): value == equipped.beetle
        case .hat(let value): value == equipped.accessory
        }
    }

    private func owned(_ item: Item) -> Bool {
        switch item {
        case .beetle(let value): purchases.ownership.owns(value)
        case .hat(let value): value.map(purchases.ownership.owns) ?? true
        }
    }

    private func status(for item: Item) -> String {
        guard item.hasArt else { return "Unavailable" }
        if isEquipped(item) { return "Equipped" }
        if owned(item) { return "Owned" }
        if case .hat = item, !purchases.gift.permitsPayment {
            switch purchases.gift {
            case .available: return "Claim free"
            case .unavailable: return "Check iCloud"
            default: return "Checking…"
            }
        }
        return item.productID.flatMap { purchases.products[$0]?.displayPrice } ?? (purchases.isLoadingProducts ? "Loading…" : "Unavailable")
    }

    @ViewBuilder private func action(for item: Item) -> some View {
        if purchases.busy {
            ProgressView().frame(minHeight: 44)
        } else if !item.hasArt {
            Text("Unavailable")
        } else if owned(item) {
            if isEquipped(item) {
                Label("Equipped", systemImage: "checkmark").frame(minHeight: 44)
            } else {
                primary("Equip") {
                    switch item {
                    case .beetle(let value): equippedBeetle = value.rawValue
                    case .hat(let value): equippedAccessory = value?.rawValue ?? ""
                    }
                }
            }
        } else if case .hat(let hat?) = item, !purchases.gift.permitsPayment {
            switch purchases.gift {
            case .available: primary("Claim free") { confirmation = hat }
            case .unavailable:
                Text("Sign in to iCloud or retry to check your included accessory").font(.footnote)
                Button("Retry") { Task { await purchases.refreshEntitlements() } }.frame(minHeight: 44)
            default: ProgressView("Checking included accessory…")
            }
        } else if let id = item.productID, let product = purchases.products[id] {
            Text("Includes Stag Pro").font(.footnote)
            primary("Buy — \(product.displayPrice)") { Task { await purchases.purchase(id) } }
        } else if purchases.isLoadingProducts {
            ProgressView()
        } else {
            Text("Unavailable")
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(preview.buttonText)
                .background(preview.accent, in: RoundedRectangle(cornerRadius: 14))
        }
    }
}
