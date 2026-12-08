import Foundation
import simd

/// 房间空间音频监听位姿（AVAudioEnvironmentNode 右手坐标系：+X 右、+Y 上、-Z 房间正前方，单位：米）。
/// - 路线 1（默认现行）：AirPods Pro 3 耳机陀螺仪 + iPhone 地磁方位，`position == .zero`，`is6DoF == false`，零相机唤醒、夜间躺床省电不打扰。
/// - 路线 2（可扩展接口）：ARKit 6DoF 房间世界锚点（`ARWorldMap` / `ARAnchor`）融合耳机朝向，提供真实房间内走动距离衰减与方位。
public struct RoomPose6DoF: Equatable, Sendable {
    public var position: SIMD3<Float>
    public var orientation: simd_quatf
    public var is6DoF: Bool

    public init(position: SIMD3<Float> = .zero,
                orientation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
                is6DoF: Bool = false) {
        self.position = position
        self.orientation = orientation
        self.is6DoF = is6DoF
    }
}

/// 路线 2（ARKit 6DoF 房间世界锚点）可插拔提供者协议。
/// 未挂载提供者或光线不足停跑 ARKit 时，`HeadPose` 无缝回退到现行路线 1（耳机陀螺仪 + 地磁对齐）。
public protocol SpatialWorldAnchorProvider: AnyObject {
    /// 当前是否已稳定建立房间 6DoF 追踪。
    var isTracking6DoF: Bool { get }
    /// 本地是否已保存当前场景（桌前 / 床上）的房间世界锚点。
    var hasPersistedRoomAnchor: Bool { get }
    /// 按需启动 6DoF 房间追踪会话（绝不在躺床黑灯或后台自动强开相机）。
    func startAnchorSession()
    /// 停止 6DoF 房间追踪会话，释放相机与视觉惯导功耗。
    func stopAnchorSession()
    /// 将当前房间位置与正前方记录并持久化为房间世界锚点原点。
    @discardableResult
    func captureRoomOrigin() -> Bool
    /// 重新将当前会话重定位到已持久化的房间世界锚点。
    @discardableResult
    func relocateToRoomOrigin() -> Bool
    /// 采样最新 6DoF 房间位姿，并在佩戴 AirPods Pro 3 时融合耳机头部姿态。
    func samplePose(headphoneAttitude: simd_quatf?) -> RoomPose6DoF?
}

/// 结合 AirPods 头部姿态（重力对齐、偏航漂移）与 iPhone 地磁正北偏航（路线 1），并支持 ARKit 6DoF 房间锚点矩阵换算（路线 2）。
public struct WorldAnchor {
    public private(set) var roomWorldYaw: Float?
    public private(set) var yawOffset: Float = 0
    public private(set) var hasHeadOffset = false
    public private(set) var listenerPosition: SIMD3<Float> = .zero

    public init(roomWorldYaw: Float? = nil) {
        self.roomWorldYaw = roomWorldYaw
    }

    public static func wrapAngle(_ angle: Float) -> Float {
        var wrapped = fmodf(angle + .pi, 2 * .pi)
        if wrapped < 0 { wrapped += 2 * .pi }
        return wrapped - .pi
    }

    /// Core Motion z-up 四元数 -> AVAudioEnvironmentNode y-up 四元数。
    public static func audioQuaternion(x: Float, y: Float, z: Float, w: Float) -> simd_quatf {
        simd_quatf(ix: x, iy: z, iz: -y, r: w)
    }

    /// AVAudioEnvironmentNode y-up 水平偏航角（0 = -Z 正前方，+pi/2 = 向左 / -X）。
    public static func horizontalYaw(_ q: simd_quatf) -> Float {
        let forward = q.act(SIMD3<Float>(0, 0, -1))
        guard forward.x * forward.x + forward.z * forward.z > 1e-6 else { return 0 }
        return atan2f(-forward.x, -forward.z)
    }

    /// Core Motion xMagneticNorthZVertical 水平方位角（平放取手机顶部 +Y，竖握取后摄 -Z）。
    public static func phoneWorldYaw(quaternion q: simd_quatf, gravityZ: Float) -> Float? {
        let pointer = abs(gravityZ) > 0.7 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, 0, -1)
        let world = q.act(pointer)
        guard world.x * world.x + world.y * world.y > 1e-5 else { return nil }
        return atan2f(world.y, world.x)
    }

    /// 路线 2 几何核：将 ARKit 世界坐标系下的相机 4x4 矩阵换算至房间锚点局部坐标系（右手 y-up，与 AVAudioEnvironmentNode 同构），
    /// 若同时佩戴耳机，则用耳机姿态接管头部俯仰/横滚与相对房间锚点的偏航融合。
    public static func roomPoseFromARKit(cameraTransform: simd_float4x4,
                                         anchorTransform: simd_float4x4,
                                         headphoneOrientation: simd_quatf? = nil) -> RoomPose6DoF {
        let relative = simd_mul(simd_inverse(anchorTransform), cameraTransform)
        let col3 = relative.columns.3
        let pos = SIMD3<Float>(col3.x, col3.y, col3.z)
        let rotMatrix = simd_float3x3(
            SIMD3<Float>(relative.columns.0.x, relative.columns.0.y, relative.columns.0.z),
            SIMD3<Float>(relative.columns.1.x, relative.columns.1.y, relative.columns.1.z),
            SIMD3<Float>(relative.columns.2.x, relative.columns.2.y, relative.columns.2.z)
        )
        let deviceQuat = simd_normalize(simd_quatf(rotMatrix))
        let finalOrientation = headphoneOrientation ?? deviceQuat
        return RoomPose6DoF(position: pos, orientation: finalOrientation, is6DoF: true)
    }

    /// 将当前朝向锚定为房间正前方（-Z）。
    public mutating func anchorRoom(headYaw: Float, phoneWorldYaw: Float?) {
        if let phoneWorldYaw {
            roomWorldYaw = Self.wrapAngle(phoneWorldYaw)
        }
        yawOffset = Self.wrapAngle(-headYaw)
        listenerPosition = .zero
        hasHeadOffset = true
    }

    /// 用手机当前地磁朝向重新将漂移或重连的耳机对齐回已锚定的现实房间方向。
    @discardableResult
    public mutating func alignToRoom(headYaw: Float, phoneWorldYaw: Float) -> Bool {
        guard let roomWorldYaw else { return false }
        let desiredRoomYaw = Self.wrapAngle(phoneWorldYaw - roomWorldYaw)
        yawOffset = Self.wrapAngle(desiredRoomYaw - headYaw)
        hasHeadOffset = true
        return true
    }

    /// 首次收到耳机数据时自动初始化合理朝向。
    public mutating func seedIfNeeded(headYaw: Float, phoneWorldYaw: Float?) {
        guard !hasHeadOffset else { return }
        if let phoneWorldYaw, alignToRoom(headYaw: headYaw, phoneWorldYaw: phoneWorldYaw) {
            return
        }
        yawOffset = Self.wrapAngle(-headYaw)
        hasHeadOffset = true
    }

    public mutating func updatePosition(_ position: SIMD3<Float>) {
        listenerPosition = position
    }

    public mutating func resetHeadOffset() {
        hasHeadOffset = false
        yawOffset = 0
        listenerPosition = .zero
    }

    /// 仅绕世界 +Y 轴旋转偏航，保持重力俯仰与横滚与真实房间一致。
    public func orientation(head: simd_quatf) -> simd_quatf {
        simd_quatf(angle: yawOffset, axis: SIMD3<Float>(0, 1, 0)) * head
    }

    /// 输出统一房间位姿结构（路线 1 默认 position 为零点，路线 2 带入 6DoF 位移）。
    public func pose(head: simd_quatf, position: SIMD3<Float>? = nil) -> RoomPose6DoF {
        let p = position ?? listenerPosition
        return RoomPose6DoF(position: p, orientation: orientation(head: head), is6DoF: p != .zero)
    }
}
