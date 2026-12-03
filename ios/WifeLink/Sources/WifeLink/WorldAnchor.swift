import Foundation
import simd

/// Combines AirPods head orientation (gravity-aligned, arbitrary yaw) with iPhone magnetic-north yaw
/// so her sound stays anchored in the real room rather than drifting with the phone or headset session.
public struct WorldAnchor {
    public private(set) var roomWorldYaw: Float?
    public private(set) var yawOffset: Float = 0
    public private(set) var hasHeadOffset = false

    public init(roomWorldYaw: Float? = nil) {
        self.roomWorldYaw = roomWorldYaw
    }

    public static func wrapAngle(_ angle: Float) -> Float {
        var wrapped = fmodf(angle + .pi, 2 * .pi)
        if wrapped < 0 { wrapped += 2 * .pi }
        return wrapped - .pi
    }

    /// Core Motion z-up quaternion -> AVAudioEnvironmentNode y-up quaternion.
    public static func audioQuaternion(x: Float, y: Float, z: Float, w: Float) -> simd_quatf {
        simd_quatf(ix: x, iy: z, iz: -y, r: w)
    }

    /// Horizontal heading in AVAudioEnvironmentNode y-up space (0 = -Z forward, +pi/2 = left / -X).
    public static func horizontalYaw(_ q: simd_quatf) -> Float {
        let forward = q.act(SIMD3<Float>(0, 0, -1))
        guard forward.x * forward.x + forward.z * forward.z > 1e-6 else { return 0 }
        return atan2f(-forward.x, -forward.z)
    }

    /// Horizontal heading in Core Motion xMagneticNorthZVertical space (0 = magnetic north, +pi/2 = west / CCW).
    /// Uses phone top (+Y) when lying flat, or rear camera (-Z) when held upright facing the user.
    public static func phoneWorldYaw(quaternion q: simd_quatf, gravityZ: Float) -> Float? {
        let pointer = abs(gravityZ) > 0.7 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, 0, -1)
        let world = q.act(pointer)
        guard world.x * world.x + world.y * world.y > 1e-5 else { return nil }
        return atan2f(world.y, world.x)
    }

    /// Defines the user's current facing direction as the room's forward axis (-Z).
    public mutating func anchorRoom(headYaw: Float, phoneWorldYaw: Float?) {
        if let phoneWorldYaw {
            roomWorldYaw = Self.wrapAngle(phoneWorldYaw)
        }
        yawOffset = Self.wrapAngle(-headYaw)
        hasHeadOffset = true
    }

    /// Re-aligns a drifted or reconnected headset to the previously anchored real-world room direction
    /// without moving her anchor in the room.
    @discardableResult
    public mutating func alignToRoom(headYaw: Float, phoneWorldYaw: Float) -> Bool {
        guard let roomWorldYaw else { return false }
        let desiredRoomYaw = Self.wrapAngle(phoneWorldYaw - roomWorldYaw)
        yawOffset = Self.wrapAngle(desiredRoomYaw - headYaw)
        hasHeadOffset = true
        return true
    }

    /// Ensures a sensible initial yaw when tracking starts before manual calibration.
    public mutating func seedIfNeeded(headYaw: Float, phoneWorldYaw: Float?) {
        guard !hasHeadOffset else { return }
        if let phoneWorldYaw, alignToRoom(headYaw: headYaw, phoneWorldYaw: phoneWorldYaw) {
            return
        }
        yawOffset = Self.wrapAngle(-headYaw)
        hasHeadOffset = true
    }

    public mutating func resetHeadOffset() {
        hasHeadOffset = false
        yawOffset = 0
    }

    /// Rotates only around world +Y so Earth gravity pitch/roll stay true to the real room.
    public func orientation(head: simd_quatf) -> simd_quatf {
        simd_quatf(angle: yawOffset, axis: SIMD3<Float>(0, 1, 0)) * head
    }
}
