import SwiftUI
import Combine
import QoLCore

/// Walks through every permission the enabled features need, one at a time, and moves on by itself once each is granted.
struct PermissionSetupView: View {
    var onDone: () -> Void
    @ObservedObject private var permissions = Permissions.shared
    @ObservedObject private var registry = FeatureRegistry.shared
    @State private var steps: [Permission] = []
    @State private var index = 0
    @State private var skipped: Set<Permission> = []
    @State private var repairing = false
    @State private var repairFailed = false
    private let poll = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    private var enabled: [Feature] { registry.features.filter(registry.isEnabled) }
    private var finished: Bool { index >= steps.count }

    var body: some View {
        HStack(spacing: 16) {
            sidebar.frame(width: 240).glassCard(radius: GlassStyle.panel)
            Group { if finished { summary } else { step(steps[index]) } }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(28)
                .glassCard(radius: GlassStyle.panel)
                .animation(.spring(duration: 0.35), value: index)
        }
        .padding(16)
        .background { AmbientBackground() }
        .onAppear {
            steps = permissions.needed(by: enabled)
            index = steps.firstIndex { !permissions.isGranted($0) } ?? steps.count
        }
        .onReceive(poll) { _ in permissions.refresh() }
        .onChange(of: permissions.revision) {
            // Move on by itself once the current permission is granted.
            if !finished, permissions.isGranted(steps[index]) { withAnimation { advance() } }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Permissions").font(.headline).padding(.bottom, 8)
            if steps.isEmpty { Text("Nothing you turned on needs a permission.").font(.callout).foregroundStyle(.secondary) }
            ForEach(Array(steps.enumerated()), id: \.element) { i, p in
                Button { index = i } label: {
                    HStack(spacing: 8) {
                        IconTile(p.icon, color: permissions.isGranted(p) ? .green : .blue, size: 22)
                        Text(p.title).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 8)
                    .background(i == index ? AnyShapeStyle(.tint.opacity(0.15)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 7))
                    .contentShape(.rect)
                }.buttonStyle(.plain)
            }
            Spacer()
            Button(finished ? "Done" : "Finish later") { onDone() }.controlSize(.large).glassButtonStyle()
        }.padding(20)
    }

    @ViewBuilder private func statusIcon(_ p: Permission) -> some View {
        if permissions.isGranted(p) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        else if skipped.contains(p) { Image(systemName: "minus.circle").foregroundStyle(.secondary) }
        else { Image(systemName: "circle").foregroundStyle(.tertiary) }
    }

    private func step(_ p: Permission) -> some View {
        let users = enabled.filter { $0.requiredPermissions.contains(p) }
        let granted = permissions.isGranted(p)
        return VStack(alignment: .leading, spacing: 16) {
            Text("Step \(index + 1) of \(steps.count)").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                IconTile(p.icon, color: granted ? .green : .blue, size: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.title).font(.title2.bold())
                    Label(granted ? "Allowed" : "Not allowed yet", systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(granted ? .green : .orange).font(.callout)
                }
            }
            Text(p.why).fixedSize(horizontal: false, vertical: true)
            Text("Needed by \(users.prefix(5).map(\.info.title).joined(separator: ", "))\(users.count > 5 ? " and \(users.count - 5) more" : "").")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if p.managedInSettings && !granted {
                VStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. Click Open System Settings.")
                        Text("2. Turn on **The BIG QoL App** in the list. If it isn't listed, click **+** and choose it from Applications.")
                        Text("3. Come back here. This page notices by itself.")
                        if permissions.isNewBuild || p == .accessibility || p == .screenRecording {
                            Text("Already on, but still says Not allowed? The switch belongs to an older copy of the app. Click **Fix old entry**: macOS forgets the old one and asks again.")
                                .foregroundStyle(.secondary).padding(.top, 4)
                        }
                    }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }.glassCard(radius: 14)
            }
            if repairFailed { Text("Could not clear the old entry. Remove the app from the list with the − button, then add it again with +.").font(.callout).foregroundStyle(.orange) }

            HStack(spacing: 10) {
                if granted {
                    Button("Next") { withAnimation { advance() } }.keyboardShortcut(.defaultAction).controlSize(.large).glassButtonStyle(prominent: true)
                } else {
                    Button(p.managedInSettings ? "Open System Settings" : "Allow…") { permissions.request(p) }
                        .keyboardShortcut(.defaultAction).controlSize(.large).glassButtonStyle(prominent: true)
                    if p.managedInSettings {
                        Button(repairing ? "Fixing…" : "Fix old entry") {
                            repairing = true; repairFailed = false
                            Task { repairFailed = !(await permissions.repair(p)); repairing = false }
                        }.disabled(repairing).controlSize(.large).glassButtonStyle()
                    }
                    Button("Skip") { skipped.insert(p); withAnimation { advance() } }.controlSize(.large).glassButtonStyle()
                }
            }
            if p.needsRelaunch && !granted {
                Text("macOS applies this one after the app restarts. You'll get a button for that at the end.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var summary: some View {
        let missing = steps.filter { !permissions.isGranted($0) }
        return VStack(alignment: .leading, spacing: 14) {
            Image(systemName: missing.isEmpty ? "checkmark.seal.fill" : "exclamationmark.triangle").font(.system(size: 38)).foregroundStyle(missing.isEmpty ? .green : .orange)
            Text(missing.isEmpty ? "All set" : "Almost there").font(.title.bold())
            if steps.isEmpty { Text("None of the features you turned on need a permission.") }
            else if missing.isEmpty { Text("Every permission your features need is allowed.") }
            else { Text("Still missing: \(missing.map(\.title).joined(separator: ", ")). The features that need them wait and start by themselves once you allow them. You can come back here from Permissions.").fixedSize(horizontal: false, vertical: true) }
            if !permissions.pendingRelaunch.isEmpty {
                GroupBox {
                    HStack {
                        Text("Restart the app so macOS applies \(permissions.pendingRelaunch.map(\.title).sorted().joined(separator: " and ")).").font(.callout)
                        Spacer()
                        Button("Restart Now") { permissions.relaunch() }.glassButtonStyle(prominent: true)
                    }.padding(4)
                }
            }
            HStack {
                if !missing.isEmpty { Button("Go Back") { index = steps.firstIndex(of: missing[0]) ?? 0 } }
                Button("Done") { onDone() }.keyboardShortcut(.defaultAction).controlSize(.large).glassButtonStyle(prominent: true)
            }.padding(.top, 6)
        }
    }

    private func advance() {
        repairFailed = false
        let next = steps.indices.first { $0 > index && !permissions.isGranted(steps[$0]) && !skipped.contains(steps[$0]) }
        index = next ?? steps.count
    }
}
