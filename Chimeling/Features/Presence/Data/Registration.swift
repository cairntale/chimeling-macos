import Foundation
import OpenAPIRuntime

struct RegistrationOutcome: Sendable {
    var alreadySatisfied: Bool
    var appID: String?
}

enum RegistrationError: Error, LocalizedError {
    case superseded
    case unauthorized
    case deviceReplaced
    case iconUnprocessable
    case iconMissing
    case cacheUnavailable
    case keychain(OSStatus)
    case requestFailed(operation: String, status: Int)

    var errorDescription: String? {
        switch self {
        case .superseded:
            "Registration superseded"
        case .unauthorized:
            "Presence authorization failed"
        case .deviceReplaced:
            "Device registration changed, retry required"
        case .iconUnprocessable:
            "Icon was not accepted"
        case .iconMissing:
            "Icon is missing for app registration"
        case .cacheUnavailable:
            "Registration cache is not loaded"
        case .keychain(let status):
            "Keychain failed: \(status)"
        case .requestFailed(let operation, let status):
            "\(operation) failed: \(status)"
        }
    }
}

final class Registration {
    private let client: any APIProtocol
    private let cache: RegistrationCache
    private let icons: AppIconProvider
    let currentUserID: () -> String?
    private var appsLoadedForDeviceID: String?
    /// Accepted by the server, not in the Keychain yet.
    private var pendingDevices: [String: (id: String, name: String)] = [:]
    private var deviceIDTasks: [String: Task<String, Error>] = [:]

    init(
        client: any APIProtocol,
        cache: RegistrationCache,
        icons: AppIconProvider,
        currentUserID: @escaping () -> String?
    ) {
        self.client = client
        self.cache = cache
        self.icons = icons
        self.currentUserID = currentUserID
    }

    func cachedDeviceID() throws -> String? {
        guard let userID = currentUserID() else { return nil }
        return try keychain { try DeviceIdentity.load(for: userID) }
    }

    func ensureDeviceID() async throws -> String {
        guard let userID = currentUserID() else { throw RegistrationError.unauthorized }
        if let id = try cachedDeviceID() {
            pendingDevices[userID] = nil
            try cache.load(deviceID: id)
            if appsLoadedForDeviceID != id { appsLoadedForDeviceID = nil }
            return id
        }
        if let pending = pendingDevices[userID] {
            try commitPendingDevice(pending.id, name: pending.name, for: userID)
            return pending.id
        }

        let task: Task<String, Error>
        if let existing = deviceIDTasks[userID] {
            task = existing
        } else {
            task = Task { @MainActor in
                defer { self.deviceIDTasks[userID] = nil }
                return try await self.registerDevice(for: userID)
            }
            deviceIDTasks[userID] = task
        }
        let result = await task.result
        guard currentUserID() == userID else { throw RegistrationError.superseded }
        return try result.get()
    }

    private func registerDevice(for userID: String) async throws -> String {
        guard currentUserID() == userID else { throw RegistrationError.superseded }
        let name = DeviceName.current
        // TODO: Switching accounts before token lookup may register an extra device for the new user.
        let output = try await client.registerDevice(
            .init(body: .json(.init(name: name, platform: .darwin)))
        )
        switch output {
        case .created(let created):
            let device = try created.body.json
            guard device.userId == userID else { throw RegistrationError.superseded }
            try commitPendingDevice(device.id, name: name, for: userID)
            return device.id
        case .unauthorized:
            throw RegistrationError.unauthorized
        case .badRequest:
            throw RegistrationError.requestFailed(operation: "registerDevice", status: 400)
        case .undocumented(let status, _):
            try reject("registerDevice", status: status)
        }
    }

    func syncDeviceName() async throws {
        let deviceID = try await ensureDeviceID()
        let name = DeviceName.current
        if try cache.cachedDevice()?.name == name { return }
        let output = try await client.updateDevice(
            .init(path: .init(deviceId: deviceID), body: .json(.init(name: name)))
        )
        try requireCurrentDevice(deviceID)
        switch output {
        case .ok:
            try cache.setDeviceName(name)
        case .forbidden, .notFound:
            try await invalidateDevice()
        case .unauthorized:
            throw RegistrationError.unauthorized
        case .badRequest:
            throw RegistrationError.requestFailed(operation: "updateDevice", status: 400)
        case .undocumented(let status, _):
            try reject("updateDevice", status: status)
        }
    }

    func run(for presence: Presence) async throws -> RegistrationOutcome {
        guard let activity = presence.activity else {
            return RegistrationOutcome(alreadySatisfied: true, appID: nil)
        }
        return try await run(activity: activity)
    }

    // During a switch, Clerk and the single-device SwiftData cache can change at different times.
    func requireCurrentDevice(_ id: String) throws {
        guard try cachedDeviceID() == id, try cache.cachedDevice()?.id == id else {
            throw RegistrationError.superseded
        }
    }

    func invalidateDevice() async throws {
        guard let userID = currentUserID() else { throw RegistrationError.superseded }
        pendingDevices[userID] = nil
        try keychain { try DeviceIdentity.delete(for: userID) }
        _ = try await ensureDeviceID()
    }

    func invalidateApp(identifier: String) throws {
        try cache.dropApp(identifier: identifier)
    }

    private func run(activity: FocusedActivity) async throws -> RegistrationOutcome {
        let userID = currentUserID()
        let initialID = try await ensureDeviceID()
        var didWork = false
        if appsLoadedForDeviceID != initialID, try cache.appsEmpty() {
            try await hydrate(deviceID: initialID)
            didWork = true
        }
        // Hydration can replace a device rejected by the server.
        guard currentUserID() == userID else { throw RegistrationError.superseded }
        guard let deviceID = try cache.cachedDevice()?.id else {
            throw RegistrationError.cacheUnavailable
        }
        guard try cachedDeviceID() == deviceID else { throw RegistrationError.superseded }
        appsLoadedForDeviceID = deviceID

        let png = icons.png(for: activity.identifier)
        let iconHash = png.map(SHA256Hex.hash)

        if let hash = iconHash, let png {
            didWork = try await ensureIcon(hash: hash, png: png, deviceID: deviceID) || didWork
        }

        let existing = try cache.findApp(identifier: activity.identifier)
        if let existing {
            let hashKnown = if let iconHash { try cache.hasIcon(iconHash) } else { true }
            let iconOK = iconHash == existing.iconHash && (iconHash == nil || hashKnown)
            if existing.name == activity.name, iconOK {
                return RegistrationOutcome(alreadySatisfied: !didWork, appID: existing.appID)
            }
        }

        let row: CachedApp
        if let existing {
            row = try await patchApp(deviceID: deviceID, existing: existing, activity: activity, iconHash: iconHash)
        } else {
            row = try await registerApp(deviceID: deviceID, activity: activity, iconHash: iconHash)
        }
        return RegistrationOutcome(alreadySatisfied: false, appID: row.appID)
    }

    private func hydrate(deviceID: String) async throws {
        let output = try await client.listApps(.init(path: .init(deviceId: deviceID)))
        try requireCurrentDevice(deviceID)
        switch output {
        case .ok(let ok):
            let apps = try ok.body.json
            let cached = apps.map {
                CachedApp(
                    identifier: $0.identifier,
                    appID: $0.id,
                    name: $0.name,
                    iconHash: $0.iconHash
                )
            }
            let icons = cached.compactMap(\.iconHash)
            try cache.replace(apps: cached, iconHashes: icons)
        case .forbidden, .notFound:
            try await invalidateDevice()
        case .unauthorized:
            throw RegistrationError.unauthorized
        case .undocumented(let status, _):
            try reject("listApps", status: status)
        }
    }

    private func ensureIcon(hash: String, png: Data, deviceID: String) async throws -> Bool {
        if try cache.hasIcon(hash) {
            return false
        }

        let head = try await client.checkIconExistence(.init(path: .init(hash: hash)))
        try requireCurrentDevice(deviceID)
        switch head {
        case .ok:
            try cache.addIcon(hash)
            return true
        case .notFound:
            break
        case .undocumented(let status, _):
            try reject("checkIconExistence", status: status)
        }

        try cache.dropIcon(hash)

        let posted = try await client.registerIcon(.init(body: .png(HTTPBody(png))))
        try requireCurrentDevice(deviceID)
        switch posted {
        case .created, .conflict:
            try cache.addIcon(hash)
            return true
        case .contentTooLarge, .unsupportedMediaType:
            try cache.dropIcon(hash)
            throw RegistrationError.iconUnprocessable
        case .unauthorized:
            throw RegistrationError.unauthorized
        case .undocumented(let status, _):
            try reject("registerIcon", status: status)
        }
    }

    private func registerApp(
        deviceID: String,
        activity: FocusedActivity,
        iconHash: String?
    ) async throws -> CachedApp {
        let output = try await client.registerApp(
            .init(
                path: .init(deviceId: deviceID),
                body: .json(.init(name: activity.name, identifier: activity.identifier, iconHash: iconHash))
            )
        )
        try requireCurrentDevice(deviceID)
        switch output {
        case .created(let created):
            let app = try created.body.json
            let row = CachedApp(
                identifier: activity.identifier,
                appID: app.id,
                name: activity.name,
                iconHash: iconHash
            )
            try cache.upsert(row)
            return row
        case .forbidden, .notFound:
            try await invalidateDevice()
            throw RegistrationError.deviceReplaced
        case .unprocessableContent:
            if let iconHash {
                try cache.dropIcon(iconHash)
            }
            throw RegistrationError.iconMissing
        case .unauthorized:
            throw RegistrationError.unauthorized
        case .badRequest:
            throw RegistrationError.requestFailed(operation: "registerApp", status: 400)
        case .undocumented(let status, _):
            try reject("registerApp", status: status)
        }
    }

    private func patchApp(
        deviceID: String,
        existing: CachedApp,
        activity: FocusedActivity,
        iconHash: String?
    ) async throws -> CachedApp {
        let output = try await client.updateApp(
            .init(
                path: .init(deviceId: deviceID, appId: existing.appID),
                body: .json(.init(name: activity.name, iconHash: iconHash))
            )
        )
        try requireCurrentDevice(deviceID)
        switch output {
        case .ok:
            let row = CachedApp(
                identifier: activity.identifier,
                appID: existing.appID,
                name: activity.name,
                iconHash: iconHash
            )
            try cache.upsert(row)
            return row
        case .notFound:
            try cache.dropApp(identifier: activity.identifier)
            return try await registerApp(deviceID: deviceID, activity: activity, iconHash: iconHash)
        case .forbidden:
            try await invalidateDevice()
            throw RegistrationError.deviceReplaced
        case .unprocessableContent:
            if let iconHash {
                try cache.dropIcon(iconHash)
            }
            throw RegistrationError.iconMissing
        case .unauthorized:
            throw RegistrationError.unauthorized
        case .badRequest:
            throw RegistrationError.requestFailed(operation: "updateApp", status: 400)
        case .undocumented(let status, _):
            try reject("updateApp", status: status)
        }
    }

    private func commitPendingDevice(_ id: String, name: String, for userID: String) throws {
        pendingDevices[userID] = (id, name)
        try keychain { try DeviceIdentity.save(id, for: userID) }
        pendingDevices[userID] = nil
        guard currentUserID() == userID else { throw RegistrationError.superseded }
        try cache.load(deviceID: id)
        try cache.setDeviceName(name)
        appsLoadedForDeviceID = id
    }

    private func reject(_ operation: String, status: Int) throws -> Never {
        if status == 401 {
            throw RegistrationError.unauthorized
        }
        throw RegistrationError.requestFailed(operation: operation, status: status)
    }

    private func keychain<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch let failure as DeviceIdentity.Failure {
            throw RegistrationError.keychain(failure.status)
        }
    }
}

enum DeviceName {
    static var current: String {
        let name = Host.current().localizedName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty {
            return name
        }
        return "Unknown"
    }
}
