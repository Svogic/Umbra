import SwiftUI
import UIKit

struct BlackCamView: View {
    var onClose: (() -> Void)? = nil
    @StateObject private var camera = BlackCamEngine()
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("bc_autoDim") private var autoDim = true
    @AppStorage("bc_coverMode") private var coverModeRaw = ScreenCoverMode.pureBlack.rawValue
    @State private var savedBrightness: CGFloat = 0.5
    @State private var page = 0 // 0 = Readable Control Menu, 1 = Pure Black Capture Screen
    @State private var now = Date()

    private let clockTimer = Timer.publish(every: 15, on: .main, in: .common).autoconnect()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE, MMM d"
        return f
    }()

    private var coverMode: ScreenCoverMode {
        ScreenCoverMode(rawValue: coverModeRaw) ?? .pureBlack
    }

    private var activeScreen: UIScreen? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.screen
    }

    var body: some View {
        TabView(selection: $page) {
            controlMenuPage
                .tag(0)

            pureBlackCapturePage
                .tag(1)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .ignoresSafeArea()
        .statusBarHidden(page == 1)
        .persistentSystemOverlays(page == 1 ? .hidden : .automatic)
        .background(Color.black.ignoresSafeArea())
        .onReceive(clockTimer) { now = $0 }
        .onAppear {
            if let scr = activeScreen, scr.brightness > 0.02 {
                savedBrightness = scr.brightness
            }
            camera.start()
        }
        .onDisappear {
            restoreBrightness()
            camera.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: page) { _, newPage in
            applyBrightnessForCurrentState(isBlackPage: newPage == 1)
            // Without this the phone locks after 30 s on the dark page and the camera stops.
            UIApplication.shared.isIdleTimerDisabled = (newPage == 1) || camera.isRecording || camera.isIntervalRunning
        }
        .onChange(of: autoDim) { _, _ in
            applyBrightnessForCurrentState(isBlackPage: page == 1)
        }
        .onChange(of: camera.isRecording) { _, rec in
            UIApplication.shared.isIdleTimerDisabled = rec || page == 1 || camera.isIntervalRunning
        }
        .onChange(of: camera.isIntervalRunning) { _, running in
            UIApplication.shared.isIdleTimerDisabled = running || page == 1 || camera.isRecording
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                // Control Center / banners make the app .inactive; only a real background trip should end a clip.
                if phase == .background && camera.isRecording { camera.triggerAction() }
                restoreBrightness()
            } else {
                applyBrightnessForCurrentState(isBlackPage: page == 1)
            }
        }
    }

    // MARK: - Page 0: Readable Control Menu (Full Brightness)

    private var controlMenuPage: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if camera.isRecording {
                    HStack(spacing: 10) {
                        Circle().fill(Color.red).frame(width: 10, height: 10)
                        Text("Recording \(String(format: "%02d:%02d", camera.elapsedSeconds / 60, camera.elapsedSeconds % 60))")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundColor(.white)
                        Spacer()
                        Button("Stop") {
                            camera.triggerAction()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(CU.Palette.record, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(CU.Palette.record.opacity(0.22))
                }

                if camera.isIntervalRunning {
                    HStack(spacing: 10) {
                        Text("Shooting every \(camera.intervalSeconds) s")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundColor(.white)
                        Spacer()
                        Button("Stop") {
                            camera.triggerAction()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(CU.Palette.record, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(CU.Palette.record.opacity(0.22))
                }

                if camera.permissionDenied {
                    CUPermissionCard()
                        .padding(.top, 16)
                } else if let notice = camera.lastNotice {
                    CUToast(message: notice, systemImage: "info.circle")
                        .padding(.top, 10)
                }

                Form {
                    Section {
                        Button {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                page = 1
                            }
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Dark screen")
                                        .font(.headline)
                                        .foregroundColor(.white)
                                    Text(summarySubtitle)
                                        .font(.caption)
                                        .foregroundColor(CU.Palette.textSecondary)
                                    Text("Swipe left to go dark. Swipe right to return.")
                                        .font(.caption2)
                                        .foregroundColor(CU.Palette.textTertiary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    Section {
                        Picker("Mode", selection: $camera.isVideoMode) {
                            Text("Video").tag(true)
                            Text("Photo").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .disabled(camera.isRecording)

                        Picker("Lens", selection: $camera.lens) {
                            ForEach(BlackCamLens.available) { Text($0.rawValue).tag($0) }
                        }
                        .disabled(camera.isRecording)

                        if !camera.isVideoMode {
                            Picker("Photo format", selection: $camera.photoFormat) {
                                ForEach(PhotoFormat.allCases) { Text($0.label).tag($0) }
                            }
                            .disabled(camera.isRecording)

                            Picker("Interval", selection: $camera.intervalSeconds) {
                                Text("Off").tag(0)
                                Text("Every 2 seconds").tag(2)
                                Text("Every 5 seconds").tag(5)
                                Text("Every 10 seconds").tag(10)
                                Text("Every 30 seconds").tag(30)
                            }
                        }

                        if camera.isVideoMode {
                            Picker("Quality", selection: $camera.quality) {
                                ForEach(BlackVideoQuality.allCases) { Text($0.label).tag($0) }
                            }
                            .disabled(camera.isRecording)

                            Toggle("Stabilisation", isOn: $camera.stabilizeVideo)
                                .disabled(camera.isRecording)
                            Toggle("Record audio", isOn: $camera.recordAudio)
                                .disabled(camera.isRecording)
                        }
                    } header: {
                        Text("Capture")
                    } footer: {
                        if !camera.isVideoMode && camera.photoFormat.wantsRaw {
                            Text("RAW saves an uncompressed DNG, about 25 MB each, from the 0.5x or 1x camera. If Photos can't be reached, files go to Files › Umbra › RAW.")
                        }
                    }

                    Section {
                        Picker("Screen style", selection: $coverModeRaw) {
                            ForEach(ScreenCoverMode.allCases) { Text($0.label).tag($0.rawValue) }
                        }
                        Toggle("Dim screen to 0%", isOn: $autoDim)
                        Toggle("Haptics", isOn: $camera.hapticsEnabled)
                    } header: {
                        Text("Screen")
                    } footer: {
                        Text("On the dark screen, tap anywhere to take a photo or start and stop video. One buzz means started, two means stopped. Files save to Photos, or to Files › Umbra if Photos can't be reached. For an even darker screen, turn on Settings › Accessibility › Display & Text Size › Reduce White Point and set it to maximum.")
                    }
                }
                .cuFormStyle()
            }
            .navigationTitle("Umbra")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onClose {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            onClose()
                        } label: {
                            Label("Close", systemImage: "xmark")
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Page 1: 100% Pure Black Capture Screen (Zero Visible Buttons)

    private var pureBlackCapturePage: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    camera.triggerAction()
                }

            if coverMode == .minimalClock {
                VStack(spacing: 4) {
                    Text(timeString(from: now))
                        .font(.system(size: 64, weight: .thin))
                        .monospacedDigit()
                        .foregroundColor(.white.opacity(camera.isRecording ? 0.12 : 0.20))
                    Text(dateString(from: now))
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.white.opacity(camera.isRecording ? 0.08 : 0.14))
                    Spacer()
                }
                .padding(.top, 92)
                .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Brightness Helpers

    private func applyBrightnessForCurrentState(isBlackPage: Bool) {
        guard let scr = activeScreen else { return }
        if isBlackPage && autoDim {
            if scr.brightness > 0.02 { savedBrightness = scr.brightness }
            scr.brightness = 0.0
        } else {
            restoreBrightness()
        }
    }

    private func restoreBrightness() {
        guard autoDim else { return }
        activeScreen?.brightness = max(savedBrightness, 0.35)
    }

    private var summarySubtitle: String {
        if camera.isVideoMode {
            let stab = camera.stabilizeVideo ? "Stabilised" : "Not stabilised"
            return "Video · \(camera.quality.targetWidth == 3840 ? "4K" : "1080p") \(camera.quality.targetFPS)fps · \(camera.lens.rawValue) · \(stab)"
        } else {
            let count = camera.photoCount > 0 ? " · \(camera.photoCount) saved" : ""
            let every = camera.intervalSeconds > 0 ? " · every \(camera.intervalSeconds) s" : ""
            return "12MP \(camera.photoFormat.shortLabel) photo · \(camera.lens.rawValue)\(every)\(count)"
        }
    }

    private func timeString(from date: Date) -> String {
        Self.timeFormatter.string(from: date)
    }

    private func dateString(from date: Date) -> String {
        Self.dateFormatter.string(from: date)
    }
}
