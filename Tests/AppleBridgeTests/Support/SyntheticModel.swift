import Compression
import CoreData
import Foundation
import Synchronization

// The Core Data model of a synthetic store, archived and compressed as Core Data keeps one in
// `Z_MODELCACHE`. Its entity and property names are those of macOS 27.0.1's model, cut down to what
// decides the column names in `ReminderStore.schema`.
enum SyntheticModel {
    struct Entity {
        let name: String
        var parent: String?
        var attributes: [String] = []
        // Name, destination, inverse.
        var toOne: [(String, String, String?)] = []
        // Name, destination, inverse, ordered.
        var toMany: [(String, String, String?, Bool)] = []
    }

    static func entities(for model: ReminderStore.Model) -> [Entity] {
        var entities = [
            Entity(
                name: "REMCDObject", attributes: ["ckIdentifier", "identifier", "markedForDeletion"],
                toOne: [("account", "REMCDAccount", nil)]),
            Entity(
                name: "REMCDAccount", parent: "REMCDObject", attributes: ["inactive", "name", "type"],
                toMany: [("reminders", "REMCDReminder", nil, false)]),
            Entity(
                name: "REMCDAlarm", parent: "REMCDObject",
                attributes: ["acknowledgedDate", "alarmUID", "isExtraneous", "originalAlarmUID"],
                toOne: [("reminder", "REMCDReminder", "alarmStorage"), ("trigger", "REMCDAlarmTrigger", "alarm")]),
            Entity(
                name: "REMCDAlarmTrigger", parent: "REMCDObject", attributes: ["isExtraneous"],
                toOne: [("alarm", "REMCDAlarm", "trigger")]),
            Entity(name: "REMCDAlarmDateTrigger", parent: "REMCDAlarmTrigger", attributes: ["dateComponentsData"]),
            Entity(
                name: "REMCDAlarmLocationTrigger", parent: "REMCDAlarmTrigger",
                attributes: ["address", "latitude", "longitude", "proximity", "radius", "title"]),
            Entity(name: "REMCDAlarmTimeIntervalTrigger", parent: "REMCDAlarmTrigger", attributes: ["timeInterval"]),
            Entity(name: "REMCDAlarmVehicleTrigger", parent: "REMCDAlarmTrigger", attributes: ["event"]),
            Entity(
                name: "REMCDAssignment", parent: "REMCDObject", attributes: ["status"],
                toOne: [("reminder", "REMCDReminder", "assignments")]),
            Entity(
                name: "REMCDAttachment", parent: "REMCDObject", attributes: ["uti"],
                toOne: [("reminder", "REMCDReminder", "attachments")]),
            Entity(name: "REMCDFileAttachment", parent: "REMCDAttachment", attributes: ["fileName", "fileSize"]),
            Entity(name: "REMCDAudioAttachment", parent: "REMCDFileAttachment", attributes: ["length"]),
            Entity(name: "REMCDImageAttachment", parent: "REMCDFileAttachment", attributes: ["height", "width"]),
            Entity(name: "REMCDURLAttachment", parent: "REMCDAttachment", attributes: ["metadata", "url"]),
            Entity(
                name: "REMCDHashtag", parent: "REMCDObject", attributes: ["creationDate", "name", "type"],
                toOne: [("hashtagLabel", "REMCDHashtagLabel", "hashtags"), ("reminder", "REMCDReminder", "hashtags")]),
            Entity(
                name: "REMCDRecurrenceRule", parent: "REMCDObject",
                attributes: [
                    "daysOfTheMonth", "daysOfTheWeek", "daysOfTheYear", "endDate", "firstDayOfTheWeek", "frequency",
                    "interval", "monthsOfTheYear", "occurrenceCount", "setPositions", "weeksOfTheYear",
                ], toOne: [("reminder", "REMCDReminder", "recurrenceRules")]),
            Entity(
                name: "REMCDSharedToMeReminderPlaceholder", parent: "REMCDObject",
                toOne: [("reminder", "REMCDReminder", "sharedToMeReminderPlaceholder")]),
            Entity(
                name: "REMCDSharee", parent: "REMCDObject", attributes: ["address", "status"],
                toOne: [("list", "REMCDList", "sharees")]),
            Entity(
                name: "REMCDReminder", attributes: ["identifier", "markedForDeletion", "title"],
                toOne: [
                    ("account", "REMCDAccount", nil), ("list", "REMCDList", "reminders"),
                    ("parentReminder", "REMCDReminder", "children"),
                    ("sharedToMeReminderPlaceholder", "REMCDSharedToMeReminderPlaceholder", "reminder"),
                ],
                toMany: [
                    ("alarmStorage", "REMCDAlarm", "reminder", true),
                    ("assignments", "REMCDAssignment", "reminder", false),
                    ("attachments", "REMCDAttachment", "reminder", true),
                    ("children", "REMCDReminder", "parentReminder", false),
                    ("hashtags", "REMCDHashtag", "reminder", false),
                    ("recurrenceRules", "REMCDRecurrenceRule", "reminder", true),
                ]),
            Entity(name: "REMCDBaseList", attributes: ["identifier", "markedForDeletion", "name"]),
            Entity(
                name: "REMCDList", parent: "REMCDBaseList", attributes: ["isGroup", "sharingStatus"],
                toMany: [
                    ("reminders", "REMCDReminder", "list", true), ("sections", "REMCDListSection", "list", true),
                    ("sharees", "REMCDSharee", "list", false),
                ]),
            Entity(name: "REMCDSmartList", parent: "REMCDBaseList", attributes: ["smartListType"]),
            Entity(
                name: "REMCDBaseSection",
                attributes: ["ckIdentifier", "creationDate", "displayName", "identifier", "markedForDeletion"],
                toOne: [("account", "REMCDAccount", nil)]),
            Entity(
                name: "REMCDListSection", parent: "REMCDBaseSection", attributes: ["canonicalName"],
                toOne: [("list", "REMCDList", "sections")]),
            Entity(
                name: "REMCDSmartListSection", parent: "REMCDBaseSection",
                toOne: [("smartList", "REMCDSmartList", nil)]),
            Entity(
                name: "REMCDHashtagLabel", attributes: ["canonicalName", "name"],
                toMany: [("hashtags", "REMCDHashtag", "hashtagLabel", false)]),
        ]
        if let extra = model.extraEntity {
            entities.append(Entity(name: extra, parent: "REMCDObject", toOne: [("reminder", "REMCDReminder", nil)]))
        }
        return entities
    }

    static func supers(for model: ReminderStore.Model) -> [String: String] {
        var supers: [String: String] = [:]
        for entity in entities(for: model) { supers[entity.name] = entity.parent }
        return supers
    }

    private static let caches = Mutex<[String: [UInt8]]>([:])

    static func modelCache(for model: ReminderStore.Model) throws -> [UInt8] {
        if let known = caches.withLock({ $0[model.name] }) { return known }
        let archive = try NSKeyedArchiver.archivedData(
            withRootObject: managedObjectModel(entities(for: model)), requiringSecureCoding: true)
        let cache = try deflate(Array(archive))
        caches.withLock { $0[model.name] = cache }
        return cache
    }

    static func managedObjectModel(_ entities: [Entity]) -> NSManagedObjectModel {
        var descriptions: [String: NSEntityDescription] = [:]
        for entity in entities {
            let description = NSEntityDescription()
            description.name = entity.name
            description.managedObjectClassName = "NSManagedObject"
            description.properties = entity.attributes.map { name in
                let attribute = NSAttributeDescription()
                attribute.name = name
                attribute.attributeType = .stringAttributeType
                attribute.isOptional = true
                return attribute
            }
            descriptions[entity.name] = description
        }
        var relationships: [String: NSRelationshipDescription] = [:]
        for entity in entities {
            for (name, destination, _) in entity.toOne {
                relationships["\(entity.name).\(name)"] = relationship(name, to: descriptions[destination], maximum: 1)
            }
            for (name, destination, _, ordered) in entity.toMany {
                let relationship = relationship(name, to: descriptions[destination], maximum: 0)
                relationship.isOrdered = ordered
                relationships["\(entity.name).\(name)"] = relationship
            }
        }
        for entity in entities {
            let inverses =
                entity.toOne.map { ($0.0, $0.1, $0.2) } + entity.toMany.map { ($0.0, $0.1, $0.2) }
            for (name, destination, inverse) in inverses {
                guard let relationship = relationships["\(entity.name).\(name)"] else { continue }
                if let inverse { relationship.inverseRelationship = relationships["\(destination).\(inverse)"] }
                descriptions[entity.name]?.properties.append(relationship)
            }
        }
        for entity in entities {
            guard let parent = entity.parent, let description = descriptions[entity.name] else { continue }
            descriptions[parent]?.subentities.append(description)
        }
        let model = NSManagedObjectModel()
        model.entities = entities.compactMap { descriptions[$0.name] }
        return model
    }

    private static func relationship(
        _ name: String, to destination: NSEntityDescription?, maximum: Int
    ) -> NSRelationshipDescription {
        let relationship = NSRelationshipDescription()
        relationship.name = name
        relationship.destinationEntity = destination
        relationship.minCount = 0
        relationship.maxCount = maximum
        relationship.isOptional = true
        relationship.deleteRule = .nullifyDeleteRule
        return relationship
    }

    static func deflate(_ bytes: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: bytes.count + 4096)
        let written = compression_encode_buffer(&output, output.count, bytes, bytes.count, nil, COMPRESSION_ZLIB)
        guard written > 0 else { throw FixtureError("the model did not compress") }
        return Array(output[..<written])
    }
}
