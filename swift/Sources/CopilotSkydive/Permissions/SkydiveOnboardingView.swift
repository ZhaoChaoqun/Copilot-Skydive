import AppKit
import AVFoundation
import SwiftUI

/// Native Liquid Glass first-launch onboarding & live permissions status view,
/// adapting cleanly to system Light and Dark appearances (`appearance = nil`).
public struct SkydiveOnboardingView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject public var coordinator: PermissionOnboardingCoordinator
    public var onDismissWindow: (() -> Void)?

    public init(
        coordinator: PermissionOnboardingCoordinator,
        onDismissWindow: (() -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.onDismissWindow = onDismissWindow
    }

    public var body: some View {
        let palette = GlassPalette(colorScheme)
        ZStack {
            LiquidGlassBackground(cornerRadius: 0, clearStyle: false, interactive: true)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                contentView(palette: palette)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(24)
        }
        .frame(width: 520, height: 440)
    }

    @ViewBuilder
    private func contentView(palette: GlassPalette) -> some View {
        switch coordinator.step {
        case .installLocationRequired(let assessment):
            installLocationView(assessment: assessment, palette: palette)
        case .welcome:
            welcomeView(palette: palette)
        case .corePermissions:
            corePermissionsView(palette: palette)
        case .screenRestartPending:
            screenRestartPendingView(palette: palette)
        case .microphone:
            microphoneView(palette: palette)
        case .ready:
            readyView(palette: palette)
        case .verifying:
            verifyingView(palette: palette)
        case .recovery(let missing):
            recoveryView(missing: missing, palette: palette)
        case .running:
            runningStatusView(palette: palette)
        }
    }

    // MARK: - Step 0: Install Location Guard (DMG / App Translocation / Downloads)

    private func installLocationView(
        assessment: InstallLocationAssessment,
        palette: GlassPalette
    ) -> some View {
        let installedReady = coordinator.installedApplicationsCopyPath != nil
        return VStack(alignment: .leading, spacing: 14) {
            headerBadge(systemName: "folder.badge.gearshape", color: palette.accentAmber, palette: palette)

            Text("请先将 Copilot Skydive 移至「应用程序」文件夹")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(palette.primaryText)

            Text(installLocationExplanation(for: assessment))
                .font(.system(size: 13))
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Text(assessment.bundlePath)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(palette.tertiaryText)
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.rowSurfaceFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.controlBorder, lineWidth: 1)
                )

            if let notice = coordinator.installHandoffNotice {
                recoveryCallout(message: notice, palette: palette)
            }

            Spacer()

            HStack(spacing: 8) {
                Button("在 Finder 中显示") {
                    let url = URL(fileURLWithPath: assessment.bundlePath)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .buttonStyle(.bordered)

                Button("打开「应用程序」") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
                }
                .buttonStyle(.bordered)

                Spacer()

                if installedReady {
                    Button("从「应用程序」重新打开") {
                        _ = coordinator.relaunchFromInstalledApplicationsCopy()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("从「应用程序」重新打开") {
                        _ = coordinator.relaunchFromInstalledApplicationsCopy()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private func verifyingView(palette: GlassPalette) -> some View {
        VStack(alignment: .center, spacing: 14) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text("正在验证屏幕录制权限…")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(palette.primaryText)
            Text("正在确认系统屏幕录制授权有效，验证通过后将自动进入 Copilot Skydive。")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func installLocationExplanation(for assessment: InstallLocationAssessment) -> String {
        if assessment.isAppTranslocated {
            return "检测到当前正在 macOS App Translocation 临时沙盒路径中运行。请先退出并将应用拖入「应用程序（/Applications）」文件夹后再重新打开，否则系统授权会在重启后失效。"
        }
        if assessment.isReadOnlyVolumeOrDMG {
            return "检测到当前正在磁盘映像（DMG）或只读卷中运行。请先将 Copilot Skydive.app 拖入「应用程序（/Applications）」文件夹后再打开，以保证 macOS 权限稳定生效。"
        }
        return "为避免 macOS 权限在更新或重启后失效，请先将 Copilot Skydive.app 移动到「应用程序（/Applications）」或「~/Applications」文件夹后再完成授权。"
    }

    // MARK: - Step 1: Welcome

    private func welcomeView(palette: GlassPalette) -> some View {
        VStack(alignment: .center, spacing: 16) {
            Spacer()

            appIconView
                .frame(width: 72, height: 72)

            Text("欢迎使用 Copilot Skydive")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(palette.primaryText)

            Text("原生 macOS 视觉协作助手——静默悬浮、随时以语音或文字协同操作屏幕。接下来只需完成两项核心系统授权。")
                .font(.system(size: 13.5))
                .foregroundStyle(palette.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 390)

            Spacer()

            Button("开始设置") {
                coordinator.beginSetup()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Step 2: Core Permissions (Twin-Row Card)

    private func corePermissionsView(palette: GlassPalette) -> some View {
        let highlighted = coordinator.highlightedCorePermission
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("在系统设置中开启两项核心权限")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(palette.primaryText)

                Text(coreEraSubtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 10) {
                permissionCardRow(
                    kind: .screenRecording,
                    title: "屏幕录制",
                    subtitle: "让 Copilot Skydive 在工作时看见你的屏幕",
                    icon: "rectangle.dashed.badge.record",
                    isGranted: coordinator.permissions.screenRecording && coordinator.screenCaptureVerified,
                    isPendingVerification: coordinator.isVerifyingScreenCapture,
                    needsRestart: coordinator.permissions.screenRecording
                        && !coordinator.screenCaptureVerified
                        && !coordinator.isVerifyingScreenCapture,
                    isHighlighted: highlighted == .screenRecording,
                    palette: palette,
                    primaryAction: {
                        if coordinator.permissions.screenRecording && !coordinator.screenCaptureVerified {
                            _ = coordinator.requestScreenPermissionRelaunch()
                        } else {
                            coordinator.openSystemSettings(for: .screenRecording)
                        }
                    }
                )

                permissionCardRow(
                    kind: .accessibility,
                    title: "辅助功能",
                    subtitle: "让 Copilot Skydive 按你的要求点击和输入",
                    icon: "hand.point.up.left.fill",
                    isGranted: coordinator.permissions.accessibility,
                    isPendingVerification: false,
                    needsRestart: false,
                    isHighlighted: highlighted == .accessibility,
                    palette: palette,
                    primaryAction: {
                        coordinator.openSystemSettings(for: .accessibility)
                    }
                )
            }

            if let message = coordinator.screenCaptureRecoveryMessage {
                recoveryCallout(message: message, palette: palette)
            }

            Spacer()

            HStack(spacing: 8) {
                if coordinator.didOpenScreenRecordingSettings && !coordinator.screenCaptureVerified {
                    Button("已开启屏幕录制？退出并重新打开") {
                        _ = coordinator.requestScreenPermissionRelaunch()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11.5, weight: .medium))
                } else {
                    Text("两项权限可按任意顺序开启；状态会自动实时更新。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.tertiaryText)
                }
                Spacer()
                Button("刷新状态") {
                    coordinator.refreshPermissionsNow()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var coreEraSubtitle: String {
        switch coordinator.macOSEra {
        case .autonomousControl273Plus:
            return "点击「前往授权」打开系统设置，在 Recently Requested 或权限列表中开启 Copilot Skydive。"
        case .deviceControl270To272:
            return "在「设备控制与数据访问」中允许屏幕录制与辅助功能；建议先开启屏幕录制。"
        case .legacy15To26:
            return "在「隐私与安全性」中允许屏幕录制与辅助功能；建议先开启屏幕录制（可能需要重启一次）。"
        }
    }

    // MARK: - Step 2b: Screen Recording Restart Pending

    private func screenRestartPendingView(palette: GlassPalette) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            headerBadge(systemName: "arrow.clockwise.circle.fill", color: palette.accentBlue, palette: palette)

            Text("需要重新打开 Copilot Skydive 以生效")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(palette.primaryText)

            Text("macOS 要求在首次开启「屏幕录制」后重新启动应用。点击下方按钮后将自动退出并重新打开，并继续当前的设置进度。")
                .font(.system(size: 13))
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Spacer()

            HStack(spacing: 10) {
                Button("返回检查权限") {
                    coordinator.returnToCorePermissionsFromRestartPrompt()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("退出并重新打开") {
                    _ = coordinator.requestScreenPermissionRelaunch()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: - Step 3: Microphone (Optional — Text-Only Skip Supported)

    private func microphoneView(palette: GlassPalette) -> some View {
        let isDenied = (coordinator.microphoneAuthStatus == .denied || coordinator.microphoneAuthStatus == .restricted)
        return VStack(alignment: .leading, spacing: 16) {
            headerBadge(systemName: "mic.fill", color: palette.accentViolet, palette: palette)

            Text("允许访问麦克风以使用语音控制")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(palette.primaryText)

            Text(
                isDenied
                    ? "系统当前已拒绝麦克风权限。请前往系统设置「麦克风」中为 Copilot Skydive 开启权限，或先以纯文字模式使用。"
                    : "授权后即可通过快捷键随时开启实时语音交互；音频仅在你主动开启语音时采集。"
            )
            .font(.system(size: 13))
            .foregroundStyle(palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)

            Spacer()

            HStack(spacing: 10) {
                Button("暂不使用语音（仅文字模式）") {
                    coordinator.skipMicrophoneForTextOnly()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button(isDenied ? "前往系统设置" : "允许访问麦克风") {
                    Task {
                        await coordinator.requestMicrophonePermission()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: - Step 4: Ready

    private func readyView(palette: GlassPalette) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            headerBadge(systemName: "checkmark.seal.fill", color: palette.accentGreen, palette: palette)

            Text("Copilot Skydive 已就绪")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(palette.primaryText)

            Text(
                coordinator.permissions.canUseVoice
                    ? "所有必要权限已就绪，随时用语音或文字唤醒 Copilot Skydive。"
                    : "桌面控制权限已就绪（当前为仅文字模式，后续可随时在菜单栏「权限设置…」开启麦克风）。"
            )
            .font(.system(size: 13))
            .foregroundStyle(palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                shortcutRow(
                    key: coordinator.voiceHotkeyDisplayLabel,
                    description: coordinator.permissions.canUseVoice ? "开启 / 停止实时语音控制" : "语音控制快捷键（开启麦克风后可用）",
                    palette: palette
                )
                shortcutRow(
                    key: "⌥K",
                    description: "快速键入文字指令",
                    palette: palette
                )
                shortcutRow(
                    key: "双击 Esc",
                    description: "随时立即中断当前任务并收回控制权",
                    palette: palette
                )
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.rowSurfaceFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.controlBorder, lineWidth: 1)
            )

            Spacer()

            HStack {
                Spacer()
                Button("开始使用") {
                    coordinator.completeOnboarding()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: - Recovery

    private func recoveryView(missing: Set<PermissionKind>, palette: GlassPalette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBadge(systemName: "exclamationmark.triangle.fill", color: palette.accentAmber, palette: palette)

            Text("需要重新确认系统权限")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(palette.primaryText)

            if let message = coordinator.screenCaptureRecoveryMessage {
                recoveryCallout(message: message, palette: palette)
            } else {
                Text("检测到核心桌面权限已被关闭或失效，已安全暂停当前任务。重新授权后即可继续使用。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 10) {
                if missing.contains(.screenRecording) || !coordinator.screenCaptureVerified {
                    permissionCardRow(
                        kind: .screenRecording,
                        title: "屏幕录制",
                        subtitle: "让 Copilot Skydive 在工作时看见你的屏幕",
                        icon: "rectangle.dashed.badge.record",
                        isGranted: coordinator.permissions.screenRecording && coordinator.screenCaptureVerified,
                        isPendingVerification: coordinator.isVerifyingScreenCapture,
                        needsRestart: false,
                        isHighlighted: true,
                        palette: palette,
                        primaryAction: {
                            coordinator.openSystemSettings(for: .screenRecording)
                        }
                    )
                }

                if missing.contains(.accessibility) || !coordinator.permissions.accessibility {
                    permissionCardRow(
                        kind: .accessibility,
                        title: "辅助功能",
                        subtitle: "让 Copilot Skydive 按你的要求点击和输入",
                        icon: "hand.point.up.left.fill",
                        isGranted: coordinator.permissions.accessibility,
                        isPendingVerification: false,
                        needsRestart: false,
                        isHighlighted: !missing.contains(.screenRecording),
                        palette: palette,
                        primaryAction: {
                            coordinator.openSystemSettings(for: .accessibility)
                        }
                    )
                }
            }

            Spacer()

            HStack(spacing: 10) {
                Button("重新检查") {
                    coordinator.refreshPermissionsNow()
                }
                .buttonStyle(.bordered)

                Spacer()

                if missing.contains(.screenRecording) || !coordinator.screenCaptureVerified {
                    Button("退出并重新打开") {
                        _ = coordinator.requestScreenPermissionRelaunch(manualOverride: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    // MARK: - Live Permissions Status (Opened Manually While Running)

    private func runningStatusView(palette: GlassPalette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("系统权限状态")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(palette.primaryText)

            VStack(spacing: 10) {
                permissionCardRow(
                    kind: .screenRecording,
                    title: "屏幕录制",
                    subtitle: "让 Copilot Skydive 在工作时看见你的屏幕",
                    icon: "rectangle.dashed.badge.record",
                    isGranted: coordinator.permissions.screenRecording,
                    isPendingVerification: coordinator.isVerifyingScreenCapture,
                    needsRestart: false,
                    isHighlighted: false,
                    palette: palette,
                    primaryAction: {
                        coordinator.openSystemSettings(for: .screenRecording)
                    }
                )

                permissionCardRow(
                    kind: .accessibility,
                    title: "辅助功能",
                    subtitle: "让 Copilot Skydive 按你的要求点击和输入",
                    icon: "hand.point.up.left.fill",
                    isGranted: coordinator.permissions.accessibility,
                    isPendingVerification: false,
                    needsRestart: false,
                    isHighlighted: false,
                    palette: palette,
                    primaryAction: {
                        coordinator.openSystemSettings(for: .accessibility)
                    }
                )

                permissionCardRow(
                    kind: .microphone,
                    title: "麦克风",
                    subtitle: "用于实时语音指令输入（可选）",
                    icon: "mic.fill",
                    isGranted: coordinator.permissions.microphone,
                    isPendingVerification: false,
                    needsRestart: false,
                    isHighlighted: false,
                    palette: palette,
                    primaryAction: {
                        Task {
                            await coordinator.requestMicrophonePermission()
                        }
                    }
                )
            }

            Spacer()

            HStack {
                Button("刷新状态") {
                    coordinator.refreshPermissionsNow()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("完成") {
                    onDismissWindow?()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Shared UI Building Blocks

    private var appIconView: some View {
        Group {
            if let icon = NSApp?.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "cursorarrow.motionlines")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.blue)
            }
        }
    }

    private func headerBadge(systemName: String, color: Color, palette: GlassPalette) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(color.opacity(palette.isDark ? 0.20 : 0.14))
                .frame(width: 44, height: 44)
            Image(systemName: systemName)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(color)
        }
    }

    private func permissionCardRow(
        kind: PermissionKind,
        title: String,
        subtitle: String,
        icon: String,
        isGranted: Bool,
        isPendingVerification: Bool,
        needsRestart: Bool,
        isHighlighted: Bool,
        palette: GlassPalette,
        primaryAction: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill((isGranted ? palette.accentGreen : palette.accentBlue).opacity(palette.isDark ? 0.18 : 0.12))
                    .frame(width: 36, height: 36)
                Image(systemName: isGranted ? "checkmark.circle.fill" : icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isGranted ? palette.accentGreen : palette.accentBlue)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryText)
            }

            Spacer(minLength: 8)

            if isGranted {
                Label("已授权", systemImage: "checkmark")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.accentGreen)
            } else if isPendingVerification {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("验证中…")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.secondaryText)
                }
            } else if needsRestart {
                Button("退出并重新打开", action: primaryAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            } else if isHighlighted {
                Button("前往授权", action: primaryAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            } else {
                Button("前往授权", action: primaryAction)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.rowSurfaceFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isHighlighted && !isGranted ? palette.accentBlue.opacity(0.55) : palette.controlBorder,
                    lineWidth: isHighlighted && !isGranted ? 1.3 : 1.0
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("permission-row-\(kind.rawValue)")
    }

    private func recoveryCallout(message: String, palette: GlassPalette) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(palette.accentAmber)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(palette.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(palette.accentAmber.opacity(palette.isDark ? 0.16 : 0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(palette.accentAmber.opacity(0.40), lineWidth: 1)
        )
    }

    private func shortcutRow(key: String, description: String, palette: GlassPalette) -> some View {
        HStack(spacing: 12) {
            Text(key)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.primaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.controlFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.controlBorder, lineWidth: 0.75)
                )
                .frame(minWidth: 82, alignment: .center)

            Text(description)
                .font(.system(size: 12.5))
                .foregroundStyle(palette.secondaryText)

            Spacer()
        }
    }
}
