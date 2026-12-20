import AwenKit
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

// MARK: - Composer Attachment Menu (Multi-Photo, Camera, Files/PDFs)

struct ComposerAttachmentButton: View {
    @Environment(AppStore.self) private var store

    let channelId: String?
    @Binding var pendingAttachments: [Attachment]

    @State private var showPhotosPicker = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var showFileImporter = false
    @State private var activeUploads = 0

    var body: some View {
        Menu {
            Button {
                showPhotosPicker = true
            } label: {
                Label("Photo Library", systemImage: "photo.on.rectangle.angled")
            }

            #if os(iOS)
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    showCamera = true
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
            }
            #endif

            Button {
                showFileImporter = true
            } label: {
                Label("Choose File", systemImage: "doc")
            }
        } label: {
            Group {
                if activeUploads > 0 {
                    ProgressView()
                        .controlSize(.small)
                        .tint(AwenTheme.accent)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AwenTheme.textSecondary)
                }
            }
            .frame(width: 34, height: 34)
            .background(AwenTheme.bgCard, in: Circle())
            .overlay(Circle().strokeBorder(AwenTheme.border, lineWidth: 1))
        }
        .disabled(channelId == nil)
        .accessibilityLabel("Add attachment")
        .photosPicker(
            isPresented: $showPhotosPicker,
            selection: $selectedPhotos,
            maxSelectionCount: 5,
            matching: .images
        )
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            let batch = items
            selectedPhotos = []
            Task { await uploadPhotoItems(batch) }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls):
                Task { await uploadFileURLs(urls) }
            case let .failure(error):
                store.errorMessage = error.localizedDescription
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showCamera) {
            CameraImagePickerView { image in
                showCamera = false
                if let image, let data = image.jpegData(compressionQuality: 0.85) {
                    let filename = "photo-\(Int(Date().timeIntervalSince1970)).jpg"
                    Task { await uploadRaw(data: data, filename: filename, mimeType: "image/jpeg") }
                }
            } onCancel: {
                showCamera = false
            }
            .ignoresSafeArea()
        }
        #endif
    }

    private func uploadPhotoItems(_ items: [PhotosPickerItem]) async {
        for (idx, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let utType = item.supportedContentTypes.first
            let ext = utType?.preferredFilenameExtension ?? "jpg"
            let mime = utType?.preferredMIMEType ?? "image/jpeg"
            let filename = "photo-\(Int(Date().timeIntervalSince1970))-\(idx + 1).\(ext)"
            await uploadRaw(data: data, filename: filename, mimeType: mime)
        }
    }

    private func uploadFileURLs(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let filename = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
                let utType = UTType(filenameExtension: url.pathExtension)
                let mime = utType?.preferredMIMEType ?? "application/octet-stream"
                await uploadRaw(data: data, filename: filename, mimeType: mime)
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func uploadRaw(data: Data, filename: String, mimeType: String) async {
        activeUploads += 1
        defer { activeUploads = max(0, activeUploads - 1) }
        if let att = await store.uploadAttachment(
            channelId: channelId,
            data: data,
            filename: filename,
            mimeType: mimeType
        ) {
            pendingAttachments.append(att)
        }
    }
}

// MARK: - Pending Attachments Strip (above Composer)

struct PendingAttachmentsStripView: View {
    @Binding var attachments: [Attachment]

    var body: some View {
        if !attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { att in
                        HStack(spacing: 7) {
                            if att.isImage, let urlStr = att.downloadUrl, let url = URL(string: urlStr) {
                                AsyncImage(url: url) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
                                    AwenTheme.bgSurface
                                }
                                .frame(width: 26, height: 26)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            } else {
                                Image(systemName: AttachmentFormatting.iconName(for: att))
                                    .font(.caption)
                                    .foregroundStyle(AwenTheme.accent)
                            }

                            VStack(alignment: .leading, spacing: 1) {
                                Text(att.filename)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(AwenTheme.textPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 140, alignment: .leading)
                                if att.byteSize > 0 {
                                    Text(AttachmentFormatting.byteSizeString(att.byteSize))
                                        .font(.caption2)
                                        .foregroundStyle(AwenTheme.textMuted)
                                }
                            }

                            Button {
                                attachments.removeAll { $0.id == att.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(AwenTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(AwenTheme.bgCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(AwenTheme.border, lineWidth: 1)
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
        }
    }
}

// MARK: - Message Attachments View (Images -> Lightbox, Files -> QuickLook)

struct MessageAttachmentsView: View {
    @Environment(AppStore.self) private var store

    let attachments: [Attachment]

    @State private var quickLookURL: URL?
    @State private var loadingAttachmentId: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(attachments) { att in
                if att.isImage, let urlStr = att.downloadUrl, let url = URL(string: urlStr) {
                    Button {
                        store.lightboxAttachment = att
                    } label: {
                        AsyncImage(url: url) { img in
                            img.resizable().scaledToFit()
                        } placeholder: {
                            ProgressView()
                                .frame(width: 140, height: 90)
                                .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .frame(maxHeight: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(AwenTheme.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        Task { await previewAttachment(att) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: AttachmentFormatting.iconName(for: att))
                                .font(.title3)
                                .foregroundStyle(AwenTheme.accent)
                                .frame(width: 34, height: 34)
                                .background(AwenTheme.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(att.filename)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AwenTheme.textPrimary)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    if att.byteSize > 0 {
                                        Text(AttachmentFormatting.byteSizeString(att.byteSize))
                                    }
                                    if !att.mimeType.isEmpty {
                                        Text("· \(AttachmentFormatting.shortTypeLabel(for: att))")
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(AwenTheme.textMuted)
                            }

                            Spacer(minLength: 8)

                            if loadingAttachmentId == att.id {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.down.circle")
                                    .font(.body)
                                    .foregroundStyle(AwenTheme.textSecondary)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: 300, alignment: .leading)
                        .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(AwenTheme.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingAttachmentId == att.id)
                }
            }
        }
        .quickLookPreview($quickLookURL)
    }

    private func previewAttachment(_ att: Attachment) async {
        guard let urlStr = att.downloadUrl, let remoteURL = URL(string: urlStr) else {
            store.showNotice("Download URL unavailable for \(att.filename)")
            return
        }
        loadingAttachmentId = att.id
        defer { loadingAttachmentId = nil }

        let safeName = att.filename.replacingOccurrences(of: "/", with: "_")
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("awen-attachments", isDirectory: true)
            .appendingPathComponent(att.id, isDirectory: true)
        let localURL = cacheDir.appendingPathComponent(safeName)

        if FileManager.default.fileExists(atPath: localURL.path) {
            quickLookURL = localURL
            return
        }

        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let (data, _) = try await URLSession.shared.data(from: remoteURL)
            try data.write(to: localURL, options: .atomic)
            quickLookURL = localURL
        } catch {
            store.showNotice("Couldn't open \(att.filename): \(error.localizedDescription)")
        }
    }
}

// MARK: - Formatting Helpers

enum AttachmentFormatting {
    static func byteSizeString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func iconName(for att: Attachment) -> String {
        let mime = att.mimeType.lowercased()
        let ext = URL(fileURLWithPath: att.filename).pathExtension.lowercased()
        if mime.contains("pdf") || ext == "pdf" { return "doc.richtext" }
        if mime.hasPrefix("video/") { return "film" }
        if mime.hasPrefix("audio/") { return "waveform.circle" }
        if mime.contains("zip") || mime.contains("tar") || mime.contains("gzip") || ext == "zip" { return "doc.zipper" }
        if mime.contains("spreadsheet") || ext == "csv" || ext == "xlsx" { return "tablecells" }
        if mime.hasPrefix("text/") || ext == "json" || ext == "md" || ext == "swift" || ext == "odin" { return "doc.plaintext" }
        return "doc"
    }

    static func shortTypeLabel(for att: Attachment) -> String {
        let ext = URL(fileURLWithPath: att.filename).pathExtension.uppercased()
        if !ext.isEmpty { return ext }
        return att.mimeType.split(separator: "/").last.map { String($0).uppercased() } ?? "FILE"
    }
}

// MARK: - iOS Camera Picker Wrapper

#if os(iOS)
private struct CameraImagePickerView: UIViewControllerRepresentable {
    let onImage: (UIImage?) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onImage: onImage, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onImage: (UIImage?) -> Void
        let onCancel: () -> Void

        init(onImage: @escaping (UIImage?) -> Void, onCancel: @escaping () -> Void) {
            self.onImage = onImage
            self.onCancel = onCancel
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            let img = info[.originalImage] as? UIImage
            onImage(img)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }
    }
}
#endif
