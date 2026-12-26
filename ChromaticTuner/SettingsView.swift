import StoreKit
import SwiftUI
import TunerCore

struct SettingsView: View {
    @Environment(\.stagAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var purchases: PurchaseManager
    @Binding var equippedBeetle: String
    @Binding var equippedAccessory: String
    @Binding var referencePitch: Double
    @Binding var tolerance: Double
    @Binding var accidentalPreference: String
    @Binding var hapticsEnabled: Bool
    @Binding var reverseDirection: Bool
    @State private var showingPro = false
    @State private var requestedFeature: String?

    private var hasProAccess: Bool { purchases.isPro }
    private var versionLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                proStatus

                Section {
                    NavigationLink {
                        CollectionView(purchases: purchases, equippedBeetle: $equippedBeetle, equippedAccessory: $equippedAccessory)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Label("Collection", systemImage: "square.grid.2x2")
                            Text("\(appearance.beetle.rawValue.capitalized) · \(appearance.accessory?.name ?? "No hat")")
                                .font(.subheadline).foregroundStyle(.secondary)
                            if purchases.gift == .available && !Accessory.allCases.allSatisfy(purchases.ownership.owns) {
                                Text("Choose your free accessory").foregroundStyle(appearance.accentText)
                            }
                        }
                    }
                    Button("Restore Purchases") { Task { await purchases.restorePurchases() } }
                        .disabled(purchases.busy)
                    if purchases.isPurchasing { ProgressView() }
                    if let message = purchases.message { Text(message).font(.footnote) }
                }

                Section("Reference pitch") {
                    if hasProAccess {
                        HStack {
                            Text("Concert A")
                            Spacer()
                            Text("\(Int(referencePitch)) Hz")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $referencePitch, in: 390...490, step: 1)
                        Button("Reset to 440 Hz") { referencePitch = 440 }
                            .disabled(referencePitch == 440)
                    } else {
                        lockedSetting("Concert A", value: "440 Hz", feature: "Custom reference pitch")
                    }
                }

                Section("Display") {
                    if hasProAccess {
                        Picker("Accidentals", selection: $accidentalPreference) {
                            ForEach(AccidentalPreference.allCases) { preference in
                                Text(preference.rawValue).tag(preference.rawValue)
                            }
                        }
                        Toggle("Reverse tuning direction", isOn: $reverseDirection)
                        Text(reverseDirection ? "Flat moves up · Sharp moves down" : "Sharp moves up · Flat moves down")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        lockedSetting("Accidental style", value: "Automatic", feature: "Accidental style")
                        lockedSetting("Display direction", value: "Sharp ↑", feature: "Display direction")
                    }
                }

                Section("Tuning") {
                    if hasProAccess {
                        HStack {
                            Text("In-tune tolerance")
                            Spacer()
                            Text("±\(Int(tolerance)) cents")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $tolerance, in: 1...10, step: 1)
                    } else {
                        lockedSetting("In-tune tolerance", value: "±10 ¢", feature: "Adjustable tuning tolerance")
                    }

                    Toggle("Haptic confirmation", isOn: $hapticsEnabled)
                }

                Section {
                    Text("Audio is analyzed entirely on this iPhone. No recordings are saved or transmitted.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("About") {
                    NavigationLink {
                        PrivacyPolicyView()
                    } label: {
                        Label("Privacy Policy", systemImage: "hand.raised")
                    }

                    LabeledContent("Version", value: versionLabel)
                }
            }
            .scrollContentBackground(.hidden)
            .background(appearance.gradient.ignoresSafeArea())
            .foregroundStyle(appearance.text)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("Settings")
                        .foregroundStyle(appearance.text)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(appearance.text)
                }
            }
        }
        .preferredColorScheme(.dark)
        // Sheets start a new presentation, so the equipped tint is applied again here.
        .tint(appearance.accentText)
        .sheet(isPresented: $showingPro) {
            StagProView(purchases: purchases, equippedBeetle: $equippedBeetle, equippedAccessory: $equippedAccessory, requestedFeature: requestedFeature)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private var proStatus: some View {
        if purchases.isPro {
            Section {
                Label("Stag Pro unlocked", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(appearance.accentText)
            } footer: {
                Text("Adjust reference pitch, tuning tolerance, direction and notation.")
            }
        } else {
            Section {
                Button {
                    requestedFeature = nil
                    showingPro = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("EXPLORE STAG PRO")
                                .font(.caption.weight(.bold))
                                .tracking(1.4)
                            Text("More control. One purchase. Yours forever.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(appearance.accentText)
            } footer: {
                Text("Every paid beetle or hat also unlocks Stag Pro tuning controls.")
            }
        }
    }

    private func lockedSetting(_ title: String, value: String, feature: String) -> some View {
        Button {
            requestedFeature = feature
            showingPro = true
        } label: {
            HStack(spacing: 10) {
                Text(title)
                    .foregroundStyle(appearance.text)
                Spacer()
                Text(value)
                    .foregroundStyle(.secondary)
                Text("PRO")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(appearance.accentText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(appearance.accent.opacity(0.12), in: Capsule())
            }
        }
    }
}

private struct PrivacyPolicyView: View {
    @Environment(\.stagAppearance) private var appearance
    private let onlinePolicyURL = URL(string: "https://spencer-timkar.github.io/stag-tune/privacy.html")!

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                privacySection(
                    "Microphone",
                    "Stag Tune uses microphone input only to calculate pitch while the tuner is open. Audio is processed on your iPhone and is never recorded, saved, or transmitted."
                )
                privacySection(
                    "Data collection",
                    "Stag Tune does not collect personal information, analytics, location, advertising identifiers, or usage history. The app does not track you across apps or websites."
                )
                privacySection(
                    "Purchases",
                    "Apple processes Pro, beetle and hat purchases. Stag Tune checks Apple entitlements but never receives payment details."
                )
                privacySection(
                    "Settings",
                    "Tuning preferences and equipped items stay on this iPhone. No audio or user images are sent for image generation."
                )

                privacySection(
                    "Included accessory",
                    "To synchronize your choice, Stag Tune saves the original Pro purchase ID and chosen hat in your private iCloud database. The choice stays with that iCloud account while its data is retained."
                )

                Link(destination: onlinePolicyURL) {
                    Label("VIEW FULL POLICY ONLINE", systemImage: "arrow.up.right.square")
                        .font(.caption.weight(.bold))
                        .tracking(1.2)
                        .foregroundStyle(appearance.accentText)
                }
                .accessibilityHint("Opens the Stag Tune privacy policy in your browser")

                Text("Last updated December 14, 2026")
                    .font(.caption)
                    .foregroundStyle(appearance.text.opacity(0.68))
            }
            .padding(24)
        }
        .background(appearance.background.ignoresSafeArea())
        .foregroundStyle(appearance.text)
        .navigationTitle("Privacy")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func privacySection(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title.uppercased())
                .font(.caption.weight(.bold))
                .tracking(1.4)
                .foregroundStyle(appearance.accentText)
            Text(body)
                .font(.body)
                .foregroundStyle(appearance.text.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct StagProView: View {
    @Environment(\.stagAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var purchases: PurchaseManager
    @Binding var equippedBeetle: String
    @Binding var equippedAccessory: String
    let requestedFeature: String?
    @State private var showingCollection = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [appearance.background, appearance.beetle == .classic ? Color(red: 0.05, green: 0.025, blue: 0.07) : appearance.middle],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 22) {
                    HStack {
                        Spacer()
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(appearance.text.opacity(0.7))
                                .frame(width: 34, height: 34)
                                .background(appearance.text.opacity(0.06), in: Circle())
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Close")
                    }
                    .padding(.top, 14)

                    StagLogoMark(color: appearance.accent)
                        .frame(width: 34, height: 40)
                        .shadow(color: appearance.accent.opacity(0.55), radius: 9)

                    VStack(spacing: 8) {
                        Text("TUNE IT YOUR WAY")
                            .font(.system(size: 20, weight: .semibold))
                            .tracking(2.4)
                            .foregroundStyle(appearance.text)
                        Text(purchases.isPro ? "All tuning controls are unlocked." : requestedFeature.map { "Unlock \($0.lowercased()) and every Stag Pro control." }
                             ?? "Adjust precision, reference pitch, note direction, and notation.")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(appearance.text.opacity(0.62))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        benefit("Adjustable tuning tolerance")
                        benefit("Custom concert pitch")
                        benefit("Display direction and notation controls")
                        if !purchases.isPro {
                            benefit("Includes one accessory of your choice. iCloud required to claim.")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    TextButton("Browse Collection") { showingCollection = true }
                        .foregroundStyle(appearance.accentText)

                    if purchases.isPro {
                        Label("Stag Pro unlocked", systemImage: "checkmark.seal.fill")
                    } else {
                    VStack(spacing: 12) {
                        Button {
                            Task {
                                await purchases.purchase(CosmeticOwnership.proProductID)
                                if purchases.ownership.hasDirectPro { dismiss() }
                            }
                        } label: {
                            HStack(spacing: 9) {
                                if purchases.isPurchasing {
                                    ProgressView().tint(appearance.buttonText)
                                }
                                Text(purchaseButtonTitle)
                                    .font(.system(size: 14, weight: .bold))
                                    .tracking(1)
                            }
                            .foregroundStyle(appearance.buttonText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(appearance.accent, in: RoundedRectangle(cornerRadius: 14))
                        }
                        .disabled(purchases.busy || purchases.isPro || proProduct == nil)

                        // Each row is 44 pt tall, so rows need no gap to stay easy to tap.
                        VStack(spacing: 0) {
                            if purchases.productLoadComplete && proProduct == nil {
                                TextButton("Retry App Store Connection") {
                                    Task { await purchases.refreshStoreState() }
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(appearance.accentText)
                            }

                            TextButton("Not now") { dismiss() }
                                .font(.subheadline)
                                .foregroundStyle(appearance.text.opacity(0.58))

                            TextButton("Restore Purchase") {
                                Task { await purchases.restorePurchases() }
                            }
                            .font(.caption)
                            .foregroundStyle(appearance.text.opacity(0.58))
                        }
                    }

                    }

                    if let message = purchases.message {
                        Text(message)
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(appearance.text.opacity(0.65))
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 28)
            }
        }
        .sheet(isPresented: $showingCollection) {
            NavigationStack {
                CollectionView(purchases: purchases, equippedBeetle: $equippedBeetle, equippedAccessory: $equippedAccessory)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingCollection = false }
                        }
                    }
            }
            .preferredColorScheme(.dark)
        }
        .task {
            await purchases.refreshStoreState()
        }
    }

    private var proProduct: Product? { purchases.products[CosmeticOwnership.proProductID] }

    private var purchaseButtonTitle: String {
        if let price = proProduct?.displayPrice {
            return "UNLOCK FOREVER — \(price)"
        }
        return purchases.isLoadingProducts ? "CONNECTING TO APP STORE…" : "CHECK AVAILABILITY"
    }

    private func benefit(_ text: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(appearance.accentText)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(appearance.text.opacity(0.82))
        }
    }
}
