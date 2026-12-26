import Foundation

extension Readers {
    static let threeD: [String: Reader] = [
        "blender": Blender.read,
        "cinema4d": Cinema4D.read,
        "houdini": Houdini.read,
        "maya": Maya.read,
    ]
}
