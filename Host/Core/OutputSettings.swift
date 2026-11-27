//
//  OutputSettings.swift
//  Viewfinder
//
//  The shape of the picture sent to the simulator. It is the scene as the
//  phone's camera sees it held upright, so portrait 3:4 matches an iPhone's
//  sensor. Apps crop it further to their session preset, as on a device.
//

import CoreGraphics
import Foundation

enum CanvasAspect: String, CaseIterable, Identifiable, Codable {
    case portrait3x4 = "3:4"
    case portrait9x16 = "9:16"
    case square = "1:1"
    case landscape4x3 = "4:3"
    case landscape16x9 = "16:9"

    var id: String { rawValue }

    var ratio: (width: Double, height: Double) {
        switch self {
        case .portrait3x4: (3, 4)
        case .portrait9x16: (9, 16)
        case .square: (1, 1)
        case .landscape4x3: (4, 3)
        case .landscape16x9: (16, 9)
        }
    }

    var label: String {
        switch self {
        case .portrait3x4: "Portrait 3:4 (iPhone sensor)"
        case .portrait9x16: "Portrait 9:16"
        case .square: "Square 1:1"
        case .landscape4x3: "Landscape 4:3"
        case .landscape16x9: "Landscape 16:9"
        }
    }
}

struct OutputSettings: Codable, Equatable {
    var aspect: CanvasAspect = .portrait3x4
    /// Pixels along the longer side.
    var longSide: Int = 1920
    /// Fill crops the source to the canvas; fit letterboxes it.
    var fill: Bool = true
    var mirror: Bool = false
    var framesPerSecond: Int = 30

    static let longSideChoices = [1280, 1920, 2560, 4032]
    static let frameRateChoices = [15, 24, 30, 60]

    var canvasSize: CGSize {
        let (w, h) = aspect.ratio
        let scale = Double(longSide) / max(w, h)
        // Even sizes keep every downstream format happy.
        return CGSize(width: (Int(w * scale) / 2) * 2, height: (Int(h * scale) / 2) * 2)
    }

    static func load() -> OutputSettings {
        guard let data = UserDefaults.standard.data(forKey: "outputSettings"),
              let settings = try? JSONDecoder().decode(OutputSettings.self, from: data) else { return OutputSettings() }
        return settings
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "outputSettings") }
    }
}
