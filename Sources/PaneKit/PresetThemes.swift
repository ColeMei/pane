import CryptoKit
import Foundation

/// Bringing the preset themes an earlier Pane copied into the Themes folder up to date (251).
///
/// Only a copy that is still byte for byte a preset Pane shipped is replaced. One that was edited is
/// the user's, and one that was deleted stays deleted.
public enum PresetThemes {
    /// SHA-256 of every version of a preset shipped before the one in this build.
    static let shipped: [String: Set<String>] = [
        "Compact.css": ["f375a22df4af764de8f23f02b86e24452ce03c72882658868a772441b7958874"],
        "Reading.css": ["7735b03704770958f7b851f636d182252cec034e769ffc9db68627f6fbdda6f0"],
    ]

    public static func isSupersededPreset(name: String, contents: Data) -> Bool {
        let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        return shipped[name]?.contains(hash) == true
    }

    /// Returns the names it replaced.
    @discardableResult
    public static func refresh(in folder: URL, from bundled: URL) -> [String] {
        shipped.keys.sorted().filter { name in
            let copy = folder.appendingPathComponent(name)
            guard let old = try? Data(contentsOf: copy), isSupersededPreset(name: name, contents: old),
                  let new = try? Data(contentsOf: bundled.appendingPathComponent(name)), new != old
            else { return false }
            return (try? new.write(to: copy, options: .atomic)) != nil
        }
    }
}
