import Foundation
import CoreGraphics
import CoreText
import SwiftUI

/// Native, selectable text with wrapped table cells and repeated headers on continuation pages.
public enum StorySummaryPDF {
    private enum Layout {
        static let pageSize = CGSize(width: 612, height: 792)
        static let margin: CGFloat = 50
        static let width = pageSize.width - margin * 2
        static let right = margin + width
        static let top: CGFloat = 740
        static let continuationTop: CGFloat = 718
        static let bottom: CGFloat = 58
        static let spacing: CGFloat = 4
        static let sectionGap = spacing * 2
        static let paragraphGap: CGFloat = 7
        static let tableGap = spacing * 2
        static let snapshotInset: CGFloat = 12
        static let cellInset: CGFloat = 4
        static let cellTextSize: CGFloat = 10
        static let dateTextSize: CGFloat = 7.5
        static let minimumRowHeight = cellInset * 2 + 18

        static func columns(_ headers: [String], labTrends: Bool = false) -> [CGFloat] {
            let spans: [CGFloat]
            switch headers.count {
            case 2: spans = headers == ["", ""] ? [3, 9] : [2, 10]
            case 3 where headers == FounderSummaryPresentation.coordinationHeaders: spans = [3, 4.5, 4.5]
            case 3: spans = headers == FounderSummaryPresentation.conditionHeaders ? [2, 7, 3] : [3, 7, 2]
            case 4 where headers == FounderSummaryPresentation.planHeaders: spans = [2.4, 5.4, 2.3, 1.9]
            case 4 where headers == FounderSummaryPresentation.medicationHeaders: spans = [2.3, 5.2, 2, 2.5]
            case 4: spans = labTrends ? [3, 3, 4, 2] : [2, 5, 3, 2]
            default: return headers.map { _ in width / CGFloat(headers.count) }
            }
            return spans.map { $0 * width / 12 }
        }
    }

    public struct Typography {
        public let title: CTFont
        public let heading: CTFont
        public let body: CTFont
        public let ink: CGColor
        public let tableFill: CGColor

        public init(title: CTFont, heading: CTFont, body: CTFont, ink: CGColor, tableFill: CGColor) {
            self.title = title
            self.heading = heading
            self.body = body
            self.ink = ink
            self.tableFill = tableFill
        }
    }

    @MainActor public static func renderSummary(_ summary: StorySharedSummary, title: String, patientName: String?, typography: Typography? = nil, excludeSensitiveDetails: Bool = true) throws -> Data {
        try render(text: summary.text, title: title, generatedAt: summary.generatedAt, patientName: patientName, labs: summary.labReadings ?? [], bulletDates:summary.bulletDates ?? [], providerContacts:summary.providerContacts ?? [], typography: typography, excludeSensitiveDetails: excludeSensitiveDetails, summary: summary) { series, context, rect in
            let renderer = ImageRenderer(content: StoryLabSparkline(series).frame(width: rect.width, height: rect.height).environment(\.colorScheme, .light))
            renderer.render { _, paint in
                context.saveGState()
                context.translateBy(x: rect.minX, y: rect.minY)
                paint(context)
                context.restoreGState()
            }
        }
    }
    public static func render(text:String,title:String,generatedAt:Date,patientName:String?=nil,labs:[StoryLabReading]=[],bulletDates:[StorySummaryBulletDate]=[],providerContacts:[CareTeamMember]=[],typography:Typography?=nil,excludeSensitiveDetails:Bool=false,summary:StorySharedSummary?=nil,drawChart:((StoryLabSeries,CGContext,CGRect)->Void)?=nil) throws -> Data {
        let output=NSMutableData();var page = CGRect(origin: .zero, size: Layout.pageSize)
        guard let consumer=CGDataConsumer(data:output as CFMutableData),let context=CGContext(consumer:consumer,mediaBox:&page,nil) else {throw StoryEditError.invalidMutation}
        let ink=typography?.ink ?? CGColor(red:0.282,green:0.239,blue:0.247,alpha:1)
        let wash=typography?.tableFill ?? CGColor(red:1,green:0.933,blue:0.812,alpha:1)
        let rule=CGColor(red:0.88,green:0.85,blue:0.83,alpha:1)
        let secondary=CGColor(red:0.443,green:0.392,blue:0.408,alpha:1)
        let accent=CGColor(red:0.651,green:0.2,blue:0.188,alpha:1)
        var y = Layout.top; var pageNumber = 0
        func attributed(_ text:String,size:CGFloat=10.5,bold:Bool=false,color:CGColor?=nil,displayTitle:Bool=false)->NSAttributedString {
            var spacing:CGFloat=2
            let style=withUnsafePointer(to:&spacing) {pointer in
                var setting=CTParagraphStyleSetting(spec:.lineSpacingAdjustment,valueSize:MemoryLayout<CGFloat>.size,value:pointer)
                return CTParagraphStyleCreate(&setting,1)
            }
            let face = displayTitle ? typography?.title : (bold ? typography?.heading : typography?.body)
            let font = face.map { CTFontCreateCopyWithAttributes($0, size, nil, nil) }
                ?? CTFontCreateWithName((displayTitle ? "Georgia" : bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
            return NSAttributedString(string:text,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font,NSAttributedString.Key(kCTForegroundColorAttributeName as String):color ?? ink,NSAttributedString.Key(kCTParagraphStyleAttributeName as String):style])
        }
        func height(_ value:NSAttributedString,width:CGFloat)->CGFloat {
            ceil(CTFramesetterSuggestFrameSizeWithConstraints(CTFramesetterCreateWithAttributedString(value),CFRange(location:0,length:0),nil,CGSize(width:width,height:1000000),nil).height)+2
        }
        @discardableResult func draw(_ value:NSAttributedString,offset:Int=0,rect:CGRect)->Int {
            let frame=CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(value),CFRange(location:offset,length:0),CGPath(rect:rect,transform:nil),nil)
            CTFrameDraw(frame,context);return CTFrameGetVisibleStringRange(frame).length
        }
        var snapshotActive = false
        var snapshotTop: CGFloat?
        var snapshotBottom: CGFloat?
        func extendSnapshot(top: CGFloat, bottom: CGFloat) {
            guard snapshotActive else { return }
            if snapshotTop == nil { snapshotTop = top }
            snapshotBottom = bottom
        }
        func finishSnapshotRail() {
            if let top = snapshotTop, let bottom = snapshotBottom, top > bottom {
                context.setFillColor(accent)
                context.fill(CGRect(x:Layout.margin,y:bottom,width:2.5,height:top-bottom))
            }
            snapshotTop = nil; snapshotBottom = nil
        }
        var section = ""
        func newPage() throws {
            if pageNumber>0 {finishSnapshotRail();context.endPDFPage()}
            guard pageNumber<100 else {throw StoryEditError.invalidMutation}
            context.beginPDFPage(nil);pageNumber+=1;y=Layout.top
            context.setFillColor(CGColor(gray:1,alpha:1));context.fill(page);context.textMatrix = .identity
            context.setStrokeColor(rule);context.setLineWidth(0.5)
            context.move(to:CGPoint(x:Layout.margin,y:46));context.addLine(to:CGPoint(x:Layout.right,y:46));context.strokePath()
            context.textPosition=CGPoint(x:Layout.margin,y:30)
            CTLineDraw(CTLineCreateWithAttributedString(attributed("Collective Care",size:8.5,bold:true,color:secondary)),context)
            let number=CTLineCreateWithAttributedString(attributed("\(pageNumber)",size:8.5,color:secondary))
            context.textPosition=CGPoint(x:Layout.right-CGFloat(CTLineGetTypographicBounds(number,nil,nil,nil)),y:30)
            CTLineDraw(number,context)
            if pageNumber > 1 {
                let runningTitle=[title, patientName?.isEmpty == false ? patientName:nil, section.isEmpty ? nil : section].compactMap{$0}.joined(separator:"  ·  ")
                let line=CTLineCreateWithAttributedString(attributed(runningTitle,size:9,color:secondary))
                let clipped=CTLineCreateTruncatedLine(line,Double(Layout.width),.end,CTLineCreateWithAttributedString(attributed("…",size:9,color:secondary))) ?? line
                context.textPosition=CGPoint(x:Layout.margin,y:749);CTLineDraw(clipped,context)
                context.setStrokeColor(rule);context.move(to:CGPoint(x:Layout.margin,y:737));context.addLine(to:CGPoint(x:Layout.right,y:737));context.strokePath()
                y=Layout.continuationTop
            }
        }
        func paragraph(_ string:String,size:CGFloat=10.5,bold:Bool=false,color:CGColor?=nil,keepNext:CGFloat=0,bullet:Bool=false,displayTitle:Bool=false, accentRange: NSRange? = nil, accentColor: CGColor? = nil, dateTag: String? = nil, highlighted: Bool = false, band: Bool = false) throws {
            let value=NSMutableAttributedString(attributedString: attributed(string,size:size,bold:bold,color:color,displayTitle:displayTitle))
            if bullet, let separator=string.range(of:" — "), separator.lowerBound > string.startIndex {
                let topic=NSRange(string.startIndex..<separator.lowerBound,in:string)
                let boldAttributes=attributed(String(string[..<separator.lowerBound]),size:size,bold:true).attributes(at:0,effectiveRange:nil)
                if let font=boldAttributes[NSAttributedString.Key(kCTFontAttributeName as String)],topic.length>0 {
                    value.addAttribute(NSAttributedString.Key(kCTFontAttributeName as String),value:font,range:topic)
                }
            }
            if let accentRange, let accentColor {
                value.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String), value: accentColor, range: accentRange)
            }
            if let dateTag {
                value.append(attributed("  ", size: size))
                // Nonbreaking spaces keep the complete date together when it wraps.
                let tag = NSMutableAttributedString(attributedString: attributed(
                    "\u{00a0}" + dateTag.replacingOccurrences(of: " ", with: "\u{00a0}") + "\u{00a0}",
                    size: 7.5, color: secondary))
                value.append(tag)
            }
            let inset: CGFloat = highlighted ? Layout.snapshotInset : 0
            let indent: CGFloat = bullet ? 14 : 0
            let width = Layout.width - indent - inset * 2
            if bullet, let separator=string.range(of:" — ") {
                let prefix=value.attributedSubstring(from:NSRange(string.startIndex..<separator.upperBound,in:string))
                var hanging=min(CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(prefix),nil,nil,nil)),width * 0.4)
                var lineSpacing:CGFloat=2
                let style=withUnsafePointer(to:&hanging) { indentPointer in
                    withUnsafePointer(to:&lineSpacing) { spacingPointer in
                        let settings=[CTParagraphStyleSetting(spec:.headIndent,valueSize:MemoryLayout<CGFloat>.size,value:indentPointer),CTParagraphStyleSetting(spec:.lineSpacingAdjustment,valueSize:MemoryLayout<CGFloat>.size,value:spacingPointer)]
                        return CTParagraphStyleCreate(settings,settings.count)
                    }
                }
                value.addAttribute(NSAttributedString.Key(kCTParagraphStyleAttributeName as String),value:style,range:NSRange(location:0,length:value.length))
            }
            let total=height(value,width:width)
            if y-Layout.bottom < min(total+keepNext,Layout.continuationTop-Layout.bottom) {try newPage()}
            var offset=0
            while offset<value.length {
                let remaining=value.attributedSubstring(from:NSRange(location:offset,length:value.length-offset))
                let h=min(height(remaining,width:width),y-Layout.bottom)
                extendSnapshot(top: y+5, bottom: y-h-5)
                if band {
                    context.setFillColor(CGColor(red:0.985,green:0.965,blue:0.93,alpha:1))
                    context.fill(CGRect(x:Layout.margin,y:y-h-5,width:Layout.width,height:h+10))
                }
                if bullet && offset == 0 {
                    draw(attributed("•",size:size),rect:CGRect(x:Layout.margin+inset,y:y-h,width:indent,height:h))
                }
                let count=draw(value,offset:offset,rect:CGRect(x:Layout.margin+inset+indent,y:y-h,width:width,height:h))
                guard count>0 else {throw StoryEditError.invalidMutation}
                offset+=count;y-=h
                if offset<value.length {try newPage()}
            }
            y -= highlighted ? Layout.sectionGap : bullet ? Layout.spacing : Layout.paragraphGap
        }
        let cellPadding = Layout.cellInset * 2
        func tableHeader(_ headers: [String], widths: [CGFloat]) -> (values: [NSAttributedString], height: CGFloat) {
            guard headers.contains(where: { !$0.isEmpty }), !(headers.count == 3 && headers.last == "Date") else { return ([], 0) }
            let values = headers.map { attributed($0, size: Layout.cellTextSize, bold: true) }
            let contentHeight = zip(values, widths).map { height($0, width: $1 - cellPadding) }.max() ?? 0
            return (values, contentHeight + cellPadding)
        }
        func tableCell(_ text: String, column: Int, headers: [String]) -> NSAttributedString {
            if headers == FounderSummaryPresentation.planHeaders {
                return attributed(text, size: 9, bold: column == 0, color: ink)
            }
            let date = headers[column] == "Date" || headers[column] == "When"
            return attributed(text, size: date ? Layout.dateTextSize : Layout.cellTextSize,
                              bold: column == 0, color: date ? secondary : ink)
        }
        func tableRowHeight(_ row: [String], headers: [String], widths: [CGFloat]) -> CGFloat {
            let content = row.prefix(headers.count).enumerated().map { column, text in
                height(tableCell(text, column: column, headers: headers), width: widths[column] - cellPadding)
            }
            return (content.max() ?? 0) + cellPadding
        }
        func tableStartHeight(headers: [String], widths: [CGFloat], headerHeight: CGFloat, first: [String]) -> CGFloat {
            let rowCapacity = Layout.continuationTop - Layout.bottom - headerHeight
            let firstHeight = tableRowHeight(first, headers: headers, widths: widths)
            return headerHeight + (firstHeight <= rowCapacity ? firstHeight : Layout.minimumRowHeight)
        }
        func table(headers:[String],rows:[[String]],series:[StoryLabSeries]=[],rowDates:[String?]=[],accentStripe:Bool=false, leadingInset:CGFloat=0) throws {
            guard !headers.isEmpty, let first = rows.first else { return }
            var widths = Layout.columns(headers, labTrends: !series.isEmpty)
            // Inset the topic below its group while keeping the detail column and right edge fixed.
            widths[0] -= leadingInset
            let (headerValues, headerHeight) = tableHeader(headers, widths: widths)
            guard headerHeight < 220, widths.allSatisfy({ $0 > cellPadding }) else { throw StoryEditError.invalidMutation }
            func header() {
                guard headerHeight > 0 else { return }
                extendSnapshot(top:y,bottom:y-headerHeight)
                context.setFillColor(wash);context.fill(CGRect(x:Layout.margin,y:y-headerHeight,width:Layout.width,height:headerHeight))
                var x = Layout.margin + leadingInset
                for column in headers.indices {
                    draw(headerValues[column],rect:CGRect(x:x+Layout.cellInset,y:y-headerHeight+Layout.cellInset,width:widths[column]-cellPadding,height:headerHeight-cellPadding));x+=widths[column]
                }
                y-=headerHeight
            }
            let rowCapacity = Layout.continuationTop - Layout.bottom - headerHeight
            if y - Layout.bottom < tableStartHeight(headers: headers, widths: widths, headerHeight: headerHeight, first: first) {
                try newPage()
            }
            header()
            for (index,row) in rows.enumerated() {
                let trend = series.indices.contains(index) ? series[index] : nil
                var chartHeight: CGFloat = trend?.points.isEmpty == false && drawChart != nil ? 16 : 0
                let values = row.prefix(headers.count).enumerated().map { column, text -> NSAttributedString in
                    let value = NSMutableAttributedString(attributedString: tableCell(text, column: column, headers: headers))
                    if column == 1, rowDates.indices.contains(index), let date = rowDates[index] {
                        value.append(attributed("  " + date.replacingOccurrences(of:" ",with:"\u{00a0}"),size:7.5,color:secondary))
                    }
                    if column == 1, let trend {
                        let label=[trend.latest.valueLabel,trend.latest.arrow].compactMap{$0}.joined(separator:" ")
                        let range=(text as NSString).range(of:label)
                        if range.location != NSNotFound {
                            let color=trend.latest.isImproving(in:labs) ? CGColor(red:0.12,green:0.43,blue:0.22,alpha:1) : CGColor(red:0.65,green:0.12,blue:0.10,alpha:1)
                            value.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String),value:color,range:range)
                        }
                    }
                    return value
                };var offsets=Array(repeating:0,count:values.count)
                var pending=true
                while pending {
                    let heights=values.indices.map{column -> CGFloat in
                        if offsets[column]>=values[column].length {return 0}
                        return height(values[column].attributedSubstring(from:NSRange(location:offsets[column],length:values[column].length-offsets[column])),width:widths[column]-cellPadding) + (column == 2 ? chartHeight : 0)
                    }
                    let wanted = (heights.max() ?? 0) + cellPadding
                    let needed = wanted <= rowCapacity ? wanted : Layout.minimumRowHeight
                    if y - Layout.bottom < needed { try newPage(); header() }
                    let rowHeight = min(wanted, y - Layout.bottom)
                    extendSnapshot(top:y,bottom:y-rowHeight)
                    if accentStripe && !snapshotActive {
                        context.setFillColor(accent)
                        context.fill(CGRect(x:46,y:y-rowHeight,width:2.5,height:rowHeight))
                    }
                    var x = Layout.margin + leadingInset;var progressed=0
                    for column in values.indices {
                        if column == 2, chartHeight > 0, let trend {
                            drawChart?(trend,context,CGRect(x:x+Layout.cellInset,y:y-Layout.cellInset-chartHeight,width:widths[column]-cellPadding,height:chartHeight))
                        }
                        if offsets[column]<values[column].length {
                            let count=draw(values[column],offset:offsets[column],rect:CGRect(x:x+Layout.cellInset,y:y-rowHeight+Layout.cellInset,width:widths[column]-cellPadding,height:rowHeight-cellPadding-(column == 2 ? chartHeight : 0)))
                            offsets[column]+=count;progressed+=count
                        }
                        x+=widths[column]
                    }
                    guard progressed>0 || values.allSatisfy({$0.length==0}) else {throw StoryEditError.invalidMutation}
                    chartHeight = 0
                    y-=rowHeight
                    context.setStrokeColor(rule);context.setLineWidth(0.4);context.move(to:CGPoint(x:Layout.margin,y:y));context.addLine(to:CGPoint(x:Layout.right,y:y));context.strokePath()
                    pending=values.indices.contains{offsets[$0]<values[$0].length}
                    if pending {try newPage();header()}
                }
            }
            y -= snapshotActive ? Layout.spacing : Layout.tableGap
        }
        try newPage()
        try paragraph("COLLECTIVE CARE",size:9,bold:true,color:accent,keepNext:90)
        y-=3
        let namedPatient=patientName?.trimmingCharacters(in:.whitespacesAndNewlines)
        try paragraph(namedPatient?.isEmpty == false ? namedPatient! : title,size:28,bold:true,color:ink,keepNext:65,displayTitle:true)
        if namedPatient?.isEmpty == false {try paragraph(title,size:12,bold:true,color:secondary,keepNext:40)}
        let dateFormatter=DateFormatter();dateFormatter.locale=Locale(identifier:"en_US_POSIX");dateFormatter.dateFormat="d MMM yyyy"
        try paragraph("Prepared " + dateFormatter.string(from:generatedAt),size:9,color:secondary,keepNext:30)
        y-=4
        context.setStrokeColor(rule);context.setLineWidth(0.7)
        context.move(to:CGPoint(x:Layout.margin,y:y));context.addLine(to:CGPoint(x:Layout.right,y:y));context.strokePath()
        y-=16
        let labs = excludeSensitiveDetails ? labs.filter { !StorySummarySharing.isSensitive([$0.name,$0.result,$0.specimen,$0.context,$0.interpretation].joined(separator:" ")) } : labs
        let abnormalLabs = labs.filter { $0.abnormalLabel != nil }
        let presentation = StorySummaryDocument.practitionerPresentation(text, hasAbnormalLabs: !abnormalLabs.isEmpty, bulletDates: bulletDates, providerContacts:providerContacts, patientName:patientName)
        let founder = summary.map { FounderSummaryPresentation(summary:$0,hasAbnormalLabs:!abnormalLabs.isEmpty,patientName:patientName,pdfSnapshotBySystem:true,excludeSensitiveDetails:excludeSensitiveDetails) }
        let organized = founder?.blocks ?? presentation.blocks
        let displayDates = founder?.dates ?? presentation.dates
        let blocks = excludeSensitiveDetails ? StorySummarySharing.excludingSensitiveDetails(organized) : organized
        func heightToFirstContent(after index: Int) -> CGFloat {
            var reserved = Layout.paragraphGap
            for block in blocks.dropFirst(index + 1) {
                switch block {
                case let .heading(title, level):
                    guard level > 2 else { return reserved }
                    reserved += Layout.spacing + height(attributed(title, size: 11, bold: true), width: Layout.width)
                        + Layout.paragraphGap
                case let .paragraph(text), let .bullet(text):
                    return reserved + min(60, height(attributed(text), width: Layout.width))
                case let .table(headers, rows):
                    guard let first = rows.first, !headers.isEmpty else { continue }
                    let widths = Layout.columns(headers)
                    let headerHeight = tableHeader(headers, widths: widths).height
                    return reserved + tableStartHeight(headers: headers, widths: widths, headerHeight: headerHeight, first: first)
                }
            }
            return reserved
        }

        let evidenceByID = Dictionary((summary?.evidence ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var recordNumbers: [String: Int] = [:]
        var recordTitles: [String] = []
        func snapshotCitation(_ point: String) -> String {
            var numbers = Set<Int>()
            for id in founder?.snapshotSources[point] ?? [] {
                guard let evidence = evidenceByID[id] else { continue }
                let key = evidence.recordID?.uuidString ?? id
                if recordNumbers[key] == nil {
                    recordNumbers[key] = recordTitles.count + 1
                    let title = evidence.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    recordTitles.append(title.isEmpty || (excludeSensitiveDetails && StorySummarySharing.isSensitive(title)) ? "Source record" : title)
                }
                if let number = recordNumbers[key] { numbers.insert(number) }
            }
            return numbers.isEmpty ? "" : " [" + numbers.sorted().map(String.init).joined(separator: ", ") + "]"
        }

        var renderedRows=Set<Int>()
        var showedCareTeamLegend = false
        for (index,block) in blocks.enumerated() {
            if renderedRows.contains(index) {continue}
            switch block {
            case let .heading(value,level):
                if level == 2 {finishSnapshotRail(); snapshotActive=false; section=value}
                y -= level == 2 ? Layout.sectionGap : Layout.spacing
                var following = heightToFirstContent(after: index)
                if level == 2, value == "Labs & Investigations" {following=max(following,90)}
                let snapshotGroup = level > 2 && section == "Clinical Snapshot"
                try paragraph(value,size:level==2 ? 13:11,bold:true,color:(snapshotGroup || (level > 2 && section == "Care Plan & Interventions")) ? ink : accent,keepNext:following,highlighted:snapshotGroup,band:snapshotGroup)
                if snapshotGroup, summary?.practitionerPolicy == "founder-v1" {
                    var rows: [[String]] = []
                    var rowDates: [String?] = []
                    var previousTopic = ""
                    for next in blocks.indices.dropFirst(index + 1) {
                        guard case let .bullet(point) = blocks[next] else { break }
                        let fields = StorySummaryDocument.topicAndNote(point)
                        rows.append([fields.topic == previousTopic ? "" : fields.topic, fields.note + snapshotCitation(point)])
                        previousTopic = fields.topic
                        let date = displayDates.first(where: { $0.text == point })?.displayLabel()
                        // The evidence timeLabel may be a verbatim conversational
                        // fragment. Only use calendar labels as stand-alone date tags.
                        let calendarDate = date?.range(of: #"^(?:c\. )?(?:[A-Za-z]{3} |\d{1,2} [A-Za-z]{3} )?(?:19|20)\d{2}(?:[-–].*)?$"#, options: .regularExpression) != nil
                        rowDates.append(calendarDate ? date : nil)
                        renderedRows.insert(next)
                    }
                    if rows.allSatisfy({ $0[0].isEmpty }) {
                        for (index, row) in rows.enumerated() {
                            try paragraph(row[1], dateTag: rowDates[index], highlighted: true)
                        }
                    } else {
                        try table(headers: ["", ""], rows: rows, rowDates: rowDates, leadingInset: Layout.snapshotInset * 2 - Layout.cellInset)
                    }
                }
                if level == 2 { snapshotActive = value == "Clinical Snapshot" }
                if level == 2, value != "Labs & Investigations" {
                    var rows:[[String]]=[]
                    var precedingTopic = ""
                    for nextIndex in (index+1)..<blocks.count {
                        if case .heading=blocks[nextIndex] {break}
                        guard case let .bullet(point)=blocks[nextIndex] else {break}
                        guard !StorySummaryDocument.topicAndNote(point).topic.isEmpty else {break}
                        let date=displayDates.first{StorySummaryDocument.shareShorthand($0.text)==point}?.displayLabel(history:value == "Comprehensive Health History") ?? "—"
                        let fields=StorySummaryDocument.topicAndNote(point)
                        let repeated = !fields.topic.isEmpty && fields.topic.caseInsensitiveCompare(precedingTopic) == .orderedSame
                        if value == "Comprehensive Health History" {
                            rows.append([date,repeated ? fields.note : point])
                        } else {
                            rows.append([repeated ? "" : fields.topic, fields.note, date == "—" ? "" : date])
                        }
                        precedingTopic = fields.topic
                        renderedRows.insert(nextIndex)
                    }
                    if !rows.isEmpty {try table(headers:value == "Comprehensive Health History" ? ["Year","Health events and course"] : [value == "Care Plan & Interventions" ? "Treatment / action" : "Topic","Notes","Date"],rows:rows,accentStripe:value == "Clinical Snapshot")}
                }
                if level == 2, value == "Labs & Investigations", !abnormalLabs.isEmpty {
                    let groups=StoryLabSeries.grouped(abnormalLabs)
                    let rows=groups.map { group -> [String] in
                        let reading=group.latest
                        let value=[reading.valueLabel,reading.arrow].compactMap{$0}.joined(separator:" ")
                        let status=reading.abnormalLabel?.replacingOccurrences(of:"↑ ",with:"").replacingOccurrences(of:"↓ ",with:"") ?? ""
                        let statusLine=[status,reading.isImproving(in:labs) ? "Improving" : nil].compactMap{$0}.joined(separator:" · ")
                        let latest=[value,statusLine,reading.dateLabel == "Date unknown" ? nil : reading.dateLabel].compactMap{$0}.joined(separator:"\n")
                        let history=group.readings.dropFirst().reversed().map { $0.dateLabel + " · " + $0.valueLabel }.joined(separator:"\n")
                        return [group.title,latest,history.isEmpty ? "—" : history,reading.interval.isEmpty ? "—" : reading.interval]
                    }
                    try table(headers:["Marker","Latest abnormal","Earlier results","Lab interval"],rows:rows,series:groups)
                }
            case let .bullet(value):
                let date=displayDates.first{StorySummaryDocument.shareShorthand($0.text)==value}?.displayLabel()
                let citation = section == "Clinical Snapshot" ? snapshotCitation(value) : ""
                try paragraph(value + citation, bullet: true, dateTag: date, highlighted: section == "Clinical Snapshot")
            case let .paragraph(value):try paragraph(value, highlighted: section == "Clinical Snapshot")
            case let .table(headers,rows):
                if headers == FounderSummaryPresentation.conditionHeaders, !showedCareTeamLegend {
                    try paragraph(FounderSummaryPresentation.careTeamLegend, size: 9, color: secondary, keepNext: 42)
                    showedCareTeamLegend = true
                }
                try table(headers:headers,rows:rows)
            }
        }
        finishSnapshotRail()
        snapshotActive = false
        if !recordTitles.isEmpty {
            section = "Clinical Snapshot sources"
            try paragraph("Clinical Snapshot sources", size: 11, bold: true, color: accent, keepNext: 22)
            for (index, title) in recordTitles.enumerated() {
                try paragraph("[\(index + 1)] " + title, size: 9, color: secondary)
            }
        }
        context.endPDFPage();context.closePDF();return output as Data
    }
}
