import SwiftUI

/// The right panel: a floating Liquid Glass card over the page, like the queue and lyrics panels in Apple Music.
struct InspectorPanel: View {
    let jobID: UUID?
    var tagAlbumIDs: [UUID] = []
    var tagSelection: Set<UUID> = []
    var tagSheet: Binding<TagSheet?> = .constant(nil)
    var recordingID: UUID?
    var analogSelection: Set<UUID> = []
    var analogSheet: Binding<AnalogSheet?> = .constant(nil)
    var placeholder = "Select a job to see and edit its details."
    static let cornerRadius: CGFloat = 22

    var body: some View {
        Group {
            if let jobID {
                JobInspector(jobID: jobID).id(jobID)
            } else if let recordingID {
                AnalogInspector(recordingID: recordingID, selection: analogSelection, sheet: analogSheet)
                    .id(recordingID)
            } else if !tagAlbumIDs.isEmpty {
                TagEditorInspector(albumIDs: tagAlbumIDs, selection: tagSelection, sheet: tagSheet)
                    .id(tagAlbumIDs)
            } else {
                ContentUnavailableView("Nothing to Inspect", systemImage: "sidebar.right",
                                       description: Text(placeholder))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Forms and lists would otherwise paint an opaque window background over the glass.
        .scrollContentBackground(.hidden)
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .glassEffect(.regular, in: .rect(cornerRadius: Self.cornerRadius, style: .continuous))
    }
}

/// Background of the page: a soft wash from the artwork (or the disc type's color) at the top. It continues
/// underneath the sidebar, the inspector and the toolbar, so both glass panels visibly float above it.
struct PageBackdrop: View {
    let job: Job?
    /// Artwork and color of pages that do not show a job (the Tag Editor).
    var cover: CoverImage?
    var tint: Color?

    var body: some View {
        ZStack(alignment: .top) {
            Color(nsColor: .windowBackgroundColor)
            artwork
                .frame(maxWidth: .infinity)
                .frame(height: 460)
                .clipped()
                .mask(LinearGradient(colors: [.black, .black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom))
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var artwork: some View {
        // Blurred by 80 pt anyway, so a small image looks the same and costs a fraction to decode and blur.
        if let cover = job?.audioInfo?.cover ?? cover {
            CoverArtwork(cover: cover, points: 128) { image in
                image
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 80, opaque: true)
                    .opacity(0.5)
            } placeholder: { _ in
                tintWash
            }
        } else if let job, job.discType.isVideo, let url = Metadata.webURL(job.posterURL) {
            RemoteImage(url: url, points: 128, fill: true) { tintWash }
                .blur(radius: 80, opaque: true)
                .opacity(0.45)
        } else {
            tintWash
        }
    }

    private var tintWash: some View {
        LinearGradient(colors: [(job?.discType.tint ?? tint ?? .accentColor).opacity(0.22), .clear],
                       startPoint: .top, endPoint: .bottom)
    }
}

/// Width of a short number field that hugs its text, so pairs like "1 of 2" read without gaps.
enum NumberFieldWidth {
    static func fitting(_ text: String) -> CGFloat {
        let width = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width
        return max(14, ceil(width) + 4)
    }
}
