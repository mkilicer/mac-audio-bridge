import AudioBridgeCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var portText = ""

    var body: some View {
        Form {
            Section("Ağ") {
                HStack {
                    TextField("Port", text: $portText)
                        .frame(width: 90)
                        .onAppear { portText = String(model.port) }
                    Button("Uygula") {
                        if let p = Int(portText), (1024...65000).contains(p) {
                            model.port = p
                            if model.engine.isActive { model.stop(); model.start() }
                        } else {
                            portText = String(model.port)
                        }
                    }
                }
                Text("Port doluysa sonraki 9 port denenir. HTTP ve WebRTC (UDP) aynı port numarasını kullanır.")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper("Aynı anda dinleyebilecek cihaz: \(model.maxClients)", value: $model.maxClients, in: 1...4)
                if !model.addresses.isEmpty {
                    Picker("QR koddaki adres", selection: $model.preferredInterface) {
                        Text("Otomatik").tag("")
                        ForEach(model.addresses, id: \.self) { a in
                            Text("\(a.ip) (\(a.interface))").tag(a.interface)
                        }
                    }
                }
                Text("Yalnızca yerel ağ. İnternete hiçbir şey gönderilmez, ses kaydedilmez.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("İzinler") {
                Text("Sistem sesini yakalamak için macOS ilk başlatmada izin ister: Sistem Ayarları > Gizlilik ve Güvenlik > Ekran ve Sistem Sesi Kaydı (yalnızca sistem sesi).")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Button("Gizlilik ayarlarını aç", action: model.openPrivacySettings)
            }
            Section("Başlangıç") {
                Toggle("Oturum açılınca başlat", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .padding(.vertical, 8)
    }
}
