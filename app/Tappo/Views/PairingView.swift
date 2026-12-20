import CoreImage.CIFilterBuiltins
import SwiftUI

/// First launch: link this Mac as a WhatsApp device by scanning a QR code.
struct PairingView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 48) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Collega Tappo a WhatsApp")
                    .font(.largeTitle.weight(.semibold))
                VStack(alignment: .leading, spacing: 10) {
                    step(1, "Apri WhatsApp sul telefono.")
                    step(2, "Vai in Impostazioni › Dispositivi collegati.")
                    step(3, "Tocca Collega un dispositivo e inquadra il codice.")
                }
                .font(.title3)
                Text("Tappo è un client non ufficiale. I messaggi restano cifrati e salvati solo su questo Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
            .frame(maxWidth: 360, alignment: .leading)

            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(.white)
                if let code = model.qrCode, let image = qrImage(code) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .padding(16)
                } else {
                    ProgressView().controlSize(.large).environment(\.colorScheme, .light)
                }
            }
            .frame(width: 264, height: 264)
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)")
                .font(.callout.weight(.bold))
                .frame(width: 24, height: 24)
                .background(Circle().fill(Palette.accent.opacity(0.2)))
            Text(text)
        }
    }

    private func qrImage(_ string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
