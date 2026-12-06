import AppleBridgeObjC
import EventKit
import Foundation

enum InProcessSharing: Sendable, Equatable {
    case notShared
    case shared
    case unknown

    // ReminderKit's `REMList.isShared`, its storage's `sharingStatus` and `sharees`, and EventKit's private
    // `sharingStatus`. One that says shared wins; with none able to say, the answer is unknown.
    static func of(_ calendar: EKCalendar) -> InProcessSharing {
        var answers: [InProcessSharing] = []
        if ABReminderKit.missingSelectors(forAction: "base").isEmpty {
            switch ABReminderKit().sharing(ofList: calendar.calendarIdentifier.uppercased()) {
            case .shared: answers.append(.shared)
            case .notShared: answers.append(.notShared)
            case .unknown: break
            @unknown default: break
            }
        }
        if let status = ABIntegerValue(calendar, "sharingStatus") {
            answers.append(status.intValue == 0 ? .notShared : .shared)
        }
        if answers.contains(.shared) { return .shared }
        return answers.contains(.notShared) ? .notShared : .unknown
    }

    static var canCheck: Bool {
        ABReminderKit.missingSelectors(forAction: "base").isEmpty
            || EKCalendar.instancesRespond(to: NSSelectorFromString("sharingStatus"))
    }
}

struct ReminderKitWriter: RichWriting {
    func missing(_ action: PrivateAction) -> [String] {
        ABReminderKit.missingSelectors(forAction: action.rawValue)
    }

    func change(_ id: String, expectedList: String, sectionOrder: [String], _ change: RichChange)
        throws(WriterRefusal)
    {
        let request = ABReminderKitChange()
        request.reminderID = id
        request.expectedList = expectedList
        request.addTags = change.addTags
        request.removeTags = change.removeTags
        request.flagged = change.flagged.map { NSNumber(value: $0) }
        switch change.parent {
        case .keep: break
        case .clear: request.changesParent = true
        case .set(let parent):
            request.changesParent = true
            request.parent = parent
        }
        switch change.section {
        case .keep: break
        case .clear: request.changesSection = true
        case .set(let name):
            request.changesSection = true
            request.sectionName = name
        }
        request.sectionOrder = sectionOrder
        do {
            try ABReminderKit().apply(request)
        } catch {
            throw Self.refusal(error)
        }
    }

    func restore(_ id: String, into list: String) throws(WriterRefusal) {
        do {
            try ABReminderKit().restoreReminder(id, intoList: list)
        } catch {
            throw Self.refusal(error)
        }
    }

    static func refusal(_ error: any Error) -> WriterRefusal {
        let error = error as NSError
        let detail = error.userInfo[ABReminderKitDetailKey] as? String ?? ""
        guard error.domain == ABReminderKitErrorDomain, let code = ABReminderKitError.Code(rawValue: error.code)
        else { return .failed("\(error.domain) \(error.code)") }
        switch code {
        case .unsupported: return .unsupported(detail)
        case .notFound: return .notFound
        case .listChanged: return .listChanged
        case .shared: return .shared
        case .sharingUnknown: return .sharingUnknown
        case .nestedSubtask: return .nestedSubtask
        case .sectionOnSubtask: return .sectionOnSubtask
        case .parentNotFound: return .parentNotFound
        case .parentInAnotherList: return .parentInAnotherList
        case .sectionAmbiguous: return .sectionAmbiguous
        case .failed: return .failed(detail)
        case .exception: return .exception(detail)
        @unknown default: return .failed("\(error.domain) \(error.code)")
        }
    }
}
