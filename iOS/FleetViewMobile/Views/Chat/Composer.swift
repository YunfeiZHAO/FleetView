import FleetViewClient
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The composer under the transcript: multi-line text (the keyboard's dictation key works in it),
/// the quick commands (`notes`) as chips, photo/camera/file attachments uploaded to the Mac with
/// their path inserted, the agent's options as big buttons when it is asking, a run bar with Stop
/// while it works, and the cut-off prompt offered back after an Escape.
///
/// Send goes out as `POST /type` with `wait=1&nonce=` — the outcome (typed/submitted/stuck) is shown
/// under the message by the chat, and a retry carries the same nonce so the Mac never types twice.
struct Composer: View {
    @Bindable var chat: ChatStore
    let board: BoardStore
    var onSend: () -> Void = {}
    @State private var photos: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showCamera = false
    @State private var uploading: String?
    @State private var error: String?
    @FocusState private var focused: Bool

    private var notes: [WebSnapshot.NoteJ] { board.snapshot?.notes ?? [] }
    private var empty: Bool { chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 8) {
            if !chat.options.isEmpty { OptionsPanel(chat: chat) }
            else if chat.working || chat.pendingTool != nil { runBar }
            if let cut = chat.cut { cutBar(cut) }
            if !notes.isEmpty, focused || chat.draft.isEmpty { notesChips }
            HStack(alignment: .bottom, spacing: 8) {
                attachMenu
                TextField(placeholder, text: $chat.draft, axis: .vertical)
                    .lineLimit(1...8)
                    .focused($focused)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.separator.opacity(0.6)))
                sendButton
            }
            if let uploading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Uploading \(uploading)…").lineLimit(1)
                }
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onTapGesture { self.error = nil }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8).padding(.bottom, 6)
        .background(.bar)
        .photosPicker(isPresented: $showPhotos, selection: $photos, maxSelectionCount: 6, matching: .images)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { for u in urls { await attach(u) } } }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                showCamera = false
                if let image { Task { await attach(image: image, name: "camera.jpg") } }
            }
            .ignoresSafeArea()
        }
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            Task {
                for item in items { await attach(item) }
                photos = []
            }
        }
    }

    private var placeholder: String {
        if chat.shell { return "Type into the shell" }
        if !chat.options.isEmpty { return "Or type an answer" }
        if chat.working { return "Message (queued after this run)" }
        return "Message"
    }

    // MARK: - Pieces

    private var runBar: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text(chat.pendingTool ?? "Working").font(.caption.weight(.medium)).lineLimit(1)
                if let t = chat.pendingText, !t.isEmpty {
                    Text(t).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            Button { chat.stop() } label: {
                Label("Stop", systemImage: "stop.fill").font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
            .accessibilityHint("Sends Escape to the agent")
        }
    }

    /// A prompt an Escape cut off before it was answered: put it back to edit and resend, or let go.
    private func cutBar(_ cut: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.uturn.left.circle").foregroundStyle(.secondary)
            (Text("Interrupted: ") + Text(cut).font(.caption.weight(.medium)))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button("Put back") { chat.putBackCut(); focused = true }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered).controlSize(.small)
            Button { chat.dismissCut() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
    }

    /// Quick commands from the Mac's Notes — appended, never replacing what is typed.
    private var notesChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(notes) { n in
                    Button {
                        let pad = chat.draft.isEmpty || chat.draft.hasSuffix(" ") || chat.draft.hasSuffix("\n") ? "" : " "
                        chat.draft += pad + n.text
                        focused = true
                        Haptics.selection()
                    } label: {
                        Text(n.text).font(.caption).lineLimit(1)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var attachMenu: some View {
        Menu {
            Button { showPhotos = true } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { showCamera = true } label: { Label("Take Photo", systemImage: "camera") }
            }
            Button { showFiles = true } label: { Label("Choose File", systemImage: "folder") }
            if UIPasteboard.general.hasImages {
                Button {
                    if let img = UIPasteboard.general.image { Task { await attach(image: img, name: "pasted.jpg") } }
                } label: { Label("Paste Image", systemImage: "doc.on.clipboard") }
            }
        } label: {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 28))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .frame(height: 36)
        }
        .disabled(uploading != nil)
        .accessibilityLabel("Attach")
    }

    // Send only sends. Stop lives in the run bar, which is on screen whenever the agent works; a send
    // button that turned into Stop when the box was empty interrupted runs on a stray tap.
    private var sendButton: some View {
        Button {
            chat.send(chat.draft)
            onSend()
        } label: {
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 30))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, empty ? Color.secondary.opacity(0.5) : Color.accentColor)
                .frame(height: 36)
        }
        .buttonStyle(.plain)
        .disabled(uploading != nil || empty)
        .accessibilityLabel("Send")
        .keyboardShortcut(.return, modifiers: .command)
    }

    // MARK: - Attachments

    private func attach(_ item: PhotosPickerItem) async {
        error = nil
        uploading = "photo"
        defer { uploading = nil }
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            error = "Couldn't read that photo."
            return
        }
        // HEIC is what the library hands over, and an agent reading the path may not decode it;
        // a 48 MP original is also a long upload on a phone link for what a model downsizes anyway.
        if let img = UIImage(data: data) {
            await attach(image: img, name: "photo.jpg")
        } else {
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "img"
            await upload(name: "photo.\(ext)", data: data)
        }
    }

    private func attach(image: UIImage, name: String) async {
        uploading = name
        defer { uploading = nil }
        let data = await Task.detached(priority: .userInitiated) { Self.jpeg(image) }.value
        guard let data else { error = "Couldn't encode that image."; return }
        await upload(name: name, data: data)
    }

    private func attach(_ url: URL) async {
        error = nil
        uploading = url.lastPathComponent
        defer { uploading = nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { error = "Couldn't read \(url.lastPathComponent)."; return }
        await upload(name: url.lastPathComponent, data: data)
    }

    private func upload(name: String, data: Data) async {
        do {
            let reply = try await chat.upload(name: name, data)
            let pad = chat.draft.isEmpty || chat.draft.hasSuffix(" ") || chat.draft.hasSuffix("\n") ? "" : " "
            chat.draft += pad + reply.path + " "
            focused = true
            Haptics.success()
        } catch {
            self.error = "Upload failed: \(Friendly.text(error))"
            Haptics.error()
        }
    }

    /// Longest side capped at 2048 px (what the models look at), JPEG at 0.85.
    nonisolated static func jpeg(_ image: UIImage) -> Data? {
        let maxSide: CGFloat = 2048
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height))
        guard scale < 1 else { return image.jpegData(compressionQuality: 0.85) }
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.85)
    }
}

/// The agent is blocked on a decision: its options as full-width buttons — the one thing most often
/// done from a phone, so it gets thumb-sized targets instead of a row of capsules that overflowed
/// the screen on "2. Yes, and don't ask again for this command". The first option (the agent's
/// default) is the prominent one; a tap stands every button down until the screen moves on.
struct OptionsPanel: View {
    let chat: ChatStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    if let q = chat.question, !q.isEmpty {
                        Text(q).font(.subheadline.weight(.semibold)).lineLimit(4)
                    } else {
                        Text("The agent is asking").font(.subheadline.weight(.semibold))
                    }
                    if let pt = chat.pendingTool {
                        Text(pt + (chat.pendingText.flatMap { $0.isEmpty || $0 == pt ? nil : " · \($0)" } ?? ""))
                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                            .truncationMode(.middle)
                    }
                }
            }
            VStack(spacing: 6) {
                ForEach(Array(chat.options.enumerated()), id: \.element.n) { i, o in
                    Button { chat.choose(o) } label: {
                        HStack(spacing: 8) {
                            Text(o.n).font(.footnote.monospacedDigit().weight(.bold))
                                .frame(width: 22, height: 22)
                                .background(.white.opacity(i == 0 ? 0.25 : 0), in: Circle())
                            Text(o.label).font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            if chat.chosenOption == o.n { ProgressView().controlSize(.small) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                    }
                    .modifier(OptionStyle(primary: i == 0))
                    .disabled(chat.chosenOption != nil)
                }
            }
        }
        .padding(10)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.orange.opacity(0.3)))
    }
}

private struct OptionStyle: ViewModifier {
    let primary: Bool
    func body(content: Content) -> some View {
        if primary { content.buttonStyle(.borderedProminent).tint(.orange) }
        else { content.buttonStyle(.bordered).tint(.primary) }
    }
}

/// The camera, for a photo straight into the chat (a whiteboard, an error on another screen).
struct CameraPicker: UIViewControllerRepresentable {
    var done: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let c = UIImagePickerController()
        c.sourceType = .camera
        c.delegate = context.coordinator
        return c
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void
        init(done: @escaping (UIImage?) -> Void) { self.done = done }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { done(nil) }
    }
}
