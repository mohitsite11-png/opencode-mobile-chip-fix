import Foundation
import Keel

/// Deterministic XML Property List reader and writer (`Info.plist` & `.entitlements`).
public enum PlistCodec {
    public static func renderXML(_ dict: [String: PlistValue]) -> String {
        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">"#,
            #"<plist version="1.0">"#,
        ]
        renderValue(.dict(dict), indent: "", into: &lines)
        lines.append("</plist>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func renderValue(_ value: PlistValue, indent: String, into lines: inout [String]) {
        switch value {
        case let .string(s):
            lines.append("\(indent)<string>\(xmlEscape(s))</string>")
        case let .bool(b):
            lines.append("\(indent)<\(b ? "true" : "false")/>")
        case let .int(n):
            lines.append("\(indent)<integer>\(n)</integer>")
        case let .double(d):
            lines.append("\(indent)<real>\(d)</real>")
        case let .array(items):
            if items.isEmpty {
                lines.append("\(indent)<array/>")
            } else {
                lines.append("\(indent)<array>")
                for item in items {
                    renderValue(item, indent: indent + "\t", into: &lines)
                }
                lines.append("\(indent)</array>")
            }
        case let .dict(entries):
            if entries.isEmpty {
                lines.append("\(indent)<dict/>")
            } else {
                lines.append("\(indent)<dict>")
                for key in entries.keys.sorted() {
                    lines.append("\(indent)\t<key>\(xmlEscape(key))</key>")
                    renderValue(entries[key]!, indent: indent + "\t", into: &lines)
                }
                lines.append("\(indent)</dict>")
            }
        }
    }

    public static func parseFile(at url: URL) throws -> [String: PlistValue] {
        let data = try Data(contentsOf: url)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let nsDict = raw as? [String: Any] else {
            throw NSError(domain: "Keel.PlistCodec", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Top-level plist object at \(url.path) is not a dictionary",
            ])
        }
        var out: [String: PlistValue] = [:]
        for (k, v) in nsDict {
            if let pv = fromAny(v) {
                out[k] = pv
            }
        }
        return out
    }

    private static func fromAny(_ any: Any) -> PlistValue? {
        if let num = any as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let objCType = String(cString: num.objCType)
            if ["f", "d"].contains(objCType) {
                return .double(num.doubleValue)
            }
            return .int(num.intValue)
        }
        if let str = any as? String {
            return .string(str)
        }
        if let arr = any as? [Any] {
            return .array(arr.compactMap(fromAny))
        }
        if let dict = any as? [String: Any] {
            var out: [String: PlistValue] = [:]
            for (k, v) in dict {
                if let pv = fromAny(v) { out[k] = pv }
            }
            return .dict(out)
        }
        return nil
    }

    public static func xmlEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(ch)
            }
        }
        return out
    }
}
