import SwiftUI
import UIKit
import PDFKit

enum SummaryReportScope {
    case weekly
    case daily(UUID)
    case recording(UUID)

    var title: String {
        switch self {
        case .weekly: "Weekly Trends"
        case .daily: "Daily Trends"
        case .recording: "Recording Summary"
        }
    }

    var pageSize: CGSize {
        if case .weekly = self { return CGSize(width: 792, height: 612) }
        return CGSize(width: 612, height: 792)
    }

    var isLandscape: Bool { pageSize.width > pageSize.height }
}

struct SummaryReportValue: Identifiable {
    let id: String
    let title: String
    let value: Double?
    let formatted: String
    let color: Color
}

struct SummaryReportRecord: Identifiable {
    let id: UUID
    let date: Date
    let device: String
    let duration: String
    let metrics: SessionSummaryMetrics?
    let includesFNIRS: Bool
    let includesEEG: Bool
    let eegUnavailableMessage: String?
    let notes: [String]
}

struct SummaryReportPoint {
    let recordID: UUID
    let date: Date
    let value: Double?
    let formatted: String
    let unavailableMessage: String?
    let selected: Bool
}

struct SummaryReportTrend {
    let title: String
    let color: Color
    let points: [SummaryReportPoint]
    let brainMeasurement: BrainSummaryMeasurement?
    let rangeLabel: String
}

struct SummaryReportTask {
    let title: String
    let date: Date
    let level: String
    let results: [String]
}

enum SummaryReportPage {
    case overview
    case trends([SummaryReportTrend])
    case tasks([SummaryReportTask])
    case records([SummaryReportRecord])
    case note(String, String)
}

struct SummaryReportDocument {
    let scope: SummaryReportScope
    let profileID: UUID
    let profileName: String
    let generatedAt: Date
    let description: String
    let records: [SummaryReportRecord]
    let overviewMetrics: SessionSummaryMetrics?
    let overviewValues: [SummaryReportValue]
    let overviewEEGMessage: String?
    let trends: [SummaryReportTrend]
    let tasks: [SummaryReportTask]
    let contextRecords: [SummaryReportRecord]

    static let disclaimer = "Values are not clinically validated. This device has not been approved by the U.S. Food and Drug Administration (FDA). For general wellness only; not intended to diagnose, treat, cure, mitigate, or prevent any disease or disorder."

    var pages: [SummaryReportPage] {
        var result: [SummaryReportPage] = [.overview]
        result += trends.reportChunks(of: scope.isLandscape ? 1 : 2).map(SummaryReportPage.trends)
        result += tasks.reportChunks(of: scope.isLandscape ? 2 : 3).map(SummaryReportPage.tasks)
        result += records.reportChunks(of: scope.isLandscape ? 3 : 5).map(SummaryReportPage.records)
        for record in records {
            for note in record.notes {
                // Long decoder/analysis errors must never be silently truncated from the PDF.
                for part in Array(note).reportChunks(of: scope.isLandscape ? 900 : 1_200) {
                    result.append(.note(record.date.formatted(date: .abbreviated, time: .shortened), String(part)))
                }
            }
        }
        return result
    }
}

private extension Array {
    func reportChunks(of count: Int) -> [[Element]] {
        stride(from: 0, to: self.count, by: count).map {
            Array(self[$0..<Swift.min($0 + count, self.count)])
        }
    }
}

enum SummaryReportError: LocalizedError {
    case noRecordings
    case renderFailed(Int)
    case invalidPDF
    case brainRenderFailed

    var errorDescription: String? {
        switch self {
        case .noRecordings: "No saved recordings are available for this report."
        case .renderFailed(let page): "Report page \(page) could not be rendered. Please try again."
        case .invalidPDF: "The generated PDF could not be verified."
        case .brainRenderFailed: "A brain image could not be prepared for the report. Please try again."
        }
    }
}

@MainActor
enum SummaryReportExporter {
    static func brainImage(level: Double) throws -> UIImage {
        let renderer = ImageRenderer(content:
            FrontalBrainImage(leftLevel: level, rightLevel: level)
                .frame(width: 180, height: 180)
                .background(.white)
        )
        renderer.scale = 3
        guard let image = renderer.uiImage else { throw SummaryReportError.brainRenderFailed }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        format.preferredRange = .standard
        // Resolve SwiftUI masks/gradients once into opaque pixels, not PDF transparency groups.
        return UIGraphicsImageRenderer(size: CGSize(width: 180, height: 180), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 180, height: 180))
            image.draw(in: CGRect(x: 0, y: 0, width: 180, height: 180))
        }
    }

    static func write(_ document: SummaryReportDocument) throws -> URL {
        guard !document.records.isEmpty else { throw SummaryReportError.noRecordings }
        var levels = Set(BrainSummaryMeasurement.allCases.compactMap {
            $0.level(for: $0.value(in: document.overviewMetrics))
        })
        for trend in document.trends {
            if let measurement = trend.brainMeasurement {
                levels.formUnion(trend.points.compactMap { measurement.level(for: $0.value) })
            }
        }
        var brainImages: [Double: UIImage] = [:]
        for level in levels { brainImages[level] = try brainImage(level: level) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fNIIRSRecordIR-Report-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let name = document.scope.title.replacingOccurrences(of: " ", with: "-")
        let url = directory.appendingPathComponent("fNIIRSRecordIR-\(name).pdf")
        do {
            let pages = document.pages
            let pageSize = document.scope.pageSize
            let format = UIGraphicsPDFRendererFormat()
            format.documentInfo = [
                kCGPDFContextTitle as String: "\(document.scope.title) - \(document.profileName)",
                kCGPDFContextCreator as String: "fNIIRS RecordIR"
            ]
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pageSize), format: format)
            var failedPage: Int?
            try renderer.writePDF(to: url) { context in
                for (index, page) in pages.enumerated() {
                    context.beginPage()
                    var rendered = false
                    let imageRenderer = ImageRenderer(content: SummaryReportPageView(
                        document: document, page: page, pageNumber: index + 1, totalPages: pages.count,
                        brainImages: brainImages
                    ))
                    imageRenderer.proposedSize = ProposedViewSize(width: pageSize.width, height: pageSize.height)
                    imageRenderer.render { size, draw in
                        guard size == pageSize else {
                            failedPage = index + 1
                            return
                        }
                        context.cgContext.saveGState()
                        context.cgContext.translateBy(x: 0, y: pageSize.height)
                        context.cgContext.scaleBy(x: 1, y: -1)
                        draw(context.cgContext)
                        context.cgContext.restoreGState()
                        rendered = true
                    }
                    if !rendered { failedPage = index + 1 }
                }
            }
            if let failedPage { throw SummaryReportError.renderFailed(failedPage) }
            guard let pdf = PDFDocument(url: url), pdf.pageCount == pages.count,
                  (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 1_000 else {
                throw SummaryReportError.invalidPDF
            }
            return url
        } catch {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch let cleanupError {
                throw NSError(domain: "fNIIRSRecordIRReport", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(error.localizedDescription) Temporary report cleanup also failed: \(cleanupError.localizedDescription)"
                ])
            }
            throw error
        }
    }

    static func remove(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
        try FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

private struct SummaryReportPageView: View {
    let document: SummaryReportDocument
    let page: SummaryReportPage
    let pageNumber: Int
    let totalPages: Int
    let brainImages: [Double: UIImage]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("fNIIRS RecordIR", systemImage: "waveform.path.ecg").font(.title3.bold())
                Spacer()
                Label("fNIRS + EEG", systemImage: "waveform.path.ecg").font(.subheadline.bold())
            }
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(document.scope.title).font(.title2.bold())
                    Text(document.profileName).font(.headline).lineLimit(2)
                }
                Spacer()
                Text("Created \(document.generatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2).multilineTextAlignment(.trailing)
            }
            Divider()
            content
            Spacer(minLength: 0)
            Divider()
            Text(SummaryReportDocument.disclaimer).font(.system(size: 8))
            HStack {
                Text("fNIIRS RecordIR • Private profile data — share only with intended recipients")
                Spacer()
                Text("\(pageNumber) / \(totalPages)")
            }.font(.system(size: 8))
        }
        .padding(28)
        .frame(width: document.scope.pageSize.width, height: document.scope.pageSize.height, alignment: .topLeading)
        .background(.white)
        .foregroundStyle(.black)
        .environment(\.colorScheme, .light)
        .environment(\.dynamicTypeSize, .medium)
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .overview:
            overview
        case .trends(let panels):
            VStack(alignment: .leading, spacing: 16) {
                Text("Brain images & measurement trends").font(.headline)
                ForEach(Array(panels.enumerated()), id: \.offset) { _, panel in
                    trend(panel)
                }
                Text("Solid lines connect adjacent valid readings. Dotted lines bridge missing readings; they are not measured values. Images illustrate whole-recording estimates, not spatial maps. Flow uses device-scaled arbitrary units.")
                    .font(.system(size: 9))
            }
        case .tasks(let tasks):
            Text("Cognitive Performance").font(.headline)
            ForEach(Array(tasks.enumerated()), id: \.offset) { _, task in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(task.title) • \(task.level)").font(.headline)
                    Text(task.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                    ForEach(Array(task.results.enumerated()), id: \.offset) { _, result in
                        Text(result).font(.system(size: 11))
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 12))
            }
        case .records(let records):
            Text("Included recordings").font(.headline)
            ForEach(records) { record in
                VStack(alignment: .leading, spacing: 5) {
                    Text(record.date.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                    Text("\(record.device) • \(record.duration)").font(.caption)
                    Text(record.notes.isEmpty ? "No saved quality or analysis warnings." : "Quality / analysis notes included on following pages.")
                        .font(.system(size: 10))
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 10))
            }
        case .note(let title, let text):
            Text("Recording notes • \(title)").font(.headline)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(document.description).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
            if document.scope.isLandscape {
                HStack(alignment: .top, spacing: 20) {
                    overviewBrains.frame(maxWidth: .infinity)
                    overviewValues.frame(maxWidth: .infinity)
                }
            } else {
                overviewBrains
                overviewValues
            }
            Text("\(document.tasks.count) cognitive task runs included.")
                .font(.caption)
        }
    }

    private var overviewBrains: some View {
        HStack(alignment: .top, spacing: 12) {
            if document.records.contains(where: \.includesFNIRS) {
                brain(.flow)
                brain(.tissueOxygen)
            }
            if document.records.contains(where: \.includesEEG) {
                if let message = document.overviewEEGMessage {
                    UnavailableEEGView(message: message).frame(maxWidth: .infinity, minHeight: 125)
                } else {
                    brain(.eeg)
                }
            }
        }
    }

    private var overviewValues: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Summary values").font(.headline)
            VStack(spacing: 4) {
                ForEach(document.overviewValues) { item in
                    HStack {
                        Text(item.title)
                        Spacer()
                        Text(item.formatted).fontWeight(.semibold)
                    }.font(.system(size: 11))
                    Divider()
                }
            }
        }
    }

    private func brain(_ measurement: BrainSummaryMeasurement) -> some View {
        let value = measurement.value(in: document.overviewMetrics)
        let intensity = measurement.level(for: value)
        return VStack(spacing: 4) {
            Text(measurement.title).font(.system(size: 10, weight: .semibold)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let intensity, let image = brainImages[intensity] {
                Image(uiImage: image).resizable().scaledToFit().frame(height: 95)
            } else {
                Text("Data unavailable").font(.caption).frame(height: 95)
            }
            Text(measurement.formatted(value)).font(.caption.bold())
        }.frame(maxWidth: .infinity)
    }

    private func trend(_ panel: SummaryReportTrend) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(panel.title).font(.system(size: 13, weight: .bold))
            Text(panel.rangeLabel).font(.system(size: 9))
            HStack(alignment: .top, spacing: 6) {
                ForEach(Array(panel.points.enumerated()), id: \.offset) { _, point in
                    VStack(spacing: 4) {
                        if let measurement = panel.brainMeasurement {
                            if point.value == nil {
                                Text(point.unavailableMessage ?? "Data unavailable")
                                    .font(.system(size: 7)).multilineTextAlignment(.center)
                                    .frame(height: document.scope.isLandscape ? 55 : 45)
                            } else {
                                if let level = measurement.level(for: point.value), let image = brainImages[level] {
                                    Image(uiImage: image).resizable().scaledToFit()
                                        .frame(height: document.scope.isLandscape ? 55 : 45)
                                }
                            }
                        }
                        VStack(spacing: 1) {
                            Text(point.date.formatted(date: .numeric, time: .omitted))
                            Text(point.date.formatted(date: .omitted, time: .shortened))
                        }
                        .font(.system(size: 8)).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        Text(point.formatted).font(.system(size: 9, weight: .semibold))
                        if point.selected { Text("Selected").font(.system(size: 8, weight: .bold)) }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(4)
                    .background(point.selected ? Color(white: 0.9) : .clear, in: RoundedRectangle(cornerRadius: 7))
                }
            }
            SummaryReportPlot(points: panel.points).frame(height: document.scope.isLandscape ? 48 : 40)
            let values = panel.points.compactMap(\.value)
            Text(values.isEmpty ? "No valid values. Missing data does not indicate absent brain activity."
                 : "Range: \(BrainValueFormatting.string(values.min(), suffix: "", decimals: 2)) to \(BrainValueFormatting.string(values.max(), suffix: "", decimals: 2)) • recordings ordered by time")
                .font(.system(size: 8))
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct SummaryReportLineSegment: Equatable {
    let startIndex: Int
    let endIndex: Int
    var bridgesMissingData: Bool { endIndex > startIndex + 1 }

    static func connecting(_ values: [Double?]) -> [Self] {
        let valid = values.indices.filter { values[$0]?.isFinite == true }
        return zip(valid, valid.dropFirst()).map { Self(startIndex: $0, endIndex: $1) }
    }
}

private struct SummaryReportPlot: View {
    let points: [SummaryReportPoint]

    var body: some View {
        GeometryReader { geometry in
            let values = points.compactMap(\.value).filter(\.isFinite)
            let low = values.min() ?? 0
            let range = max((values.max() ?? 0) - low, abs(low) * 0.02, 1e-9)
            let locations = points.enumerated().map { index, point -> CGPoint? in
                guard let value = point.value, value.isFinite else { return nil }
                return CGPoint(
                    x: points.count == 1 ? geometry.size.width / 2 : CGFloat(index) / CGFloat(points.count - 1) * geometry.size.width,
                    y: geometry.size.height - 4 - CGFloat((value - low) / range) * (geometry.size.height - 8)
                )
            }
            let segments = SummaryReportLineSegment.connecting(points.map(\.value))
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                if let start = locations[segment.startIndex], let end = locations[segment.endIndex] {
                    Path { path in
                        path.move(to: start)
                        path.addLine(to: end)
                    }
                    .stroke(.black, style: StrokeStyle(
                        lineWidth: 1.5, lineCap: .round,
                        dash: segment.bridgesMissingData ? [1, 4] : []
                    ))
                }
            }
            ForEach(Array(locations.enumerated()), id: \.offset) { _, location in
                if let location {
                    Circle().fill(.black).frame(width: 5, height: 5).position(location)
                }
            }
        }
        .background(.white)
    }
}

private struct SharedSummaryReport: Identifiable {
    let id = UUID()
    let url: URL
}

struct SendSummaryReportButton: View {
    var enabled = true
    let makeDocument: () throws -> SummaryReportDocument
    @State private var preparing = false
    @State private var report: SharedSummaryReport?
    @State private var reportURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        Button {
            preparing = true
            Task { @MainActor in
                // Allow the progress state to paint before synchronous PDF rendering.
                await Task.yield()
                defer { preparing = false }
                do {
                    if let reportURL {
                        try SummaryReportExporter.remove(reportURL)
                        self.reportURL = nil
                    }
                    let url = try SummaryReportExporter.write(makeDocument())
                    reportURL = url
                    report = SharedSummaryReport(url: url)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } label: {
            HStack {
                if preparing { ProgressView() } else { Image(systemName: "square.and.arrow.up") }
                Text(preparing ? "Preparing Summary Report…" : "Send Summary Report")
                    .font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(SecondaryActionStyle())
        .disabled(!enabled || preparing)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(AppPalette.background)
        .sheet(item: $report, onDismiss: cleanup) { report in
            SummaryReportShareSheet(url: report.url) { error in
                self.report = nil
                if let error { errorMessage = error.localizedDescription }
            }
        }
        .alert("Summary report", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func cleanup() {
        guard let reportURL else { return }
        do {
            try SummaryReportExporter.remove(reportURL)
            self.reportURL = nil
        } catch {
            errorMessage = "The temporary report could not be removed: \(error.localizedDescription)"
        }
    }
}

struct SummaryReportShareSheet: UIViewControllerRepresentable {
    let url: URL
    let completed: (Error?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        controller.completionWithItemsHandler = { _, _, _, error in
            Task { @MainActor in completed(error) }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
