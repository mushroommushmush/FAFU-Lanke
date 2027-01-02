import XCTest
@testable import CampusCore
final class ElectiveTests: XCTestCase {
    private func course(_ title: String, _ category: String, _ credit: String, _ grade: String,
                        nature: String = "任意选修课", makeup: String = "", note: String = "") -> TableRecord {
        TableRecord(id: title + grade, fields: [
            TableField(label: "课程名称", value: title), TableField(label: "课程性质", value: nature),
            TableField(label: "课程归属", value: category), TableField(label: "学分", value: credit),
            TableField(label: "成绩", value: grade), TableField(label: "补考成绩", value: makeup),
            TableField(label: "备注", value: note)
        ])
    }

    func testTotalIncludesOtherCategoriesAndCountsFailedAttemptsWithoutTheirCredit() throws {
        let plan = try HTMLParser.electives("""
        <table id="DataGrid4"><tr><td>任意选修课</td><td>10.0</td></tr></table>
        <table id="DataGrid5"><tr><td>自然科学类 0</td><td>人文社科类 0</td>
        <td>艺术、体育类 2</td><td>文学素养类 0</td><td>创新创业教育类 0</td></tr></table>
        """)
        let grades = [
            course("甲", "“四史”教育类", "1.5", "92"),
            course("乙", "人文社科类", "2", "60", nature: "公共选修课"),
            course("丙", "人文社科类", "2", "良好"),
            course("丁", "人文社科类", "2", "59"),
            course("戊", "艺术体育类", "1.5", "80")
        ]
        let groups = ElectiveProgress.groups(plan: plan.records, grades: grades)
        XCTAssertEqual(groups.map { $0.courses.count }, [5, 0, 3, 1, 0, 0])
        XCTAssertEqual(groups.map(\.earned), [7, 0, 4, 1.5, 0, 0])
        XCTAssertEqual(groups.map(\.remaining), [3, 0, 0, 0.5, 0, 0])
        XCTAssertEqual(groups[0].courses[3].status, .failed)
        XCTAssertEqual(groups[0].courses[3].credit, 2)
    }

    func testMakeupRetakeAndMissingRequirements() throws {
        let plan = try HTMLParser.electives("<table id='DataGrid4'><tr><td>任意选修课 8.5</td></tr></table>")
        let grades = [
            course("甲", "人文社科类", "1.5", "58", makeup: "60"),
            course("乙", "自然科学类", "2", "72"),
            course("乙", "自然科学类", "2", "85"),
            course("丙", "自然科学类", "1", "80", nature: "专业必修课"),
            course("丁", "文学素养类", "2", "90", note: "英语分级"),
            course("戊", "人文社科类", "2", "待录入")
        ]
        let groups = ElectiveProgress.groups(plan: plan.records, grades: grades)
        XCTAssertEqual(groups[0].courses.map(\.status), [.earned, .duplicate, .earned, .pending])
        XCTAssertEqual(groups[0].earned, 3.5)
        XCTAssertEqual(groups[0].remaining, 5)
        XCTAssertNil(groups[1].remaining)
    }

    func testPreservesFirstRowAndFractionalCredits() throws {
        let html = "<table id='DataGrid5'><tr><td>艺术、体育类 2.5</td><td>自然科学类 3</td></tr></table><table id='DataGrid4'><tr><td>任意选修课 8</td></tr></table>"
        let result = try HTMLParser.electives(html)
        XCTAssertEqual(result.records.count, 2)
        XCTAssertEqual(result.records[0].fields[0].value, "艺术、体育类 2.5")
        XCTAssertEqual(result.records[1].fields[0].value, "任意选修课 8")
        let groups = ElectiveProgress.groups(plan: result.records, grades: [])
        XCTAssertEqual(groups[0].required, 8)
        XCTAssertEqual(groups[3].required, 2.5)
    }
    func testExtraNumbersInSameCellAreNotMergedIntoRequirement() throws {
        let plan = try HTMLParser.electives("<table id='DataGrid4'><tr><td>任意选修课 10 7</td></tr></table>")
        XCTAssertEqual(ElectiveProgress.groups(plan: plan.records, grades: []).first?.required, 10)
    }
    func testMissingTableIsNotZeroCredits() {
        XCTAssertThrowsError(try HTMLParser.electives("<p>学校维护中</p>"))
    }
    func testExpiredLoginIsRejected() {
        XCTAssertThrowsError(try HTMLParser.electives("<input name='txtUserName'><table id='DataGrid5'></table>")) { error in
            XCTAssertEqual(error as? CampusError, .sessionExpired)
        }
    }
    func testOldSnapshotRemainsReadable() throws {
        let data = Data(#"{"schemaVersion":1,"student":{"account":"123","name":"测试"}}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(CampusSnapshot.self, from: data).electives)
    }
}
