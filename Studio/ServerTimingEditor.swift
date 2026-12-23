import Store
import SwiftUI

struct ServerTimingEditor: View {
    @Binding var job: ServerJob

    private enum Mode: Hashable { case now, once, repeated }

    private var mode: Binding<Mode> {
        Binding(get: {
            if job.repeats { return .repeated }
            return job.timing == .immediate ? .now : .once
        }, set: { selection in
            switch selection {
            case .now: job.timing = .immediate
            case .once:
                job.timing = nil
                if job.runAt <= .now { job.runAt = .now.addingTimeInterval(3600) }
            case .repeated:
                job.timing = .weekly(days: Set(1...7), zone: TimeZone.current.identifier)
            }
        })
    }

    var body: some View {
        Picker("Schedule", selection: mode) {
            Text("Run Now").tag(Mode.now)
            Text("Schedule once").tag(Mode.once)
            Text("Recurring").tag(Mode.repeated)
        }
        .pickerStyle(.segmented)
        if case let .weekly(days, zone) = job.timing {
            DatePicker("When", selection: $job.runAt, displayedComponents: .hourAndMinute)
                .environment(\.timeZone, TimeZone(identifier: zone) ?? .current)
            HStack {
                ForEach(1...7, id: \.self) { day in
                    Toggle(Calendar.current.shortStandaloneWeekdaySymbols[day % 7], isOn: Binding(
                        get: { days.contains(day) },
                        set: { selected in
                            var changed = days
                            if selected { changed.insert(day) } else { changed.remove(day) }
                            job.timing = .weekly(days: changed, zone: zone)
                        }))
                    .toggleStyle(.button)
                }
            }
            if let next = job.timing?.next(after: .now, time: job.runAt) {
                LabeledContent("Next run", value: "\(next.formatted()) · \(zone)")
            } else {
                Text("Choose at least one weekday.").foregroundStyle(.red)
            }
            Text("Requires a systemd user timer with lingering. Missed runs are skipped. Stop the schedule from the job menu.")
                .font(.caption).foregroundStyle(.secondary)
        } else if job.timing == nil {
            DatePicker("When", selection: $job.runAt, in: Date.now...)
        }
    }
}
