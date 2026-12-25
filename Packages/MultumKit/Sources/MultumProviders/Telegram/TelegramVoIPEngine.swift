import Foundation
import CoreGraphics
import OSLog
#if os(macOS)
import AudioToolbox
import AVFoundation
import CoreAudio
import Darwin
#endif

private let voipLogger = Logger(subsystem: "enotix.MultumChat", category: "TelegramVoIP")

public struct TelegramCallConnection: Decodable, Sendable {
    public let id: Int64
    public let ip: String
    public let ipv6: String
    public let port: Int
    public let peerTagBase64: String?
    public let turn: Bool?
    public let stun: Bool?
    public let username: String?
    public let password: String?
    public let tcp: Bool?
}

public struct TelegramCallReadyPayload: Decodable, Sendable {
    public let callID: String
    public let authKeyBase64: String
    public let keyFingerprint: Int64
    public let isOutgoing: Bool
    public let isVideo: Bool
    public let p2pAllowed: Bool
    public let maxLayer: Int
    public let libraryVersions: [String]
    public let connections: [TelegramCallConnection]
}

#if os(macOS)
// MARK: - ntgcalls C ABI Bindings (macOS arm64)

private enum NTGABI {
    // Verified against Packages/MultumKit/Binaries/ntgcalls/include/ntgcalls.h on arm64 macOS
    static let audioDescSize = 32
    static let audioDescMediaSourceOffset = 0
    static let audioDescSampleRateOffset = 4
    static let audioDescChannelCountOffset = 8
    static let audioDescInputOffset = 16
    static let audioDescKeepOpenOffset = 24

    static let videoDescSize = 32
    static let videoDescMediaSourceOffset = 0
    static let videoDescWidthOffset = 4
    static let videoDescHeightOffset = 6
    static let videoDescFPSOffset = 8
    static let videoDescInputOffset = 16
    static let videoDescKeepOpenOffset = 24

    static let mediaDescSize = 32
    static let mediaDescMicrophoneOffset = 0
    static let mediaDescSpeakerOffset = 8
    static let mediaDescCameraOffset = 16

    static let rtcServerSize = 72
    static let rtcServerIDOffset = 0
    static let rtcServerIPv4Offset = 8
    static let rtcServerIPv6Offset = 16
    static let rtcServerPortOffset = 24
    static let rtcServerUsernameOffset = 32
    static let rtcServerPasswordOffset = 40
    static let rtcServerTurnOffset = 48
    static let rtcServerStunOffset = 49
    static let rtcServerTCPOffset = 50
    static let rtcServerPeerTagOffset = 56
    static let rtcServerPeerTagLenOffset = 64

    static let mediaDevicesSize = 64
    static let mediaDevicesMicOffset = 0
    static let mediaDevicesMicLenOffset = 8
    static let mediaDevicesSpkOffset = 16
    static let mediaDevicesSpkLenOffset = 24
    static let mediaDevicesCamOffset = 32
    static let mediaDevicesCamLenOffset = 40
    static let deviceInfoSize = 16
    static let deviceInfoMetadataOffset = 8

    static let frameSize = 40
    static let frameDataPtrOffset = 8
    static let frameDataLenOffset = 16
    static let frameRotationOffset = 32
    static let frameWidthOffset = 36
    static let frameHeightOffset = 38

    static let logMessageLevelOffset = 0
    static let logMessageTextOffset = 24
}

private final class NTGCallCallbackContext: @unchecked Sendable {
    let callID: String
    let chatKey: Int64
    let emitSignaling: (@Sendable (String, String) -> Void)?
    weak var engine: TelegramVoIPEngine?

    init(
        callID: String,
        chatKey: Int64,
        emitSignaling: (@Sendable (String, String) -> Void)?,
        engine: TelegramVoIPEngine
    ) {
        self.callID = callID
        self.chatKey = chatKey
        self.emitSignaling = emitSignaling
        self.engine = engine
    }
}

private let ntgFramesTrampoline: @convention(c) (
    OpaquePointer?,
    Int64,
    Int32,
    Int32,
    UnsafeRawPointer?,
    Int,
    UnsafeMutableRawPointer?
) -> Void = { _, _, mode, device, framesPtr, framesLen, userData in
    // Deliver NTG_STREAM_MODE_PLAYBACK (1) audio and video frames to Swift pipelines.
    guard mode == 1, let framesPtr, framesLen > 0, let userData else { return }
    let ctx = Unmanaged<NTGCallCallbackContext>.fromOpaque(userData).takeUnretainedValue()
    guard let engine = ctx.engine else { return }
    for idx in 0..<framesLen {
        let frame = framesPtr.advanced(by: idx * NTGABI.frameSize)
        let dataPtr = frame.load(fromByteOffset: NTGABI.frameDataPtrOffset, as: UnsafePointer<UInt8>?.self)
        let dataLen = frame.load(fromByteOffset: NTGABI.frameDataLenOffset, as: Int.self)
        if device == 0 || device == 1 {
            if let dataPtr, dataLen >= 2 {
                engine.enqueuePlaybackPCM(dataPtr, byteCount: dataLen)
            }
        } else if device == 2 || device == 3 {
            if let dataPtr, dataLen > 0 {
                let rotation = frame.load(fromByteOffset: NTGABI.frameRotationOffset, as: Int32.self)
                let width = frame.load(fromByteOffset: NTGABI.frameWidthOffset, as: UInt16.self)
                let height = frame.load(fromByteOffset: NTGABI.frameHeightOffset, as: UInt16.self)
                engine.handleRemoteVideoFrame(
                    dataPtr,
                    byteCount: dataLen,
                    width: Int(width),
                    height: Int(height),
                    rotation: Int(rotation)
                )
            }
        }
    }
}

private let ntgSignalingTrampoline: @convention(c) (
    OpaquePointer?,
    Int64,
    UnsafePointer<UInt8>?,
    Int,
    UnsafeMutableRawPointer?
) -> Void = { _, _, dataPtr, dataLen, userData in
    guard let dataPtr, dataLen > 0, let userData else { return }
    let ctx = Unmanaged<NTGCallCallbackContext>.fromOpaque(userData).takeUnretainedValue()
    let data = Data(bytes: dataPtr, count: dataLen)
    ctx.emitSignaling?(ctx.callID, data.base64EncodedString())
}

private let ntgConnectionChangeTrampoline: @convention(c) (
    OpaquePointer?,
    Int64,
    UInt64,
    UnsafeMutableRawPointer?
) -> Void = { _, _, packedInfo, userData in
    guard let userData else { return }
    let ctx = Unmanaged<NTGCallCallbackContext>.fromOpaque(userData).takeUnretainedValue()
    let state = Int32(truncatingIfNeeded: packedInfo & 0xFFFF_FFFF)
    let kind = Int32(truncatingIfNeeded: packedInfo >> 32)
    voipLogger.warning("ntgcalls connection state=\(state, privacy: .public) kind=\(kind, privacy: .public) callID=\(ctx.callID, privacy: .public)")
    ctx.engine?.handleConnectionStateChanged(state: state)
}

private let ntgLogTrampoline: @convention(c) (UnsafeRawPointer, UnsafeMutableRawPointer?) -> Void = { msgPtr, _ in
    let level = msgPtr.load(fromByteOffset: NTGABI.logMessageLevelOffset, as: Int32.self)
    let textPtr = msgPtr.load(fromByteOffset: NTGABI.logMessageTextOffset, as: UnsafePointer<CChar>?.self)
    let text = textPtr.map { String(cString: $0) } ?? ""
    if level >= 4 || text.localizedCaseInsensitiveContains("error") || text.localizedCaseInsensitiveContains("fail") || text.localizedCaseInsensitiveContains("unable") || text.localizedCaseInsensitiveContains("established") {
        voipLogger.warning("ntgcalls[\(level, privacy: .public)]: \(text, privacy: .public)")
    } else {
        voipLogger.debug("ntgcalls[\(level, privacy: .public)]: \(text, privacy: .public)")
    }
}

private final class NTGCallsDynamicAPI: @unchecked Sendable {
    typealias GetVersionFn = @convention(c) () -> UnsafePointer<CChar>?
    typealias LastErrorFn = @convention(c) () -> UnsafePointer<CChar>?
    typealias SetLogCallbackFn = @convention(c) (@convention(c) (UnsafeRawPointer, UnsafeMutableRawPointer?) -> Void, UnsafeMutableRawPointer?) -> Void
    typealias InstanceCreateFn = @convention(c) () -> OpaquePointer?
    typealias InstanceDestroyFn = @convention(c) (OpaquePointer?) -> Void
    typealias GetMediaDevicesFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    typealias MediaDevicesFreeFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias CreateP2PCallFn = @convention(c) (OpaquePointer?, Int64) -> Int32
    typealias SkipExchangeFn = @convention(c) (OpaquePointer?, Int64, UnsafePointer<UInt8>?, Int, Bool) -> Int32
    typealias SetStreamSourcesFn = @convention(c) (OpaquePointer?, Int64, Int32, UnsafeRawPointer) -> Int32
    typealias ConnectP2PFn = @convention(c) (
        OpaquePointer?,
        Int64,
        UnsafeRawPointer?,
        Int,
        UnsafePointer<UnsafePointer<CChar>?>?,
        Int,
        Bool,
        UnsafePointer<CChar>?
    ) -> Int32
    typealias SendSignalingDataFn = @convention(c) (OpaquePointer?, Int64, UnsafePointer<UInt8>?, Int) -> Int32
    typealias SendExternalFrameFn = @convention(c) (OpaquePointer?, Int64, Int32, UnsafePointer<UInt8>?, Int, Int64, UInt64) -> Int32
    typealias MuteFn = @convention(c) (OpaquePointer?, Int64, UnsafeMutablePointer<Bool>?) -> Int32
    typealias UnmuteFn = @convention(c) (OpaquePointer?, Int64, UnsafeMutablePointer<Bool>?) -> Int32
    typealias StopFn = @convention(c) (OpaquePointer?, Int64) -> Int32
    typealias OnSignalingDataCallbackFn = @convention(c) (
        OpaquePointer?,
        (@convention(c) (OpaquePointer?, Int64, UnsafePointer<UInt8>?, Int, UnsafeMutableRawPointer?) -> Void)?,
        UnsafeMutableRawPointer?
    ) -> Int32
    typealias OnConnectionChangeCallbackFn = @convention(c) (
        OpaquePointer?,
        (@convention(c) (OpaquePointer?, Int64, UInt64, UnsafeMutableRawPointer?) -> Void)?,
        UnsafeMutableRawPointer?
    ) -> Int32
    typealias OnFramesCallbackFn = @convention(c) (
        OpaquePointer?,
        (@convention(c) (OpaquePointer?, Int64, Int32, Int32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?) -> Void)?,
        UnsafeMutableRawPointer?
    ) -> Int32

    static let shared: NTGCallsDynamicAPI? = NTGCallsDynamicAPI.load()

    let handle: UnsafeMutableRawPointer
    let version: String
    let getVersion: GetVersionFn
    let lastError: LastErrorFn
    let setLogCallback: SetLogCallbackFn?
    let instanceCreate: InstanceCreateFn
    let instanceDestroy: InstanceDestroyFn
    let getMediaDevices: GetMediaDevicesFn
    let mediaDevicesFree: MediaDevicesFreeFn
    let createP2PCall: CreateP2PCallFn
    let skipExchange: SkipExchangeFn
    let setStreamSources: SetStreamSourcesFn
    let connectP2P: ConnectP2PFn
    let sendSignalingData: SendSignalingDataFn
    let sendExternalFrame: SendExternalFrameFn
    let mute: MuteFn
    let unmute: UnmuteFn
    let stop: StopFn
    let onSignalingDataCallback: OnSignalingDataCallbackFn
    let onConnectionChangeCallback: OnConnectionChangeCallbackFn
    let onFramesCallback: OnFramesCallbackFn

    private init?(handle: UnsafeMutableRawPointer) {
        func sym<T>(_ name: String) -> T? {
            guard let ptr = dlsym(handle, name) else {
                voipLogger.error("Missing ntgcalls symbol: \(name, privacy: .public)")
                return nil
            }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard let getVersion: GetVersionFn = sym("ntg_get_version"),
              let lastError: LastErrorFn = sym("ntg_last_error"),
              let instanceCreate: InstanceCreateFn = sym("ntg_instance_create"),
              let instanceDestroy: InstanceDestroyFn = sym("ntg_instance_destroy"),
              let getMediaDevices: GetMediaDevicesFn = sym("ntg_get_media_devices"),
              let mediaDevicesFree: MediaDevicesFreeFn = sym("ntg_media_devices_free"),
              let createP2PCall: CreateP2PCallFn = sym("ntg_create_p2p_call"),
              let skipExchange: SkipExchangeFn = sym("ntg_skip_exchange"),
              let setStreamSources: SetStreamSourcesFn = sym("ntg_set_stream_sources"),
              let connectP2P: ConnectP2PFn = sym("ntg_connect_p2p"),
              let sendSignalingData: SendSignalingDataFn = sym("ntg_send_signaling_data"),
              let sendExternalFrame: SendExternalFrameFn = sym("ntg_send_external_frame"),
              let mute: MuteFn = sym("ntg_mute"),
              let unmute: UnmuteFn = sym("ntg_unmute"),
              let stop: StopFn = sym("ntg_stop"),
              let onSignalingDataCallback: OnSignalingDataCallbackFn = sym("ntg_on_signaling_data_callback"),
              let onConnectionChangeCallback: OnConnectionChangeCallbackFn = sym("ntg_on_connection_change_callback"),
              let onFramesCallback: OnFramesCallbackFn = sym("ntg_on_frames_callback")
        else {
            return nil
        }

        self.handle = handle
        self.getVersion = getVersion
        self.lastError = lastError
        self.setLogCallback = dlsym(handle, "ntg_set_log_callback").map { unsafeBitCast($0, to: SetLogCallbackFn.self) }
        self.instanceCreate = instanceCreate
        self.instanceDestroy = instanceDestroy
        self.getMediaDevices = getMediaDevices
        self.mediaDevicesFree = mediaDevicesFree
        self.createP2PCall = createP2PCall
        self.skipExchange = skipExchange
        self.setStreamSources = setStreamSources
        self.connectP2P = connectP2P
        self.sendSignalingData = sendSignalingData
        self.sendExternalFrame = sendExternalFrame
        self.mute = mute
        self.unmute = unmute
        self.stop = stop
        self.onSignalingDataCallback = onSignalingDataCallback
        self.onConnectionChangeCallback = onConnectionChangeCallback
        self.onFramesCallback = onFramesCallback
        self.version = getVersion().map { String(cString: $0) } ?? "unknown"
        self.setLogCallback?(ntgLogTrampoline, nil)
    }

    private static func candidatePaths() -> [String] {
        var paths: [String] = []
        if let fwURL = Bundle.main.privateFrameworksURL {
            paths.append(fwURL.appendingPathComponent("libntgcalls.dylib").path)
        }
        paths.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/libntgcalls.dylib").path)
        if let exeURL = Bundle.main.executableURL {
            paths.append(exeURL.deletingLastPathComponent().appendingPathComponent("../Frameworks/libntgcalls.dylib").standardized.path)
        }
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Telegram
            .deletingLastPathComponent() // MultumProviders
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // MultumKit
        paths.append(packageRoot.appendingPathComponent("Binaries/ntgcalls/lib/libntgcalls.dylib").path)
        paths.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Packages/MultumKit/Binaries/ntgcalls/lib/libntgcalls.dylib").path)
        return paths
    }

    private static func load() -> NTGCallsDynamicAPI? {
        for path in candidatePaths() {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            if let dl = dlopen(path, RTLD_NOW | RTLD_LOCAL),
               let api = NTGCallsDynamicAPI(handle: dl)
            {
                voipLogger.info("Loaded libntgcalls v\(api.version, privacy: .public) from \(path, privacy: .public)")
                return api
            } else if let errPtr = dlerror() {
                let err = String(cString: errPtr)
                voipLogger.error("Failed to dlopen \(path, privacy: .public): \(err, privacy: .public)")
            }
        }
        return nil
    }

    func errorDescription(code: Int32) -> String {
        let detail = lastError().map { String(cString: $0) } ?? ""
        return detail.isEmpty ? "code \(code)" : "code \(code) (\(detail))"
    }
}

private func defaultAudioDeviceUID(isInput: Bool) -> String? {
    let selector = isInput
        ? kAudioHardwarePropertyDefaultInputDevice
        : kAudioHardwarePropertyDefaultOutputDevice
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &size,
        &deviceID
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }

    var uidRef: CFString?
    var uidSize = UInt32(MemoryLayout<CFString?>.size)
    var uidAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let uidStatus = withUnsafeMutablePointer(to: &uidRef) { ptr in
        AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, ptr)
    }
    guard uidStatus == noErr, let uidRef else { return nil }
    return uidRef as String
}
#endif

/// Bridges Telegram MTProto DH key exchange and signaling data to prebuilt `pytgcalls/ntgcalls`
/// (`libntgcalls.dylib`) on macOS arm64. On iOS, compiles cleanly without external native binaries.
public final class TelegramVoIPEngine: @unchecked Sendable {
    public var onEmitSignalingData: (@Sendable (String, String) -> Void)?
    public var onRemoteVideoFrame: (@Sendable (CGImage) -> Void)?

    private let lock = NSLock()
    private var activeCallID: String?
    #if os(macOS)
    private let voipQueue = DispatchQueue(label: "enotix.MultumChat.telegramVoIP", qos: .userInitiated)
    private let jokePacerQueue = DispatchQueue(label: "enotix.MultumChat.telegramVoIP.pacer", qos: .userInteractive)
    private let jokeBufferLock = NSLock()
    private var activeChatKey: Int64 = 0
    private var ntgInstance: OpaquePointer?
    private var callbackContext: Unmanaged<NTGCallCallbackContext>?
    private var isMutedState: Bool = false
    private var isCameraEnabledState: Bool = false
    private var isAllMutedState: Bool = false
    private var isSpeakerEnabledState: Bool = true
    private var jokeVoiceEnabled: Bool = false
    private var jokeAudioEngine: AVAudioEngine?
    private var jokePacerTimer: DispatchSourceTimer?
    private var jokePendingPCM = Data()
    private var cachedMicMetadata: String = ""
    private var cachedCameraMetadata: String = ""
    private var activeIsVideo: Bool = false
    private let playbackLock = NSLock()
    private var playbackAudioEngine: AVAudioEngine?
    private var playbackPlayerNode: AVAudioPlayerNode?
    private var playbackFloatFormat: AVAudioFormat?
    private var pendingPlaybackBuffers: Int = 0
    private var loggedFirstAudioFrame: Bool = false
    private var lastAudioStatsLogTime: CFAbsoluteTime = 0
    private var loggedFirstVideoFrame: Bool = false
    private var lastVideoFrameNanos: UInt64 = 0
    private var didReapplyCameraOnConnect: Bool = false
    private let voiceSuppressor = VoiceNoiseAndEchoSuppressor()
    #endif

    public init() {}

    public var isNativeEngineLinked: Bool {
        #if os(macOS)
        return NTGCallsDynamicAPI.shared != nil
        #else
        return false
        #endif
    }

    public var nativeEngineVersion: String? {
        #if os(macOS)
        return NTGCallsDynamicAPI.shared?.version
        #else
        return nil
        #endif
    }

    public private(set) var isRelayOnly: Bool = false
    public var onRelayOnlyChange: (@Sendable (Bool) -> Void)?

    public func start(payload: TelegramCallReadyPayload) {
        #if os(macOS)
        voipQueue.async { [weak self] in
            self?.performStart(payload: payload)
        }
        #else
        lock.lock()
        activeCallID = payload.callID
        lock.unlock()
        voipLogger.info("Telegram call \(payload.callID, privacy: .public) DH key established on iOS (\(payload.connections.count) servers); handoff via Telegram iOS app.")
        #endif
    }

    #if os(macOS)
    private func performStart(payload: TelegramCallReadyPayload) {
        performStop()

        guard let api = NTGCallsDynamicAPI.shared else {
            voipLogger.error("libntgcalls.dylib not loaded; run `pnpm run build:tgcalls`.")
            return
        }
        guard let authKey = Data(base64Encoded: payload.authKeyBase64), authKey.count == 256 else {
            voipLogger.error("Invalid DH authKey for Telegram call \(payload.callID, privacy: .public)")
            return
        }
        guard let handle = api.instanceCreate() else {
            voipLogger.error("ntg_instance_create returned NULL")
            return
        }

        let rawKey = Int64(payload.callID) ?? Int64(bitPattern: UInt64(truncatingIfNeeded: payload.callID.hashValue))
        let chatKey: Int64 = rawKey == 0 ? 1 : rawKey
        let ctx = NTGCallCallbackContext(
            callID: payload.callID,
            chatKey: chatKey,
            emitSignaling: onEmitSignalingData,
            engine: self
        )
        let unmanagedCtx = Unmanaged.passRetained(ctx)
        let rawCtx = unmanagedCtx.toOpaque()

        lock.lock()
        activeCallID = payload.callID
        activeChatKey = chatKey
        ntgInstance = handle
        callbackContext = unmanagedCtx
        activeIsVideo = payload.isVideo
        isMutedState = false
        isCameraEnabledState = payload.isVideo
        isAllMutedState = false
        loggedFirstVideoFrame = false
        lastVideoFrameNanos = 0
        didReapplyCameraOnConnect = false
        lock.unlock()

        playbackLock.lock()
        isSpeakerEnabledState = true
        playbackLock.unlock()
        voiceSuppressor.reset()

        _ = api.onSignalingDataCallback(handle, ntgSignalingTrampoline, rawCtx)
        _ = api.onConnectionChangeCallback(handle, ntgConnectionChangeTrampoline, rawCtx)
        _ = api.onFramesCallback(handle, ntgFramesTrampoline, rawCtx)

        let createRes = api.createP2PCall(handle, chatKey)
        if createRes != 0 {
            voipLogger.error("ntg_create_p2p_call failed: \(api.errorDescription(code: createRes), privacy: .public)")
            performStop()
            return
        }

        let exchangeRes = authKey.withUnsafeBytes { bytes in
            api.skipExchange(handle, chatKey, bytes.bindMemory(to: UInt8.self).baseAddress, authKey.count, payload.isOutgoing)
        }
        if exchangeRes != 0 {
            voipLogger.error("ntg_skip_exchange failed: \(api.errorDescription(code: exchangeRes), privacy: .public)")
            performStop()
            return
        }

        configureMediaStreams(api: api, handle: handle, chatKey: chatKey, isVideo: payload.isVideo)

        let serverCount = payload.connections.count
        let serversRaw = serverCount > 0
            ? UnsafeMutableRawPointer.allocate(byteCount: serverCount * NTGABI.rtcServerSize, alignment: 8)
            : nil
        if let serversRaw {
            serversRaw.initializeMemory(as: UInt8.self, repeating: 0, count: serverCount * NTGABI.rtcServerSize)
        }

        var ownedCStrings: [UnsafeMutablePointer<CChar>] = []
        var ownedBuffers: [UnsafeMutablePointer<UInt8>] = []
        defer {
            for ptr in ownedCStrings { free(ptr) }
            for buf in ownedBuffers { buf.deallocate() }
            serversRaw?.deallocate()
        }

        func dupCString(_ value: String) -> UnsafeMutablePointer<CChar>? {
            guard let ptr = strdup(value) else { return nil }
            ownedCStrings.append(ptr)
            return ptr
        }

        if let serversRaw {
            for (index, conn) in payload.connections.enumerated() {
                let slot = serversRaw.advanced(by: index * NTGABI.rtcServerSize)
                var peerTagPtr: UnsafeMutablePointer<UInt8>?
                var peerTagLen = 0
                if let tagB64 = conn.peerTagBase64,
                   !tagB64.isEmpty,
                   let tagData = Data(base64Encoded: tagB64),
                   !tagData.isEmpty
                {
                    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: tagData.count)
                    tagData.copyBytes(to: buf, count: tagData.count)
                    ownedBuffers.append(buf)
                    peerTagPtr = buf
                    peerTagLen = tagData.count
                }

                slot.storeBytes(of: UInt64(bitPattern: conn.id), toByteOffset: NTGABI.rtcServerIDOffset, as: UInt64.self)
                slot.storeBytes(of: dupCString(conn.ip), toByteOffset: NTGABI.rtcServerIPv4Offset, as: UnsafeMutablePointer<CChar>?.self)
                slot.storeBytes(of: dupCString(conn.ipv6), toByteOffset: NTGABI.rtcServerIPv6Offset, as: UnsafeMutablePointer<CChar>?.self)
                slot.storeBytes(of: UInt16(clamping: conn.port), toByteOffset: NTGABI.rtcServerPortOffset, as: UInt16.self)
                slot.storeBytes(of: dupCString(conn.username ?? ""), toByteOffset: NTGABI.rtcServerUsernameOffset, as: UnsafeMutablePointer<CChar>?.self)
                slot.storeBytes(of: dupCString(conn.password ?? ""), toByteOffset: NTGABI.rtcServerPasswordOffset, as: UnsafeMutablePointer<CChar>?.self)
                slot.storeBytes(of: conn.turn ?? false, toByteOffset: NTGABI.rtcServerTurnOffset, as: Bool.self)
                slot.storeBytes(of: conn.stun ?? false, toByteOffset: NTGABI.rtcServerStunOffset, as: Bool.self)
                slot.storeBytes(of: conn.tcp ?? false, toByteOffset: NTGABI.rtcServerTCPOffset, as: Bool.self)
                slot.storeBytes(of: peerTagPtr, toByteOffset: NTGABI.rtcServerPeerTagOffset, as: UnsafeMutablePointer<UInt8>?.self)
                slot.storeBytes(of: peerTagLen, toByteOffset: NTGABI.rtcServerPeerTagLenOffset, as: Int.self)
            }
        }

        let versions = payload.libraryVersions.isEmpty ? ["8.0.0", "9.0.0", "12.0.0", "13.0.0"] : payload.libraryVersions
        let versionPtrs: [UnsafePointer<CChar>?] = versions.map { dupCString($0).map { UnsafePointer($0) } }

        let connectRes: Int32 = versionPtrs.withUnsafeBufferPointer { verBuf in
            api.connectP2P(
                handle,
                chatKey,
                serversRaw.map { UnsafeRawPointer($0) },
                serverCount,
                verBuf.baseAddress,
                verBuf.count,
                payload.p2pAllowed,
                nil
            )
        }
        if connectRes != 0 {
            voipLogger.error("ntg_connect_p2p failed: \(api.errorDescription(code: connectRes), privacy: .public)")
            performStop()
            return
        }

        lock.lock()
        isRelayOnly = !payload.p2pAllowed
        let relayOnlyCallback = onRelayOnlyChange
        lock.unlock()
        relayOnlyCallback?(!payload.p2pAllowed)

        voipLogger.warning("Started ntgcalls P2P call \(payload.callID, privacy: .public) (outgoing=\(payload.isOutgoing, privacy: .public), video=\(payload.isVideo, privacy: .public), p2p=\(payload.p2pAllowed, privacy: .public), maxLayer=\(payload.maxLayer, privacy: .public), servers=\(serverCount, privacy: .public), versions=\(versions.joined(separator: ","), privacy: .public))")
    }
    #endif

    public func receiveSignalingData(callID: String, dataBase64: String) {
        #if os(macOS)
        voipQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.activeCallID
            let chatKey = self.activeChatKey
            let handle = self.ntgInstance
            self.lock.unlock()

            guard current == callID, let handle, let api = NTGCallsDynamicAPI.shared else { return }
            guard let data = Data(base64Encoded: dataBase64), !data.isEmpty else { return }

            let res = data.withUnsafeBytes { bytes in
                api.sendSignalingData(handle, chatKey, bytes.bindMemory(to: UInt8.self).baseAddress, data.count)
            }
            if res != 0 {
                voipLogger.warning("ntg_send_signaling_data failed: \(api.errorDescription(code: res), privacy: .public)")
            }
        }
        #else
        _ = (callID, dataBase64)
        #endif
    }

    public func setMuted(_ muted: Bool) {
        #if os(macOS)
        lock.lock()
        isMutedState = muted
        lock.unlock()

        voipQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let handle = self.ntgInstance
            let chatKey = self.activeChatKey
            let micMeta = self.cachedMicMetadata
            let stillMuted = self.isMutedState
            let hasExternalEngine = self.jokeAudioEngine != nil
            self.lock.unlock()

            guard let handle, chatKey != 0, let api = NTGCallsDynamicAPI.shared else { return }
            if hasExternalEngine {
                // External 20ms pacer automatically emits silence frames while isMutedState is true.
                return
            }
            self.setCaptureSource(
                api: api,
                handle: handle,
                chatKey: chatKey,
                mediaSource: 4, // NTG_MEDIA_SOURCE_DEVICE
                channelCount: 1,
                input: micMeta,
                includeMic: !stillMuted
            )
        }
        #else
        _ = muted
        #endif
    }

    public func setCameraEnabled(_ enabled: Bool) {
        #if os(macOS)
        lock.lock()
        isCameraEnabledState = enabled
        if enabled {
            activeIsVideo = true
        }
        lock.unlock()

        voipQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let handle = self.ntgInstance
            let chatKey = self.activeChatKey
            let micMeta = self.cachedMicMetadata
            var camMeta = self.cachedCameraMetadata
            let stillEnabled = self.isCameraEnabledState
            let micMuted = self.isMutedState
            let hasExternalEngine = self.jokeAudioEngine != nil
            self.lock.unlock()

            guard let handle, chatKey != 0, let api = NTGCallsDynamicAPI.shared else { return }
            if stillEnabled && camMeta.isEmpty {
                camMeta = self.discoverCameraMetadata(api: api)
                self.lock.lock()
                self.cachedCameraMetadata = camMeta
                self.lock.unlock()
            }
            self.setCaptureSource(
                api: api,
                handle: handle,
                chatKey: chatKey,
                mediaSource: hasExternalEngine ? 6 : 4,
                channelCount: 1,
                input: hasExternalEngine ? "" : micMeta,
                includeMic: hasExternalEngine || !micMuted
            )
        }
        #else
        _ = enabled
        #endif
    }

    public func setAllMuted(_ muted: Bool) {
        #if os(macOS)
        lock.lock()
        isAllMutedState = muted
        lock.unlock()

        voipQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let handle = self.ntgInstance
            let chatKey = self.activeChatKey
            self.lock.unlock()

            guard let handle, chatKey != 0, let api = NTGCallsDynamicAPI.shared else { return }
            var state = false
            let res = muted ? api.mute(handle, chatKey, &state) : api.unmute(handle, chatKey, &state)
            if res != 0 {
                voipLogger.warning("ntg_\(muted ? "mute" : "unmute", privacy: .public) failed: \(api.errorDescription(code: res), privacy: .public)")
            }
        }
        #else
        _ = muted
        #endif
    }

    public func setSpeakerEnabled(_ enabled: Bool) {
        #if os(macOS)
        playbackLock.lock()
        isSpeakerEnabledState = enabled
        playbackPlayerNode?.volume = enabled ? 1.0 : 0.0
        playbackLock.unlock()
        #else
        _ = enabled
        #endif
    }

    /// Toggles +1 octave pitch shift asynchronously on `voipQueue`, keeping UI responsive.
    public func setJokeVoiceEnabled(_ enabled: Bool) {
        #if os(macOS)
        lock.lock()
        jokeVoiceEnabled = enabled
        lock.unlock()

        voipQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let handle = self.ntgInstance
            let chatKey = self.activeChatKey
            let micMeta = self.cachedMicMetadata
            let stillWanted = self.jokeVoiceEnabled
            let hasExternalEngine = self.jokeAudioEngine != nil
            self.lock.unlock()

            guard let handle, chatKey != 0, let api = NTGCallsDynamicAPI.shared else { return }

            if stillWanted && !hasExternalEngine {
                if !self.startCaptureAudioPipeline(api: api, handle: handle, chatKey: chatKey) {
                    self.setCaptureSource(
                        api: api,
                        handle: handle,
                        chatKey: chatKey,
                        mediaSource: 4, // NTG_MEDIA_SOURCE_DEVICE
                        channelCount: 1,
                        input: micMeta
                    )
                }
            }
            // When Joke is toggled OFF mid-call, keep the external 20ms pacer running
            // in clean bypass instead of switching back to NTG_MEDIA_SOURCE_DEVICE
            // (which can fail CoreAudio re-initialization mid-call and drop the mic).
        }
        #else
        _ = enabled
        #endif
    }

    public func stop() {
        #if os(macOS)
        voipQueue.async { [weak self] in
            self?.performStop()
        }
        #else
        lock.lock()
        activeCallID = nil
        lock.unlock()
        #endif
    }

    #if os(macOS)
    private func performStop() {
        stopCaptureAudioPipeline()
        stopPlaybackAudioPipeline()

        lock.lock()
        let handle = ntgInstance
        let chatKey = activeChatKey
        let ctx = callbackContext
        activeCallID = nil
        activeChatKey = 0
        ntgInstance = nil
        callbackContext = nil
        isMutedState = false
        isCameraEnabledState = false
        isAllMutedState = false
        jokeVoiceEnabled = false
        activeIsVideo = false
        cachedCameraMetadata = ""
        loggedFirstVideoFrame = false
        lastVideoFrameNanos = 0
        didReapplyCameraOnConnect = false
        lock.unlock()

        playbackLock.lock()
        isSpeakerEnabledState = true
        playbackLock.unlock()
        voiceSuppressor.reset()

        if let handle, let api = NTGCallsDynamicAPI.shared {
            _ = api.onFramesCallback(handle, nil, nil)
            _ = api.onSignalingDataCallback(handle, nil, nil)
            _ = api.onConnectionChangeCallback(handle, nil, nil)
            _ = api.stop(handle, chatKey)
            api.instanceDestroy(handle)
        }
        ctx?.release()
    }

    fileprivate func handleConnectionStateChanged(state: Int32) {
        // NTG_CONNECTION_STATE_CONNECTED == 1: ensure camera capture binds cleanly once P2P DTLS/ICE is connected.
        guard state == 1 else { return }
        voipQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldReapply = !self.didReapplyCameraOnConnect && self.activeIsVideo && self.isCameraEnabledState
            if shouldReapply {
                self.didReapplyCameraOnConnect = true
            }
            let handle = self.ntgInstance
            let chatKey = self.activeChatKey
            let micMeta = self.cachedMicMetadata
            var camMeta = self.cachedCameraMetadata
            let micMuted = self.isMutedState
            let hasExternalEngine = self.jokeAudioEngine != nil
            self.lock.unlock()

            guard shouldReapply, let handle, chatKey != 0, let api = NTGCallsDynamicAPI.shared else { return }
            if camMeta.isEmpty {
                camMeta = self.discoverCameraMetadata(api: api)
                self.lock.lock()
                self.cachedCameraMetadata = camMeta
                self.lock.unlock()
            }
            guard !camMeta.isEmpty else { return }
            self.setCaptureSource(
                api: api,
                handle: handle,
                chatKey: chatKey,
                mediaSource: hasExternalEngine ? 6 : 4,
                channelCount: 1,
                input: hasExternalEngine ? "" : micMeta,
                includeMic: hasExternalEngine || !micMuted
            )
            voipLogger.info("Re-applied camera capture source on P2P connected")
        }
    }

    private func setCaptureSource(
        api: NTGCallsDynamicAPI,
        handle: OpaquePointer,
        chatKey: Int64,
        mediaSource: Int32,
        channelCount: UInt8,
        input: String,
        includeMic: Bool = true
    ) {
        lock.lock()
        let wantsVideo = activeIsVideo && isCameraEnabledState
        let camMeta = cachedCameraMetadata
        lock.unlock()

        var inputCStr: UnsafeMutablePointer<CChar>?
        var micAudioRaw: UnsafeMutableRawPointer?
        if includeMic {
            inputCStr = strdup(input)
            let mic = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.audioDescSize, alignment: 8)
            mic.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.audioDescSize)
            mic.storeBytes(of: mediaSource, toByteOffset: NTGABI.audioDescMediaSourceOffset, as: Int32.self)
            mic.storeBytes(of: UInt32(48_000), toByteOffset: NTGABI.audioDescSampleRateOffset, as: UInt32.self)
            mic.storeBytes(of: channelCount, toByteOffset: NTGABI.audioDescChannelCountOffset, as: UInt8.self)
            mic.storeBytes(of: inputCStr, toByteOffset: NTGABI.audioDescInputOffset, as: UnsafeMutablePointer<CChar>?.self)
            mic.storeBytes(of: false, toByteOffset: NTGABI.audioDescKeepOpenOffset, as: Bool.self)
            micAudioRaw = mic
        }

        let capMediaRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.mediaDescSize, alignment: 8)
        capMediaRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.mediaDescSize)

        var camInputCStr: UnsafeMutablePointer<CChar>?
        var camVideoRaw: UnsafeMutableRawPointer?
        if wantsVideo && !camMeta.isEmpty {
            let camSize = preferredCameraDimensions()
            camInputCStr = strdup(camMeta)
            let vid = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.videoDescSize, alignment: 8)
            vid.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.videoDescSize)
            vid.storeBytes(of: Int32(4), toByteOffset: NTGABI.videoDescMediaSourceOffset, as: Int32.self) // NTG_MEDIA_SOURCE_DEVICE
            vid.storeBytes(of: camSize.width, toByteOffset: NTGABI.videoDescWidthOffset, as: Int16.self)
            vid.storeBytes(of: camSize.height, toByteOffset: NTGABI.videoDescHeightOffset, as: Int16.self)
            vid.storeBytes(of: UInt8(30), toByteOffset: NTGABI.videoDescFPSOffset, as: UInt8.self)
            vid.storeBytes(of: camInputCStr, toByteOffset: NTGABI.videoDescInputOffset, as: UnsafeMutablePointer<CChar>?.self)
            vid.storeBytes(of: false, toByteOffset: NTGABI.videoDescKeepOpenOffset, as: Bool.self)
            camVideoRaw = vid
        }

        defer {
            if let inputCStr { free(inputCStr) }
            micAudioRaw?.deallocate()
            if let camInputCStr { free(camInputCStr) }
            camVideoRaw?.deallocate()
            capMediaRaw.deallocate()
        }

        if let micAudioRaw {
            capMediaRaw.storeBytes(of: micAudioRaw, toByteOffset: NTGABI.mediaDescMicrophoneOffset, as: UnsafeMutableRawPointer?.self)
        }
        if let camVideoRaw {
            capMediaRaw.storeBytes(of: camVideoRaw, toByteOffset: NTGABI.mediaDescCameraOffset, as: UnsafeMutableRawPointer?.self)
        }

        let capRes = api.setStreamSources(handle, chatKey, 0, UnsafeRawPointer(capMediaRaw))
        if capRes != 0 {
            voipLogger.warning("ntg_set_stream_sources(capture=\(mediaSource, privacy: .public), mic=\(includeMic, privacy: .public), video=\(camVideoRaw != nil, privacy: .public)) failed: \(api.errorDescription(code: capRes), privacy: .public)")
        }
    }

    private func discoverCameraMetadata(api: NTGCallsDynamicAPI) -> String {
        let devicesRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.mediaDevicesSize, alignment: 8)
        devicesRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.mediaDevicesSize)
        let devRes = api.getMediaDevices(devicesRaw)
        defer {
            if devRes == 0 {
                api.mediaDevicesFree(devicesRaw)
            }
            devicesRaw.deallocate()
        }
        let camPtr = devicesRaw.load(fromByteOffset: NTGABI.mediaDevicesCamOffset, as: UnsafeRawPointer?.self)
        let camLen = devicesRaw.load(fromByteOffset: NTGABI.mediaDevicesCamLenOffset, as: Int.self)
        let defaultCamUID = AVCaptureDevice.default(for: .video)?.uniqueID
        return pickDeviceMetadata(ptr: camPtr, count: camLen, preferredUID: defaultCamUID) ?? ""
    }

    private func startCaptureAudioPipeline(api: NTGCallsDynamicAPI, handle: OpaquePointer, chatKey: Int64) -> Bool {
        stopCaptureAudioPipeline()
        stopPlaybackAudioPipeline()

        let engine = AVAudioEngine()
        let _ = engine.mainMixerNode
        let _ = engine.outputNode
        let inputNode = engine.inputNode
        var aecEnabled = false
        do {
            try inputNode.setVoiceProcessingEnabled(true)
            inputNode.isVoiceProcessingBypassed = false
            inputNode.isVoiceProcessingAGCEnabled = true
            if #available(macOS 14.0, *) {
                inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: true,
                    duckingLevel: .default
                )
            }
            aecEnabled = true
        } catch {
            voipLogger.warning("setVoiceProcessingEnabled(true) failed: \(error.localizedDescription, privacy: .public)")
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            voipLogger.warning("Invalid CoreAudio input format for full-duplex audio pipeline")
            return false
        }

        guard let floatFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let pitchShifter = OctavePitchShifter() else {
            voipLogger.warning("Failed to configure CoreAudio format/pitch processor for audio pipeline")
            return false
        }

        let playerNode = AVAudioPlayerNode()
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: floatFormat)

        setCaptureSource(
            api: api,
            handle: handle,
            chatKey: chatKey,
            mediaSource: 6, // NTG_MEDIA_SOURCE_EXTERNAL
            channelCount: 1,
            input: ""
        )

        let frameByteSize = 960 // 480 samples (10 ms) @ 48 kHz mono Int16
        let maxBufferedBytes = 48_000 // ~500 ms cap to accommodate 100ms VPIO tap bursts without dropping frames

        jokeBufferLock.lock()
        jokePendingPCM.removeAll(keepingCapacity: true)
        jokeBufferLock.unlock()

        let micLogLock = NSLock()
        var didLogFirstMicFrame = false

        inputNode.installTap(onBus: 0, bufferSize: 960, format: nil) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.lock()
            let muted = self.isMutedState
            let pitchEnabled = self.jokeVoiceEnabled
            self.lock.unlock()
            guard !muted else { return }

            let inCount = Int(buffer.frameLength)
            let inRate = buffer.format.sampleRate
            guard inCount > 0, inRate > 0 else { return }

            let targetRate = 48_000.0
            let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
            let outCount: Int
            var samples: [Int16]

            if let floatCh0 = buffer.floatChannelData?[0] {
                if abs(inRate - targetRate) < 1.0 {
                    outCount = inCount
                    samples = [Int16](repeating: 0, count: outCount)
                    for i in 0..<outCount {
                        let clamped = max(-1.0, min(1.0, floatCh0[i * stride]))
                        samples[i] = Int16(clamped * 32767.0)
                    }
                } else {
                    let ratio = targetRate / inRate
                    outCount = max(1, Int(floor(Double(inCount) * ratio)))
                    samples = [Int16](repeating: 0, count: outCount)
                    let step = inRate / targetRate
                    for i in 0..<outCount {
                        let pos = Double(i) * step
                        let idx0 = min(inCount - 1, Int(pos))
                        let idx1 = min(inCount - 1, idx0 + 1)
                        let frac = Float(pos - Double(idx0))
                        let s0 = floatCh0[idx0 * stride]
                        let s1 = floatCh0[idx1 * stride]
                        let interp = s0 + (s1 - s0) * frac
                        let clamped = max(-1.0, min(1.0, interp))
                        samples[i] = Int16(clamped * 32767.0)
                    }
                }
            } else if let int16Ch0 = buffer.int16ChannelData?[0] {
                if abs(inRate - targetRate) < 1.0 {
                    outCount = inCount
                    samples = [Int16](repeating: 0, count: outCount)
                    for i in 0..<outCount {
                        samples[i] = int16Ch0[i * stride]
                    }
                } else {
                    let ratio = targetRate / inRate
                    outCount = max(1, Int(floor(Double(inCount) * ratio)))
                    samples = [Int16](repeating: 0, count: outCount)
                    let step = inRate / targetRate
                    for i in 0..<outCount {
                        let pos = Double(i) * step
                        let idx0 = min(inCount - 1, Int(pos))
                        let idx1 = min(inCount - 1, idx0 + 1)
                        let frac = pos - Double(idx0)
                        let s0 = Double(int16Ch0[idx0 * stride])
                        let s1 = Double(int16Ch0[idx1 * stride])
                        samples[i] = Int16(max(-32768.0, min(32767.0, s0 + (s1 - s0) * frac)))
                    }
                }
            } else {
                return
            }

            micLogLock.lock()
            let shouldLogMic = !didLogFirstMicFrame
            if shouldLogMic {
                didLogFirstMicFrame = true
            }
            micLogLock.unlock()
            if shouldLogMic {
                let peak = samples.reduce(Int32(0)) { max($0, abs(Int32($1))) }
                voipLogger.warning("Captured first mic frame (rate=\(inRate, privacy: .public), channels=\(buffer.format.channelCount, privacy: .public), interleaved=\(buffer.format.isInterleaved, privacy: .public), in=\(inCount, privacy: .public), out=\(outCount, privacy: .public), ch0Peak=\(peak, privacy: .public))")
            }

            samples.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                self.voiceSuppressor.processInPlace(ptr, count: outCount)
                if pitchEnabled {
                    pitchShifter.processInPlace(ptr, count: outCount, enabled: true)
                }
            }

            let pcmData = samples.withUnsafeBytes { Data($0) }
            self.jokeBufferLock.lock()
            self.jokePendingPCM.append(pcmData)
            if self.jokePendingPCM.count > maxBufferedBytes {
                let overflow = self.jokePendingPCM.count - maxBufferedBytes
                self.jokePendingPCM.removeFirst(overflow)
            }
            self.jokeBufferLock.unlock()
        }

        let silenceFrame = Data(repeating: 0, count: frameByteSize)

        do {
            engine.prepare()
            try engine.start()
            playbackLock.lock()
            playerNode.volume = isSpeakerEnabledState ? 1.0 : 0.0
            playerNode.play()
            playbackAudioEngine = engine
            playbackPlayerNode = playerNode
            playbackFloatFormat = floatFormat
            pendingPlaybackBuffers = 0
            loggedFirstAudioFrame = false
            playbackLock.unlock()

            let timer = DispatchSource.makeTimerSource(queue: jokePacerQueue)
            timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let currentHandle = self.ntgInstance
                let currentChatKey = self.activeChatKey
                let muted = self.isMutedState
                self.lock.unlock()

                guard let currentHandle, currentChatKey != 0 else { return }

                let chunk: Data
                if muted {
                    chunk = silenceFrame
                } else {
                    self.jokeBufferLock.lock()
                    if self.jokePendingPCM.count >= frameByteSize {
                        chunk = Data(self.jokePendingPCM.prefix(frameByteSize))
                        self.jokePendingPCM.removeFirst(frameByteSize)
                    } else {
                        chunk = silenceFrame
                    }
                    self.jokeBufferLock.unlock()
                }

                let timestampMs = Int64(Date().timeIntervalSince1970 * 1000)
                chunk.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    let sendRes = api.sendExternalFrame(
                        currentHandle,
                        currentChatKey,
                        0, // NTG_STREAM_DEVICE_MICROPHONE
                        base,
                        frameByteSize,
                        timestampMs,
                        0
                    )
                    if sendRes != 0 {
                        voipLogger.warning("ntg_send_external_frame(mic) failed: \(api.errorDescription(code: sendRes), privacy: .public)")
                    }
                }
            }
            timer.resume()

            lock.lock()
            self.jokeAudioEngine = engine
            self.jokePacerTimer = timer
            lock.unlock()
            voipLogger.warning("Started full-duplex CoreAudio VoiceProcessing (AEC=\(aecEnabled, privacy: .public)) pipeline (48kHz mono)")
            return true
        } catch {
            inputNode.removeTap(onBus: 0)
            playerNode.stop()
            engine.stop()
            voipLogger.error("Failed to start full-duplex AVAudioEngine: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func stopCaptureAudioPipeline() {
        lock.lock()
        let engine = jokeAudioEngine
        let timer = jokePacerTimer
        jokeAudioEngine = nil
        jokePacerTimer = nil
        lock.unlock()

        timer?.cancel()
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
        }
        playbackLock.lock()
        let isSharedPlaybackEngine = (engine != nil && playbackAudioEngine === engine)
        let node = isSharedPlaybackEngine ? playbackPlayerNode : nil
        if isSharedPlaybackEngine {
            playbackAudioEngine = nil
            playbackPlayerNode = nil
            playbackFloatFormat = nil
            pendingPlaybackBuffers = 0
            loggedFirstAudioFrame = false
        }
        playbackLock.unlock()

        node?.stop()
        engine?.stop()
        jokeBufferLock.lock()
        jokePendingPCM.removeAll(keepingCapacity: false)
        jokeBufferLock.unlock()
    }

    fileprivate func enqueuePlaybackPCM(_ dataPtr: UnsafePointer<UInt8>, byteCount: Int) {
        let sampleCount = byteCount / 2
        guard sampleCount > 0 else { return }

        playbackLock.lock()
        guard let node = playbackPlayerNode,
              let format = playbackFloatFormat,
              pendingPlaybackBuffers < 30 else {
            playbackLock.unlock()
            return
        }
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = pcmBuffer.floatChannelData?[0] else {
            playbackLock.unlock()
            return
        }
        pcmBuffer.frameLength = AVAudioFrameCount(sampleCount)
        let int16Ptr = UnsafeRawPointer(dataPtr).bindMemory(to: Int16.self, capacity: sampleCount)
        var sumSquares: Float = 0.0
        for i in 0..<sampleCount {
            let sample = Float(int16Ptr[i]) / 32768.0
            dst[i] = sample
            sumSquares += sample * sample
        }
        let farEndRMS = isSpeakerEnabledState ? sqrt(sumSquares / Float(sampleCount)) : 0.0
        let shouldLogFirstAudio = !loggedFirstAudioFrame
        if shouldLogFirstAudio {
            loggedFirstAudioFrame = true
        }
        pendingPlaybackBuffers += 1
        let currentPending = pendingPlaybackBuffers
        let currentVolume = node.volume
        let isEngineRunning = playbackAudioEngine?.isRunning ?? false
        let now = CFAbsoluteTimeGetCurrent()
        let shouldLogPeriodic = shouldLogFirstAudio || (now - lastAudioStatsLogTime >= 2.0)
        if shouldLogPeriodic {
            lastAudioStatsLogTime = now
        }
        playbackLock.unlock()

        voiceSuppressor.updateFarEndRMS(farEndRMS)

        if shouldLogFirstAudio {
            voipLogger.warning("Received first remote audio frame (\(sampleCount, privacy: .public) samples, rms=\(String(format: "%.5f", farEndRMS), privacy: .public), pending=\(currentPending, privacy: .public), vol=\(String(format: "%.2f", currentVolume), privacy: .public), running=\(isEngineRunning, privacy: .public))")
        } else if shouldLogPeriodic {
            voipLogger.warning("Remote audio stats: rms=\(String(format: "%.5f", farEndRMS), privacy: .public) pending=\(currentPending, privacy: .public) vol=\(String(format: "%.2f", currentVolume), privacy: .public) running=\(isEngineRunning, privacy: .public)")
        }

        node.scheduleBuffer(pcmBuffer) { [weak self] in
            guard let self else { return }
            self.playbackLock.lock()
            if self.pendingPlaybackBuffers > 0 {
                self.pendingPlaybackBuffers -= 1
            }
            self.playbackLock.unlock()
        }
    }

    private func preferredCameraDimensions() -> (width: Int16, height: Int16) {
        guard let device = AVCaptureDevice.default(for: .video) else {
            return (1280, 720)
        }
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        if dims.width > 0 && dims.height > 0 && (Double(dims.width) / Double(dims.height)) < 1.5 {
            return (640, 480)
        }
        return (1280, 720)
    }

    fileprivate func handleRemoteVideoFrame(
        _ dataPtr: UnsafePointer<UInt8>,
        byteCount: Int,
        width: Int,
        height: Int,
        rotation: Int
    ) {
        let chromaW = (width + 1) / 2
        let chromaH = (height + 1) / 2
        let ySize = width * height
        let chromaSize = chromaW * chromaH
        guard width > 0, height > 0, byteCount >= ySize + 2 * chromaSize else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if lastVideoFrameNanos != 0 && now &- lastVideoFrameNanos < 33_000_000 {
            lock.unlock()
            return
        }
        lastVideoFrameNanos = now
        let shouldLogFirstVideo = !loggedFirstVideoFrame
        if shouldLogFirstVideo {
            loggedFirstVideoFrame = true
        }
        let callback = onRemoteVideoFrame
        lock.unlock()

        if shouldLogFirstVideo {
            voipLogger.info("Received first remote video frame (\(width, privacy: .public)x\(height, privacy: .public), rotation=\(rotation, privacy: .public), bytes=\(byteCount, privacy: .public))")
        }
        guard let callback else { return }

        let normalizedRot = ((rotation % 4) + 4) % 4
        let outWidth = (normalizedRot == 1 || normalizedRot == 3) ? height : width
        let outHeight = (normalizedRot == 1 || normalizedRot == 3) ? width : height

        let yPlane = dataPtr
        let uPlane = dataPtr.advanced(by: ySize)
        let vPlane = uPlane.advanced(by: chromaSize)

        var bgra = Data(count: outWidth * outHeight * 4)
        bgra.withUnsafeMutableBytes { rawOut in
            guard let out = rawOut.bindMemory(to: UInt8.self).baseAddress else { return }
            for row in 0..<height {
                let yRowOffset = row * width
                let uvRowOffset = (row >> 1) * chromaW
                for col in 0..<width {
                    let yVal = Int32(yPlane[yRowOffset + col])
                    let uvIdx = uvRowOffset + (col >> 1)
                    let uVal = Int32(uPlane[uvIdx]) - 128
                    let vVal = Int32(vPlane[uvIdx]) - 128

                    let c = yVal - 16
                    var r = (298 * c + 409 * vVal + 128) >> 8
                    var g = (298 * c - 100 * uVal - 208 * vVal + 128) >> 8
                    var b = (298 * c + 516 * uVal + 128) >> 8

                    if r < 0 { r = 0 } else if r > 255 { r = 255 }
                    if g < 0 { g = 0 } else if g > 255 { g = 255 }
                    if b < 0 { b = 0 } else if b > 255 { b = 255 }

                    let dstRow: Int
                    let dstCol: Int
                    switch normalizedRot {
                    case 1:
                        dstRow = col
                        dstCol = height - 1 - row
                    case 2:
                        dstRow = height - 1 - row
                        dstCol = width - 1 - col
                    case 3:
                        dstRow = width - 1 - col
                        dstCol = row
                    default:
                        dstRow = row
                        dstCol = col
                    }

                    let px = (dstRow * outWidth + dstCol) * 4
                    out[px] = UInt8(b)
                    out[px + 1] = UInt8(g)
                    out[px + 2] = UInt8(r)
                    out[px + 3] = 255
                }
            }
        }

        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        )
        guard let provider = CGDataProvider(data: bgra as CFData),
              let image = CGImage(
                width: outWidth,
                height: outHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: outWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return
        }
        callback(image)
    }

    private func startPlaybackAudioPipeline() {
        stopPlaybackAudioPipeline()

        guard let floatFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1) else {
            voipLogger.warning("Failed to create 48kHz playback AVAudioFormat")
            return
        }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: floatFormat)

        do {
            engine.prepare()
            try engine.start()
            playbackLock.lock()
            node.volume = isSpeakerEnabledState ? 1.0 : 0.0
            node.play()
            playbackAudioEngine = engine
            playbackPlayerNode = node
            playbackFloatFormat = floatFormat
            pendingPlaybackBuffers = 0
            loggedFirstAudioFrame = false
            playbackLock.unlock()
            voipLogger.info("Started external CoreAudio speaker playback pipeline (48kHz mono)")
        } catch {
            engine.stop()
            voipLogger.error("Failed to start CoreAudio playback AVAudioEngine: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func stopPlaybackAudioPipeline() {
        playbackLock.lock()
        let engine = playbackAudioEngine
        let node = playbackPlayerNode
        playbackAudioEngine = nil
        playbackPlayerNode = nil
        playbackFloatFormat = nil
        pendingPlaybackBuffers = 0
        loggedFirstAudioFrame = false
        playbackLock.unlock()

        lock.lock()
        let isSharedCaptureEngine = (engine != nil && jokeAudioEngine === engine)
        let timer = isSharedCaptureEngine ? jokePacerTimer : nil
        if isSharedCaptureEngine {
            jokeAudioEngine = nil
            jokePacerTimer = nil
        }
        lock.unlock()

        timer?.cancel()
        if isSharedCaptureEngine, let engine {
            engine.inputNode.removeTap(onBus: 0)
        }
        node?.stop()
        engine?.stop()
    }

    private func configureMediaStreams(api: NTGCallsDynamicAPI, handle: OpaquePointer, chatKey: Int64, isVideo: Bool) {
        let devicesRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.mediaDevicesSize, alignment: 8)
        devicesRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.mediaDevicesSize)
        let devRes = api.getMediaDevices(devicesRaw)
        defer {
            if devRes == 0 {
                api.mediaDevicesFree(devicesRaw)
            }
            devicesRaw.deallocate()
        }

        let micPtr = devicesRaw.load(fromByteOffset: NTGABI.mediaDevicesMicOffset, as: UnsafeRawPointer?.self)
        let micLen = devicesRaw.load(fromByteOffset: NTGABI.mediaDevicesMicLenOffset, as: Int.self)
        let camPtr = devicesRaw.load(fromByteOffset: NTGABI.mediaDevicesCamOffset, as: UnsafeRawPointer?.self)
        let camLen = devicesRaw.load(fromByteOffset: NTGABI.mediaDevicesCamLenOffset, as: Int.self)

        let defaultMicUID = defaultAudioDeviceUID(isInput: true)
        let defaultCamUID = isVideo ? AVCaptureDevice.default(for: .video)?.uniqueID : nil

        let micMetadata = pickDeviceMetadata(ptr: micPtr, count: micLen, preferredUID: defaultMicUID) ?? ""
        let camMetadata = isVideo ? (pickDeviceMetadata(ptr: camPtr, count: camLen, preferredUID: defaultCamUID) ?? "") : ""

        let spkInputCStr = strdup("")
        let playCamInputCStr = strdup("")
        let spkAudioRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.audioDescSize, alignment: 8)
        let playCamVideoRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.videoDescSize, alignment: 8)
        let playMediaRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.mediaDescSize, alignment: 8)
        spkAudioRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.audioDescSize)
        playCamVideoRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.videoDescSize)
        playMediaRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.mediaDescSize)
        defer {
            free(spkInputCStr)
            free(playCamInputCStr)
            spkAudioRaw.deallocate()
            playCamVideoRaw.deallocate()
            playMediaRaw.deallocate()
        }

        spkAudioRaw.storeBytes(of: Int32(6), toByteOffset: NTGABI.audioDescMediaSourceOffset, as: Int32.self) // NTG_MEDIA_SOURCE_EXTERNAL
        spkAudioRaw.storeBytes(of: UInt32(48_000), toByteOffset: NTGABI.audioDescSampleRateOffset, as: UInt32.self)
        spkAudioRaw.storeBytes(of: UInt8(1), toByteOffset: NTGABI.audioDescChannelCountOffset, as: UInt8.self)
        spkAudioRaw.storeBytes(of: spkInputCStr, toByteOffset: NTGABI.audioDescInputOffset, as: UnsafeMutablePointer<CChar>?.self)
        spkAudioRaw.storeBytes(of: false, toByteOffset: NTGABI.audioDescKeepOpenOffset, as: Bool.self)

        playCamVideoRaw.storeBytes(of: Int32(6), toByteOffset: NTGABI.videoDescMediaSourceOffset, as: Int32.self) // NTG_MEDIA_SOURCE_EXTERNAL
        playCamVideoRaw.storeBytes(of: Int16(1280), toByteOffset: NTGABI.videoDescWidthOffset, as: Int16.self)
        playCamVideoRaw.storeBytes(of: Int16(720), toByteOffset: NTGABI.videoDescHeightOffset, as: Int16.self)
        playCamVideoRaw.storeBytes(of: UInt8(30), toByteOffset: NTGABI.videoDescFPSOffset, as: UInt8.self)
        playCamVideoRaw.storeBytes(of: playCamInputCStr, toByteOffset: NTGABI.videoDescInputOffset, as: UnsafeMutablePointer<CChar>?.self)
        playCamVideoRaw.storeBytes(of: false, toByteOffset: NTGABI.videoDescKeepOpenOffset, as: Bool.self)

        playMediaRaw.storeBytes(of: spkAudioRaw, toByteOffset: NTGABI.mediaDescMicrophoneOffset, as: UnsafeMutableRawPointer?.self)
        playMediaRaw.storeBytes(of: spkAudioRaw, toByteOffset: NTGABI.mediaDescSpeakerOffset, as: UnsafeMutableRawPointer?.self)
        playMediaRaw.storeBytes(of: playCamVideoRaw, toByteOffset: NTGABI.mediaDescCameraOffset, as: UnsafeMutableRawPointer?.self)

        let playRes = api.setStreamSources(handle, chatKey, 1, UnsafeRawPointer(playMediaRaw))
        if playRes != 0 {
            voipLogger.warning("ntg_set_stream_sources(playback=external) failed: \(api.errorDescription(code: playRes), privacy: .public)")
        }

        lock.lock()
        cachedMicMetadata = micMetadata
        cachedCameraMetadata = camMetadata
        let isMicMuted = isMutedState
        lock.unlock()

        voipLogger.warning("Configured Telegram media streams: mic=\(!micMetadata.isEmpty, privacy: .public), video=\(isVideo, privacy: .public), cam=\(!camMetadata.isEmpty, privacy: .public)")

        // Always start unified full-duplex AVAudioEngine with VoiceProcessing AEC so speaker
        // playback serves as the echo-cancellation reference for microphone capture.
        if !startCaptureAudioPipeline(api: api, handle: handle, chatKey: chatKey) {
            startPlaybackAudioPipeline()
            setCaptureSource(
                api: api,
                handle: handle,
                chatKey: chatKey,
                mediaSource: 4, // NTG_MEDIA_SOURCE_DEVICE
                channelCount: 1,
                input: micMetadata,
                includeMic: !isMicMuted
            )
        }
    }

    private func pickDeviceMetadata(ptr: UnsafeRawPointer?, count: Int, preferredUID: String?) -> String? {
        guard let ptr, count > 0 else { return nil }
        func metadataAt(_ index: Int) -> String? {
            let metaPtr = ptr
                .advanced(by: index * NTGABI.deviceInfoSize)
                .load(fromByteOffset: NTGABI.deviceInfoMetadataOffset, as: UnsafePointer<CChar>?.self)
            return metaPtr.map { String(cString: $0) }
        }
        if let preferredUID {
            for idx in 0..<count {
                if let meta = metadataAt(idx), meta.contains(preferredUID) {
                    return meta
                }
            }
        }
        for idx in 0..<count {
            if let meta = metadataAt(idx), meta.contains("BuiltIn") {
                return meta
            }
        }
        return metadataAt(0)
    }
    #endif
}

#if os(macOS)
/// Real-time +1 octave pitch shifter (preserving 1.0x speaking tempo) backed directly by
/// CoreAudio's `kAudioUnitSubType_NewTimePitch` AudioUnit (48 kHz mono Int16 interface).
internal final class OctavePitchShifter: @unchecked Sendable {
    private final class InputFIFO: @unchecked Sendable {
        var samples: [Float] = []
        var readOffset: Int = 0

        func appendInt16(_ ptr: UnsafePointer<Int16>, count: Int) {
            if readOffset > 4096 {
                samples.removeFirst(readOffset)
                readOffset = 0
            }
            samples.reserveCapacity(samples.count + count)
            for i in 0..<count {
                samples.append(Float(ptr[i]) / 32768.0)
            }
        }

        func pop(into dest: UnsafeMutablePointer<Float>, count: Int) {
            let available = max(0, samples.count - readOffset)
            let toCopy = min(count, available)
            if toCopy > 0 {
                samples.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    dest.update(from: base.advanced(by: readOffset), count: toCopy)
                }
                readOffset += toCopy
            }
            if toCopy < count {
                dest.advanced(by: toCopy).initialize(repeating: 0, count: count - toCopy)
            }
        }

        func clear() {
            samples.removeAll(keepingCapacity: true)
            readOffset = 0
        }
    }

    private static let inputRenderCallback: AURenderCallback = { (
        inRefCon: UnsafeMutableRawPointer,
        _: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        _: UnsafePointer<AudioTimeStamp>,
        _: UInt32,
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>?
    ) -> OSStatus in
        guard let ioData else { return kAudioUnitErr_InvalidParameter }
        let fifo = Unmanaged<InputFIFO>.fromOpaque(inRefCon).takeUnretainedValue()
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard let mData = abl[0].mData else { return noErr }
        let dest = mData.assumingMemoryBound(to: Float.self)
        fifo.pop(into: dest, count: Int(inNumberFrames))
        return noErr
    }

    private let lock = NSLock()
    private let maxSliceFrames = 4096
    private let audioUnit: AudioUnit
    private let fifo = InputFIFO()
    private let unmanagedFIFO: Unmanaged<InputFIFO>
    private var renderScratch: [Float]
    private var sampleTime: Double = 0.0
    private var wasEnabled: Bool = false

    init?() {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter,
            componentSubType: kAudioUnitSubType_NewTimePitch,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            return nil
        }

        var unitOpt: AudioUnit?
        guard AudioComponentInstanceNew(component, &unitOpt) == noErr, let unit = unitOpt else {
            return nil
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        guard AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, asbdSize) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &asbd, asbdSize) == noErr
        else {
            AudioComponentInstanceDispose(unit)
            return nil
        }

        var maxFrames = UInt32(4096)
        guard AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFrames,
            UInt32(MemoryLayout<UInt32>.size)
        ) == noErr else {
            AudioComponentInstanceDispose(unit)
            return nil
        }

        let retainedFIFO = Unmanaged.passRetained(fifo)
        var callbackStruct = AURenderCallbackStruct(
            inputProc: Self.inputRenderCallback,
            inputProcRefCon: retainedFIFO.toOpaque()
        )
        guard AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        ) == noErr else {
            retainedFIFO.release()
            AudioComponentInstanceDispose(unit)
            return nil
        }

        guard AudioUnitSetParameter(unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, 1.0, 0) == noErr,
              AudioUnitSetParameter(unit, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, 1200.0, 0) == noErr,
              AudioUnitSetParameter(unit, kNewTimePitchParam_Smoothness, kAudioUnitScope_Global, 0, 8.0, 0) == noErr,
              AudioUnitInitialize(unit) == noErr
        else {
            retainedFIFO.release()
            AudioComponentInstanceDispose(unit)
            return nil
        }

        self.audioUnit = unit
        self.unmanagedFIFO = retainedFIFO
        self.renderScratch = Array(repeating: 0, count: 4096)
    }

    deinit {
        AudioUnitUninitialize(audioUnit)
        AudioComponentInstanceDispose(audioUnit)
        unmanagedFIFO.release()
    }

    func processInPlace(_ samples: UnsafeMutablePointer<Int16>, count: Int, enabled: Bool) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }

        guard enabled else {
            if wasEnabled {
                AudioUnitReset(audioUnit, kAudioUnitScope_Global, 0)
                fifo.clear()
                sampleTime = 0.0
                wasEnabled = false
            }
            return
        }

        if !wasEnabled {
            AudioUnitReset(audioUnit, kAudioUnitScope_Global, 0)
            fifo.clear()
            sampleTime = 0.0
            wasEnabled = true
        }

        fifo.appendInt16(samples, count: count)

        var rendered = 0
        while rendered < count {
            let sliceFrames = min(maxSliceFrames, count - rendered)
            var actionFlags: AudioUnitRenderActionFlags = []
            var timeStamp = AudioTimeStamp()
            timeStamp.mSampleTime = sampleTime
            timeStamp.mFlags = .sampleTimeValid

            let status: OSStatus = renderScratch.withUnsafeMutableBufferPointer { buf in
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(sliceFrames * MemoryLayout<Float>.size),
                        mData: UnsafeMutableRawPointer(buf.baseAddress)
                    )
                )
                return AudioUnitRender(audioUnit, &actionFlags, &timeStamp, 0, UInt32(sliceFrames), &bufferList)
            }
            sampleTime += Double(sliceFrames)

            guard status == noErr else {
                voipLogger.warning("NewTimePitch AudioUnitRender failed with OSStatus \(status, privacy: .public)")
                break
            }

            for j in 0..<sliceFrames {
                let clamped = max(-1.0, min(1.0, renderScratch[j]))
                samples[rendered + j] = Int16((clamped * 32767.0).rounded())
            }
            rendered += sliceFrames
        }
    }
}
#endif

/// Real-time 48 kHz mono DSP stage combining an 80 Hz 2nd-order Butterworth high-pass filter,
/// stationary background noise suppression, and far-end residual echo suppression (NLP).
public final class VoiceNoiseAndEchoSuppressor: @unchecked Sendable {
    private let lock = NSLock()

    // 80 Hz 2nd-order Butterworth high-pass filter @ 48 kHz (Direct Form II Transposed)
    private let b0: Float
    private let b1: Float
    private let b2: Float
    private let a1: Float
    private let a2: Float
    private var z1: Float = 0.0
    private var z2: Float = 0.0

    // Adaptive noise floor and far-end acoustic echo envelope
    private var noiseFloor: Float = 0.0025
    private var farEndEnvelope: Float = 0.0
    private var currentGain: Float = 1.0
    private var scratch: [Float] = []

    public init(sampleRate: Double = 48_000.0, cutoffHz: Double = 80.0) {
        let w0 = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / sqrt(2.0) // Q = 1 / sqrt(2) Butterworth
        let a0 = 1.0 + alpha

        self.b0 = Float(((1.0 + cosW0) * 0.5) / a0)
        self.b1 = Float(-(1.0 + cosW0) / a0)
        self.b2 = Float(((1.0 + cosW0) * 0.5) / a0)
        self.a1 = Float((-2.0 * cosW0) / a0)
        self.a2 = Float((1.0 - alpha) / a0)
    }

    public func reset() {
        lock.lock()
        z1 = 0.0
        z2 = 0.0
        noiseFloor = 0.0025
        farEndEnvelope = 0.0
        currentGain = 1.0
        lock.unlock()
    }

    public func updateFarEndRMS(_ rms: Float) {
        let clamped = max(0.0, min(1.0, rms))
        lock.lock()
        // Smooth peak envelope representing ~150 ms room/speaker acoustic tail per 10 ms frame
        farEndEnvelope = max(farEndEnvelope * 0.935, clamped)
        lock.unlock()
    }

    public func processInPlace(_ samples: UnsafeMutablePointer<Int16>, count: Int) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }

        if scratch.count < count {
            scratch = [Float](repeating: 0.0, count: count)
        }

        let subBlockSize = 480 // 10 ms @ 48 kHz
        let attackCoeff: Float = 1.0 - exp(-1.0 / (0.005 * 48_000.0)) // ~5 ms attack
        let releaseCoeff: Float = 1.0 - exp(-1.0 / (0.120 * 48_000.0)) // ~120 ms release

        var offset = 0
        while offset < count {
            let blockLen = min(subBlockSize, count - offset)

            // 1. Apply 80 Hz HPF to scratch buffer and compute sub-block RMS
            var sumSquares: Float = 0.0
            for j in 0..<blockLen {
                let x = Float(samples[offset + j]) / 32768.0
                let y = b0 * x + z1
                z1 = b1 * x - a1 * y + z2
                z2 = b2 * x - a2 * y
                scratch[j] = y
                sumSquares += y * y
            }
            let frameRMS = sqrt(sumSquares / Float(blockLen))

            // 2. Adapt stationary noise floor slowly when far-end speaker is quiet or energy is low
            if farEndEnvelope < 0.015 || frameRMS < noiseFloor * 1.5 {
                if frameRMS < noiseFloor {
                    noiseFloor = noiseFloor * 0.92 + frameRMS * 0.08
                } else if frameRMS < noiseFloor * 2.5 {
                    noiseFloor = noiseFloor * 0.995 + frameRMS * 0.005
                }
                noiseFloor = max(0.0005, min(0.02, noiseFloor))
            }

            // 3. Determine target suppression gain (NLP echo gate vs stationary noise vs speech)
            let noiseThreshold = max(0.004, noiseFloor * 2.2)
            let targetGain: Float
            if farEndEnvelope > 0.02 && frameRMS < farEndEnvelope * 0.45 {
                targetGain = 0.05 // -26 dB residual speaker echo attenuation
            } else if frameRMS < noiseThreshold {
                targetGain = 0.06 // -24 dB stationary background noise attenuation
            } else {
                targetGain = 1.0
            }

            // 4. Smooth per-sample gain envelope
            let coeff = targetGain > currentGain ? attackCoeff : releaseCoeff
            for j in 0..<blockLen {
                currentGain += (targetGain - currentGain) * coeff
                let out = max(-1.0, min(1.0, scratch[j] * currentGain))
                samples[offset + j] = Int16((out * 32767.0).rounded())
            }

            // Decay far-end tail per 10 ms sub-block so silence resumes cleanly when playback stops
            farEndEnvelope *= 0.935
            offset += blockLen
        }
    }
}
