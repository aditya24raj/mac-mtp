import CLibMTP
import Foundation

protocol MTPDeviceDiscovering: Sendable {
    func scan() async throws -> [MTPDeviceDescriptor]
}

enum MTPDiscoveryError: LocalizedError, Sendable {
    case detectionFailed(code: UInt32)

    var errorDescription: String? {
        switch self {
        case let .detectionFailed(code):
            "libmtp could not scan USB devices (error \(code)). Check the USB cable and macOS USB permission."
        }
    }
}

actor LibMTPDeviceDiscovery: MTPDeviceDiscovering {
    private struct USBKey: Hashable, Sendable {
        let vendorID: UInt16
        let productID: UInt16
        let busLocation: UInt32
        let deviceNumber: UInt8
    }

    private nonisolated static let initializeLibrary: Void = {
        LIBMTP_Init()
    }()

    /// Reopening a ready device on every scan would contend with the FSKit
    /// extension's MTP session, so cached metadata is reused. Storage
    /// can still change under a connected phone, so refresh it occasionally.
    ///
    /// This is measured in elapsed time rather than in scans: hotplug callbacks
    /// drive scans at whatever rate the USB bus changes, which may be once an
    /// hour or ten times a second.
    private static let metadataRefreshInterval: TimeInterval = 60

    private var cachedDevicesByUSBKey: [USBKey: MTPDeviceDescriptor]
    private var lastMetadataRefresh: Date?

    init(cachedDevices: [MTPDeviceDescriptor] = []) {
        cachedDevicesByUSBKey = Dictionary(
            uniqueKeysWithValues: cachedDevices.map {
                (
                    USBKey(
                        vendorID: $0.vendorID,
                        productID: $0.productID,
                        busLocation: $0.busLocation,
                        deviceNumber: $0.deviceNumber
                    ),
                    $0
                )
            }
        )
    }

    func scan() async throws -> [MTPDeviceDescriptor] {
        let cachedDevicesByUSBKey = self.cachedDevicesByUSBKey
        let now = Date()
        let refreshesMetadata = lastMetadataRefresh == nil
            || now.timeIntervalSince(lastMetadataRefresh ?? now) >= Self.metadataRefreshInterval
        if refreshesMetadata || lastMetadataRefresh == nil {
            lastMetadataRefresh = now
        }
        let devices = try await Task.detached(priority: .utility) {
            try Self.scanSynchronously(
                cachedDevicesByUSBKey: cachedDevicesByUSBKey,
                refreshesMetadata: refreshesMetadata
            )
        }.value
        self.cachedDevicesByUSBKey = Dictionary(
            uniqueKeysWithValues: devices.map {
                (
                    USBKey(
                        vendorID: $0.vendorID,
                        productID: $0.productID,
                        busLocation: $0.busLocation,
                        deviceNumber: $0.deviceNumber
                    ),
                    $0
                )
            }
        )
        return devices
    }

    private nonisolated static func scanSynchronously(
        cachedDevicesByUSBKey: [USBKey: MTPDeviceDescriptor],
        refreshesMetadata: Bool
    ) throws -> [MTPDeviceDescriptor] {
        _ = initializeLibrary

        var rawDevices: UnsafeMutablePointer<LIBMTP_raw_device_t>?
        var deviceCount: Int32 = 0
        let result = LIBMTP_Detect_Raw_Devices(&rawDevices, &deviceCount)

        if result == LIBMTP_ERROR_NO_DEVICE_ATTACHED {
            return cachedDevicesStillPresentOnUSB(cachedDevicesByUSBKey)
        }
        guard result == LIBMTP_ERROR_NONE else {
            throw MTPDiscoveryError.detectionFailed(code: result.rawValue)
        }
        guard let rawDevices, deviceCount > 0 else {
            return cachedDevicesStillPresentOnUSB(cachedDevicesByUSBKey)
        }
        defer { LIBMTP_FreeMemory(rawDevices) }

        return (0..<Int(deviceCount)).map { index in
            let rawDevice = rawDevices.advanced(by: index)
            let raw = rawDevice.pointee
            let key = USBKey(
                vendorID: raw.device_entry.vendor_id,
                productID: raw.device_entry.product_id,
                busLocation: raw.bus_location,
                deviceNumber: raw.devnum
            )
            if let cached = cachedDevicesByUSBKey[key],
               cached.availability == .ready,
               !cached.storages.isEmpty {
                guard refreshesMetadata else { return cached }
                // Opening can fail while the extension owns the MTP session, so a
                // failed refresh must keep the known-good descriptor rather
                // than report a phone that is still plugged in as unavailable.
                let refreshed = descriptor(for: rawDevice)
                return refreshed.availability == .ready && !refreshed.storages.isEmpty
                    ? refreshed
                    : cached
            }
            return descriptor(for: rawDevice)
        }
        .sorted { lhs, rhs in
            if lhs.displayName == rhs.displayName {
                return lhs.stableID < rhs.stableID
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// libmtp cannot always detect a device while this app's FSKit
    /// extension owns its MTP interface. libusb can still see whether the USB
    /// device is physically attached, preventing a false disconnect/removal.
    private nonisolated static func cachedDevicesStillPresentOnUSB(
        _ cachedDevicesByUSBKey: [USBKey: MTPDeviceDescriptor]
    ) -> [MTPDeviceDescriptor] {
        guard libusb_init(nil) == 0 else { return [] }
        defer { libusb_exit(nil) }

        var usbDevices: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(nil, &usbDevices)
        guard count > 0, let usbDevices else { return [] }
        defer { libusb_free_device_list(usbDevices, 1) }

        var attachedSignatures: Set<USBPresenceSignature> = []
        for index in 0..<Int(count) {
            guard let usbDevice = usbDevices[index] else { continue }
            var descriptor = libusb_device_descriptor()
            guard libusb_get_device_descriptor(usbDevice, &descriptor) == 0 else { continue }
            attachedSignatures.insert(
                USBPresenceSignature(
                    vendorID: descriptor.idVendor,
                    productID: descriptor.idProduct,
                    deviceNumber: libusb_get_device_address(usbDevice)
                )
            )
        }

        return cachedDevicesByUSBKey.values.filter {
            attachedSignatures.contains(
                USBPresenceSignature(
                    vendorID: $0.vendorID,
                    productID: $0.productID,
                    deviceNumber: $0.deviceNumber
                )
            )
        }
        .sorted { $0.stableID < $1.stableID }
    }

    private struct USBPresenceSignature: Hashable {
        let vendorID: UInt16
        let productID: UInt16
        let deviceNumber: UInt8
    }

    private nonisolated static func descriptor(
        for rawDevice: UnsafeMutablePointer<LIBMTP_raw_device_t>
    ) -> MTPDeviceDescriptor {
        let raw = rawDevice.pointee
        let fallbackManufacturer = copyString(raw.device_entry.vendor) ?? ""
        let fallbackModel = copyString(raw.device_entry.product) ?? "MTP device"

        guard let device = LIBMTP_Open_Raw_Device_Uncached(rawDevice) else {
            let stableID = MTPDeviceDescriptor.makeStableID(
                serialNumber: nil,
                vendorID: raw.device_entry.vendor_id,
                productID: raw.device_entry.product_id,
                busLocation: raw.bus_location
            )
            return MTPDeviceDescriptor(
                stableID: stableID,
                manufacturer: fallbackManufacturer,
                model: fallbackModel,
                serialNumber: nil,
                vendorID: raw.device_entry.vendor_id,
                productID: raw.device_entry.product_id,
                busLocation: raw.bus_location,
                deviceNumber: raw.devnum,
                storages: [],
                availability: .unavailable,
                statusDetail: "Detected over USB but could not open an MTP session. If applicable, unlock the device and select MTP or File Transfer, then close other MTP applications."
            )
        }
        defer { LIBMTP_Release_Device(device) }

        let manufacturer = takeOwnedString(LIBMTP_Get_Manufacturername(device))
            ?? fallbackManufacturer
        let model = takeOwnedString(LIBMTP_Get_Modelname(device))
            ?? fallbackModel
        let friendlyName = takeOwnedString(LIBMTP_Get_Friendlyname(device))
        // This optional property may fail independently of storage readiness.
        LIBMTP_Clear_Errorstack(device)
        let serialNumber = takeOwnedString(LIBMTP_Get_Serialnumber(device))
        let storageResult = LIBMTP_Get_Storage(device, LIBMTP_STORAGE_SORTBY_NOTSORTED)
        let storages = storageResult == 0 ? copyStorages(device.pointee.storage) : []
        let stableID = MTPDeviceDescriptor.makeStableID(
            serialNumber: serialNumber,
            vendorID: raw.device_entry.vendor_id,
            productID: raw.device_entry.product_id,
            busLocation: raw.bus_location
        )

        let storageIsReady = storageResult == 0 && !storages.isEmpty
        return MTPDeviceDescriptor(
            stableID: stableID,
            manufacturer: manufacturer,
            model: model,
            serialNumber: serialNumber,
            vendorID: raw.device_entry.vendor_id,
            productID: raw.device_entry.product_id,
            busLocation: raw.bus_location,
            deviceNumber: raw.devnum,
            storages: storages,
            availability: storageIsReady ? .ready : .unavailable,
            statusDetail: storageIsReady
                ? nil
                : "The device opened, but its storage list could not be read. Reconnect the device and try again.",
            friendlyName: friendlyName
        )
    }

    private nonisolated static func copyStorages(
        _ firstStorage: UnsafeMutablePointer<LIBMTP_devicestorage_t>?
    ) -> [MTPStorageDescriptor] {
        var result: [MTPStorageDescriptor] = []
        var current = firstStorage

        while let storage = current {
            let value = storage.pointee
            let description = copyString(value.StorageDescription)
            let volumeIdentifier = copyString(value.VolumeIdentifier)
            let name = description.flatMap { $0.isEmpty ? nil : $0 } ?? "Storage"
            result.append(
                MTPStorageDescriptor(
                    id: value.id,
                    name: name,
                    volumeIdentifier: volumeIdentifier,
                    capacityBytes: value.MaxCapacity,
                    freeBytes: value.FreeSpaceInBytes
                )
            )
            current = value.next
        }
        return result
    }

    private nonisolated static func copyString(_ pointer: UnsafePointer<CChar>?) -> String? {
        pointer.map { String(cString: $0) }
    }

    private nonisolated static func takeOwnedString(
        _ pointer: UnsafeMutablePointer<CChar>?
    ) -> String? {
        guard let pointer else { return nil }
        defer { LIBMTP_FreeMemory(pointer) }
        return String(cString: pointer)
    }
}
