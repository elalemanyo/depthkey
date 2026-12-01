import Foundation

/// What a preset saves: the background and the cut-off. The camera, the model and the app options
/// belong to the Mac, not to a look, so they stay as they are when switching.
struct Look: Codable, Equatable {
    var mode: BackgroundMode
    var cutoff: Double
    var softness: Double
    var blur: Double
    var colorHex: String
    var imagePath: String
    var videoPath: String
    var sharpEdges: Bool
    var lightWrap: Double
    var followFace: Bool

    /// The same look as far as anyone could see: values compared as the sliders show them, and the
    /// distance ignored while both follow the face, as it moves with you there.
    func matches(_ other: Look) -> Bool {
        func rounded(_ l: Look) -> Look {
            var l = l
            l.cutoff = l.followFace ? 0 : (l.cutoff * 100).rounded()
            l.softness = (l.softness * 100).rounded()
            l.blur = l.blur.rounded()
            l.lightWrap = (l.lightWrap * 100).rounded()
            l.colorHex = l.colorHex.lowercased()
            return l
        }
        return rounded(self) == rounded(other)
    }
}

struct Preset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var look: Look
}

extension Settings {
    /// Copies of the background images people chose, one file each, so every preset keeps its own.
    static var backgroundsDirectory: URL {
        ModelStore.directory.deletingLastPathComponent().appendingPathComponent("Backgrounds", isDirectory: true)
    }

    var look: Look {
        Look(mode: mode, cutoff: cutoff, softness: softness, blur: blur, colorHex: colorHex,
             imagePath: imagePath, videoPath: videoPath, sharpEdges: sharpEdges, lightWrap: lightWrap,
             followFace: followFace)
    }

    var activePreset: Preset? { presets.first { $0.id == presetID } }

    /// The active preset's look was changed since it was picked or saved.
    var presetEdited: Bool { activePreset.map { !$0.look.matches(look) } ?? false }

    func preset(named name: String) -> Preset? {
        let key = Self.key(name)
        return presets.first { Self.key($0.name) == key }
    }

    /// Switches to a preset (nil: none, keeping the current look). Unsaved changes are dropped.
    func selectPreset(_ id: UUID?) {
        presetID = presets.contains { $0.id == id } ? id : nil
        if let preset = activePreset { apply(preset.look) }
    }

    /// Saves the current look under `name` and makes it the active preset. An existing preset with
    /// that name is replaced (the UI asks first).
    func savePreset(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let i = presets.firstIndex(where: { Self.key($0.name) == Self.key(name) }) {
            presets[i].name = name
            presets[i].look = look
            presetID = presets[i].id
        } else {
            let preset = Preset(name: name, look: look)
            presets.append(preset)
            presetID = preset.id
        }
        pruneBackgrounds()
    }

    func updateActivePreset() {
        guard let i = presets.firstIndex(where: { $0.id == presetID }) else { return }
        presets[i].look = look
        pruneBackgrounds()
    }

    func renameActivePreset(to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = presets.firstIndex(where: { $0.id == presetID }) else { return }
        presets[i].name = name
    }

    /// Deletes the active preset; the look stays, with no preset active.
    func deleteActivePreset() {
        presets.removeAll { $0.id == presetID }
        presetID = nil
        pruneBackgrounds()
    }

    func revertActivePreset() {
        if let preset = activePreset { apply(preset.look) }
    }

    /// Removes copied background images that neither the current look nor any preset uses.
    func pruneBackgrounds() {
        let used = Set(presets.map(\.look.imagePath) + [imagePath])
        let fm = FileManager.default
        let dirs = [Self.backgroundsDirectory, Self.backgroundsDirectory.deletingLastPathComponent()]
        for dir in dirs {
            for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                // the Backgrounds folder, and the single `background.*` copy of earlier versions
                guard dir == dirs[0] || file.lastPathComponent.hasPrefix("background.") else { continue }
                if !used.contains(file.path) { try? fm.removeItem(at: file) }
            }
        }
    }

    private static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
