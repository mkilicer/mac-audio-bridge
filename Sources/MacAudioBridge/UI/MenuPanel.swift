import AudioBridgeCore
import SwiftUI

struct MenuPanel: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Button(action: model.toggle) {
                Text(model.engine.isActive ? "Durdur" : "Başlat")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(model.engine.isActive ? .secondary : .accentColor)
            .keyboardShortcut(.defaultAction)

            sourcePicker
            Toggle("Mac'in kendi sesini kapat", isOn: $model.muteLocal)
                .help("Açıkken ses yalnızca telefondan çıkar. Yayın durunca Mac'in sesi geri gelir.")

            notices

            if model.state == .running {
                Divider()
                ConnectionView()
                Divider()
                StatsView()
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 330)
        .onAppear { model.refreshApps() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 10, height: 10)
            Text(statusText).font(.headline)
            Spacer()
            Text("Mac Ses Köprüsü").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        switch model.state {
        case .stopped: return .secondary
        case .starting: return .orange
        case .running: return model.connectedCount > 0 ? .green : .orange
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch model.state {
        case .stopped: return "Kapalı"
        case .starting: return "Başlıyor…"
        case .running: return model.connectedCount > 0 ? "Yayında" : "Telefon bekleniyor"
        case .failed: return "Hata"
        }
    }

    private var sourcePicker: some View {
        Picker("Kaynak", selection: $model.source) {
            Text("Tüm sistem sesi").tag(SourceChoice.system)
            ForEach(model.apps) { app in
                Text(app.isPlaying ? "\(app.name) (çalıyor)" : app.name)
                    .tag(SourceChoice.app(bundleID: app.bundleID, name: app.name))
            }
            if case let .app(bid, name) = model.source, !model.apps.contains(where: { $0.bundleID == bid }) {
                Text("\(name) (şu an ses yok)").tag(model.source)
            }
            Text("Test sesi (sol/sağ bip)").tag(SourceChoice.testTone)
        }
        .onHover { if $0 { model.refreshApps() } }
    }

    @ViewBuilder private var notices: some View {
        if case let .failed(msg) = model.state {
            Notice(text: msg, color: .red, showPrivacy: msg.contains("izin"))
        }
        if let note = model.captureNote {
            Notice(text: note, color: .orange, showPrivacy: false)
        }
        if model.noCallbacksWarning {
            Notice(text: "Ses aygıtından veri gelmiyor. Ses yakalama izni verilmemiş olabilir.", color: .orange, showPrivacy: true)
        } else if model.silenceWarning {
            Notice(text: "Yakalanan ses tamamen sessiz. Mac'te bir şey çalıyor mu? Çalıyorsa Ekran ve Sistem Sesi Kaydı izninin açık olduğunu kontrol et.",
                   color: .orange, showPrivacy: true)
        }
    }

    private var footer: some View {
        HStack {
            Button("Ayarlar…") {
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }
            if let u = model.latencyTestURL {
                Button("Gecikme testi") { NSWorkspace.shared.open(u) }
                    .help("Mac'te flaş + tık sesi çalan sayfayı açar. Yöntem: docs/TESTING.md")
            }
            Spacer()
            Button("Çık") { NSApp.terminate(nil) }
        }
        .buttonStyle(.borderless)
    }
}

struct Notice: View {
    @EnvironmentObject var model: AppModel
    let text: String
    let color: Color
    let showPrivacy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            if showPrivacy {
                Button("Gizlilik ayarlarını aç") { model.openPrivacySettings() }
                    .buttonStyle(.link)
                    .font(.callout)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ConnectionView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let url = model.url {
            HStack(alignment: .top, spacing: 12) {
                QRCodeView(text: url)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Telefonla okut").font(.subheadline.bold())
                    Text("Android'de Chrome ile aç. Telefon ve Mac aynı Wi-Fi ağında olmalı.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Kopyala", action: model.copyURL)
                        Button("Yeni kod", action: model.rotateToken)
                            .help("Eski kodu geçersiz kılar. Bağlı cihazlar bağlı kalır.")
                    }
                    .controlSize(.small)
                    Text("Kod \(model.tokenExpires, style: .relative) içinde yenilenir")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let addr = model.displayAddress {
                Text(addr).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        } else {
            Text("Bağlantı hazırlanıyor…").foregroundStyle(.secondary)
        }
        HStack {
            Text("Bağlı cihaz: \(model.connectedCount) / \(model.maxClients)")
            Spacer()
            Button("Cihazları ayır", action: model.revokeSessions)
                .controlSize(.small)
                .help("Tüm eşleşmeleri iptal eder ve yeni kod üretir.")
                .disabled(model.status.sessions == 0)
        }
        .font(.callout)
    }
}

struct StatsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let s = model.stats
        let peer = model.status.peers.first { $0.state == "connected" }
        VStack(alignment: .leading, spacing: 6) {
            LevelMeter(db: s.peakDB)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                row("Biçim", model.sourceFormat)
                row("Saat kaynağı", model.outputDeviceName)
                row("Mac tamponu", ms(s.backlogMs), help: "Mac'te gönderilmeyi bekleyen ses (Mac'te hesaplanır).")
                row("Ağ gidiş-dönüş", ms(peer?.rttMs), help: "Telefonun ölçtüğü ağ gidiş-dönüş süresi.")
                row("Telefon tamponu", ms(peer?.jitterBufferMs), help: "Telefondaki tarayıcının ses tamponu (telefon ölçer).")
                row("Atılan kare", "\(s.ringOverflowFrames + s.ringDiscardedFrames)", help: "Gecikme birikmesin diye atılan eski ses.")
                row("Kayıp paket", peer.map { "\($0.packetsLost ?? 0) / \($0.packetsReceived ?? 0)" } ?? "–", help: "Telefona ulaşmayan / ulaşan paket.")
                row("Gönderilemeyen", "\(model.senderDropped)", help: "Mac'te gönderilemeden atılan paket.")
            }
            .font(.caption)
            Text("Uçtan uca gecikme bu değerlerin toplamından fazladır; ölçmek için Gecikme testi.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func row(_ k: String, _ v: String, help: String = "") -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            Text(v).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help(help)
    }

    private func ms(_ v: Double?) -> String {
        guard let v, v.isFinite else { return "–" }
        return "\(Int(v.rounded())) ms"
    }
}

struct LevelMeter: View {
    let db: Float

    var body: some View {
        let frac = CGFloat(max(0, min(1, (db + 60) / 60)))
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(db > -3 ? Color.red : Color.green).frame(width: g.size.width * frac)
            }
        }
        .frame(height: 6)
        .accessibilityLabel("Ses seviyesi \(Int(db)) dBFS")
    }
}
