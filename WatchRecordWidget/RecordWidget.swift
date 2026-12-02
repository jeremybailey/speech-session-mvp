import WidgetKit
import SwiftUI

struct RecordEntry: TimelineEntry { let date: Date }

struct RecordTimeline: TimelineProvider {
    func placeholder(in context: Context) -> RecordEntry { RecordEntry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (RecordEntry) -> Void) {
        completion(placeholder(in: context))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<RecordEntry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}

@main
struct RecordWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CollectiveCareRecord", provider: RecordTimeline()) { _ in
            Image(systemName: "mic.fill")
                .accessibilityLabel("Record")
                .widgetURL(URL(string: "collectivecare-watch://record"))
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Record")
        .description("Start a Collective Care recording.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}
