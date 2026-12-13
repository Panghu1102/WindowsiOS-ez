// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

struct MediaLibraryView: View {
    @State private var shelf = MediaShelf.shared
    @State private var pickerRequest: DocumentPickerRequest?
    @State private var showDownloadForm = false
    @State private var removeCandidate: WindowsMedia?
    @State private var discard: ISOExport?

    var body: some View {
        List {
            Section {
                Button("Import Windows ISO", systemImage: "square.and.arrow.down") { pickerRequest = DocumentPickerRequest(kind: .iso) }
                    .disabled(shelf.busy)
                Button("Download from a Link", systemImage: "link") { showDownloadForm = true }
                    .disabled(shelf.job != nil || shelf.restoring)
                Link(destination: URL(string: "https://www.microsoft.com/software-download/windows11arm64")!) {
                    Label("Microsoft ARM64 download page", systemImage: "arrow.up.right.square")
                }
            } header: {
                Text("Windows ARM64 installation media")
            } footer: {
                Text("Import a Windows ARM64 ISO with EFI boot files, Windows PE and an ARM64 install image. Other operating systems and x64 media are not supported.")
            }
            ImportInboxSection(kinds: [.iso], disabled: shelf.busy) {
                shelf.importISO(ImportSelection($0.url))
            }
            if let job = shelf.job {
                Section("Download") {
                    DownloadStatusView(shelf: shelf, job: job,
                                       export: { pickerRequest = DocumentPickerRequest(exporting: $0) },
                                       discard: { discard = ISOExport(url: $0) })
                }
            }
            if !shelf.recoveredISOs.isEmpty {
                Section("Recovered downloads") {
                    ForEach(shelf.recoveredISOs, id: \.self) { file in
                        Menu {
                            Button("Revalidate ISO", systemImage: "checkmark.shield") {
                                shelf.validateRecovered(file)
                            }
                            Button("Export ISO", systemImage: "square.and.arrow.up") { pickerRequest = DocumentPickerRequest(exporting: file) }
                            Button(role: .destructive) {
                                discard = ISOExport(url: file)
                            } label: {
                                Label("Discard ISO", systemImage: "trash")
                            }
                        } label: {
                            Label("Recovered ISO · \(formattedBytes(Int64((try? regularFileSize(file)) ?? 0)))",
                                  systemImage: "opticaldisc")
                        }
                        .disabled(shelf.busy)
                    }
                }
            }
            if shelf.busy {
                HStack {
                    ImportProgressView(progress: shelf.importProgress)
                    if shelf.importing {
                        Button("Cancel", systemImage: "xmark.circle", role: .cancel) {
                            shelf.cancelISOImport()
                        }
                    }
                }
            }
            Section("Installation media") {
                if shelf.items.isEmpty {
                    Text("No installation media").foregroundStyle(.secondary)
                }
                ForEach(shelf.items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(.headline)
                        Text("ARM64 · \(formattedBytes(Int64(item.bytes)))")
                            .foregroundStyle(.secondary).font(.subheadline)
                        if let filesystem = item.filesystem {
                            Text(filesystem).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Remove", role: .destructive) { removeCandidate = item }
                            .disabled(shelf.busy)
                    }
                    .contextMenu {
                        if let diagnostics = item.diagnostics, let hash = item.computedSHA256 {
                            ShareLink(item: "\(diagnostics)\nSHA-256: \(hash)") {
                                Label("Share Media Diagnostics", systemImage: "doc.text")
                            }
                        }
                        Button("Remove Stored ISO", role: .destructive) { removeCandidate = item }
                            .disabled(shelf.busy)
                    }
                }
            }
        }
        .navigationTitle("Downloads")
        .confirmationDialog("Remove the stored ISO?", isPresented: Binding(
            get: { removeCandidate != nil }, set: { if !$0 { removeCandidate = nil } }
        ), presenting: removeCandidate) { item in
            Button("Remove", role: .destructive) {
                removeCandidate = nil
                shelf.remove(item)
            }
        } message: { item in
            Text("This removes the app’s stored copy of \(item.name).")
        }
        .confirmationDialog("Discard this downloaded ISO?", isPresented: Binding(
            get: { discard != nil }, set: { if !$0 { discard = nil } }
        ), presenting: discard) { item in
            Button("Discard ISO", role: .destructive) {
                if shelf.completedISO == item.url { shelf.cancel() }
                else { shelf.discardRecovered(item.url) }
                discard = nil
            }
        } message: { _ in
            Text("This removes the retained download from the app.")
        }
        .task { shelf.open() }
        .documentPicker($pickerRequest) { _, selection in
            shelf.importISO(selection)
        }
        .sheet(isPresented: $showDownloadForm) {
            DownloadForm { address in
                try shelf.start(address: address)
            }
        }
        .alert("Windows Installation Media", isPresented: Binding(
            get: { shelf.error != nil }, set: { if !$0 { shelf.error = nil } }
        )) {
            Button("OK", role: .cancel) { shelf.error = nil }
        } message: {
            Text(shelf.error ?? "")
        }
    }
}

private struct ISOExport: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct DownloadStatusView: View {
    let shelf: MediaShelf
    let job: WindowsDownload
    let export: (URL) -> Void
    let discard: (URL) -> Void

    var body: some View {
        switch job.phase {
        case .transferring:
            if shelf.expectedBytes > 0 {
                ProgressView(value: min(1, Double(shelf.writtenBytes) / Double(shelf.expectedBytes)))
                LabeledContent("Remaining", value: formattedBytes(max(0, shelf.expectedBytes - shelf.writtenBytes)))
            } else {
                ProgressView("Downloading ISO…")
                LabeledContent("Downloaded", value: formattedBytes(shelf.writtenBytes))
            }
            if shelf.speed > 0 { LabeledContent("Speed", value: "\(formattedBytes(Int64(shelf.speed)))/s") }
            Button("Pause", systemImage: "pause") { shelf.pause() }
                .disabled(shelf.restoring)
        case .pausing:
            ProgressView("Pausing download…")
        case .paused, .failed:
            if let failure = job.failure {
                Text(failure).foregroundStyle(.secondary).textSelection(.enabled)
            } else {
                Text("Paused")
            }
            if let file = shelf.completedISO {
                Button("Revalidate ISO", systemImage: "checkmark.shield") {
                    do { try shelf.revalidate() }
                    catch { shelf.error = error.localizedDescription }
                }
                .disabled(shelf.restoring)
                Button("Export ISO", systemImage: "square.and.arrow.up") { export(file) }
                if let failure = job.failure {
                    ShareLink(item: failure) { Label("Share Validation Details", systemImage: "doc.text") }
                }
                Button("Discard ISO", role: .destructive) { discard(file) }
                    .disabled(shelf.restoring)
            } else {
                Button(job.resumeData == nil ? "Restart Download" : "Resume Download", systemImage: "play") { shelf.resume() }
                    .disabled(shelf.restoring)
            }
        case .verifying:
            if let fraction = shelf.verificationFraction, fraction < 1 {
                ProgressView("Reading ISO…", value: fraction)
            } else {
                ProgressView("Validating Windows ARM64 installation media…")
            }
        }
        if job.phase != .verifying && shelf.completedISO == nil {
            Button("Cancel Download", role: .destructive) { shelf.cancel() }
                .disabled(shelf.restoring)
        }
    }
}

private struct DownloadForm: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var error: String?
    let onStart: (String) throws -> Void

    init(onStart: @escaping (String) throws -> Void) {
        self.onStart = onStart
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Direct HTTPS ISO link", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Download Windows ISO")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Download") {
                        do {
                            try onStart(address)
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                    .disabled(address.isEmpty)
                }
            }
        }
    }
}

private func formattedBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct JITSettingsView: View {
    @ObservedObject var vm: VMViewModel
    @State private var pickerRequest: DocumentPickerRequest?
    @State private var checkingPairing = false
    @State private var pairingStatus: String?

    var body: some View {
        Form {
            JITStatusSection(vm: vm)
            Section("Setup") {
                Text("Sign with a profile that allows debugging and enable Developer Mode where required. Complete pairing in your authorized debugger. Select and start a VM before enabling JIT so the app can request that machine’s cache and RAM.")
                Text("On a paired Mac, the existing LLDB launcher can attach using the installed bundle identifier.")
                Toggle("Open guest sign-in links in Safari", isOn: Binding(
                    get: { vm.useSafariForOAuth },
                    set: { if $0 != vm.useSafariForOAuth { vm.toggleOAuthBrowserMode() } }
                ))
            }
            Section("Pairing files") {
                Button("Check Pairing File", systemImage: "doc.badge.gearshape") {
                    pickerRequest = DocumentPickerRequest(kind: .pairing)
                }
                .disabled(checkingPairing)
                if checkingPairing { ProgressView("Reading pairing file…") }
                if let pairingStatus { Text(pairingStatus).foregroundStyle(.secondary) }
            }
            ImportInboxSection(kinds: [.pairing], disabled: checkingPairing) { checkPairing(ImportSelection($0.url)) }
        }
        .navigationTitle("Settings")
        .documentPicker($pickerRequest) { _, selection in checkPairing(selection) }
    }

    private func checkPairing(_ selection: ImportSelection) {
        guard !checkingPairing else { return }
        checkingPairing = true
        pairingStatus = nil
        Task {
            defer { checkingPairing = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try VMFiles.withFileAccess(selection, kind: .pairing, perform: PairingFile.validate)
                }.value
                pairingStatus = "Pairing file format verified. Use the original file in your authorized debugger to pair."
            } catch let error as VMError {
                pairingStatus = error.localizedDescription
            } catch {
                pairingStatus = "Could not read the pairing file. Check that it is available in Files."
            }
        }
    }
}

struct JITStatusSection: View {
    @ObservedObject var vm: VMViewModel

    var body: some View {
        Section("JIT") {
            Label(vm.jitReadiness.title,
                  systemImage: vm.jitReadiness == .usable ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(vm.jitReadiness == .usable ? Color.green : Color.orange)
            Text(vm.jitStatusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !vm.isJITLive {
                Button("Open StikDebug", systemImage: "bolt") { vm.requestStikDebugJIT() }
                Button("Check JIT Readiness", systemImage: "arrow.clockwise") { vm.onAppBecameActive() }
            }
        }
    }
}

struct DiagnosticsView: View {
    @ObservedObject var vm: VMViewModel

    private let snapshot = URL.documentsDirectory.appendingPathComponent("boot_status.txt")

    var body: some View {
        List {
            Section("Device") {
                LabeledContent("iOS / iPadOS", value: UIDevice.current.systemVersion)
                LabeledContent("Physical memory", value: "\(ProcessInfo.processInfo.physicalMemory >> 20) MiB")
                LabeledContent("Estimated process headroom", value: "\(vm.availableMemoryMB) MiB")
            }
            Section("Document import") {
                let events = ImportDiagnostics.shared.events
                if let event = events.last {
                    Text(event).font(.caption).textSelection(.enabled)
                    ShareLink(item: events.joined(separator: "\n")) {
                        Label("Export Picker Diagnostics", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Text("No picker events in this session.").foregroundStyle(.secondary)
                }
            }
            Section("Engine") {
                Text(vm.vmStatusText)
                Text(vm.jitStatusText)
                if FileManager.default.fileExists(atPath: snapshot.path) {
                    ShareLink(item: snapshot) { Label("Export Diagnostics", systemImage: "square.and.arrow.up") }
                }
            }
        }
        .navigationTitle("Diagnostics")
        .task { WinIOSBridge.shared.captureDiagnostics() }
        .refreshable { WinIOSBridge.shared.captureDiagnostics() }
    }
}
