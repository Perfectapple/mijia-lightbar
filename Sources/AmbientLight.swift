import Foundation
import IOKit

// The Mac's ambient light sensor is only reachable through IOKit's HID event system, whose
// client functions are not in the public Swift headers. They have been stable for years and
// are what display utilities use on Apple silicon.
@_silgen_name("IOHIDEventSystemClientCreate")
private func hidClientCreate(_ allocator: CFAllocator?) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventSystemClientSetMatching")
private func hidSetMatching(_ client: AnyObject, _ match: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices")
private func hidCopyServices(_ client: AnyObject) -> Unmanaged<CFArray>?
@_silgen_name("IOHIDServiceClientCopyEvent")
private func hidCopyEvent(_ service: AnyObject, _ type: Int64, _ options: Int32, _ timestamp: Int64) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventGetFloatValue")
private func hidFloat(_ event: AnyObject, _ field: Int32) -> Double

/// Reads the built-in ambient light sensor in lux. Returns nil on Macs without one
/// (desktops) and while the lid is closed, when the sensor is covered.
final class AmbientLight {
    private static let eventType: Int64 = 12  // kIOHIDEventTypeAmbientLightSensor
    private var client: AnyObject?
    private var service: AnyObject?

    private func connect() {
        guard service == nil, let c = hidClientCreate(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        // vendor-defined usage page, usage 4 = ambient light sensor
        _ = hidSetMatching(c, ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 4] as CFDictionary)
        client = c
        service = (hidCopyServices(c)?.takeRetainedValue() as? [AnyObject])?.first
    }

    static var lidClosed: Bool {
        let root = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources/IOPMrootDomain")
        var entry = root
        if entry == 0 { entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain")) }
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        let v = IORegistryEntryCreateCFProperty(entry, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (v as? Bool) ?? false
    }

    func lux() -> Double? {
        connect()
        guard let service = service, !AmbientLight.lidClosed,
              let event = hidCopyEvent(service, AmbientLight.eventType, 0, 0)?.takeRetainedValue() else { return nil }
        let v = hidFloat(event, Int32(AmbientLight.eventType << 16))
        return v.isFinite && v >= 0 ? v : nil
    }
}

/// How bright the lamp should be for a given room light.
///
/// The lamp fills in what the room lacks: more light in a dim room, less next to a bright
/// window. In a dark room it stays moderate, because a bright desk against dark
/// surroundings is tiring to look at. `offset` is the user's own preference, learned from
/// the brightness they pick by hand.
enum AmbientCurve {
    /// (lux, brightness %), interpolated on a logarithmic lux axis as the eye judges light.
    static let points: [(Double, Double)] = [
        (1, 55), (10, 55), (50, 75), (150, 75), (400, 50), (1000, 25), (3000, 10),
    ]

    static func base(lux: Double) -> Double {
        let x = log10(max(lux, 1))
        guard x > log10(points[0].0) else { return points[0].1 }
        for i in 1..<points.count {
            let x1 = log10(points[i].0)
            if x <= x1 {
                let x0 = log10(points[i - 1].0)
                return points[i - 1].1 + (points[i].1 - points[i - 1].1) * (x - x0) / (x1 - x0)
            }
        }
        return points[points.count - 1].1
    }

    static func target(lux: Double, offset: Double) -> Double {
        min(max((base(lux: lux) + offset).rounded(), 5), 100)
    }

    /// The preference that makes the curve agree with a brightness the user chose at this light level.
    static func offset(lux: Double, chosen: Double) -> Double {
        min(max(chosen - base(lux: lux), -60), 60)
    }
}
