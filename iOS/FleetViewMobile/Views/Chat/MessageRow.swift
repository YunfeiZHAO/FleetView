import FleetViewClient
import SwiftUI

/// One message of the transcript, drawn the way the web chat draws it (WebDashboardPage.swift's
/// `msgHTML` is the reference): text as Markdown, tool calls as compact rows by `cat` that expand
/// on tap (the full body is fetched lazily), edits as a +N −M diff, thinking collapsed, compact
/// markers as dividers, images inline from `/conversation/image`.
struct MessageRow: View {
    let chat: ChatStore
    let msg: ConvMsg
    @State private var open = false
    @State private var fullImage: UIImage?
    @State private var confirmRewind = false
    @State private var rewindError: String?
    @State private var allOutput = false

    /// The fully-expanded message (lazy rows resolve to this on tap).
    private var full: ConvMsg { chat.body(for: msg) }
    private var rendered: AttributedString { chat.rendered(msg) }

    var body: some View {
        content
            .fullScreenCover(isPresented: Binding(get: { fullImage != nil }, set: { if !$0 { fullImage = nil } })) {
                if let ui = fullImage { ImageViewer(image: ui) { fullImage = nil } }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch msg.kind {
        case "compact": compact
        case "thinking": thinking
        case "tool": tool
        default: text
        }
    }

    // MARK: - Kinds

    private var compact: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Rectangle().fill(.secondary.opacity(0.4)).frame(height: 1)
                Label(compactText, systemImage: "fold.vertical").font(.caption2).foregroundStyle(.secondary)
                    .fixedSize()
                Rectangle().fill(.secondary.opacity(0.4)).frame(height: 1)
            }
            if open, !msg.text.isEmpty {
                Text(rendered).font(.footnote).foregroundStyle(.secondary)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.snappy) { open.toggle() } }
    }

    private var compactText: String {
        var parts = [msg.trigger == "auto" ? "Context compacted (auto)" : "Context compacted"]
        if let tokens = msg.tokens { parts.append("\(CardRow.tokens(tokens)) before") }
        return parts.joined(separator: " · ")
    }

    private var thinking: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "brain").font(.caption)
                Text(open ? "Thinking" : (msg.text.split(separator: "\n").first.map(String.init) ?? "Thinking"))
                    .font(.caption.weight(.medium)).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.down").font(.caption2)
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .foregroundStyle(.secondary)
            if open {
                Text(msg.text).font(.footnote).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.snappy) { open.toggle() } }
    }

    private var tool: some View {
        let m = full
        let isOpen = chat.isExpanded(msg)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if m.pending {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: Self.toolIcon(m.cat))
                        .font(.footnote)
                        .foregroundStyle(m.ok == false ? .red : .secondary)
                        .frame(width: 18)
                }
                Text(m.tool ?? "tool").font(.footnote.weight(.semibold))
                // Codex reports some tools with the name as their only summary ("exec exec").
                if !m.text.isEmpty, m.text != m.tool {
                    Text(m.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if let stat = Self.stat(of: m) {
                    HStack(spacing: 2) {
                        if stat.0 > 0 { Text("+\(stat.0)").foregroundStyle(.green) }
                        if stat.1 > 0 { Text("−\(stat.1)").foregroundStyle(.red) }
                    }
                    .font(.caption2.monospacedDigit())
                }
                if m.ok == false { Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.caption) }
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            images(of: m)
            if isOpen { toolBody(m) }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background((m.ok == false ? Color.red : Color.secondary).opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            if m.pending { RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.blue.opacity(0.45)) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.snappy) {
                if isOpen { chat.collapse(msg) } else { chat.expand(msg) }
            }
        }
        .contextMenu {
            if let out = m.output, !out.isEmpty {
                Button { UIPasteboard.general.string = out } label: { Label("Copy output", systemImage: "doc.on.doc") }
            }
            if let d = m.detail, !d.isEmpty {
                Button { UIPasteboard.general.string = d } label: { Label("Copy input", systemImage: "doc.on.clipboard") }
            }
            if let f = m.file, !f.isEmpty {
                Button { UIPasteboard.general.string = f } label: { Label("Copy path", systemImage: "folder") }
            }
        }
    }

    @ViewBuilder
    private func toolBody(_ m: ConvMsg) -> some View {
        if chat.isExpanding(m) {
            HStack { ProgressView().controlSize(.small); Text("Loading…").font(.caption).foregroundStyle(.secondary) }
        } else if let edits = m.edits, !edits.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if let f = m.file { Text(f).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
                ScrollView(.horizontal, showsIndicators: false) { diff(edits: edits) }
            }
        } else if let patch = m.patch {
            ScrollView(.horizontal, showsIndicators: false) { patchView(patch) }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if let detail = m.detail, !detail.isEmpty {
                    Text("Input").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(detail).font(.footnote.monospaced()).textSelection(.enabled)
                        .lineLimit(allOutput ? nil : 12)
                }
                if let output = m.output, !output.isEmpty {
                    Text("Output").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(output).font(.footnote.monospaced()).textSelection(.enabled)
                        .lineLimit(allOutput ? nil : 30)
                    if !allOutput, output.split(separator: "\n", omittingEmptySubsequences: false).count > 30 {
                        Button("Show all") { allOutput = true }.font(.caption.weight(.medium))
                    }
                }
            }
        }
    }

    private var text: some View {
        let user = msg.role == "user"
        return VStack(alignment: user ? .trailing : .leading, spacing: 4) {
            if msg.sub || msg.queued {
                HStack(spacing: 6) {
                    if msg.sub { Label("subagent", systemImage: "person.2").foregroundStyle(.purple) }
                    if msg.queued { Label("queued", systemImage: "clock").foregroundStyle(.secondary) }
                }
                .font(.caption2)
            }
            if !msg.text.isEmpty || msg.images?.isEmpty != false {
                if user {
                    Text(rendered).font(.body)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.18),
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    // The agent's answer reads as a page, not a bubble: full width, no frame — the
                    // way a phone shows a long answer without wasting a third of the screen.
                    Text(rendered).font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            images(of: msg)
            if let ts = msg.ts, let d = Formats.date(ts) {
                Text(Formats.stamp(d)).font(.caption2).foregroundStyle(.tertiary)
            }
            if let rewindError {
                Text(rewindError).font(.caption2).foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
        .padding(.leading, user ? 40 : 0)
        .contextMenu {
            Button {
                UIPasteboard.general.string = msg.text
            } label: { Label("Copy", systemImage: "doc.on.doc") }
            ShareLink(item: msg.text) { Label("Share", systemImage: "square.and.arrow.up") }
            if user, !msg.queued, !msg.sub, msg.at != nil {
                Button { chat.draft = msg.text } label: {
                    Label("Edit as new message", systemImage: "square.and.pencil")
                }
                Button(role: .destructive) { confirmRewind = true } label: {
                    Label("Rewind to before this", systemImage: "arrow.uturn.backward")
                }
            }
        }
        .confirmationDialog("Rewind the conversation?", isPresented: $confirmRewind, titleVisibility: .visible) {
            Button("Rewind", role: .destructive) {
                guard let at = msg.at else { return }
                Task {
                    let r = await chat.rewind(text: msg.text, at: at)
                    if r?.ok == true { rewindError = nil; Haptics.success() }
                    else { rewindError = "Couldn't rewind: \(r?.error ?? "no answer")"; Haptics.error() }
                }
            }
        } message: {
            Text("The agent goes back to before this message, as with Esc Esc on the Mac. Only works while it is idle; the prompt comes back into the composer.")
        }
    }

    @ViewBuilder
    private func images(of m: ConvMsg) -> some View {
        if let imgs = m.images, !imgs.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(imgs.enumerated()), id: \.offset) { _, im in
                        if let ui = chat.image(for: im) {
                            Image(uiImage: ui)
                                .resizable().scaledToFill()
                                .frame(width: 120, height: 120)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .contentShape(Rectangle())
                                .onTapGesture { fullImage = ui }
                                .accessibilityLabel("Image, tap to enlarge")
                        } else {
                            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.secondary.opacity(0.15))
                                .frame(width: 120, height: 120)
                                .overlay { ProgressView().controlSize(.small) }
                                .onAppear { chat.loadImage(im) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Diffs

    private func diff(edits: [ConvEdit]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(edits.enumerated()), id: \.offset) { i, e in
                if edits.count > 1 {
                    Text("Edit \(i + 1)").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
                }
                ForEach(Array(Self.diffRows(old: e.old, new: e.new).enumerated()), id: \.offset) { _, row in
                    switch row {
                    case .ctx(let l): Text("  " + l).font(.footnote.monospaced()).foregroundStyle(.secondary)
                    case .add(let l): Text("+ " + l).font(.footnote.monospaced()).foregroundStyle(.green)
                    case .del(let l): Text("- " + l).font(.footnote.monospaced()).foregroundStyle(.red)
                    case .gap(let n): Text("… \(n) unchanged").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .textSelection(.enabled)
    }

    private func patchView(_ patch: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(patch.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                let l = String(line)
                if l.hasPrefix("+") { Text(l).font(.footnote.monospaced()).foregroundStyle(.green) }
                else if l.hasPrefix("-") { Text(l).font(.footnote.monospaced()).foregroundStyle(.red) }
                else if l.hasPrefix("***") || l.hasPrefix("@@") { Text(l).font(.footnote.monospaced()).foregroundStyle(.blue) }
                else { Text(l).font(.footnote.monospaced()).foregroundStyle(.secondary) }
            }
        }
    }

    // MARK: - Helpers

    /// The message as it was written: Markdown rendered, the way the web chat's `md()` renders it —
    /// agents answer in Markdown, and raw `**` and backticks are unreadable. Foundation's parser
    /// collapses soft line breaks into spaces, so outside code fences every newline is made a hard
    /// break (two trailing spaces) first; the web keeps the same lines as `<br>`.
    static func markdown(_ raw: String) -> AttributedString {
        let parts = raw.split(separator: "```", omittingEmptySubsequences: false)
        var src = ""
        for (i, p) in parts.enumerated() {
            src += i % 2 == 0 ? String(p).replacingOccurrences(of: "\n", with: "  \n") : String(p)
            if i < parts.count - 1 { src += "```" }
        }
        return (try? AttributedString(markdown: src,
                                       options: .init(failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? AttributedString(raw)
    }

    static func toolIcon(_ cat: String?) -> String {
        switch cat {
        case "terminal": return "terminal"
        case "edit": return "pencil"
        case "read": return "doc.text"
        case "search": return "magnifyingglass"
        case "web": return "globe"
        case "task": return "bolt"
        default: return "circle.dotted"
        }
    }

    /// The +added/−removed a collapsed row shows: the message's own `stat`, else counted from the
    /// edits/patch it carries.
    static func stat(of m: ConvMsg) -> (Int, Int)? {
        if let s = m.stat, (s.count > 0 && s[0] > 0) || (s.count > 1 && s[1] > 0) {
            return (s.count > 0 ? s[0] : 0, s.count > 1 ? s[1] : 0)
        }
        if let edits = m.edits {
            var add = 0, del = 0
            for e in edits {
                for row in diffRows(old: e.old, new: e.new) {
                    if case .add = row { add += 1 } else if case .del = row { del += 1 }
                }
            }
            if add > 0 || del > 0 { return (add, del) }
        }
        if let patch = m.patch {
            let add = patch.split(separator: "\n").filter { $0.hasPrefix("+") }.count
            let del = patch.split(separator: "\n").filter { $0.hasPrefix("-") }.count
            if add > 0 || del > 0 { return (add, del) }
        }
        return nil
    }

    enum DiffRow {
        case ctx(String), add(String), del(String), gap(Int)
    }

    /// A line diff with the unchanged runs collapsed to a gap — the web keeps two lines of context
    /// around each change; here the same, so a big edit does not flood the phone.
    static func diffRows(old: String, new: String) -> [DiffRow] {
        let a = old.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let b = new.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard a.count <= 400, b.count <= 400 else {
            return a.map { DiffRow.del($0) } + b.map { DiffRow.add($0) }
        }
        // LCS table, bottom-up.
        var dp = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var raw: [DiffRow] = []
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] { raw.append(.ctx(a[i])); i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { raw.append(.del(a[i])); i += 1 }
            else { raw.append(.add(b[j])); j += 1 }
        }
        while i < a.count { raw.append(.del(a[i])); i += 1 }
        while j < b.count { raw.append(.add(b[j])); j += 1 }
        // Collapse unchanged runs longer than 4 lines (two of context each side) into a gap.
        var out: [DiffRow] = []
        var idx = 0
        while idx < raw.count {
            if case .ctx = raw[idx] {
                var end = idx
                while end < raw.count, case .ctx = raw[end] { end += 1 }
                let n = end - idx
                if n > 4 {
                    out.append(contentsOf: raw[idx ..< idx + 2])
                    out.append(.gap(n - 4))
                    out.append(contentsOf: raw[end - 2 ..< end])
                } else {
                    out.append(contentsOf: raw[idx ..< end])
                }
                idx = end
            } else {
                out.append(raw[idx]); idx += 1
            }
        }
        return out
    }
}

/// A transcript image full screen: pinch and double-tap to zoom, drag down or tap Done to close,
/// and the share sheet to save it or send it on — the agent's screenshot is often the thing you
/// want to keep.
struct ImageViewer: View {
    let image: UIImage
    var close: () -> Void
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                Image(uiImage: image)
                    .resizable().scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { v in scale = min(6, max(1, lastScale * v.magnification)) }
                            .onEnded { _ in
                                lastScale = scale
                                if scale == 1 { withAnimation(.snappy) { offset = .zero }; lastOffset = .zero }
                            }
                            .simultaneously(with: DragGesture()
                                .onChanged { v in
                                    offset = CGSize(width: lastOffset.width + v.translation.width,
                                                    height: lastOffset.height + v.translation.height)
                                }
                                .onEnded { v in
                                    // Unzoomed, a firm drag down closes it, as Photos does.
                                    if scale == 1, v.translation.height > 120 { close(); return }
                                    if scale == 1 { withAnimation(.snappy) { offset = .zero } }
                                    lastOffset = scale == 1 ? .zero : offset
                                })
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy) {
                            if scale > 1 { scale = 1; offset = .zero } else { scale = 2.5 }
                        }
                        lastScale = scale; lastOffset = offset
                    }
            }
            .background(Color.black.ignoresSafeArea())
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("Image", image: Image(uiImage: image)))
                }
            }
        }
    }
}
