import Foundation
import OSLog
#if os(macOS)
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

    static let mediaDescSize = 32
    static let mediaDescMicrophoneOffset = 0
    static let mediaDescSpeakerOffset = 8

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
    static let deviceInfoSize = 16
    static let deviceInfoMetadataOffset = 8

    static let logMessageLevelOffset = 0
    static let logMessageTextOffset = 24
}

private final class NTGCallCallbackContext: @unchecked Sendable {
    let callID: String
    let chatKey: Int64
    let emitSignaling: (@Sendable (String, String) -> Void)?

    init(callID: String, chatKey: Int64, emitSignaling: (@Sendable (String, String) -> Void)?) {
        self.callID = callID
        self.chatKey = chatKey
        self.emitSignaling = emitSignaling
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
    voipLogger.info("ntgcalls connection state=\(state, privacy: .public) kind=\(kind, privacy: .public) callID=\(ctx.callID, privacy: .public)")
}

private let ntgLogTrampoline: @convention(c) (UnsafeRawPointer, UnsafeMutableRawPointer?) -> Void = { msgPtr, _ in
    let level = msgPtr.load(fromByteOffset: NTGABI.logMessageLevelOffset, as: Int32.self)
    let textPtr = msgPtr.load(fromByteOffset: NTGABI.logMessageTextOffset, as: UnsafePointer<CChar>?.self)
    let text = textPtr.map { String(cString: $0) } ?? ""
    if level >= 4 {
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
    let mute: MuteFn
    let unmute: UnmuteFn
    let stop: StopFn
    let onSignalingDataCallback: OnSignalingDataCallbackFn
    let onConnectionChangeCallback: OnConnectionChangeCallbackFn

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
              let mute: MuteFn = sym("ntg_mute"),
              let unmute: UnmuteFn = sym("ntg_unmute"),
              let stop: StopFn = sym("ntg_stop"),
              let onSignalingDataCallback: OnSignalingDataCallbackFn = sym("ntg_on_signaling_data_callback"),
              let onConnectionChangeCallback: OnConnectionChangeCallbackFn = sym("ntg_on_connection_change_callback")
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
        self.mute = mute
        self.unmute = unmute
        self.stop = stop
        self.onSignalingDataCallback = onSignalingDataCallback
        self.onConnectionChangeCallback = onConnectionChangeCallback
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

    private let lock = NSLock()
    private var activeCallID: String?
    #if os(macOS)
    private var activeChatKey: Int64 = 0
    private var ntgInstance: OpaquePointer?
    private var callbackContext: Unmanaged<NTGCallCallbackContext>?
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

    public func start(payload: TelegramCallReadyPayload) {
        stop()

        #if os(macOS)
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
            emitSignaling: onEmitSignalingData
        )
        let unmanagedCtx = Unmanaged.passRetained(ctx)
        let rawCtx = unmanagedCtx.toOpaque()

        lock.lock()
        activeCallID = payload.callID
        activeChatKey = chatKey
        ntgInstance = handle
        callbackContext = unmanagedCtx
        lock.unlock()

        _ = api.onSignalingDataCallback(handle, ntgSignalingTrampoline, rawCtx)
        _ = api.onConnectionChangeCallback(handle, ntgConnectionChangeTrampoline, rawCtx)

        let createRes = api.createP2PCall(handle, chatKey)
        if createRes != 0 {
            voipLogger.error("ntg_create_p2p_call failed: \(api.errorDescription(code: createRes), privacy: .public)")
            stop()
            return
        }

        let exchangeRes = authKey.withUnsafeBytes { bytes in
            api.skipExchange(handle, chatKey, bytes.bindMemory(to: UInt8.self).baseAddress, authKey.count, payload.isOutgoing)
        }
        if exchangeRes != 0 {
            voipLogger.error("ntg_skip_exchange failed: \(api.errorDescription(code: exchangeRes), privacy: .public)")
            stop()
            return
        }

        configureAudioStreams(api: api, handle: handle, chatKey: chatKey)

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
            stop()
            return
        }

        voipLogger.info("Started ntgcalls P2P call \(payload.callID, privacy: .public) (outgoing=\(payload.isOutgoing, privacy: .public), servers=\(serverCount, privacy: .public))")
        #else
        lock.lock()
        activeCallID = payload.callID
        lock.unlock()
        voipLogger.info("Telegram call \(payload.callID, privacy: .public) DH key established on iOS (\(payload.connections.count) servers); handoff via Telegram iOS app.")
        #endif
    }

    public func receiveSignalingData(callID: String, dataBase64: String) {
        #if os(macOS)
        lock.lock()
        let current = activeCallID
        let chatKey = activeChatKey
        let handle = ntgInstance
        lock.unlock()

        guard current == callID, let handle, let api = NTGCallsDynamicAPI.shared else { return }
        guard let data = Data(base64Encoded: dataBase64), !data.isEmpty else { return }

        let res = data.withUnsafeBytes { bytes in
            api.sendSignalingData(handle, chatKey, bytes.bindMemory(to: UInt8.self).baseAddress, data.count)
        }
        if res != 0 {
            voipLogger.warning("ntg_send_signaling_data failed: \(api.errorDescription(code: res), privacy: .public)")
        }
        #else
        _ = (callID, dataBase64)
        #endif
    }

    public func setMuted(_ muted: Bool) {
        #if os(macOS)
        lock.lock()
        let handle = ntgInstance
        let chatKey = activeChatKey
        lock.unlock()

        guard let handle, let api = NTGCallsDynamicAPI.shared else { return }
        var state = false
        let res = muted ? api.mute(handle, chatKey, &state) : api.unmute(handle, chatKey, &state)
        if res != 0 {
            voipLogger.warning("ntg_\(muted ? "mute" : "unmute", privacy: .public) failed: \(api.errorDescription(code: res), privacy: .public)")
        }
        #else
        _ = muted
        #endif
    }

    public func stop() {
        #if os(macOS)
        lock.lock()
        let handle = ntgInstance
        let chatKey = activeChatKey
        let ctx = callbackContext
        activeCallID = nil
        activeChatKey = 0
        ntgInstance = nil
        callbackContext = nil
        lock.unlock()

        if let handle, let api = NTGCallsDynamicAPI.shared {
            _ = api.stop(handle, chatKey)
            api.instanceDestroy(handle)
        }
        ctx?.release()
        #else
        lock.lock()
        activeCallID = nil
        lock.unlock()
        #endif
    }

    #if os(macOS)
    private func configureAudioStreams(api: NTGCallsDynamicAPI, handle: OpaquePointer, chatKey: Int64) {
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
        let spkPtr = devicesRaw.load(fromByteOffset: NTGABI.mediaDevicesSpkOffset, as: UnsafeRawPointer?.self)
        let spkLen = devicesRaw.load(fromByteOffset: NTGABI.mediaDevicesSpkLenOffset, as: Int.self)

        let defaultMicUID = defaultAudioDeviceUID(isInput: true)
        let defaultSpkUID = defaultAudioDeviceUID(isInput: false)

        let micMetadata = pickDeviceMetadata(ptr: micPtr, count: micLen, preferredUID: defaultMicUID) ?? ""
        let spkMetadata = pickDeviceMetadata(ptr: spkPtr, count: spkLen, preferredUID: defaultSpkUID) ?? ""

        let micInputCStr = strdup(micMetadata)
        let spkInputCStr = strdup(spkMetadata)
        let micAudioRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.audioDescSize, alignment: 8)
        let spkAudioRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.audioDescSize, alignment: 8)
        let capMediaRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.mediaDescSize, alignment: 8)
        let playMediaRaw = UnsafeMutableRawPointer.allocate(byteCount: NTGABI.mediaDescSize, alignment: 8)
        micAudioRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.audioDescSize)
        spkAudioRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.audioDescSize)
        capMediaRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.mediaDescSize)
        playMediaRaw.initializeMemory(as: UInt8.self, repeating: 0, count: NTGABI.mediaDescSize)
        defer {
            free(micInputCStr)
            free(spkInputCStr)
            micAudioRaw.deallocate()
            spkAudioRaw.deallocate()
            capMediaRaw.deallocate()
            playMediaRaw.deallocate()
        }

        micAudioRaw.storeBytes(of: Int32(4), toByteOffset: NTGABI.audioDescMediaSourceOffset, as: Int32.self)
        micAudioRaw.storeBytes(of: UInt32(48_000), toByteOffset: NTGABI.audioDescSampleRateOffset, as: UInt32.self)
        micAudioRaw.storeBytes(of: UInt8(1), toByteOffset: NTGABI.audioDescChannelCountOffset, as: UInt8.self)
        micAudioRaw.storeBytes(of: micInputCStr, toByteOffset: NTGABI.audioDescInputOffset, as: UnsafeMutablePointer<CChar>?.self)
        micAudioRaw.storeBytes(of: false, toByteOffset: NTGABI.audioDescKeepOpenOffset, as: Bool.self)
        capMediaRaw.storeBytes(of: micAudioRaw, toByteOffset: NTGABI.mediaDescMicrophoneOffset, as: UnsafeMutableRawPointer?.self)

        let capRes = api.setStreamSources(handle, chatKey, 0, UnsafeRawPointer(capMediaRaw))
        if capRes != 0 {
            voipLogger.warning("ntg_set_stream_sources(capture) failed: \(api.errorDescription(code: capRes), privacy: .public)")
        }

        spkAudioRaw.storeBytes(of: Int32(4), toByteOffset: NTGABI.audioDescMediaSourceOffset, as: Int32.self)
        spkAudioRaw.storeBytes(of: UInt32(48_000), toByteOffset: NTGABI.audioDescSampleRateOffset, as: UInt32.self)
        spkAudioRaw.storeBytes(of: UInt8(2), toByteOffset: NTGABI.audioDescChannelCountOffset, as: UInt8.self)
        spkAudioRaw.storeBytes(of: spkInputCStr, toByteOffset: NTGABI.audioDescInputOffset, as: UnsafeMutablePointer<CChar>?.self)
        spkAudioRaw.storeBytes(of: false, toByteOffset: NTGABI.audioDescKeepOpenOffset, as: Bool.self)
        playMediaRaw.storeBytes(of: spkAudioRaw, toByteOffset: NTGABI.mediaDescSpeakerOffset, as: UnsafeMutableRawPointer?.self)

        let playRes = api.setStreamSources(handle, chatKey, 1, UnsafeRawPointer(playMediaRaw))
        if playRes != 0 {
            voipLogger.warning("ntg_set_stream_sources(playback) failed: \(api.errorDescription(code: playRes), privacy: .public)")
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
