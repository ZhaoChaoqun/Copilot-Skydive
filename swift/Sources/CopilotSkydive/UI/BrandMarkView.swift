import AppKit
import SwiftUI

/// Loads and caches the bundled Copilot Skydive brand icon (`BrandIcon.png` — the glacial
/// Liquid Glass scalloped cloud + 3D white cursor mark) with development-tree fallback.
@MainActor
public enum BrandIconStore {
    private static var cachedMark: NSImage?
    private static var didAttemptLoad = false

    public static func markImage() -> NSImage? {
        if didAttemptLoad { return cachedMark }
        didAttemptLoad = true

        var candidates: [URL] = []
        if let resURL = Bundle.main.url(forResource: "BrandIcon", withExtension: "png") {
            candidates.append(resURL)
        }
        if let projectDir = Bundle.main.object(forInfoDictionaryKey: "CopilotSkydiveProjectDir") as? String,
           !projectDir.isEmpty {
            let root = URL(fileURLWithPath: projectDir)
            candidates.append(root.appendingPathComponent("assets/brand_mark.png"))
            candidates.append(root.appendingPathComponent("assets/brand_icon.png"))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("assets/brand_mark.png"))
        candidates.append(cwd.deletingLastPathComponent().appendingPathComponent("assets/brand_mark.png"))
        candidates.append(cwd.appendingPathComponent("assets/brand_icon.png"))
        candidates.append(cwd.deletingLastPathComponent().appendingPathComponent("assets/brand_icon.png"))

        for url in candidates {
            if FileManager.default.fileExists(atPath: url.path),
               let img = NSImage(contentsOf: url) {
                cachedMark = img
                return img
            }
        }
        return nil
    }
}

/// Unified brand icon view displayed everywhere the Copilot Skydive identity appears
/// (Collapsed floating badge, Expanded composer pill, Answer Platter header, Agent Cursor
/// companion pill, Notes & Permissions windows).
///
/// Renders the glacial Liquid Glass cloud+cursor artwork crisply at any size and adds
/// subtle phase-reactive audio breathing and chromatic halo during active voice/agent phases.
public struct BrandMarkView: View {
    @Environment(\.colorScheme) private var colorScheme

    public var phase: AgentPhase
    public var audioLevel: Float
    public var size: CGFloat
    public var showPhaseRing: Bool

    @State private var pulsePhase: Bool = false

    public init(
        phase: AgentPhase = .idle,
        audioLevel: Float = 0,
        size: CGFloat = 34,
        showPhaseRing: Bool = true
    ) {
        self.phase = phase
        self.audioLevel = audioLevel
        self.size = size
        self.showPhaseRing = showPhaseRing
    }

    private var isActivePhase: Bool {
        switch phase {
        case .listening, .thinking, .working, .responding:
            return true
        case .idle, .composing, .muted:
            return false
        }
    }

    private var clampedAudio: CGFloat {
        CGFloat(min(max(audioLevel, 0), 1.0))
    }

    private var phaseTint: Color {
        let palette = GlassPalette(colorScheme)
        switch phase {
        case .listening:
            return palette.accentCyan
        case .thinking, .working:
            return palette.accentViolet
        case .responding:
            return palette.accentBlue
        case .composing:
            return palette.accentBlue.opacity(0.75)
        case .muted:
            return palette.accentCoral
        case .idle:
            return palette.accentCyan
        }
    }

    private var cornerRadius: CGFloat {
        max(4, size * 0.235)
    }

    public var body: some View {
        let breathingScale: CGFloat = isActivePhase
            ? (1.0 + clampedAudio * 0.065 + (pulsePhase ? 0.025 : 0.0))
            : 1.0

        ZStack {
            // Soft outer phase aura when actively listening / thinking / working
            if showPhaseRing && isActivePhase {
                RoundedRectangle(cornerRadius: cornerRadius + 2, style: .continuous)
                    .stroke(
                        AngularGradient(
                            colors: [
                                phaseTint.opacity(0.85),
                                Color(red: 0.24, green: 0.78, blue: 1.0).opacity(0.65),
                                Color(red: 0.62, green: 0.44, blue: 1.0).opacity(0.75),
                                phaseTint.opacity(0.85)
                            ],
                            center: .center
                        ),
                        lineWidth: max(1.4, size * 0.055)
                    )
                    .frame(width: size + max(3, size * 0.12), height: size + max(3, size * 0.12))
                    .blur(radius: size > 28 ? 1.4 : 0.7)
                    .opacity(0.55 + Double(clampedAudio) * 0.40)
                    .scaleEffect(pulsePhase ? 1.04 : 0.98)
            }

            if let image = BrandIconStore.markImage() {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .saturation(phase == .muted ? 0.25 : 1.04)
                    .opacity(phase == .muted ? 0.76 : 1.0)
                    .scaleEffect(breathingScale)
                    .shadow(
                        color: isActivePhase
                            ? phaseTint.opacity(colorScheme == .dark ? 0.36 : 0.26)
                            : Color.black.opacity(colorScheme == .dark ? 0.28 : 0.12),
                        radius: max(2, size * 0.12),
                        x: 0,
                        y: max(1, size * 0.04)
                    )
            } else {
                // Crisp vector fallback matching the scalloped glass cloud + cursor motif
                FallbackCloudCursorMark(size: size, accent: phaseTint)
                    .scaleEffect(breathingScale)
            }

            // Subtle muted badge slash when muted
            if phase == .muted && size >= 24 {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: max(8, size * 0.26), weight: .bold))
                    .foregroundStyle(Color.white)
                    .padding(max(2.5, size * 0.08))
                    .background(
                        Circle()
                            .fill(GlassPalette(colorScheme).accentCoral)
                            .shadow(color: Color.black.opacity(0.28), radius: 2, x: 0, y: 1)
                    )
                    .offset(x: size * 0.33, y: size * 0.33)
            }
        }
        .frame(width: size, height: size)
        .animation(.easeInOut(duration: 0.18), value: audioLevel)
        .animation(.easeInOut(duration: 0.24), value: phase)
        .onAppear {
            if isActivePhase {
                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                    pulsePhase = true
                }
            }
        }
        .onChange(of: isActivePhase) { _, active in
            if active {
                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                    pulsePhase = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    pulsePhase = false
                }
            }
        }
    }
}

private struct FallbackCloudCursorMark: View {
    let size: CGFloat
    let accent: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.85, green: 0.92, blue: 0.98),
                            Color(red: 0.68, green: 0.83, blue: 0.95)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.8), lineWidth: max(1, size * 0.04))
                )
            Image(systemName: "cursorarrow")
                .font(.system(size: size * 0.48, weight: .bold))
                .foregroundStyle(Color.white)
                .shadow(color: accent.opacity(0.35), radius: 2, x: 0, y: 1)
        }
        .frame(width: size, height: size)
    }
}
