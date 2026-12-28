import CoreGraphics
import Foundation

/// Canonical event and 31-command model aligned with Skydive (`SkydiveAppEvent`).
public enum SkydiveAppEvent {

    // MARK: - Command & 31 Primitive Kinds

    public struct Command: Equatable, Codable, Sendable {
        public enum Kind: String, CaseIterable, Codable, Hashable, Sendable {
            // Pointer / Mouse (4)
            case move = "move"
            case click = "click"
            case scroll = "scroll"
            case angle = "angle"

            // Keyboard / Text (5)
            case press = "press"
            case hold = "hold"
            case release = "release"
            case text = "text"
            case hotkey = "hotkey"

            // Timing / Review / Control (6)
            case sleep = "sleep"
            case confirm = "confirm"
            case confirmCancel = "confirm.cancel"
            case inspect = "inspect"
            case stop = "stop"
            case hangup = "hangup"

            // Vector & Glass Annotations (10)
            case box = "box"
            case rect = "rect"
            case fill = "fill"
            case line = "line"
            case circle = "circle"
            case arc = "arc"
            case polyline = "polyline"
            case platter = "platter"
            case label = "label"
            case annotationsClear = "annotations.clear"

            // Canvas & Ink (3)
            case canvas = "canvas"
            case canvasList = "canvas.list"
            case ink = "ink"

            // Task Lifecycle (3)
            case taskActivate = "task.activate"
            case taskDismiss = "task.dismiss"
            case taskFinish = "task.finish"

            public var isDrawingKind: Bool {
                switch self {
                case .box, .rect, .fill, .line, .circle, .arc, .polyline, .platter, .label, .annotationsClear:
                    return true
                default:
                    return false
                }
            }

            public var isPointerTargeting: Bool {
                switch self {
                case .move, .click, .scroll, .confirm:
                    return true
                default:
                    return false
                }
            }

            public var isSessionControl: Bool {
                switch self {
                case .stop, .hangup, .taskActivate, .taskDismiss, .taskFinish:
                    return true
                default:
                    return false
                }
            }
        }

        public let kind: Kind
        public let rawLine: String?
        public let point: Point?
        public let secondaryPoint: Point?
        public let points: [Point]?
        public let placement: Placement?
        public let style: Style?
        public let button: MouseButton?
        public let clickCount: Int?
        public let moveSpeed: MoveSpeed?
        public let scrollDY: Int?
        public let scrollDX: Int?
        public let angleDegrees: Double?
        public let keyToken: String?
        public let text: String?
        public let hotkeyName: String?
        public let durationMs: Double?
        public let hardSleep: Bool
        public let ink: Ink?
        public let canvasOperation: CanvasOperation?
        public let taskID: String?

        public init(
            kind: Kind,
            rawLine: String? = nil,
            point: Point? = nil,
            secondaryPoint: Point? = nil,
            points: [Point]? = nil,
            placement: Placement? = nil,
            style: Style? = nil,
            button: MouseButton? = nil,
            clickCount: Int? = nil,
            moveSpeed: MoveSpeed? = nil,
            scrollDY: Int? = nil,
            scrollDX: Int? = nil,
            angleDegrees: Double? = nil,
            keyToken: String? = nil,
            text: String? = nil,
            hotkeyName: String? = nil,
            durationMs: Double? = nil,
            hardSleep: Bool = false,
            ink: Ink? = nil,
            canvasOperation: CanvasOperation? = nil,
            taskID: String? = nil
        ) {
            self.kind = kind
            self.rawLine = rawLine
            self.point = point
            self.secondaryPoint = secondaryPoint
            self.points = points
            self.placement = placement
            self.style = style
            self.button = button
            self.clickCount = clickCount
            self.moveSpeed = moveSpeed
            self.scrollDY = scrollDY
            self.scrollDX = scrollDX
            self.angleDegrees = angleDegrees
            self.keyToken = keyToken
            self.text = text
            self.hotkeyName = hotkeyName
            self.durationMs = durationMs
            self.hardSleep = hardSleep
            self.ink = ink
            self.canvasOperation = canvasOperation
            self.taskID = taskID
        }

        public func withPoint(_ newPoint: Point?) -> Command {
            Command(
                kind: kind,
                rawLine: rawLine,
                point: newPoint,
                secondaryPoint: secondaryPoint,
                points: points,
                placement: placement,
                style: style,
                button: button,
                clickCount: clickCount,
                moveSpeed: moveSpeed,
                scrollDY: scrollDY,
                scrollDX: scrollDX,
                angleDegrees: angleDegrees,
                keyToken: keyToken,
                text: text,
                hotkeyName: hotkeyName,
                durationMs: durationMs,
                hardSleep: hardSleep,
                ink: ink,
                canvasOperation: canvasOperation,
                taskID: taskID
            )
        }
    }

    // MARK: - Pointer & Motion Primitives

    public enum MouseButton: String, CaseIterable, Codable, Hashable, Sendable {
        case left
        case right
        case middle

        public static func parse(_ raw: String) -> MouseButton? {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "left": return .left
            case "right": return .right
            case "middle": return .middle
            default: return nil
            }
        }
    }

    public enum CursorSpeedPreset: String, CaseIterable, Codable, Hashable, Sendable {
        case fast
        case balanced
        case deliberate

        public static let userDefaultsKey = "com.copilot.skydive.cursorSpeedPreset"
        /// Unheld moves faster than 6000 desktop pt/s snap instantaneously (0ms).
        public static let immediateSpeedThresholdPtPerSec: Double = 6000.0
        /// Distance reference (pt) for logarithmic preset timing: `(600 / rate) * log2(1 + distance / 600)`.
        public static let logCalibrationDistancePt: Double = 600.0
        public static let minPresetDurationSeconds: Double = 0.04
        public static let maxPresetDurationSeconds: Double = 1.5
        public static let minExplicitDurationSeconds: Double = 0.016
        public static let maxExplicitDurationSeconds: Double = 10.0

        /// Reference desktop points per second calibrated at 600 points for logarithmic pointer motion.
        public var referencePointsPerSecond: Double? {
            switch self {
            case .fast: return nil
            case .balanced: return 1200.0
            case .deliberate: return 650.0
            }
        }

        /// Alias matching menu & timing helpers (`nil` for instant `.fast`).
        public var calibratedRatePtPerSec: Double? {
            referencePointsPerSecond
        }

        public var menuTitle: String {
            switch self {
            case .fast: return "极速 Fast (瞬移)"
            case .balanced: return "均衡 Balanced (1200 pt/s)"
            case .deliberate: return "沉稳 Deliberate (650 pt/s)"
            }
        }

        public static func loadSaved(defaults: UserDefaults = .standard) -> CursorSpeedPreset {
            guard let raw = defaults.string(forKey: userDefaultsKey),
                  let preset = CursorSpeedPreset(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                return .fast
            }
            return preset
        }

        public func save(defaults: UserDefaults = .standard) {
            defaults.set(rawValue, forKey: Self.userDefaultsKey)
        }
    }

    public enum MoveSpeed: Equatable, Codable, Hashable, Sendable {
        case preset(CursorSpeedPreset)
        case pointsPerSecond(Double)
    }

    // MARK: - Geometry, Placement & Style

    public struct Point: Equatable, Codable, Hashable, Sendable {
        public let x: Double
        public let y: Double
        public let relativeX: Bool
        public let relativeY: Bool

        public var isAbsolute: Bool { !relativeX && !relativeY }

        public init(x: Double, y: Double, relativeX: Bool = false, relativeY: Bool = false) {
            self.x = x
            self.y = y
            self.relativeX = relativeX
            self.relativeY = relativeY
        }

        public func toCoordinateSpec() -> CoordinateSpec {
            let xv: CoordinateValue = relativeX ? .relative(x) : .pixel(x)
            let yv: CoordinateValue = relativeY ? .relative(y) : .pixel(y)
            return CoordinateSpec(x: xv, y: yv)
        }
    }

    public struct Placement: Equatable, Codable, Hashable, Sendable {
        public let id: String?
        public let canvasID: String?
        public let title: String?
        public let x1: Double?
        public let y1: Double?
        public let x2: Double?
        public let y2: Double?
        public let centerX: Double?
        public let centerY: Double?
        public let radius: Double?
        public let startAngle: Double?
        public let endAngle: Double?
        public let trackFace: Bool

        public init(
            id: String? = nil,
            canvasID: String? = nil,
            title: String? = nil,
            x1: Double? = nil,
            y1: Double? = nil,
            x2: Double? = nil,
            y2: Double? = nil,
            centerX: Double? = nil,
            centerY: Double? = nil,
            radius: Double? = nil,
            startAngle: Double? = nil,
            endAngle: Double? = nil,
            trackFace: Bool = false
        ) {
            self.id = id
            self.canvasID = canvasID
            self.title = title
            self.x1 = x1
            self.y1 = y1
            self.x2 = x2
            self.y2 = y2
            self.centerX = centerX
            self.centerY = centerY
            self.radius = radius
            self.startAngle = startAngle
            self.endAngle = endAngle
            self.trackFace = trackFace
        }

        private enum CodingKeys: String, CodingKey {
            case id, canvasID, title, x1, y1, x2, y2, centerX, centerY, radius, startAngle, endAngle, trackFace
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                id: try c.decodeIfPresent(String.self, forKey: .id),
                canvasID: try c.decodeIfPresent(String.self, forKey: .canvasID),
                title: try c.decodeIfPresent(String.self, forKey: .title),
                x1: try c.decodeIfPresent(Double.self, forKey: .x1),
                y1: try c.decodeIfPresent(Double.self, forKey: .y1),
                x2: try c.decodeIfPresent(Double.self, forKey: .x2),
                y2: try c.decodeIfPresent(Double.self, forKey: .y2),
                centerX: try c.decodeIfPresent(Double.self, forKey: .centerX),
                centerY: try c.decodeIfPresent(Double.self, forKey: .centerY),
                radius: try c.decodeIfPresent(Double.self, forKey: .radius),
                startAngle: try c.decodeIfPresent(Double.self, forKey: .startAngle),
                endAngle: try c.decodeIfPresent(Double.self, forKey: .endAngle),
                trackFace: try c.decodeIfPresent(Bool.self, forKey: .trackFace) ?? false
            )
        }
    }

    public struct Style: Equatable, Codable, Hashable, Sendable {
        public let color: String?
        public let fillColor: String?
        public let strokeColor: String?
        public let tintColor: String?
        public let width: Double?
        public let cornerRadius: Double?
        public let textStyle: LabelFontStyle?
        public let fontSize: Double?
        public let fontName: String?
        public let emphasized: Bool

        public init(
            color: String? = nil,
            fillColor: String? = nil,
            strokeColor: String? = nil,
            tintColor: String? = nil,
            width: Double? = nil,
            cornerRadius: Double? = nil,
            textStyle: LabelFontStyle? = nil,
            fontSize: Double? = nil,
            fontName: String? = nil,
            emphasized: Bool = false
        ) {
            self.color = color
            self.fillColor = fillColor
            self.strokeColor = strokeColor
            self.tintColor = tintColor
            self.width = width
            self.cornerRadius = cornerRadius
            self.textStyle = textStyle
            self.fontSize = fontSize
            self.fontName = fontName
            self.emphasized = emphasized
        }
    }

    // MARK: - Canvas Operations

    public enum CanvasOperation: String, CaseIterable, Codable, Hashable, Sendable {
        case open
        case close
        case focus
        case clear
        case move
        case resize
        case rename
    }

    // MARK: - Ink Primitives (11 Tools + Gestures)

    public struct Ink: Equatable, Codable, Hashable, Sendable {
        public enum Tool: String, CaseIterable, Codable, Hashable, Sendable {
            case pen
            case pen2
            case pen3
            case pen4
            case pen5
            case pen6
            case pen7
            case bg
            case eraser
            case selection
            case text1

            public var isPen: Bool {
                switch self {
                case .pen, .pen2, .pen3, .pen4, .pen5, .pen6, .pen7:
                    return true
                default:
                    return false
                }
            }
        }

        public enum Gesture: String, CaseIterable, Codable, Hashable, Sendable {
            case stroke
            case hold
            case lift
            case move
            case down
            case up
            case on
            case off
            case copy
            case cut
            case paste
            case text
        }

        public let tool: Tool
        public let gesture: Gesture
        public let color: String?
        public let size: Double?
        public let speed: Double?
        public let points: [Point]
        public let text: String?
        public let instant: Bool
        public let id: String?
        public let trackFace: Bool

        public init(
            tool: Tool,
            gesture: Gesture,
            color: String? = nil,
            size: Double? = nil,
            speed: Double? = nil,
            points: [Point] = [],
            text: String? = nil,
            instant: Bool = false,
            id: String? = nil,
            trackFace: Bool = false
        ) {
            self.tool = tool
            self.gesture = gesture
            self.color = color
            self.size = size
            self.speed = speed
            self.points = points
            self.text = text
            self.instant = instant
            let trimmedID = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.id = (trimmedID?.isEmpty == false) ? trimmedID : nil
            self.trackFace = trackFace
        }

        private enum CodingKeys: String, CodingKey {
            case tool, gesture, color, size, speed, points, text, instant, id, trackFace
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                tool: try c.decode(Tool.self, forKey: .tool),
                gesture: try c.decode(Gesture.self, forKey: .gesture),
                color: try c.decodeIfPresent(String.self, forKey: .color),
                size: try c.decodeIfPresent(Double.self, forKey: .size),
                speed: try c.decodeIfPresent(Double.self, forKey: .speed),
                points: try c.decodeIfPresent([Point].self, forKey: .points) ?? [],
                text: try c.decodeIfPresent(String.self, forKey: .text),
                instant: try c.decodeIfPresent(Bool.self, forKey: .instant) ?? false,
                id: try c.decodeIfPresent(String.self, forKey: .id),
                trackFace: try c.decodeIfPresent(Bool.self, forKey: .trackFace) ?? false
            )
        }
    }

    // MARK: - Streaming / Telemetry / Safety Events

    public enum Update: String, CaseIterable, Codable, Hashable, Sendable {
        case begin
        case delta
        case ready
        case cancelled
    }

    public enum SafetyOutcome: String, CaseIterable, Codable, Hashable, Sendable {
        case allowed
        case blocked
        case unavailable
    }

    public struct FrameTelemetry: Equatable, Codable, Sendable {
        public let monotonicSeconds: Double
        public let frameTimestampSeconds: Double
        public let roundTripSeconds: Double?
        public let pictureWidth: Int
        public let pictureHeight: Int
        public let displayPointsPerPixel: Double

        public init(
            monotonicSeconds: Double,
            frameTimestampSeconds: Double,
            roundTripSeconds: Double? = nil,
            pictureWidth: Int,
            pictureHeight: Int,
            displayPointsPerPixel: Double
        ) {
            self.monotonicSeconds = monotonicSeconds
            self.frameTimestampSeconds = frameTimestampSeconds
            self.roundTripSeconds = roundTripSeconds
            self.pictureWidth = pictureWidth
            self.pictureHeight = pictureHeight
            self.displayPointsPerPixel = displayPointsPerPixel
        }
    }

    public struct RejectedReply: Equatable, Codable, Sendable {
        public let rawText: String
        public let reason: String

        public init(rawText: String, reason: String) {
            self.rawText = rawText
            self.reason = reason
        }
    }
}

public typealias CursorSpeedPreset = SkydiveAppEvent.CursorSpeedPreset
