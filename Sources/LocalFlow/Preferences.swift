import AVFoundation
import SwiftUI

struct Preferences: View {
    @ObservedObject var host: SettingsWindow
    @Environment(\.colorScheme) private var scheme
    @State private var devices: [AVCaptureDevice] = []
    @State private var confirmingDelete = false
    /// Which permissions someone went to System Settings for from here.
    @State private var sought = (shortcuts: false, paste: false)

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
                    Text("First, download the speech models from Hugging Face (\(size(Models.size))).")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Download Models") { host.send(.prepare) }.buttonStyle(.borderedProminent)
                }
            } else if flow.state == .installing {
                ProgressView(value: Double(flow.downloaded), total: Double(Models.size)) { EmptyView() } currentValueLabel: {
                    Text("\(size(flow.downloaded)) of \(size(Models.size))").monospacedDigit()
                }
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

            group("Your words") { YourWords(list: options.words) }

            group("Permissions") {
                permission("Microphone", "Required to record your voice", granted: flow.microphoneAllowed, button: "Allow") {
                    host.send(.microphone)
                }
                Divider()
                permission("Input Monitoring", "Required for keyboard and mouse shortcuts", granted: flow.shortcutsAllowed) {
                    sought.shortcuts = true
                    host.send(.shortcuts)
                }
                Divider()
                permission("Automatic paste", "Optional · \(PermissionGuide.Permission.accessibility.title)", granted: flow.pasteAllowed) {
                    sought.paste = true
                    host.send(.paste)
                }
                let lacksShortcuts = sought.shortcuts && !flow.shortcutsAllowed
                if lacksShortcuts || sought.paste && !flow.pasteAllowed {
                    HStack {
                        Text(lacksShortcuts
                            ? "Click Open Settings again to reopen the drag guide, or drag LocalFlow from Finder."
                            : "This copy lacks access. If the switch is on, select LocalFlow in System Settings and click the minus button. Drag this copy back from Finder and turn it on.")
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
            }
            .disabled(!flow.shortcutsAllowed || flow.state == .recording || flow.state == .transcribing)

            group("General") {
                input("Microphone", options.microphoneUID, none: "System Default")
                Divider()
                Toggle(isOn: options.lowercase) {
                    HStack { Text("Use lowercase text"); Spacer() }
                }
                Divider()
                Toggle(isOn: Binding(get: { flow.login }, set: { host.send(.login($0)) })) {
                    HStack { Text("Open at login"); Spacer() }
                }
            }

            group("For training") {
                Toggle(isOn: options.buildsDataset) {
                    HStack {
                        details("Dataset building mode",
                                "Opens each dictation in a box to check. Pasting it also keeps the recording, its text and your edits in your home folder under LocalFlowData/dictations. Nothing is uploaded.")
                        Spacer()
                    }
                }
                if flow.options.buildsDataset {
                    Divider()
                    input("Second microphone", Binding(get: { flow.options.secondMicrophoneUID ?? Microphone.builtIn ?? "" },
                                                       set: { options.wrappedValue.secondMicrophoneUID = $0 }), none: "Off")
                    if let result = flow.secondMicrophone {
                        Text(result).font(.callout).foregroundStyle(.secondary)
                    }
                    if flow.saved {
                        Divider()
                        HStack {
                            Button("Open Folder") { host.send(.openSaved) }
                            Button("Delete All…") { confirmingDelete = true }
                        }
                        .confirmationDialog("Delete all saved dictations?", isPresented: $confirmingDelete) {
                            Button("Delete All", role: .destructive) { host.send(.deleteSaved) }
                        } message: {
                            Text("This deletes the dictations folder, with every recording and its text. You can’t undo this.")
                        }
                    }
                }
            }

            if flow.state != .failed {
                Text(footer)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
        .padding(.horizontal, 24).padding(.bottom, 20).padding(.top, 10)
        .frame(width: 498)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { refreshDevices() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refreshDevices() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refreshDevices() }
    }

    private func size(_ bytes: Int) -> String { bytes.formatted(.byteCount(style: .file, spellsOutZero: false)) }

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
        return "If LocalFlow can’t type live in an app, your words appear at the bottom of the screen and are pasted when you finish. Moving the cursor stops live typing and leaves your draft in place."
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

    private func input(_ label: String, _ uid: Binding<String>, none: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Picker(label, selection: uid) {
                Text(none).tag("")
                ForEach(devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                if !uid.wrappedValue.isEmpty, !devices.contains(where: { $0.uniqueID == uid.wrappedValue }) {
                    Text("Unavailable").tag(uid.wrappedValue)
                }
            }.labelsHidden().frame(width: 190)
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
            Text(help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func refreshDevices() {
        devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
                                                    mediaType: .audio, position: .unspecified).devices
    }
}
