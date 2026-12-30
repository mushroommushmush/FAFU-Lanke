import SwiftUI
import CampusCore
import Combine
import EventKit

@MainActor final class Planner: ObservableObject {
    struct Saved: Codable {
        var manual: [Lesson] = []
        var hidden: Set<String> = []
        var beginnings: [String: Date] = [:]
        var starts = SchoolSchedule.starts
    }
    @Published var saved = Saved()
    @Published var error: String?
    private var key = ""
    func load(account: String) {
        let next = "lanke.planner." + account
        guard next != key else { return }
        key = next
        if let data = UserDefaults.standard.data(forKey: key) {
            do { saved = try JSONDecoder().decode(Saved.self, from: data) }
            catch { saved = Saved(); self.error = "本机课程设置读取失败，原数据仍保留。" }
        } else { saved = Saved() }
    }
    func persist() {
        guard !key.isEmpty else { return }
        do { UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: key) }
        catch { self.error = "课程设置保存失败：\(error.localizedDescription)" }
    }
    func clear() { UserDefaults.standard.removeObject(forKey: key); saved = Saved() }
    func beginning(_ report: TimetableReport?) -> Date {
        let semester = report?.options.selected
        let key = semester?.title ?? "当前学期"
        if let date = saved.beginnings[key] { return date }
        // Inferred from the supplied screenshot: Oct 31, 2026 is in week 9.
        return SchoolSchedule.date(2026, 8, 31)
    }
    func lessons(_ report: TimetableReport?, on date: Date) -> [Lesson] {
        let imported = SchoolSchedule.lessons(report: report, on: date, beginning: beginning(report), starts: saved.starts)
        let manual = saved.manual.filter { SchoolSchedule.calendar.isDate($0.start, inSameDayAs: date) }
        return CourseGridLayout.unique(imported + manual).filter { !saved.hidden.contains($0.id) }.sorted { $0.start < $1.start }
    }
    func activityLessons(account: String, report: TimetableReport?, on date: Date) -> [Lesson] {
        // A planner scoped to a professional timetable must never create personal activities.
        guard key == "lanke.planner." + account else { return [] }
        return lessons(report, on: date)
    }
    private var calendarKey: String { key + ".calendarEvents" }
    private var eventIDs: [String: String] { UserDefaults.standard.dictionary(forKey: calendarKey) as? [String: String] ?? [:] }
    private let eventStore = EKEventStore()
    func isInCalendar(_ lesson: Lesson) -> Bool { eventIDs[lesson.id] != nil }
    func save(_ lesson: Lesson, toCalendar: Bool) async throws {
        if toCalendar || isInCalendar(lesson) { try await updateCalendar(lesson, enabled: toCalendar) }
        if saved.manual.contains(where: { $0.id == lesson.id }) { edit(lesson) } else { add(lesson) }
    }
    private func updateCalendar(_ lesson: Lesson, enabled: Bool) async throws {
        let scope = calendarKey
        var ids = eventIDs
        guard try await eventStore.requestFullAccessToEvents() else {
            throw NSError(domain: "LankeCalendar", code: 1, userInfo: [NSLocalizedDescriptionKey: "请在系统设置中允许览课访问日历，然后重试。"])
        }
        guard scope == calendarKey else {
            throw NSError(domain: "LankeCalendar", code: 2, userInfo: [NSLocalizedDescriptionKey: "账号已切换，请重新打开课程后重试。"])
        }
        let existing = ids[lesson.id].flatMap { eventStore.event(withIdentifier: $0) }
        if enabled {
            let event = existing ?? EKEvent(eventStore: eventStore)
            if existing == nil { event.calendar = eventStore.defaultCalendarForNewEvents }
            guard let calendar = event.calendar, calendar.allowsContentModifications else {
                throw NSError(domain: "LankeCalendar", code: 3, userInfo: [NSLocalizedDescriptionKey: "没有可写入的日历，请先在系统日历中设置默认日历。"])
            }
            event.title = lesson.name
            event.location = lesson.room
            event.startDate = lesson.start
            event.endDate = lesson.end
            event.timeZone = SchoolSchedule.calendar.timeZone
            if existing == nil { event.notes = "由览课添加" }
            try eventStore.save(event, span: .thisEvent)
            ids[lesson.id] = event.eventIdentifier
        } else {
            if let existing { try eventStore.remove(existing, span: .thisEvent) }
            ids.removeValue(forKey: lesson.id)
        }
        UserDefaults.standard.set(ids, forKey: scope)
    }
    func removeWithCalendar(_ lesson: Lesson) async throws {
        if isInCalendar(lesson) { try await updateCalendar(lesson, enabled: false) }
        remove(lesson)
    }
    func add(_ lesson: Lesson) { saved.manual.append(lesson); persist() }
    func edit(_ lesson: Lesson) {
        guard let index = saved.manual.firstIndex(where: { $0.id == lesson.id }) else { return }
        saved.manual[index] = lesson; persist()
    }
    func remove(_ lesson: Lesson) { saved.hidden.insert(lesson.id); persist() }
}

enum LessonColors {
    static let soon = Color(red: 250/255, green: 192/255, blue: 61/255)
    static let active = Color(red: 192/255, green: 214/255, blue: 150/255)
    static func course(_ name: String) -> Color {
        let colors: [Color] = [.cyan, .orange, .purple, .pink, .mint, .blue, .yellow]
        let hash = name.unicodeScalars.reduce(UInt64(0)) { ($0 &* 31) &+ UInt64($1.value) }
        return colors[Int(hash % UInt64(colors.count))].opacity(0.7)
    }
}

struct ScheduleQueryBar: View {
    let options: PageOptions?
    let disabled: Bool
    @Binding var day: Date
    let beginning: Date
    let query: (Semester) -> Void
    @State private var year = ""
    @State private var term = ""
    var body: some View {
        HStack(spacing: 6) {
            if let options {
                Menu {
                    ForEach(options.years) { option in Button(option.label) { year = option.value } }
                } label: {
                    Text(year.split(separator: "-").map { String($0.suffix(2)) }.joined(separator: "–"))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }.accessibilityLabel("选择学年")
                Menu {
                    ForEach(options.terms) { option in Button("第\(option.label)学期") { term = option.value } }
                } label: { Text("\(term)学期").lineLimit(1).minimumScaleFactor(0.7) }.accessibilityLabel("选择学期")
            }
            Spacer(minLength: 0)
            Button("今天") { day = SchoolSchedule.calendar.startOfDay(for: Date()) }.font(.caption)
            WeekGlassPicker(day: $day, beginning: beginning).zIndex(2)
            Button("查询") { query(Semester(year: year, term: term)) }
                .disabled(disabled || year.isEmpty || term.isEmpty).font(.caption)
        }.font(.subheadline).buttonStyle(.plain).frame(minHeight: 40)
            .task(id: options?.selected.title) { year = options?.selected.year ?? ""; term = options?.selected.term ?? "" }
    }
}

struct WeekGlassPicker: View {
    @Binding var day: Date
    let beginning: Date
    private var week: Int { SchoolSchedule.week(on: day, beginning: beginning) }
    private var neighbors: ClosedRange<Int> { max(1, min(28, week - 1))...max(3, min(30, week + 1)) }
    var body: some View {
        Picker("周次", selection: Binding(get: { week }, set: { choose($0) })) {
            ForEach(neighbors, id: \.self) { value in Text("\(value)周").tag(value) }
        }
        .pickerStyle(.segmented).controlSize(.small).frame(width: 140)
        .accessibilityLabel("选择周次")
        .contextMenu { ForEach(1...30, id: \.self) { value in Button("第\(value)周") { choose(value) } } }
    }
    private func choose(_ value: Int) {
        let target = max(1, min(30, value))
        day = SchoolSchedule.calendar.date(byAdding: .day, value: (target - week) * 7, to: day) ?? day
    }
}

struct ScheduleHome: View {
    @EnvironmentObject var store: CampusStore
    @EnvironmentObject var personalPlanner: Planner
    @StateObject private var otherPlanner = Planner()
    @StateObject private var library = ProfessionalLibrary()
    @State private var choosingOther = false
    @State private var pickerReplacing: String?
    private var planner: Planner { library.selectedID == nil ? personalPlanner : otherPlanner }
    @Environment(\.scenePhase) private var phase
    @AppStorage("lanke.schedule.grid") private var grid = false
    @State private var day = SchoolSchedule.calendar.startOfDay(for: Date())
    @State private var lastToday = SchoolSchedule.dayKey(Date())
    @State private var adding = false
    @State private var selected: Lesson?
    @State private var selectedExam: TableRecord?
    private let ticker = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    private var report: TimetableReport? { library.current?.report ?? store.snapshot?.timetable }
    private var heading: String { library.current?.displayTitle ?? "我的课表" }
    private func refreshSchedule(_ semester: Semester?) async {
        guard let source = library.current else {
            let previous = store.snapshot?.timetable?.fetchedAt
            await store.refresh(.timetable, semester: semester)
            if let updated = store.snapshot?.timetable, updated.fetchedAt != previous, store.isOnline {
                await store.refresh(.exams, semester: updated.options.selected)
            }
            return
        }
        if let semester, semester != source.report.options.selected {
            pickerReplacing = source.id; choosingOther = true; return
        }
        do { let page = try await store.reloadProfessional(source.selection); try library.save(page, replacing: source.id) }
        catch { store.message = error.localizedDescription }
    }
    private func loadOtherPlanner() {
        otherPlanner.load(account: (store.snapshot?.student.account ?? "") + ".professional." + (library.selectedID ?? "none"))
        otherPlanner.saved.starts = personalPlanner.saved.starts
        otherPlanner.saved.beginnings = personalPlanner.saved.beginnings
    }
    private var monday: Date { SchoolSchedule.monday(day) }
    private let weekdays = ["一", "二", "三", "四", "五", "六", "日"]
    var body: some View {
        GeometryReader { bounds in
            schedulePage(landscape: bounds.size.width > bounds.size.height)
        }
    }

    private func schedulePage(landscape: Bool) -> some View {
        let split = planner.saved.starts.dropFirst(5).first
        let exams: [ScheduledExam] = library.selectedID == nil
            ? (store.snapshot?.exams?.records ?? []).compactMap(ScheduledExam.init(record:)) : []
        let examRecords = Dictionary(exams.map { ($0.slot.id, $0.record) }, uniquingKeysWith: { first, _ in first })
        let axis = gridAxis(for: exams)
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: grid ? 10 : 18) {
                    if store.needsLogin { Button("重新登录以更新数据") { Task { await store.requestLogin() } } }
                    else if store.hasSavedSession && !store.isOnline {
                        Button("恢复连接") { Task { await store.restoreConnection() } }.disabled(store.busy)
                    }
                    ScheduleQueryBar(options: report?.options, disabled: store.busy || !store.isOnline,
                        day: $day, beginning: planner.beginning(report)) { value in
                            Task { await refreshSchedule(value) }
                        }
                    if grid {
                        if landscape, let split {
                            HStack(alignment: .top, spacing: 12) {
                                weekGrid(exams: exams, records: examRecords, starts: axis.starts.filter { $0 < split }, end: split, fullAxis: axis)
                                weekGrid(exams: exams, records: examRecords, starts: axis.starts.filter { $0 >= split }, end: axis.end, fullAxis: axis)
                            }
                        } else {
                            weekGrid(exams: exams, records: examRecords, starts: axis.starts, end: axis.end, fullAxis: axis)
                        }
                        TimelineView(.periodic(from: .now, by: 15)) { context in
                            ForEach(0..<7, id: \.self) { index in
                                let date = SchoolSchedule.calendar.date(byAdding: .day, value: index, to: monday)!
                                let extra = planner.lessons(report, on: date).filter { !fitsGrid($0, starts: axis.starts, end: axis.end) }
                                if !extra.isEmpty {
                                    Text("周\(weekdays[index]) · 其他时段").font(.caption).foregroundStyle(.secondary)
                                    ForEach(extra) { lesson in
                                        Button { selected = lesson } label: { LessonRow(lesson: lesson, now: context.date) }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    } else {
                        Picker("星期", selection: Binding(get: {
                            (SchoolSchedule.calendar.component(.weekday, from: day) + 5) % 7
                        }, set: { day = SchoolSchedule.calendar.date(byAdding: .day, value: $0, to: monday)! })) {
                            ForEach(0..<7, id: \.self) { Text(weekdays[$0]).tag($0) }
                        }.pickerStyle(.segmented)
                        Text(day.formatted(.dateTime.month().day())).font(.caption).foregroundStyle(.secondary)
                        TimelineView(.periodic(from: .now, by: 15)) { context in
                            let lessons = agenda(on: day, exams: exams)
                            if lessons.isEmpty { EmptyPanel(title: "这一天没有课程或考试", detail: "可点击右上角＋添加课程。") }
                            if landscape, let split {
                                HStack(alignment: .top, spacing: 12) {
                                    agendaColumn("上午", lessons: lessons.filter { minute($0.start) < Double(split) }, records: examRecords, now: context.date)
                                    agendaColumn("下午", lessons: lessons.filter { minute($0.start) >= Double(split) }, records: examRecords, now: context.date)
                                }
                            } else {
                                agendaRows(lessons, records: examRecords, now: context.date)
                            }
                        }
                    }
                    if let practice = report?.practice, !practice.isEmpty {
                        DisclosureGroup("实践课程及其他安排") { Text(practice).textSelection(.enabled) }
                    }
                    if let report, !report.adjustments.isEmpty {
                        DisclosureGroup("调停课说明") {
                            Text(report.adjustments).font(.callout).textSelection(.enabled)
                            Text("调停课暂不自动合并。可删除当天原课程，再手动添加调整后的课程。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let report {
                        DisclosureGroup("学校原始课表") {
                            ForEach(report.courses) { cell in
                                VStack(alignment: .leading) {
                                    Text("周\(weekdays[max(0, min(6, cell.weekday - 1))]) · \(cell.period)").font(.caption)
                                    Text(cell.content).font(.callout).textSelection(.enabled)
                                }.padding(.vertical, 6)
                            }
                        }
                    }
                }.padding(grid ? 12 : 16).padding(.bottom, grid ? 16 : 0)
            }
            .background(Palette.background).navigationTitle("").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { library.selectedID = nil } label: {
                            Label("我的课表", systemImage: library.selectedID == nil ? "checkmark" : "calendar")
                        }
                        ForEach(library.saved) { source in
                            Button { library.selectedID = source.id } label: {
                                Label(source.displayTitle, systemImage: library.selectedID == source.id ? "checkmark" : "calendar")
                            }
                        }
                        Button { pickerReplacing = nil; choosingOther = true } label: { Label("添加其他课表", systemImage: "plus") }.disabled(library.saved.count >= 2)
                        if library.selectedID != nil {
                            Button("移除此课表", role: .destructive) { library.removeSelected() }
                        }
                    } label: { PageHeading(title: heading, date: report?.fetchedAt).padding(.horizontal, 4) }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { adding = true } label: { Image(systemName: "plus") }.accessibilityLabel("添加课程")
                    Button { Task { await refreshSchedule(report?.options.selected) } }
                    label: { Image(systemName: "arrow.clockwise") }.disabled(store.busy || !store.isOnline).accessibilityLabel("刷新课表")
                }
            }
            .sheet(isPresented: $adding) { AddLessonView(day: day).environmentObject(planner) }
            .sheet(isPresented: $choosingOther) { ProfessionalPicker(library: library, replacing: pickerReplacing) }
            .sheet(item: $selected) { LessonDetail(lesson: $0).environmentObject(planner) }
            .sheet(item: $selectedExam) { record in
                NavigationStack {
                    RecordDetailView(record: record)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { selectedExam = nil } } }
                }
            }
            .alert("课程设置", isPresented: Binding(get: { planner.error != nil }, set: { if !$0 { planner.error = nil } })) {
                Button("知道了") { planner.error = nil }
            } message: { Text(planner.error ?? "") }
            .task(id: store.snapshot?.student.account) { library.load(account: store.snapshot?.student.account ?? "signed-out"); loadOtherPlanner() }
            .onChange(of: library.selectedID) { _, _ in loadOtherPlanner() }
            .onReceive(ticker) { _ in followToday() }
            .onChange(of: phase) { _, value in if value == .active { followToday() } }
        }
    }
    private func followToday() {
        let today = SchoolSchedule.dayKey(Date())
        if today != lastToday { lastToday = today; day = SchoolSchedule.calendar.startOfDay(for: Date()) }
    }
    private func moveWeek(_ amount: Int) { day = SchoolSchedule.calendar.date(byAdding: .day, value: amount * 7, to: day)! }
    private let gridRowHeight: CGFloat = 52
    private func agenda(on date: Date, exams: [ScheduledExam]) -> [Lesson] {
        let slots = exams.map(\.slot).filter { SchoolSchedule.calendar.isDate($0.start, inSameDayAs: date) }
        return (planner.lessons(report, on: date) + slots).sorted { $0.start < $1.start }
    }
    private func agendaColumn(_ title: String, lessons: [Lesson], records: [String: TableRecord], now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            agendaRows(lessons, records: records, now: now)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func agendaRows(_ lessons: [Lesson], records: [String: TableRecord], now: Date) -> some View {
        ForEach(lessons) { lesson in
            Button { open(lesson, exams: records) } label: {
                if let exam = records[lesson.id] {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("考试 · " + lesson.name, systemImage: "pencil.and.list.clipboard").font(.headline)
                        Text(exam.value(["考试时间", "时间"]))
                        if !lesson.room.isEmpty { Text(lesson.room) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16).background(.purple.opacity(0.13), in: RoundedRectangle(cornerRadius: 18))
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("exam-\(exam.id)")
                } else { LessonRow(lesson: lesson, now: now) }
            }.buttonStyle(.plain)
        }
    }
    private func open(_ lesson: Lesson, exams: [String: TableRecord]) {
        if let record = exams[lesson.id] { selectedExam = record }
        else { selected = lesson }
    }
    private func gridAxis(for exams: [ScheduledExam]) -> (starts: [Int], end: Int) {
        let nextMonday = SchoolSchedule.calendar.date(byAdding: .day, value: 7, to: monday)!
        let week = exams.map(\.slot).filter { $0.start >= monday && $0.start < nextMonday }
        var starts = planner.saved.starts
        var end = starts[starts.count - 1] + 45
        if let first = week.map({ minute($0.start) }).min(), first < Double(starts[0]) {
            starts.insert(Int(first), at: 0)
        }
        if let last = week.map({ minute($0.end) }).max(), last > Double(end) {
            starts.append(end)
            end = Int(last.rounded(.up))
        }
        return (starts, end)
    }
    private func weekGrid(exams: [ScheduledExam], records: [String: TableRecord], starts: [Int], end: Int, fullAxis: (starts: [Int], end: Int)) -> some View {
        GeometryReader { geometry in
            let gap: CGFloat = 2
            let timeWidth: CGFloat = 34
            let dayWidth = max(1, (geometry.size.width - timeWidth - gap * 7) / 7)
            HStack(alignment: .top, spacing: gap) {
                VStack(spacing: 0) {
                    Text("时间").font(.system(size: 10)).frame(height: 34)
                    ForEach(starts, id: \.self) { start in
                        VStack(spacing: 3) {
                            if let period = planner.saved.starts.firstIndex(of: start) {
                                Text("\(period + 1)").font(.system(size: 12, weight: .medium))
                            }
                            Text(String(format: "%02d:%02d", start / 60, start % 60)).font(.system(size: 9)).monospacedDigit()
                        }.frame(height: gridRowHeight)
                    }
                }.frame(width: timeWidth)
                ForEach(0..<7, id: \.self) { index in
                    let date = SchoolSchedule.calendar.date(byAdding: .day, value: index, to: monday)!
                    let courses = agenda(on: date, exams: exams).filter {
                        fitsGrid($0, starts: fullAxis.starts, end: fullAxis.end)
                            && minute($0.end) > Double(starts[0]) && minute($0.start) < Double(end)
                    }
                    let layout = CourseGridLayout.placements(courses)
                    VStack(spacing: 0) {
                        VStack(spacing: 2) {
                            Text(weekdays[index]).font(.system(size: 11, weight: .semibold))
                            Text("\(SchoolSchedule.calendar.component(.month, from: date))-\(SchoolSchedule.calendar.component(.day, from: date))").font(.system(size: 9))
                        }.frame(width: dayWidth, height: 34)
                            .background(SchoolSchedule.calendar.isDateInToday(date) ? Palette.forest.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        ZStack(alignment: .topLeading) {
                            VStack(spacing: 0) {
                                ForEach(starts, id: \.self) { _ in
                                    Rectangle().fill(Color.secondary.opacity(0.06)).frame(height: gridRowHeight - 1).padding(.bottom, 1)
                                }
                            }
                            ForEach(courses) { lesson in
                                TimelineView(.periodic(from: .now, by: 15)) { context in
                                    let placement = layout[lesson.id]
                                    let cardWidth = dayWidth / CGFloat(placement?.columns ?? 1)
                                    let isExam = records[lesson.id] != nil
                                    let top = position(lesson.start, starts: starts, end: end)
                                    let bottom = position(lesson.end, starts: starts, end: end)
                                    let cardHeight = max(24, bottom - top - 1)
                                    Button { open(lesson, exams: records) } label: {
                                        VStack(spacing: 3) {
                                            Text(isExam ? "考试 · " + lesson.name : lesson.name).font(.system(size: 10, weight: .medium)).lineLimit(cardHeight < 36 ? 1 : 4)
                                            if cardHeight >= 36 { Text("@" + (lesson.room.isEmpty ? "待确认" : lesson.room)).font(.system(size: 9)).lineLimit(2) }
                                        }.foregroundStyle(isExam ? Color.primary : .black).multilineTextAlignment(.center)
                                            .padding(.horizontal, 2).padding(.vertical, cardHeight < 36 ? 1 : 4)
                                            .frame(width: cardWidth, height: cardHeight).clipped()
                                            .background(isExam ? Color.purple.opacity(0.35) : LessonColors.course(lesson.name), in: RoundedRectangle(cornerRadius: 6))
                                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(!isExam && lesson.phase(at: context.date) == .soon ? LessonColors.soon : .clear, lineWidth: 2))
                                            .shadow(color: !isExam && lesson.phase(at: context.date) == .soon ? LessonColors.soon.opacity(0.8) : .clear, radius: 3)
                                    }.buttonStyle(.plain)
                                        .accessibilityLabel((isExam ? "考试，" : "") + lesson.name + "，" + lesson.room)
                                        .offset(x: CGFloat(placement?.column ?? 0) * cardWidth, y: min(top, gridRowHeight * CGFloat(starts.count) - cardHeight))
                                }
                            }
                        }.frame(width: dayWidth, height: gridRowHeight * CGFloat(starts.count))
                    }.frame(width: dayWidth)
                }
            }.frame(width: geometry.size.width, alignment: .leading)
        }.frame(height: 34 + gridRowHeight * CGFloat(starts.count))
    }
    private func fitsGrid(_ lesson: Lesson, starts: [Int], end: Int) -> Bool {
        SchoolSchedule.calendar.isDate(lesson.start, inSameDayAs: lesson.end)
            && minute(lesson.start) >= Double(starts[0])
            && minute(lesson.end) <= Double(end)
    }
    private func minute(_ date: Date) -> Double {
        let parts = SchoolSchedule.calendar.dateComponents([.hour, .minute, .second], from: date)
        return Double(parts.hour! * 60 + parts.minute!) + Double(parts.second ?? 0) / 60
    }
    private func position(_ date: Date, starts: [Int], end: Int) -> CGFloat {
        CGFloat(SchoolSchedule.gridPosition(minute: minute(date), starts: starts, endMinute: end)) * gridRowHeight
    }
}

struct LessonRow: View {
    let lesson: Lesson
    let now: Date
    private var phase: Lesson.Phase { lesson.phase(at: now) }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text(lesson.name).font(.headline); Spacer(); Text("@" + (lesson.room.isEmpty ? "教室待确认" : lesson.room)).font(.subheadline) }
            Text(status).font(.subheadline).monospacedDigit()
        }.foregroundStyle(phase == .soon || phase == .active ? Color.black : Color.primary).padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(phase == .soon ? LessonColors.soon : (phase == .active ? LessonColors.active : Palette.card), in: RoundedRectangle(cornerRadius: 18))
    }
    private var status: String {
        switch phase {
        case .ended: return "已下课"
        case .active: return "距离下课还有 \(Int(ceil(lesson.end.timeIntervalSince(now)/60))) 分钟"
        default: return "\(lesson.start.formatted(date: .omitted, time: .shortened)) 上课 · 还有 \(max(0, Int(ceil(lesson.start.timeIntervalSince(now)/60)))) 分钟"
        }
    }
}

struct AddLessonView: View {
    let day: Date
    var existing: Lesson? = nil
    @EnvironmentObject var planner: Planner
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var room = ""
    @State private var start = Date()
    @State private var end = Date().addingTimeInterval(2700)
    @State private var syncCalendar = false
    @State private var saving = false
    @State private var calendarError: String?
    @State private var newID = UUID().uuidString
    @State private var byPeriod = false
    @State private var periods: Set<Int> = []
    private var selectedInterval: DateInterval? {
        if byPeriod { return SchoolSchedule.interval(on: start, periods: periods, starts: planner.saved.starts) }
        return end > start ? DateInterval(start: start, end: end) : nil
    }
    var body: some View {
        NavigationStack {
            Form {
                TextField("课程名称", text: $name)
                TextField("教室（如创211）", text: $room)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack { ForEach(["禧", "创", "田", "博", "明北附", "诚", "宝"], id: \.self) { prefix in
                        Button(prefix) { room = prefix }.buttonStyle(.bordered)
                    } }
                }
                Toggle("按节次设置时间", isOn: $byPeriod)
                if byPeriod {
                    DatePicker("日期", selection: $start, displayedComponents: .date)
                    Section("选择节次") {
                        ForEach(1...12, id: \.self) { number in
                            Toggle("第\(number)节", isOn: Binding(get: { periods.contains(number) }, set: { selected in
                                if selected { periods.insert(number) } else { periods.remove(number) }
                            }))
                        }
                        Text("按已选首节开始、末节结束，中间包含课间休息。").font(.caption)
                        if let interval = selectedInterval {
                            LabeledContent("课程时间", value: interval.start.formatted(date: .omitted, time: .shortened) + "–" + interval.end.formatted(date: .omitted, time: .shortened))
                        } else { Text("请至少选择一节课").foregroundStyle(.secondary) }
                    }
                } else {
                    DatePicker("上课", selection: $start)
                    DatePicker("下课", selection: $end, in: start...)
                }
                Section {
                    Toggle("同步到系统日历", isOn: $syncCalendar)
                } footer: {
                    Text("将课程名称、教室和上下课时间写入默认日历。开启后，修改或删除这堂课会同步更新日历日程。")
                }
            }.disabled(saving).navigationTitle(existing == nil ? "添加课程" : "修改课程").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("保存") {
                        guard let interval = selectedInterval else { return }
                        let lesson = Lesson(id: existing?.id ?? newID, name: name.trimmingCharacters(in: .whitespacesAndNewlines), room: room.trimmingCharacters(in: .whitespacesAndNewlines), start: interval.start, end: interval.end)
                        saving = true
                        Task { @MainActor in
                            defer { saving = false }
                            do { try await planner.save(lesson, toCalendar: syncCalendar); dismiss() }
                            catch { calendarError = error.localizedDescription }
                        }
                    }.disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedInterval == nil) }
                }
                .onAppear {
                    if let existing { syncCalendar = planner.isInCalendar(existing); name = existing.name; room = existing.room; start = existing.start; end = existing.end }
                    else { start = SchoolSchedule.calendar.date(bySettingHour: 8, minute: 0, second: 0, of: day)!; end = start.addingTimeInterval(2700) }
                }
                .alert("日历同步未完成", isPresented: Binding(get: { calendarError != nil }, set: { if !$0 { calendarError = nil } })) {
                    Button("知道了", role: .cancel) { calendarError = nil }
                } message: { Text(calendarError ?? "") }
                .onChange(of: start) { _, value in if !byPeriod && end <= value { end = value.addingTimeInterval(2700) } }
        }.environment(\.timeZone, SchoolSchedule.calendar.timeZone)
    }
}

struct LessonDetail: View {
    let lesson: Lesson
    @EnvironmentObject var planner: Planner
    @Environment(\.dismiss) private var dismiss
    @State private var calendarError: String?
    @State private var deleting = false
    @State private var confirm = false
    @State private var editing = false
    private var current: Lesson { planner.saved.manual.first(where: { $0.id == lesson.id }) ?? lesson }
    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("课程", value: current.name)
                LabeledContent("教室", value: current.room.isEmpty ? "待确认" : current.room)
                LabeledContent("上课", value: current.start.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("下课", value: current.end.formatted(date: .abbreviated, time: .shortened))
                if !current.detail.isEmpty { Text(current.detail).textSelection(.enabled) }
                if lesson.manual { Button("修改课程信息") { editing = true } }
                Button("从当日课程表删除", role: .destructive) { confirm = true }.disabled(deleting)
            }.navigationTitle("课程详情").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
                .alert("日历同步未完成", isPresented: Binding(get: { calendarError != nil }, set: { if !$0 { calendarError = nil } })) {
                    Button("知道了", role: .cancel) { calendarError = nil }
                } message: { Text(calendarError ?? "") }
                .sheet(isPresented: $editing) { AddLessonView(day: current.start, existing: current) }
                .confirmationDialog("删除本机当天这堂课及由览课同步的日历日程，不修改学校课表。", isPresented: $confirm, titleVisibility: .visible) {
                    Button("删除当天课程", role: .destructive) {
                        deleting = true
                        Task { @MainActor in
                            defer { deleting = false }
                            do { try await planner.removeWithCalendar(current); dismiss() }
                            catch { calendarError = error.localizedDescription }
                        }
                    }
                }
        }
    }
}

struct ScheduleSettings: View {
    @EnvironmentObject var activities: LessonActivityManager
    @EnvironmentObject var planner: Planner
    @EnvironmentObject var store: CampusStore
    @AppStorage("lanke.schedule.grid") private var grid = false
    @AppStorage("lanke.live.enabled.v2") private var live = true
    var body: some View {
        Form {
            Section("显示") { Picker("课表模式", selection: $grid) { Text("列表").tag(false); Text("表格").tag(true) }.pickerStyle(.segmented) }
            Section("当前学期校历") {
                DatePicker("第1周周一", selection: Binding(get: { planner.beginning(store.snapshot?.timetable) }, set: {
                    planner.saved.beginnings[store.snapshot?.timetable?.options.selected.title ?? "当前学期"] = SchoolSchedule.monday($0); planner.persist()
                }), displayedComponents: .date)
                Text("默认日期按参考图推算为2026年8月31日；切换学期后请校正。").font(.caption).foregroundStyle(.secondary)
            }
            Section("上课时间 · 每节45分钟") {
                ForEach(0..<12, id: \.self) { index in
                    DatePicker("第\(index + 1)节", selection: Binding(get: {
                        SchoolSchedule.calendar.date(byAdding: .minute, value: planner.saved.starts[index], to: SchoolSchedule.date(2026, 1, 1))!
                    }, set: { value in
                        let p = SchoolSchedule.calendar.dateComponents([.hour, .minute], from: value)
                        let minute = p.hour! * 60 + p.minute!
                        let lower = index == 0 ? 0 : planner.saved.starts[index - 1] + 45
                        let upper = index == 11 ? 1394 : planner.saved.starts[index + 1] - 45
                        planner.saved.starts[index] = min(upper, max(lower, minute)); planner.persist()
                    }), displayedComponents: .hourAndMinute)
                }
            }
            Section("实时活动") {
                Toggle("课程实时活动", isOn: $live)
                if let message = activities.message { Text(message).font(.caption).foregroundStyle(.orange) }
                Text("打开应用后预约当天最近两堂课。iOS26可预约课前20分钟启动；iOS18打开应用时提前创建最近两堂课的活动，可能更早显示。启动受系统权限和数量限制影响；强制关闭应用后不能保证准时变色、结束。可在系统中移除活动，或回到应用自动清理。关闭后重开此开关可重新预约已关闭的活动。").font(.caption).foregroundStyle(.secondary)
            }
            Section { Button("恢复已删除的课程") { planner.saved.hidden = []; planner.persist() } }
        }.navigationTitle("课表设置").navigationBarTitleDisplayMode(.inline)
            .environment(\.timeZone, SchoolSchedule.calendar.timeZone)
    }
}

@MainActor final class ProfessionalLibrary: ObservableObject {
    @Published var saved: [SavedProfessionalTimetable] = []
    @Published var selectedID: String? { didSet { persist() } }
    private var key = ""
    var current: SavedProfessionalTimetable? { saved.first { $0.id == selectedID } }
    func load(account: String) {
        let next = "lanke.professional." + account
        guard next != key else { return }
        key = next
        saved = (UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([SavedProfessionalTimetable].self, from: $0) }) ?? []
        let selected = UserDefaults.standard.string(forKey: key + ".selected")
        selectedID = saved.contains { $0.id == selected } ? selected : nil
    }
    func save(_ page: ProfessionalPage, replacing id: String?) throws {
        let duplicate = saved.first { $0.selection == page.selected }
        let target = id ?? duplicate?.id
        let item = try SavedProfessionalTimetable(id: target ?? UUID().uuidString, page: page)
        if let index = saved.firstIndex(where: { $0.id == target }) { saved[index] = item }
        else {
            guard saved.count < 2 else { throw CampusError.message("最多添加两份其他课表，请先移除一份。") }
            saved.append(item)
        }
        selectedID = item.id; persist()
    }
    func removeSelected() {
        guard let selectedID else { return }
        saved.removeAll { $0.id == selectedID }; self.selectedID = nil; persist()
    }
    private func persist() {
        guard !key.isEmpty else { return }
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: key) }
        UserDefaults.standard.set(selectedID, forKey: key + ".selected")
    }
}

struct ProfessionalPicker: View {
    @ObservedObject var library: ProfessionalLibrary
    let replacing: String?
    @EnvironmentObject var store: CampusStore
    @Environment(\.dismiss) private var dismiss
    @State private var page: ProfessionalPage?
    @State private var loading = false
    @State private var failure: String?
    private let labels = ["学年", "学期", "年级", "学院", "专业", "推荐课表"]
    private func fetch(_ key: String? = nil, _ value: String? = nil) async {
        guard !loading else { return }
        loading = true; failure = nil
        defer { loading = false }
        do { page = try await store.professionalPage(changing: key, value: value) }
        catch { failure = error.localizedDescription }
    }
    var body: some View {
        NavigationStack {
            Form {
                if let page {
                    Section("选择学校提供的课表") {
                        ForEach(Array(ProfessionalPage.keys.enumerated()), id: \.offset) { index, key in
                            NavigationLink {
                                ProfessionalOptionList(title: labels[index], options: page.options[key] ?? [], selected: page.selected[key] ?? "") { value in
                                    Task { await fetch(key, value) }
                                }
                            } label: {
                                LabeledContent(labels[index], value: page.options[key]?.first { $0.value == page.selected[key] }?.label ?? "请选择")
                            }.disabled(loading || store.busy)
                        }
                    }
                    if let report = page.report {
                        Section("查询结果") {
                            Text(page.title)
                            Text("\(report.courses.count)个课程单元格").foregroundStyle(.secondary)
                            Text("保存后可切换列表和表格，添加课程或删除当天课程。").font(.caption)
                        }
                    }
                }
                if loading { ProgressView("正在读取学校选项…") }
                if let failure {
                    Section {
                        Text(failure).foregroundStyle(.red)
                        Button("重新读取选项") { Task { await fetch() } }.disabled(loading || store.busy)
                    }
                }
            }
            .navigationTitle(replacing == nil ? "添加其他课表" : "更改课表选项").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let page else { return }
                        do { try library.save(page, replacing: replacing); dismiss() }
                        catch { failure = error.localizedDescription }
                    }.disabled(loading || store.busy || failure != nil || page?.report == nil || (page?.selected["kb"] ?? "").isEmpty)
                }
            }
            .task {
                if let source = library.saved.first(where: { $0.id == replacing }) {
                    loading = true
                    do { page = try await store.reloadProfessional(source.selection) }
                    catch { failure = error.localizedDescription }
                    loading = false
                } else { await fetch() }
            }
            .interactiveDismissDisabled(loading)
        }
    }
}


struct ProfessionalOptionList: View {
    let title: String
    let options: [SelectOption]
    let selected: String
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    var body: some View {
        List(options.filter { query.isEmpty || $0.label.localizedCaseInsensitiveContains(query) }) { option in
            Button {
                dismiss(); choose(option.value)
            } label: {
                HStack {
                    Text(option.label.isEmpty ? "请选择" : option.label).foregroundStyle(.primary)
                    Spacer()
                    if option.value == selected { Image(systemName: "checkmark") }
                }.padding(.vertical, 5)
            }
        }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索" + title)
    }
}
