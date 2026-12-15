import AVFoundation
import SwiftUI

struct Preferences: View {
    @ObservedObject var host: SettingsWindow
    @Environment(\.colorScheme) private var scheme
    @State private var devices: [AVCaptureDevice] = []

    private var flow: SettingsState { host.flow }

    private var options: Binding<SettingsState.Options> {
        Binding(get: { flow.options }, set: {
            host.flow.options = $0
            host.send(.options($0))
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                FlowMark().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text("LocalFlow").font(.title2.bold())
                    Text("Speech is processed on this Mac.").foregroundStyle(.secondary)
                }
                Spacer()
                if flow.state == .loading || flow.state == .transcribing || flow.state == .discarding {
                    ProgressView().controlSize(.small)
                }
                Text(flow.state == .ready && !flow.microphoneAllowed ? "Microphone required" : flow.state.rawValue)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(flow.state == .ready && flow.microphoneAllowed
                        ? (scheme == .light ? Color(red: 0, green: 0.42, blue: 0.35) : .mint) : .secondary)
            }

            if flow.state == .needsDownload {
                HStack {
                    Text("First, download the speech models from Hugging Face (4.08 GB).")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Download Models") { host.send(.prepare) }.buttonStyle(.borderedProminent)
                }
            } else if flow.state == .installing {
                ProgressView(value: flow.progress)
                    .accessibilityLabel("Preparing speech models")
            }

            if let issue = flow.issue {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(issue).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if flow.state == .failed {
                        Button("Retry") { host.send(.prepare) }
                    }
                }
            }

            group("Permissions") {
                permission("Microphone", "Required to record your voice", granted: flow.microphoneAllowed, button: "Allow") {
                    host.send(.microphone)
                }
                Divider()
                permission("Input Monitoring", "Required for keyboard and mouse shortcuts", granted: flow.shortcutsAllowed) {
                    host.send(.shortcuts)
                }
                Divider()
                permission("Automatic paste", "Optional · \(PermissionGuide.Permission.accessibility.title)", granted: flow.pasteAllowed) {
                    host.send(.paste)
                }
                if !flow.shortcutsAllowed || !flow.pasteAllowed {
                    HStack {
                        Text(flow.shortcutsAllowed
                            ? "This copy lacks access. If the switch is on, select LocalFlow in System Settings and click the minus button. Drag this copy back from Finder and turn it on."
                            : "Click Open Settings again to reopen the drag guide, or drag LocalFlow from Finder.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Show in Finder") {
                            host.send(.reveal)
                        }
                    }.font(.callout)
                }
            }

            group(flow.shortcutsAllowed ? "Shortcuts" : "Shortcuts · Enable Input Monitoring to use these keys") {
                shortcut("Hands-free", "Press once to start and again to finish", key: options.toggle, other: flow.options.hold)
                Divider()
                shortcut("Push to talk", "Hold to record, release to finish", key: options.hold, other: flow.options.toggle)
                if flow.options.toggle == .fn || flow.options.hold == .fn {
                    Divider()
                    Toggle(isOn: options.reserveFn) {
                        HStack { Text("Pause the Mac’s Fn action while LocalFlow is open"); Spacer() }
                    }.toggleStyle(.switch)
                }
            }
            .disabled(!flow.shortcutsAllowed || flow.state == .recording || flow.state == .transcribing)

            group("General") {
                HStack {
                    Text("Microphone")
                    Spacer()
                    Picker("Microphone", selection: options.microphoneUID) {
                        Text("System Default").tag("")
                        ForEach(devices, id: \.uniqueID) { device in
                            Text(device.localizedName).tag(device.uniqueID)
                        }
                        if !flow.options.microphoneUID.isEmpty, !devices.contains(where: { $0.uniqueID == flow.options.microphoneUID }) {
                            Text("Unavailable").tag(flow.options.microphoneUID)
                        }
                    }.labelsHidden().frame(width: 190)
                }
                Divider()
                Toggle(isOn: options.lowercase) {
                    HStack { Text("Use lowercase text"); Spacer() }
                }
                Divider()
                Toggle(isOn: Binding(get: { flow.login }, set: { host.send(.login($0)) })) {
                    HStack { Text("Open at login"); Spacer() }
                }
            }
            .toggleStyle(.switch)

            if flow.state != .failed {
                Text(footer)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 24).padding(.bottom, 20).padding(.top, 10)
        .frame(width: 498)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { refreshDevices() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refreshDevices() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refreshDevices() }
    }

    private var footer: String {
        if flow.state == .needsDownload {
            return "After the download, allow the microphone to start dictating."
        }
        if !flow.shortcutsAllowed {
            return "Use the menu bar waveform to start and stop dictation. Without automatic paste, choose Copy when your text appears."
        }
        if !flow.pasteAllowed {
            return "After dictation, copy the text from the transcript card and paste it where you want it. Press Esc to cancel dictation."
        }
        return "Preview shows the latest words when LocalFlow can’t type live. Moving the cursor stops live typing and leaves your draft in place."
    }

    private func group<Content: View>(_ name: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(name).font(.headline)
            VStack(alignment: .leading, spacing: 9, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 11).padding(.horizontal, 14)
                .background(.background.opacity(0.58), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
        }
    }

    private func shortcut(_ label: String, _ help: String, key: Binding<Trigger>, other: Trigger) -> some View {
        HStack {
            details(label, help)
            Spacer()
            Picker(label, selection: key) {
                ForEach(Trigger.allCases.filter { $0 != other }) { Text($0.label).tag($0) }
            }.labelsHidden().frame(width: 152)
        }
    }

    private func permission(_ label: String, _ help: String, granted: Bool, button: String = "Open Settings", action: @escaping () -> Void) -> some View {
        HStack {
            details(label, help)
            Spacer()
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityLabel("\(label) allowed")
            } else {
                Button(button, action: action).accessibilityLabel("\(button) for \(label)")
            }
        }
    }

    private func details(_ label: String, _ help: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
            Text(help).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func refreshDevices() {
        devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
                                                    mediaType: .audio, position: .unspecified).devices
    }
}
