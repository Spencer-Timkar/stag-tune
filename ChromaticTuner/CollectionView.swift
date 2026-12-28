import StoreKit
import SwiftUI
import TunerCore
import UIKit

/// The Collection as its own sheet, for screens outside a navigation stack.
struct CollectionSheet: View {
    @Environment(\.stagAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var purchases: PurchaseManager
    @Binding var equippedBeetle: String
    @Binding var equippedAccessory: String

    var body: some View {
        NavigationStack {
            CollectionView(purchases: purchases, equippedBeetle: $equippedBeetle, equippedAccessory: $equippedAccessory)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .tint(appearance.accentText)
        .preferredColorScheme(.dark)
    }
}

/// Beetle-first wardrobe: the live beetle fills the top of the screen, and a
/// curved dial of items underneath previews whichever item is centred.
struct CollectionView: View {
    @Environment(\.stagAppearance) private var equipped
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var pickerSelection
    @ObservedObject var purchases: PurchaseManager
    @Binding var equippedBeetle: String
    @Binding var equippedAccessory: String
    @State private var beetle = Beetle.classic
    @State private var accessory: Accessory?
    @State private var category = Category.beetles
    @State private var centered: Item?
    @State private var tuned = false
    @State private var confirmation: Beetle?
    @State private var initialized = false
    @State private var equips = 0

    /// Raise this when new items ship, so the tuner's bubble marks them as new once.
    static let release = 1
    @AppStorage("collectionReleaseSeen") private var releaseSeen = 0

    private static let medallion: CGFloat = 80

    enum Category: Hashable {
        case beetles, slot(CosmeticSlot)

        static let all = [Category.beetles] + CosmeticSlot.allCases.map(Category.slot)

        var title: String {
            switch self {
            case .beetles: "Beetles"
            case .slot(.hat): "Hats"
            }
        }

        var items: [Item] {
            switch self {
            case .beetles: Beetle.allCases.map(Item.beetle)
            case .slot(let slot):
                [Item.accessory(slot, nil)] + Accessory.allCases.filter { $0.slot == slot }.map { Item.accessory(slot, $0) }
            }
        }
    }

    enum Item: Hashable {
        case beetle(Beetle), accessory(CosmeticSlot, Accessory?)

        var name: String {
            switch self {
            case .beetle(let value): value.name
            case .accessory(_, let value): value?.name ?? "None"
            }
        }

        var productID: String? {
            switch self {
            case .beetle(let value): value.productID
            case .accessory(_, let value): value?.productID
            }
        }

        var asset: String? {
            switch self {
            case .beetle(let value): value.rawValue
            case .accessory(_, let value): value?.rawValue
            }
        }

        var hasArt: Bool {
            guard let asset else { return true }
            let layers: [String]
            switch self {
            case .beetle(.classic): layers = ["StagBody-v2", "StagMandible-v2"]
            case .beetle: layers = [asset + "-body", asset + "-jaw"]
            case .accessory: layers = [asset + "-accessory"]
            }
            return (layers + [asset + "-thumb"]).allSatisfy { Bundle.main.url(forResource: $0, withExtension: "png") != nil }
        }
    }

    static let thumbnails: [Item: UIImage] = Dictionary(uniqueKeysWithValues: Category.all.flatMap(\.items).compactMap { item in
        guard let asset = item.asset,
              let path = Bundle.main.path(forResource: asset + "-thumb", ofType: "png"),
              let image = UIImage(contentsOfFile: path) else { return nil }
        return (item, image)
    })

    private var preview: StagAppearance { StagAppearance(beetle: beetle, accessory: accessory) }
    private var selected: Item { centered ?? current(in: category) }

    var body: some View {
        GeometryReader { geometry in
            // Fits without scrolling on most screens; small screens and large text scroll.
            ScrollView {
                VStack(spacing: 0) {
                    hero
                        // The dial and its controls need about 360 pt; the beetle takes the rest.
                        .frame(height: max(190, min(geometry.size.height * 0.52, geometry.size.height - 360)))
                    categoryPicker
                        .padding(.top, 6)
                    dial(width: geometry.size.width)
                        // The dial has a fixed height, so its badges stop growing with the text.
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    details
                        .padding(.horizontal, 20)
                        .padding(.bottom, 8)
                        // Names swap with the beetle; crossfading would overlap old and new text.
                        .animation(nil, value: selected)
                }
                .frame(width: geometry.size.width)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background {
            // Only the ambient colour eases; the beetle swaps instantly and is never faded.
            preview.gradient
                .ignoresSafeArea()
                .animation(reduceMotion ? nil : StagMotion.palette, value: preview.beetle)
        }
        .foregroundStyle(preview.text)
        .tint(preview.accentText)
        .navigationTitle("Collection")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            releaseSeen = Self.release
            guard !initialized else { return }
            initialized = true
            beetle = equipped.beetle
            accessory = equipped.accessory
            centered = current(in: category)
        }
        .onChange(of: category) { _, newCategory in
            centered = current(in: newCategory)
        }
        .onChange(of: centered) { _, item in
            switch item {
            case .beetle(let value): beetle = value
            case .accessory(_, let value): accessory = value
            case nil: break
            }
        }
        .sensoryFeedback(.selection, trigger: centered)
        .sensoryFeedback(.success, trigger: equips)
        .task { await purchases.refreshStoreState() }
        .alert("Claim \(confirmation?.name ?? "")?", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { beetle in
            Button("Claim free") { Task { await purchases.claim(beetle) } }
            Button("Cancel", role: .cancel) {}
        } message: { beetle in
            Text("\(beetle.name) will be the one beetle included with your Stag Pro on this iCloud account. This choice cannot be changed.")
        }
    }

    // MARK: Beetle

    private var hero: some View {
        Button {
            // The artwork animates the clasp with its own curve.
            tuned.toggle()
        } label: {
            GeometryReader { geometry in
                // Same renderer as the tuner, drawn larger and cropped to the head and jaws.
                BottomStagGuide(tuned: tuned)
                    .frame(width: geometry.size.height * 1.16, height: geometry.size.height * 2.1)
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                    // Leave headroom so open mandible tips clear the navigation bar.
                    .offset(y: -geometry.size.height * 0.9)
            }
            // Never fade the beetle: its layers are drawn separately, so any
            // translucency shows the mandible bases through the body.
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(OpaqueButtonStyle())
        .environment(\.stagAppearance, preview)
        .accessibilityLabel("\(preview.beetle.name) beetle\(preview.accessory.map { " with \($0.name)" } ?? "")")
        .accessibilityValue(tuned ? "Showing tuned" : "Showing untuned")
        .accessibilityHint("Toggles the tuned preview")
        .sensoryFeedback(.impact(weight: .medium), trigger: tuned)
    }

    // MARK: Dial

    private var categoryPicker: some View {
        HStack(spacing: 8) {
            ForEach(Category.all, id: \.self) { item in
                Button {
                    category = item
                } label: {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                        .foregroundStyle(category == item ? preview.buttonText : preview.text.opacity(0.78))
                        .background {
                            Capsule()
                                .fill(preview.text.opacity(0.08))
                                .matchedGeometryEffect(id: item, in: pickerSelection)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(category == item ? .isSelected : [])
            }
        }
        .background {
            // One pill that slides behind every label, so no label is covered on the way.
            Capsule()
                .fill(preview.accent)
                .matchedGeometryEffect(id: category, in: pickerSelection, isSource: false)
        }
        // Scoped to the picker so the dial's items swap without crossfading.
        .animation(reduceMotion ? nil : StagMotion.select, value: category)
    }

    private func dial(width: CGFloat) -> some View {
        let size = Self.medallion
        let curve = !reduceMotion
        return ZStack {
            // The track the medallions ride on, a slice of a large circle.
            Circle()
                .stroke(preview.accent.opacity(0.3), lineWidth: 1)
                .frame(width: width * 2.4, height: width * 2.4)
                .offset(y: width * 1.2 + 8 + size / 2)
                .frame(width: width, height: 128, alignment: .top)
                .clipped()
                .accessibilityHidden(true)

            ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 24) {
                    ForEach(category.items, id: \.self) { item in
                        medallion(item, size: size)
                            .id(item)
                            .visualEffect { content, proxy in
                                // -1 at the left edge, 0 centred, 1 at the right edge. The dial
                                // spans the screen, so global midX is its own coordinate.
                                let offset = (proxy.frame(in: .global).midX - width / 2) / (width / 2)
                                let distance = min(abs(offset), 1.4)
                                // Follow the track: a circle of radius 1.2 × width.
                                let drop = 1.2 * width - (pow(1.2 * width, 2) - pow(offset * width / 2, 2)).squareRoot()
                                return content
                                    .scaleEffect(curve ? 1 - distance * 0.28 : 1)
                                    .offset(y: curve ? drop : 0)
                                    .rotationEffect(.degrees(curve ? offset * 16 : 0))
                            }
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, 8)
            }
            .contentMargins(.horizontal, (width - size) / 2, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $centered, anchor: .center)
            // scrollPosition does not move a scroll view that has not laid out yet,
            // so bring the current item to the centre whenever the list changes.
            .task(id: initialized) {
                // Content margins apply after the first layout pass; scroll once they have.
                try? await Task.sleep(for: .milliseconds(50))
                reader.scrollTo(selected, anchor: .center)
            }
            .onChange(of: category) { reader.scrollTo(current(in: category), anchor: .center) }
            }
        }
        .frame(height: 128)
    }

    private func medallion(_ item: Item, size: CGFloat) -> some View {
        let isCentered = item == selected
        return Button {
            withAnimation(reduceMotion ? nil : .snappy) { centered = item }
        } label: {
            ZStack {
                Circle()
                    .fill(preview.text.opacity(isCentered ? 0.12 : 0.06))
                Group {
                    if let image = Self.thumbnails[item] {
                        Image(uiImage: image).resizable().scaledToFit().padding(8)
                    } else {
                        Image(systemName: "nosign").font(.title2)
                    }
                }
                Circle()
                    .strokeBorder(isCentered ? preview.accent : preview.text.opacity(0.16), lineWidth: isCentered ? 2.5 : 1)
                if isEquipped(item) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body.weight(.bold))
                        .foregroundStyle(preview.accent, preview.background)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85, anchor: .topTrailing).combined(with: .opacity))
                        .accessibilityHidden(true)
                } else if !owned(item) {
                    Image(systemName: "lock.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(preview.text.opacity(0.75))
                        .padding(5)
                        .background(preview.background, in: Circle())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityLabel(item.name)
        .accessibilityValue(status(for: item))
        .accessibilityAddTraits(isCentered ? .isSelected : [])
    }

    // MARK: Details

    private var details: some View {
        VStack(spacing: 6) {
            Text(selected.name)
                .font(.title2.weight(.semibold))
            HStack(spacing: 6) {
                if isEquipped(selected) { Image(systemName: "checkmark") }
                Text(status(for: selected))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(preview.accentText)
            action(for: selected)
                .padding(.top, 4)
            if let message = purchases.message {
                Text(message)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(preview.text.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 20) {
                if purchases.productLoadComplete && purchases.products.count < CosmeticOwnership.forSaleIDs.count {
                    TextButton("Retry App Store") { Task { await purchases.refreshStoreState() } }
                }
                TextButton("Restore Purchases") { Task { await purchases.restorePurchases() } }
                    .disabled(purchases.busy)
            }
            .font(.footnote.weight(.semibold))
        }
        .frame(maxWidth: .infinity)
    }

    private func current(in category: Category) -> Item {
        switch category {
        case .beetles: .beetle(beetle)
        case .slot(let slot): .accessory(slot, accessory?.slot == slot ? accessory : nil)
        }
    }

    private func isEquipped(_ item: Item) -> Bool {
        switch item {
        case .beetle(let value): value == equipped.beetle
        case .accessory(let slot, let value):
            value == nil ? equipped.accessory?.slot != slot : value == equipped.accessory
        }
    }

    private func owned(_ item: Item) -> Bool {
        switch item {
        case .beetle(let value): purchases.ownership.owns(value)
        case .accessory(_, let value): value.map(purchases.ownership.owns) ?? true
        }
    }

    private func status(for item: Item) -> String {
        guard item.hasArt else { return "Unavailable" }
        if isEquipped(item) { return "Equipped" }
        if owned(item) { return "Owned" }
        if case .beetle = item, !purchases.gift.permitsBeetlePayment {
            switch purchases.gift {
            case .available: return "Included with your Stag Pro"
            case .unavailable, .signedOut: return "Check iCloud"
            default: return "Checking…"
            }
        }
        return item.productID.flatMap { purchases.products[$0]?.displayPrice } ?? (purchases.isLoadingProducts ? "Loading…" : "Unavailable")
    }

    @ViewBuilder private func action(for item: Item) -> some View {
        if purchases.busy {
            ProgressView().frame(minHeight: 50)
        } else if !item.hasArt {
            Text("Unavailable").frame(minHeight: 50)
        } else if owned(item) {
            if isEquipped(item) {
                Text("Wearing now").font(.footnote).foregroundStyle(preview.text.opacity(0.7)).frame(minHeight: 50)
            } else {
                primary("Equip") {
                    withAnimation(reduceMotion ? nil : StagMotion.confirm) {
                        switch item {
                        case .beetle(let value): equippedBeetle = value.rawValue
                        case .accessory(_, let value): equippedAccessory = value?.rawValue ?? ""
                        }
                    }
                    equips += 1
                }
            }
        } else if case .beetle(let beetle) = item, !purchases.gift.permitsBeetlePayment {
            switch purchases.gift {
            case .available: primary("Claim free") { confirmation = beetle }
            case .unavailable, .signedOut:
                VStack(spacing: 4) {
                    Text("Sign in to iCloud or retry to check your included beetle")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                    TextButton("Retry") { Task { await purchases.refreshEntitlements() } }
                }
            default: ProgressView("Checking included beetle…").frame(minHeight: 50)
            }
        } else if let id = item.productID, let product = purchases.products[id] {
            let unlocksPro = purchases.ownership.unlocksPro(buying: id)
            primary("Buy — \(product.displayPrice)\(unlocksPro ? " · Includes Stag Pro" : "")") { Task { await purchases.purchase(id) } }
            if case .accessory = item, !purchases.isPro, !unlocksPro {
                Text("Any two hats unlock Stag Pro")
                    .font(.footnote)
                    .foregroundStyle(preview.text.opacity(0.75))
            }
        } else if purchases.isLoadingProducts {
            ProgressView().frame(minHeight: 50)
        } else {
            Text("Unavailable").frame(minHeight: 50)
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 50)
                .foregroundStyle(preview.buttonText)
                .background(preview.accent, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}
