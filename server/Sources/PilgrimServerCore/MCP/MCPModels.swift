import Foundation
import PilgrimAPI

/// Lightweight, Sendable JSON AST for MCP JSON-RPC 2.0 payloads on the Vapor server.
public enum MCPJSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case let .int(value): value
        case let .double(value) where value.rounded() == value: Int(value)
        default: nil
        }
    }

    public var arrayValue: [MCPJSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    public var objectValue: [String: MCPJSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }

    public var stringArrayValue: [String]? {
        guard case let .array(items) = self else { return nil }
        return items.compactMap(\.stringValue)
    }

    public subscript(key: String) -> MCPJSONValue? {
        if case let .object(dict) = self { return dict[key] }
        return nil
    }

    public func encodedData(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if prettyPrinted {
            formatting.insert(.prettyPrinted)
        }
        encoder.outputFormatting = formatting
        return try encoder.encode(self)
    }

    public func encodedString(prettyPrinted: Bool = false) throws -> String {
        String(decoding: try encodedData(prettyPrinted: prettyPrinted), as: UTF8.self)
    }
}

extension MCPJSONValue: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([MCPJSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: MCPJSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

/// Row loaded from `mcp_entries` for a single user.
struct MirroredMCPEntry: Sendable {
    var entryID: UUID
    var kindID: String
    var kindName: String
    var notebookName: String?
    var title: String
    var body: String
    var occurredAt: Date
    var originalTimeZone: String?
    var tags: [String]
    var isStarred: Bool
    var isPinned: Bool
    var details: MCPEntryDetailsPayload
    var entryUpdatedAt: Date
}
