import AVFoundation
import Combine
import CoreGraphics
import UIKit

/// Ferramentas de imagem dos controles Pro (14/12): zebra (partes estouradas), realce de foco (contorno no
/// que está nítido) e histograma. Olha só o brilho (o plano Y) de uns 10 quadros por segundo, numa grade
/// menor que a imagem, numa fila própria: o vídeo que vai para o live não espera por isso.
final class FrameAnalyzer: ObservableObject {
    /// A camada por cima da imagem (zebra + realce), do tamanho da grade. Nil quando as duas estão desligadas.
    @Published private(set) var overlay: UIImage?
    /// 64 colunas de 0 a 1 (do escuro ao claro). Vazio quando o histograma está desligado.
    @Published private(set) var histogram: [Float] = []

    private let queue = DispatchQueue(label: "somun.analise", qos: .userInitiated)
    private let lock = NSLock()
    private var zebra = false
    private var peaking = false
    private var wantsHistogram = false
    private var busy = false
    private var last: CFTimeInterval = 0

    /// Tamanho da grade (16:9).
    private let gridWidth = 320
    private let gridHeight = 180
    private let bins = 64

    func configure(zebra: Bool, peaking: Bool, histogram: Bool) {
        lock.lock()
        self.zebra = zebra
        self.peaking = peaking
        wantsHistogram = histogram
        lock.unlock()
        if !zebra && !peaking {
            DispatchQueue.main.async { self.overlay = nil }
        }
        if !histogram {
            DispatchQueue.main.async { self.histogram = [] }
        }
    }

    /// Chamado com cada quadro (na fila de vídeo). Pega um a cada ~0,1 s e só se o anterior já acabou.
    func offer(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let zebra = self.zebra
        let peaking = self.peaking
        let histogram = wantsHistogram
        let now = CACurrentMediaTime()
        guard (zebra || peaking || histogram) && !busy && now - last >= 0.1,
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            lock.unlock()
            return
        }
        busy = true
        last = now
        lock.unlock()
        queue.async {
            self.analyze(pixels, zebra: zebra, peaking: peaking, histogram: histogram)
            self.lock.lock()
            self.busy = false
            self.lock.unlock()
        }
    }

    private func analyze(_ pixels: CVPixelBuffer, zebra: Bool, peaking: Bool, histogram: Bool) {
        let type = CVPixelBufferGetPixelFormatType(pixels)
        guard CVPixelBufferIsPlanar(pixels),
              type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return }
        let videoRange = type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // Brilho "de vídeo" (16–235) ou cheio (0–255) → 0...255.
        let black: Int = videoRange ? 16 : 0
        let span: Int = videoRange ? 219 : 255
        // Zebra a 95% (como nas câmeras de vídeo).
        let zebraLevel = black + span * 95 / 100
        let edgeLevel = videoRange ? 34 : 40

        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
        let width = CVPixelBufferGetWidthOfPlane(pixels, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        guard width > 4, height > 4 else { return }
        let luma = base.assumingMemoryBound(to: UInt8.self)

        let gw = gridWidth
        let gh = gridHeight
        var counts = [Int](repeating: 0, count: bins)
        let drawing = zebra || peaking
        var rgba = drawing ? [UInt8](repeating: 0, count: gw * gh * 4) : []

        for gy in 0..<gh {
            let y = min(max(gy * height / gh, 1), height - 2)
            let row = luma + y * stride
            let up = row - stride
            let down = row + stride
            for gx in 0..<gw {
                let x = min(max(gx * width / gw, 1), width - 2)
                let value = Int(row[x])
                if histogram {
                    let level = min(max((value - black) * bins / max(span, 1), 0), bins - 1)
                    counts[level] += 1
                }
                guard drawing else { continue }
                let index = (gy * gw + gx) * 4
                if zebra && value >= zebraLevel {
                    // Listras diagonais brancas e pretas.
                    let white: UInt8 = ((gx + gy) / 4) % 2 == 0 ? 255 : 0
                    rgba[index] = white
                    rgba[index + 1] = white
                    rgba[index + 2] = white
                    rgba[index + 3] = 190
                } else if peaking {
                    // Nitidez nos vizinhos de verdade (na imagem inteira), não na grade.
                    let gradient = abs(Int(row[x + 1]) - Int(row[x - 1])) + abs(Int(down[x]) - Int(up[x]))
                    if gradient >= edgeLevel {
                        // Amarelo (não é vermelho: vermelho é "no ar").
                        rgba[index] = 255
                        rgba[index + 1] = 214
                        rgba[index + 2] = 10
                        rgba[index + 3] = 255
                    }
                }
            }
        }

        var image: UIImage?
        if drawing {
            image = Self.makeImage(rgba, width: gw, height: gh)
        }
        var bars: [Float] = []
        if histogram {
            // Raiz quadrada: o pico não esmaga o resto (como os histogramas das câmeras).
            let top = Float(counts.max() ?? 1)
            bars = counts.map { top > 0 ? (Float($0) / top).squareRoot() : 0 }
        }
        DispatchQueue.main.async {
            if drawing { self.overlay = image }
            if histogram { self.histogram = bars }
        }
    }

    private static func makeImage(_ rgba: [UInt8], width: Int, height: Int) -> UIImage? {
        let data = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image)
    }
}
