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
            RecordComplicationIcon()
                .accessibilityLabel("Record")
                .widgetURL(URL(string: "collectivecare-watch://record"))
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Record")
        .description("Start a Collective Care recording.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
        .contentMarginsDisabled()
    }
}

private struct RecordComplicationIcon: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        GeometryReader { slot in
            let size = min(slot.size.width, slot.size.height) * 0.95
            Image(systemName: "heart.fill")
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: "mic.fill")
                        .resizable()
                        .scaledToFit()
                        .frame(width: size * 0.37, height: size * 0.51)
                        .offset(y: -size * 0.035)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
                // Tint the finished silhouette as one group so the microphone stays a cutout.
                .widgetAccentable()
                .offset(y: family == .accessoryCircular ? size * 0.08 : 0)
                .frame(width: slot.size.width, height: slot.size.height)
        }
    }
}
