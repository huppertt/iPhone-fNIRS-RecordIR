import SwiftUI
import UIKit

struct ProfileTransferView: View {
    let profile: ParticipantProfile
    let recordings: [RecordingSession]
    let sessions: [ParticipantSession]
    @ObservedObject var transfer: LocalProfileTransfer
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var acknowledged = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    AppHeader()
                    ProfileNameLabel(name: profile.name, profileID: profile.id).font(.title2.bold())
                    Text("Transfer Data to Local Computer").font(.title.bold())
                    Text("Only this profile's saved recordings, raw files, cognitive results, summaries, and session details are included. Original data stays on this iPhone.")
                    instructions
                    Label("Unencrypted transfer", systemImage: "exclamationmark.shield")
                        .font(.headline).foregroundStyle(AppPalette.warning)
                    Text("The download page and ZIP are NOT encrypted. Someone monitoring the network could read your data or access code. Use only a trusted private network, never public or shared Wi-Fi. An access code restricts access but does not encrypt anything.")
                    if !transfer.running && !transfer.preparing {
                        Toggle("I am on trusted private Wi-Fi and accept transferring this profile's data without encryption.", isOn: $acknowledged)
                        Button {
                            do {
                                let snapshot = try ProfileDataSnapshot(
                                    profile: profile, sessions: sessions, recordings: recordings
                                )
                                transfer.start(snapshot: snapshot)
                            } catch { transfer.errorMessage = error.localizedDescription }
                        } label: {
                            Label("Prepare Transfer", systemImage: "wifi")
                                .frame(maxWidth: .infinity).padding()
                        }
                        .buttonStyle(PrimaryActionStyle())
                        .disabled(!acknowledged || !transfer.wifiAvailable)
                    }
                    if !transfer.wifiAvailable {
                        Label("This only works when the iPhone is connected to a local Wi-Fi network. Cellular data and a USB cable are not sufficient.", systemImage: "wifi.slash")
                            .foregroundStyle(AppPalette.warning)
                    }
                    if transfer.preparing {
                        ProgressView("Preparing this profile's files…")
                    }
                    if let address = transfer.address {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Type this exact address into the COMPUTER'S browser address bar:").font(.headline)
                            Text(address).font(.title3.monospaced().bold()).textSelection(.enabled)
                            Text("Include http:// and the number after the colon. Do not enter it into a search box, and do not change it to https://.")
                                .font(.subheadline)
                            Text("Temporary access code").font(.headline)
                            Text(transfer.accessCode).font(.body.monospaced()).textSelection(.enabled)
                            Button("Copy access code") { UIPasteboard.general.string = transfer.accessCode }
                            Text("Enter all 8 digits on the computer's download page, including any leading zero. The temporary code protects against guessing, not network eavesdropping.")
                                .font(.caption)
                            if let expires = transfer.expiresAt {
                                Text("Expires at \(expires.formatted(date: .omitted, time: .shortened)) (10 minutes).")
                            }
                        }
                        .padding().background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
                    }
                    if !transfer.missingFiles.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("\(transfer.missingFiles.count) referenced raw files are missing", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(AppPalette.warning)
                            Text("The ZIP includes all available files and saved results. Its manifest.json lists the missing paths; it is not a complete raw-data backup.")
                        }
                    }
                    Text(transfer.status).font(.subheadline).accessibilityAddTraits(.updatesFrequently)
                    if transfer.running || transfer.preparing {
                        Button("End Transfer", role: .destructive) { transfer.stop() }
                            .font(.headline).frame(maxWidth: .infinity).padding()
                    }
                    if let error = transfer.errorMessage {
                        Text(error).foregroundStyle(AppPalette.warning)
                    }
                    Text("No computer installation or internet server is needed. The phone temporarily hosts the page on your local network. Stop the transfer when finished.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding()
            }
            .background(AppPalette.background)
            .navigationTitle("Local Wi-Fi Transfer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { transfer.stop(); dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(transfer.preparing || transfer.running)
        .onDisappear {
            transfer.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: transfer.running || transfer.preparing) { _, active in
            UIApplication.shared.isIdleTimerDisabled = active
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                transfer.stop(message: "Transfer ended because fNIIRS RecordIR moved to the background. Keep the app open and start again.")
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How to download on your Mac or Windows PC").font(.headline)
            Text("1. Connect the iPhone AND computer to the same local Wi-Fi network, such as your home Wi-Fi. A computer on the same home router by Ethernet may also work.")
            Text("2. Avoid guest, hotel, school, or corporate Wi-Fi. These networks often block devices from talking to each other, even when their network names match. VPNs may also block the connection.")
            Text("3. Tap Prepare Transfer below. If iOS asks, allow Local Network access. Keep this app open and the iPhone unlocked until the download finishes.")
            Text("4. On your COMPUTER, open Safari, Chrome, Edge, or Firefox. Type the address shown below into the address bar at the TOP of the browser and press Return/Enter.")
            Text("5. Enter the access code shown on this phone, then click Download Data ZIP. Choose a folder if asked; otherwise look in Downloads. The app cannot force a Save dialog.")
            Text("6. Confirm the ZIP downloaded, then tap End Transfer here. Mac: double-click the ZIP. Windows: right-click it and select Extract All.")
            Text("If the page does not open: confirm both devices are on your home Wi-Fi, turn off VPN temporarily if appropriate, allow Local Network in iPhone Settings → Apps → fNIIRS RecordIR, and start a fresh transfer. No cloud fallback is used.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding().background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }
}
