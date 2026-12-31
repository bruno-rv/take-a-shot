import SwiftUI

/// Shared pixel geometry for the preview and the full-resolution image.
/// Coordinates start at the top left. Screenshots are never stretched.
struct ScreenshotComposition {
    enum Layout: String, CaseIterable {
        case horizontal = "Horizontal"
        case vertical = "Vertical"
        case grid = "Grid"
    }

    enum Failure: LocalizedError, Equatable {
        case invalidSelection
        case tooLarge
        case sourceChanged

        var errorDescription: String? {
            switch self {
            case .invalidSelection:
                return "Select 2 to \(maximumImages) screenshots."
            case .tooLarge:
                return "Image too large. Try smaller screenshots, less spacing or a different layout."
            case .sourceChanged:
                return "A screenshot has changed. Remove it and add it again."
            }
        }
    }

    static let maximumImages = 24
    static let maximumSpacing = 64
    let size: PixelSize
    let frames: [CGRect]

    /// Validate before multiplying dimensions or allocating any bitmap.
    static func validateSize(_ size: PixelSize) throws {
        guard (1...32_768).contains(size.width), (1...32_768).contains(size.height),
              size.width * size.height <= 128 * 1_024 * 1_024 / 4 else {
            throw Failure.tooLarge
        }
    }

    init(sizes: [PixelSize], layout: Layout, spacing: Int) throws {
        guard (2...Self.maximumImages).contains(sizes.count),
              (0...Self.maximumSpacing).contains(spacing) else {
            throw Failure.invalidSelection
        }
        try sizes.forEach(Self.validateSize)
        let columns: Int
        switch layout {
        case .horizontal: columns = sizes.count
        case .vertical: columns = 1
        case .grid: columns = Int(ceil(sqrt(Double(sizes.count))))
        }
        let rows = (sizes.count + columns - 1) / columns
        var widths = Array(repeating: 0, count: columns)
        var heights = Array(repeating: 0, count: rows)
        for (index, image) in sizes.enumerated() {
            let column = index % columns
            let row = index / columns
            widths[column] = max(widths[column], image.width)
            heights[row] = max(heights[row], image.height)
        }
        size = PixelSize(
            width: widths.reduce(0, +) + spacing * (columns - 1),
            height: heights.reduce(0, +) + spacing * (rows - 1)
        )
        try Self.validateSize(size)
        frames = sizes.enumerated().map { index, image in
            let column = index % columns
            let row = index / columns
            let left = widths.prefix(column).reduce(0, +) + column * spacing
            let top = heights.prefix(row).reduce(0, +) + row * spacing
            return CGRect(
                x: left + (widths[column] - image.width) / 2,
                y: top + (heights[row] - image.height) / 2,
                width: image.width,
                height: image.height
            )
        }
    }

    /// Reload and draw one rendered source at a time to bound peak memory.
    func render(imageAt: @MainActor (Int) async throws -> CGImage) async throws -> CGImage {
        guard let context = CGContext(
            data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
            bytesPerRow: size.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { throw ImagePipelineError.contextCreation }
        context.clear(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        for (index, frame) in frames.enumerated() {
            try Task.checkCancellation()
            let image = try await imageAt(index)
            guard image.width == Int(frame.width), image.height == Int(frame.height) else {
                throw Failure.sourceChanged
            }
            var destination = frame
            destination.origin.y = CGFloat(size.height) - frame.maxY
            context.draw(image, in: destination)
        }
        guard let image = context.makeImage() else { throw ImagePipelineError.contextCreation }
        return image
    }
}

@MainActor
struct ScreenshotComposerView: View {
    let records: [CaptureRecord]
    let search: @MainActor (String) async -> [CaptureRecord]
    let loadImage: @MainActor (UUID) async throws -> CGImage
    let onCreate: @MainActor (CGImage) async throws -> Void

    private struct Selection: Identifiable {
        let id: UUID
        let title: String
        let size: PixelSize
        let thumbnail: CGImage
    }

    @Environment(\.dismiss) private var dismiss
    @State private var selected: [Selection] = []
    @State private var adding: CaptureRecord?
    @State private var creating = false
    @State private var failure: String?
    @State private var layout = ScreenshotComposition.Layout.horizontal
    @State private var spacing = 12.0
    @State private var query = ""
    @State private var matches: [CaptureRecord] = []

    private var available: [CaptureRecord] {
        let included = Set(selected.map(\.id))
        return (query.isEmpty ? records : matches).filter {
            !$0.kind.isRecording && !included.contains($0.id)
        }
    }

    private var composition: Result<ScreenshotComposition, Error> {
        Result {
            try ScreenshotComposition(sizes: selected.map(\.size), layout: layout, spacing: Int(spacing))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Screenshot Composer", systemImage: "square.grid.2x2")
                .font(.title2.bold())
            HStack(spacing: 18) {
                sources.frame(width: 290)
                VStack(spacing: 14) {
                    Picker("Layout", selection: $layout) {
                        ForEach(ScreenshotComposition.Layout.allCases, id: \.self) { layout in
                            Text(layout.rawValue).tag(layout)
                        }
                    }
                    .pickerStyle(.segmented)
                    preview
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(16)
                        .background(.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 10))
                    HStack {
                        Slider(value: $spacing, in: 0...Double(ScreenshotComposition.maximumSpacing), step: 1) {
                            Text("Spacing")
                        }
                        Text("\(Int(spacing)) px").monospacedDigit().frame(width: 50, alignment: .trailing)
                    }
                }
            }
            .disabled(creating)
            Divider()
            HStack {
                if creating || adding != nil {
                    ProgressView().controlSize(.small)
                    Text(creating ? "Creating screenshot…" : "Loading screenshot…")
                } else if case .success(let plan) = composition {
                    Text("\(plan.size.width) × \(plan.size.height) px · Transparent spacing")
                } else {
                    Text("Originals stay in your library.")
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(creating)
                Button("Create Screenshot") { creating = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating || adding != nil || (try? composition.get()) == nil)
            }
        }
        .padding(20)
        .frame(width: 790, height: 540)
        .background(Color(red: 0.08, green: 0.12, blue: 0.19))
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(creating)
        .task(id: query) {
            guard !query.isEmpty else { return }
            let results = await search(query)
            if !Task.isCancelled { matches = results }
        }
        .task(id: adding?.id) { if let adding { await add(adding) } }
        .task(id: creating) { if creating { await create() } }
        .alert("Screenshot Composer", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK") { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !selected.isEmpty {
                Text("Order · \(selected.count) of \(ScreenshotComposition.maximumImages)").font(.headline)
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(Array(selected.enumerated()), id: \.element.id) { index, item in
                                selectionRow(item, at: index)
                            }
                        }
                    }
                    .onChange(of: selected.count) { oldCount, newCount in
                        if newCount > oldCount, let last = selected.last { reader.scrollTo(last.id) }
                    }
                }
                .frame(height: min(174, CGFloat(selected.count * 44)))
                Divider()
            }
            TextField("Search screenshots", text: $query).textFieldStyle(.roundedBorder)
            let choices = available
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if choices.isEmpty {
                        Text(query.isEmpty ? "No more screenshots in your library." : "No matching screenshots.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(choices) { record in
                        Button {
                            adding = record
                        } label: {
                            HStack {
                                LibraryThumbnail(recordID: record.id)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.title).lineLimit(1)
                                    Text(record.createdAt.formatted(date: .abbreviated, time: .standard))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "plus.circle").foregroundStyle(Color.accentColor)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add \(record.title)")
                    }
                }
            }
            .disabled(adding != nil || selected.count >= ScreenshotComposition.maximumImages)
        }
    }

    private func selectionRow(_ item: Selection, at index: Int) -> some View {
        HStack {
            Text("\(index + 1)").foregroundStyle(.secondary)
            Image(decorative: item.thumbnail, scale: 1)
                .resizable().scaledToFit().frame(width: 44, height: 30)
            Text(item.title).lineLimit(1)
            Spacer()
            Button("Move earlier", systemImage: "chevron.up") {
                selected.swapAt(index, index - 1)
            }
            .disabled(index == 0)
            Button("Move later", systemImage: "chevron.down") {
                selected.swapAt(index, index + 1)
            }
            .disabled(index == selected.count - 1)
            Button("Remove", systemImage: "minus.circle") { selected.remove(at: index) }
        }
        .font(.caption)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(5)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var preview: some View {
        if selected.count < 2 {
            ContentUnavailableView(
                "Choose \(selected.isEmpty ? "two screenshots" : "one more screenshot")",
                systemImage: "photo.stack",
                description: Text("Combine screenshots with their current crops and annotations.")
            )
        } else {
            switch composition {
            case .success(let plan):
                let tiles = Array(zip(selected, plan.frames))
                GeometryReader { available in
                    let width = CGFloat(plan.size.width)
                    let height = CGFloat(plan.size.height)
                    let scale = min(available.size.width / width, available.size.height / height)
                    ZStack {
                        ForEach(tiles, id: \.0.id) { item, rect in
                            Image(decorative: item.thumbnail, scale: 1)
                                .resizable()
                                .frame(width: rect.width * scale, height: rect.height * scale)
                                .position(x: rect.midX * scale, y: rect.midY * scale)
                        }
                    }
                    .frame(width: width * scale, height: height * scale)
                    .background(.white.opacity(0.12))
                    .position(x: available.size.width / 2, y: available.size.height / 2)
                }
                .accessibilityLabel("Preview of \(selected.count) screenshots")
            case .failure(let error):
                Text(error.localizedDescription).multilineTextAlignment(.center)
            }
        }
    }

    private func add(_ record: CaptureRecord) async {
        defer { adding = nil }
        do {
            try ScreenshotComposition.validateSize(record.pixelSize)
            let image = try await loadImage(record.id)
            let size = PixelSize(width: image.width, height: image.height)
            try ScreenshotComposition.validateSize(size)
            let thumbnail = try await Task.detached(priority: .userInitiated) {
                try ImageExporter.thumbnail(for: image, maxPixelSize: 640)
            }.value
            try Task.checkCancellation()
            selected.append(Selection(id: record.id, title: record.title, size: size, thumbnail: thumbnail))
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func create() async {
        defer { creating = false }
        do {
            let plan = try composition.get()
            let ids = selected.map(\.id)
            let image = try await plan.render { index in try await loadImage(ids[index]) }
            try Task.checkCancellation()
            try await onCreate(image)
            dismiss()
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
