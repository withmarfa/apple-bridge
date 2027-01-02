import Compression
import CoreData
import CryptoKit
import Foundation
import Synchronization

// The Core Data model a store keeps in `Z_MODELCACHE`, reduced to what names the columns of a table
// several entities share.
struct StoreModel: Sendable {
    struct Failure: Error {
        let detail: String
    }

    struct Property: Sendable {
        let name: String
        // A to-one relationship whose inverse is ordered also has a column for its place in that order.
        let ordered: Bool
    }

    struct Entity: Sendable {
        let parent: String?
        // The properties stored in the entity's table that it does not inherit.
        let properties: [Property]
    }

    // Each entity's own columns, and which entity it inherits the rest from.
    struct Table: Sendable {
        fileprivate var parents: [String: String] = [:]
        fileprivate var columns: [String: [String: String]] = [:]
        fileprivate var orderColumns: [String: [String: String]] = [:]

        func column(_ entity: String, _ property: String) -> String? {
            find(entity, property, in: columns)
        }

        func orderColumn(_ entity: String, _ relationship: String) -> String? {
            find(entity, relationship, in: orderColumns)
        }

        // The entity and every entity below it.
        func family(of entity: String) -> [String] {
            var family = [entity]
            var index = 0
            while index < family.count {
                family += parents.filter { $0.value == family[index] }.map(\.key).sorted()
                index += 1
            }
            return family
        }

        private func find(_ entity: String, _ property: String, in columns: [String: [String: String]]) -> String? {
            var current: String? = entity
            while let name = current {
                if let column = columns[name]?[property] { return column }
                current = parents[name]
            }
            return nil
        }
    }

    static let maximumSize = 64 * 1024 * 1024

    let entities: [String: Entity]

    // `Z_MODELCACHE.Z_CONTENT` is a keyed archive of the model, compressed as a raw DEFLATE stream.
    init(modelCache: [UInt8]) throws {
        guard let archive = Self.inflate(modelCache) else {
            throw Failure(detail: "a model cache that does not inflate")
        }
        guard let model = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSManagedObjectModel.self, from: archive)
        else { throw Failure(detail: "a model cache that is not a model") }
        var entities: [String: Entity] = [:]
        for entity in model.entities {
            guard let name = entity.name else { continue }
            let inherited = Set(entity.superentity?.properties.map(\.name) ?? [])
            var properties: [Property] = []
            for property in entity.properties where !inherited.contains(property.name) {
                if let attribute = property as? NSAttributeDescription {
                    if !attribute.isTransient { properties.append(Property(name: property.name, ordered: false)) }
                } else if let relationship = property as? NSRelationshipDescription, !relationship.isToMany {
                    properties.append(
                        Property(name: property.name, ordered: relationship.inverseRelationship?.isOrdered ?? false))
                }
            }
            entities[name] = Entity(parent: entity.superentity?.name, properties: properties)
        }
        self.entities = entities
    }

    // Core Data on macOS 27.0.1 names a column `Z` and the property's name in capitals. Where a table
    // holds several entities and a later one, by name, has a property of a name already taken, its
    // column gets 1, 2 and so on. The reader confirms the result against the table and its rows.
    func table(rootedAt root: String) throws -> Table {
        guard entities[root] != nil else { throw Failure(detail: "a model without \(root)") }
        var table = Table()
        var members: [String] = []
        for (name, entity) in entities {
            var ancestor = entity.parent
            while let current = ancestor, current != root { ancestor = entities[current]?.parent }
            if name == root || ancestor == root { members.append(name) }
        }
        var taken: Set<String> = ["Z_PK", "Z_ENT", "Z_OPT"]
        func take(_ base: String) -> String {
            var name = base
            var suffix = 0
            while taken.contains(name) {
                suffix += 1
                name = base + String(suffix)
            }
            taken.insert(name)
            return name
        }
        for name in [root] + members.filter({ $0 != root }).sorted() {
            guard let entity = entities[name] else { continue }
            table.parents[name] = name == root ? nil : entity.parent
            for property in entity.properties.sorted(by: { $0.name < $1.name }) {
                table.columns[name, default: [:]][property.name] = take("Z" + property.name.uppercased())
                if property.ordered {
                    table.orderColumns[name, default: [:]][property.name] = take("Z_FOK_" + property.name.uppercased())
                }
            }
        }
        return table
    }

    private static func inflate(_ bytes: [UInt8]) -> Data? {
        var capacity = max(bytes.count * 4, 64 * 1024)
        while capacity <= maximumSize {
            var output = [UInt8](repeating: 0, count: capacity)
            let written = compression_decode_buffer(&output, capacity, bytes, bytes.count, nil, COMPRESSION_ZLIB)
            if written == 0 { return nil }
            // A full buffer means the output was cut short.
            if written < capacity { return Data(output[..<written]) }
            capacity *= 4
        }
        return nil
    }
}

// Decoded models by the hash of their bytes, since a store's model changes only when macOS migrates it.
final class StoreModelCache: Sendable {
    private let models = Mutex<[Data: StoreModel]>([:])

    func model(for modelCache: [UInt8]) throws -> StoreModel {
        let key = Data(SHA256.hash(data: modelCache))
        if let known = models.withLock({ $0[key] }) { return known }
        let model = try StoreModel(modelCache: modelCache)
        models.withLock { cache in
            if cache.count >= 8 { cache.removeAll() }
            cache[key] = model
        }
        return model
    }

    func forget() {
        models.withLock { $0.removeAll() }
    }
}
