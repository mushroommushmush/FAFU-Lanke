import Foundation

public extension RecordsReport {
    var supportsElectiveCredits: Bool {
        records.isEmpty || records.contains { !$0.value(["课程性质"]).isEmpty }
    }
}

public struct ElectiveCourse: Identifiable, Sendable {
    public enum Status: Equatable, Sendable { case earned, failed, duplicate, pending }
    public let record: TableRecord
    public var id: String { record.id }
    public let category: String
    public let credit: Decimal?
    public private(set) var status: Status
    private let score: Double?

    private static func numericGrade(_ text: String) -> Double? {
        let grade = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch grade {
        case "优秀", "良好", "中等", "及格", "合格", "通过": return 60
        case "不及格", "不合格", "不通过", "缺考", "旷考": return 0
        default:
            guard let number = Double(grade), (0...100).contains(number) else { return nil }
            return number
        }
    }

    private init?(_ record: TableRecord) {
        let nature = record.value(["课程性质"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["任意选修课", "公共选修课", "任意选修", "公共选修"].contains(nature),
              !record.value(["备注"]).contains("英语分级") else { return nil }
        self.record = record
        category = ElectiveProgress.normalizedCategory(record.value(["课程归属"]).filter { !$0.isWhitespace })
        let amount = record.value(["学分"]).trimmingCharacters(in: .whitespacesAndNewlines)
        credit = ElectiveProgress.creditValue(amount)
        let original = Self.numericGrade(record.value(["成绩", "总评成绩"]))
        let makeup = Self.numericGrade(record.value(["补考成绩"]))
        if let makeup, makeup >= 60, (original ?? 0) < 60 {
            score = 60
        } else {
            score = original ?? makeup
        }
        if let score, credit != nil {
            status = score >= 60 ? .earned : .failed
        } else {
            status = .pending
        }
    }

    fileprivate static func courses(from grades: [TableRecord]) -> [Self] {
        var courses = grades.compactMap(Self.init)
        // Keep every attempt visible, but award credit only once for a repeated course.
        var best: [String: Int] = [:]
        for index in courses.indices where courses[index].status == .earned {
            let name = courses[index].record.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            if let previous = best[name] {
                if (courses[previous].score ?? 0) >= (courses[index].score ?? 0) {
                    courses[index].status = .duplicate
                    continue
                }
                courses[previous].status = .duplicate
            }
            best[name] = index
        }
        return courses
    }
}

public struct ElectiveProgress: Identifiable, Sendable {
    public let title: String
    public var id: String { title }
    public let required: Decimal?
    public let courses: [ElectiveCourse]
    public var earned: Decimal {
        courses.reduce(Decimal.zero) { sum, course in
            course.status == .earned ? sum + (course.credit ?? 0) : sum
        }
    }
    public var remaining: Decimal? { required.map { max(0, $0 - earned) } }

    private static let categories = ["自然科学类", "人文社科类", "艺术、体育类", "文学素养类", "创新创业教育类"]
    fileprivate static func normalizedCategory(_ value: String) -> String {
        value.replacingOccurrences(of: "艺术体育类", with: "艺术、体育类")
            .replacingOccurrences(of: "艺术，体育类", with: "艺术、体育类")
    }

    fileprivate static func creditValue(_ value: String) -> Decimal? {
        guard value.range(of: #"^[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
        return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
    }

    // Older caches contain the original cells with generic labels. Read both
    // "艺术、体育类 2" and a category followed by a separate numeric cell.
    private static func requirements(_ records: [TableRecord]) -> [String: Decimal] {
        var values: [String: Decimal] = [:]
        let labels = categories + ["任意选修课", "公共选修课", "全部选修课"]
        for record in records {
            let cells = record.fields.map { normalizedCategory($0.value) }
            let text = cells.joined(separator: " ")
            for label in labels where text.contains(label) {
                let pattern = label + #"\s*[:：]?\s*(?:需修满|应修学分|要求学分|需满)?\s*[:：]?\s*([0-9]+(?:\.[0-9]+)?)"#
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      let range = Range(match.range(at: 1), in: text),
                      let credit = creditValue(String(text[range])) else { continue }
                values[label] = credit
            }
        }
        return values
    }

    public static func groups(plan: [TableRecord], grades: [TableRecord]) -> [Self] {
        let requirements = requirements(plan)
        let courses = ElectiveCourse.courses(from: grades)
        let total = requirements["任意选修课"] ?? requirements["公共选修课"] ?? requirements["全部选修课"]
        // A course outside the five distribution categories still counts toward the total.
        let all = Self(title: "全部选修课", required: total, courses: courses)
        return [all] + categories.map { title in
            Self(title: title, required: requirements[title], courses: courses.filter { $0.category == title })
        }
    }
}
