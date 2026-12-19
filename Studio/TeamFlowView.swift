import Store
import StudioArt
import SwiftUI
import TaskSources

/// What the flow between the teams read last.
@MainActor @Observable final class TeamFlowModel {
    var reading: TeamFlowReading?
    var isLoading = false
    var error: String?

    func load(_ teams: [PeopleTeam], through tracker: any TeamTracker) async {
        isLoading = true
        defer { isLoading = false }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo") { reading = Self.demo(teams); error = nil; return }
        #endif
        do {
            reading = try await tracker.flow(teams)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    #if DEBUG
    /// The demo's teams in the flow: analysts, developers, review, QA.
    static let demoTeams = [
        PeopleTeam(id: UUID(uuidString: "7E4A0000-0000-0000-0000-0000000000A1")!, name: "Аналитика", waitStatuses: ["Ready for Analysis"], workStatuses: ["Analysis"]),
        PeopleTeam(id: UUID(uuidString: "7E4A0000-0000-0000-0000-0000000000A2")!, name: "Разработка CSI", waitStatuses: ["Ready for Dev"], workStatuses: ["In Progress"]),
        PeopleTeam(id: UUID(uuidString: "7E4A0000-0000-0000-0000-0000000000A3")!, name: "Ревью", waitStatuses: ["Code Review"], workStatuses: ["In Review"]),
        PeopleTeam(id: UUID(uuidString: "7E4A0000-0000-0000-0000-0000000000A4")!, name: "QA", waitStatuses: ["Ready for QA"], workStatuses: ["Testing"]),
    ]

    private static func demo(_ teams: [PeopleTeam]) -> TeamFlowReading {
        let teams = TeamFlow.stages(teams).isEmpty ? demoTeams : teams
        let url = URL(string: "https://example.atlassian.net/browse/RD-1")!
        let day: (Int) -> Date = { Calendar.current.date(byAdding: .day, value: -$0, to: .now)! }
        let ann = TeamMember(id: "a1", name: "Anna Petrova"), ivan = TeamMember(id: "i2", name: "Ivan Sokolov"), olga = TeamMember(id: "o3", name: "Olga Kim")
        let issues: [(String, String, String, TeamMember?, Int)] = [
            ("RD-540", "Аналитика: возвраты по СБП", "Ready for Analysis", nil, 2),
            ("RD-520", "Аналитика: оплата двумя сертификатами", "Analysis", olga, 6),
            ("RD-530", "Цифровой рубль в чеке", "Ready for Dev", nil, 4),
            ("RD-515", "Выгрузка чека продажи подарочного сертификата", "In Progress", ann, 9),
            ("RD-512", "Сверка Z-отчёта с ОРП", "In Progress", ivan, 1),
            ("RD-490", "CSI. Выгрузка чека в ОРП", "Code Review", nil, 7),
            ("RD-488", "Повтор отправки в ОФД", "Code Review", nil, 5),
            ("RD-501", "Лимиты по картам лояльности", "Code Review", nil, 3),
            ("RD-505", "Кэш справочника магазинов", "In Review", ivan, 1),
            ("RD-470", "Чек коррекции", "Ready for QA", nil, 1),
            ("RD-466", "Отмена чека после закрытия смены", "Testing", olga, 2),
        ]
        let found = issues.map { key, summary, status, who, days in
            (issue: TeamIssue(key: key, summary: summary, status: status, phase: .inProgress, assignee: who, project: "RD", url: url),
             changes: [StatusChange(date: day(days), from: "Elsewhere", to: status)], created: Optional(day(30)))
        }
        let left = [3, 6, 2, 5]
        return TeamFlow.reading(found, teams: teams, left: Dictionary(uniqueKeysWithValues: teams.enumerated().map { ($1.id, left[$0 % left.count]) }))
    }
    #endif
}

/// The flow of issues between the project's teams (the user, 2026-12-14: analysts → developers → review → QA,
/// where the queue builds up): each team's part by its statuses, side by side in the order of the teams — what
/// waits for it, what it works on, what it passed on in two weeks and the days to clear its queue at that pace.
struct TeamFlowView: View {
    let teams: [PeopleTeam]
    let tracker: () throws -> any TeamTracker
    let trackerName: String
    let editTeam: (PeopleTeam) -> Void
    @State private var model = TeamFlowModel()
    @State private var chosenStage: UUID?
    @State private var selection: Set<String> = []

    private var flowTeams: [PeopleTeam] {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo"), TeamFlow.stages(teams).isEmpty { return TeamFlowModel.demoTeams }
        #endif
        return TeamFlow.stages(teams)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if flowTeams.isEmpty {
                ContentUnavailableView {
                    Label("No team is in the flow yet", systemImage: "rectangle.split.3x1")
                } description: {
                    Text("Give each team the statuses in which issues wait for it and those it works in: Edit Team → In the Flow Between Teams. The flow goes in the order of the teams.")
                } actions: {
                    if teams.count == 1, let team = teams.first {
                        Button("Edit Team…") { editTeam(team) }
                    } else if !teams.isEmpty {
                        Menu("Edit Team") { ForEach(teams) { team in Button(team.name) { editTeam(team) } } }.fixedSize()
                    }
                }
            } else if let error = model.error {
                ConnectionUnreachable(name: trackerName, message: error, hint: "Check the source's token in Edit Project → Task Sources.") { reload() }
            } else if let reading = model.reading {
                content(reading)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: flowTeams) { reload() }
    }

    private func reload() {
        let teams = flowTeams
        guard !teams.isEmpty, let tracker = try? tracker() else { return }
        Task { await model.load(teams, through: tracker) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "rectangle.split.3x1.fill").foregroundStyle(StudioColor.accent)
            Text("Flow Between Teams").font(.headline)
            if let reading = model.reading {
                Text("pace over the last \(reading.days) days").foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if model.isLoading { ProgressView().controlSize(.small) }
            Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                .help("Read the flow again")
                .disabled(flowTeams.isEmpty)
        }
        .font(.callout)
        .controlSize(.small)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 40)
        .studioGlassBar()
    }

    private func content(_ reading: TeamFlowReading) -> some View {
        let bottleneck = reading.bottleneck()
        let chosen = reading.stages.first { $0.id == chosenStage } ?? bottleneck ?? reading.stages.first
        return VStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(reading.stages.enumerated()), id: \.element.id) { index, stage in
                        if index > 0 {
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        card(stage, days: reading.days, isBottleneck: stage.id == bottleneck?.id, isChosen: stage.id == chosen?.id)
                            .onTapGesture { chosenStage = stage.id; selection = [] }
                    }
                }
                .padding(12)
            }
            .scrollIndicators(.automatic)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let chosen { issues(of: chosen) }
        }
    }

    private func card(_ stage: FlowStage, days: Int, isBottleneck: Bool, isChosen: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(verbatim: stage.team.name).font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                if isBottleneck {
                    Text("Queue builds up")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(StudioColor.waiting)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(StudioColor.waiting.opacity(0.14)))
                }
            }
            Text(verbatim: (stage.team.waitStatuses + stage.team.workStatuses).joined(separator: " · "))
                .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: "\(stage.waiting.count)").font(.title2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(isBottleneck ? StudioColor.waiting : .primary)
                Text("waiting").foregroundStyle(.secondary)
                if let longest = stage.waiting.first?.days() {
                    Text("· longest \(longest) d").foregroundStyle(.secondary)
                }
            }
            Text("\(stage.working.count) in work").foregroundStyle(.secondary)
            if let left = stage.left {
                Text("\(left) passed on in \(days) d").foregroundStyle(.secondary)
            }
            if let clear = stage.daysToClear(over: days) {
                Group {
                    if clear.isInfinite { Text("The queue doesn't move") } else { Text("≈ \(Int(clear.rounded(.up))) d to clear the queue") }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(isBottleneck ? StudioColor.waiting : .secondary)
            }
        }
        .font(.callout)
        .padding(10)
        .frame(width: 210, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(isChosen ? StudioColor.accent.opacity(0.08) : Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isBottleneck ? StudioColor.waiting.opacity(0.7) : isChosen ? StudioColor.accent.opacity(0.6) : StudioColor.hairline,
                                                                lineWidth: isBottleneck || isChosen ? 1.5 : 1))
        .contentShape(Rectangle())
        .contextMenu { Button("Edit Team…") { editTeam(stage.team) } }
    }

    private func issues(of stage: FlowStage) -> some View {
        let all = stage.waiting + stage.working
        return List(selection: $selection) {
            Section {
                ForEach(stage.waiting) { item in row(item, waits: true).tag(item.id) }
                if stage.waiting.isEmpty { Text("Nothing waits").font(.callout).foregroundStyle(.tertiary) }
            } header: {
                Text("Waiting for \(stage.team.name) (\(stage.waiting.count))").font(.callout.weight(.semibold)).foregroundStyle(.primary)
            }
            Section {
                ForEach(stage.working) { item in row(item, waits: false).tag(item.id) }
                if stage.working.isEmpty { Text("Nothing in work").font(.callout).foregroundStyle(.tertiary) }
            } header: {
                Text("In work (\(stage.working.count))").font(.callout.weight(.semibold)).foregroundStyle(.primary)
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { keys in
            if !keys.isEmpty {
                Button(keys.count > 1 ? String(localized: "Open \(keys.count) in \(trackerName)") : String(localized: "Open in \(trackerName)")) {
                    open(keys, in: all)
                }
                Button("Copy Keys") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(keys.sorted().joined(separator: " "), forType: .string)
                }
            }
        } primaryAction: { keys in
            open(keys, in: all)
        }
    }

    private func open(_ keys: Set<String>, in items: [FlowIssue]) {
        for item in items where keys.contains(item.id) { NSWorkspace.shared.open(item.issue.url) }
    }

    private func row(_ item: FlowIssue, waits: Bool) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: item.issue.key)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .frame(minWidth: 70, alignment: .leading)
            Text(verbatim: item.issue.summary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 6)
            Text(verbatim: item.issue.assignee?.name ?? String(localized: "Nobody's"))
                .font(.caption).foregroundStyle(item.issue.assignee == nil ? StudioColor.accent : .secondary).lineLimit(1)
            if let days = item.days() {
                Text(waits ? "waits \(days) d" : "\(days) d in work")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(waits && days >= 5 ? StudioColor.waiting : .secondary)
                    .frame(minWidth: 70, alignment: .trailing)
            }
            Text(verbatim: item.issue.status)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill((waits ? Color.secondary : StudioColor.accent).opacity(0.16)))
                .foregroundStyle(waits ? Color.secondary : StudioColor.accent)
        }
    }
}
