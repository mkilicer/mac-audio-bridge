import CoreAudio
import Foundation

public enum CaptureError: LocalizedError, Equatable {
    case coreAudio(String, OSStatus)
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioStartFailed(OSStatus)
    case noOutputDevice
    case unsupportedFormat(String)
    case noMatchingProcess(String)
    case ringAllocation

    public var errorDescription: String? {
        switch self {
        case let .coreAudio(what, st):
            return "Core Audio hatası (\(what), kod \(st))."
        case let .tapCreationFailed(st):
            return "Sistem sesi yakalanamadı (kod \(st)). macOS 14.2 veya üstü gerekir. İzin verilmediyse Sistem Ayarları > Gizlilik ve Güvenlik > Ekran ve Sistem Sesi Kaydı bölümünden Mac Ses Köprüsü'ne izin ver."
        case let .aggregateCreationFailed(st):
            return "Geçici ses aygıtı kurulamadı (kod \(st))."
        case let .ioStartFailed(st):
            return "Ses yakalama başlatılamadı (kod \(st)). İzin penceresi çıktıysa izin verip yeniden başlat."
        case .noOutputDevice:
            return "Mac'te ses çıkış aygıtı bulunamadı. Ses ayarlarından bir çıkış seç."
        case let .unsupportedFormat(f):
            return "Desteklenmeyen ses biçimi: \(f)."
        case let .noMatchingProcess(name):
            return "\(name) şu anda ses çalmıyor. Çalmaya başlayınca yakalama kendiliğinden kurulur."
        case .ringAllocation:
            return "Ses tamponu ayrılamadı."
        }
    }
}
