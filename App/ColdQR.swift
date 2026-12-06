import SwiftUI
import AVFoundation
import CryptoKit
import CoreImage.CIFilterBuiltins

/// Build 61/257 (owner, 5 Dec: "Air gap only… design this perfectly"): the QR channel between a cold signer and the
/// everyday phone. A message is cut into numbered frames; each frame is one QR code. The receiver collects frames in
/// any order and accepts the message only when every frame is present and the whole message's SHA-256 matches.
/// Nothing secret ever travels here: an address, an unsigned payment, or a signed payment.
enum ColdQR {
    /// FROZEN (owner, 6 Dec: "We would need to lock that in"): format 1 is the frame layout below plus messages with
    /// "v": 1. It never changes. A cold phone can't update without going online, so every later everyday-phone build
    /// must keep speaking format 1; anything new is a higher number added beside it, never a replacement.
    /// `testColdQRFormatOneIsFrozen` pins the exact bytes, so an accidental change fails the build.
    static let format = 1
    /// Every format this build reads and writes. A signer announces this list in its address code.
    static let speaks = [1]
    /// The format to use with a cold phone that announced `theirs`. Signers from before 6 Dec announce nothing: format 1.
    static func agreed(_ theirs: [Int]?) -> Int { (theirs ?? [format]).filter { speaks.contains($0) }.max() ?? format }
    /// True when a complete message is from a newer format than this build reads.
    static func newer(_ body: Data) -> Bool {
        guard body.count <= 1_200_000, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let version = (object["v"] as? NSNumber)?.intValue else { return false }
        return version > format
    }
    static let newerNote = "This code is from a newer wallet version than this phone reads. Nothing was signed or sent. Update this phone's app to continue."
    static let tag = "P1C1"
    static let chunk = 420
    static let maxFrames = 900
    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    static func newSession() -> String { hex(Data((0..<4).map { _ in UInt8.random(in: 0...255) })) }
    /// Frames for `body`: "P1C1/<session>/<index>/<count>/<base64>". The first 32 bytes of the joined data are the
    /// SHA-256 of the rest.
    static func frames(_ body: Data, session: String) -> [String] {
        let payload = Data(SHA256.hash(data: body)) + body
        let count = max(1, (payload.count + chunk - 1) / chunk)
        guard count <= maxFrames, session.count == 8, session.allSatisfy(\.isHexDigit) else { return [] }
        return (0..<count).map { index in
            let start = index * chunk, end = min(payload.count, start + chunk)
            return "\(tag)/\(session)/\(index + 1)/\(count)/" + payload.subdata(in: start..<end).base64EncodedString()
        }
    }
    static func frames(json: [String: Any], session: String) -> [String] {
        guard let body = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else { return [] }
        return frames(body, session: session)
    }
    enum Step: Equatable { case ignored, progress, done(Data), failed(String) }
    /// Collects frames of one session. A frame from a different session starts over with that session.
    struct Assembler {
        private(set) var session = ""
        private(set) var total = 0
        private var parts: [Int: Data] = [:]
        var have: Int { parts.count }
        /// Frame numbers received so far (display only).
        var received: Set<Int> { Set(parts.keys) }
        mutating func reset() { session = ""; total = 0; parts = [:] }
        mutating func add(_ text: String) -> Step {
            let fields = text.split(separator: "/", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5, fields[0] == Substring(ColdQR.tag) else { return .ignored }
            let id = String(fields[1])
            guard id.count == 8, id.allSatisfy(\.isHexDigit), let index = Int(fields[2]), let count = Int(fields[3]),
                  count >= 1, count <= ColdQR.maxFrames, index >= 1, index <= count,
                  let data = Data(base64Encoded: String(fields[4])), !data.isEmpty, data.count <= ColdQR.chunk else { return .failed("This QR code is damaged.") }
            if id != session || count != total { session = id; total = count; parts = [:] }
            parts[index] = data
            guard parts.count == total else { return .progress }
            var payload = Data()
            for i in 1...total { guard let piece = parts[i] else { return .progress }; payload.append(piece) }
            guard payload.count > 32 else { reset(); return .failed("This QR code is damaged.") }
            let body = payload.subdata(in: 32..<payload.count)
            guard Data(SHA256.hash(data: body)) == payload.subdata(in: 0..<32) else { reset(); return .failed("The scan didn't match. Scan again.") }
            return .done(body)
        }
    }
    /// Reads a completed message as JSON of the expected kind.
    static func message(_ body: Data, kind: String) -> [String: Any]? {
        guard body.count <= 1_200_000, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              (object["v"] as? NSNumber)?.intValue == 1, object["kind"] as? String == kind else { return nil }
        return object
    }
}

/// Shows frames as one QR code, or as a loop when there are several (owner, 6 Dec: "as safe as possible, reliable, and
/// visually stunning"). Frames are drawn at error-correction level L, so each module is larger and reads faster at
/// arm's length; the frames themselves (format 1) are unchanged. While a code is on screen the display is at full
/// brightness and the phone doesn't sleep; both go back as they were when it closes. "Slower" halves the frame rate
/// for older cameras or bright light.
struct ColdQRLoop: View {
    let frames: [String]
    @State private var slow = false
    @State private var brightness: CGFloat?
    @State private var idle: Bool?
    private static let cache = NSCache<NSString, UIImage>()
    static func picture(_ text: String) -> UIImage? {
        if let saved = cache.object(forKey: text as NSString) { return saved }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8); filter.correctionLevel = "L"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        let made = UIImage(cgImage: image)
        cache.setObject(made, forKey: text as NSString)
        return made
    }
    private var interval: Double { slow ? 0.36 : 0.18 }
    var body: some View {
        VStack(spacing: 12) {
            TimelineView(.periodic(from: .now, by: interval)) { time in
                let index = frames.isEmpty ? 0 : Int(time.date.timeIntervalSinceReferenceDate / interval) % frames.count
                VStack(spacing: 12) {
                    if let picture = frames.indices.contains(index) ? Self.picture(frames[index]) : nil {
                        Image(uiImage: picture).interpolation(.none).resizable().scaledToFit()
                            .padding(18)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Theme.mint, lineWidth: 2))
                            .frame(maxWidth: 360).accessibilityLabel("QR code")
                    } else {
                        Text("This is too large to show as a QR code.").font(Theme.subheadline).foregroundStyle(.orange)
                    }
                    if frames.count > 1 {
                        GeometryReader { box in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Theme.mint.opacity(0.15))
                                Capsule().fill(Theme.mint).frame(width: max(8, box.size.width / CGFloat(frames.count)))
                                    .offset(x: box.size.width * CGFloat(index) / CGFloat(frames.count))
                            }
                        }.frame(maxWidth: 360).frame(height: 6).accessibilityHidden(true)
                    }
                }
            }
            if frames.count > 1 {
                HStack(spacing: 12) {
                    Text(L10n.f("Moving code · %@ parts. Hold the other phone steady until it finishes.", String(frames.count)))
                        .font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Button(slow ? L10n.t("Faster") : L10n.t("Slower")) { slow.toggle() }.font(Theme.caption.weight(.semibold)).buttonStyle(.bordered)
                }.frame(maxWidth: 360)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear { brighten() }
        .onDisappear { restore() }
    }
    private func brighten() {
        if idle == nil { idle = UIApplication.shared.isIdleTimerDisabled }
        UIApplication.shared.isIdleTimerDisabled = true
        #if !targetEnvironment(macCatalyst)
        if brightness == nil { brightness = UIScreen.main.brightness }
        UIScreen.main.brightness = 1
        #endif
    }
    private func restore() {
        if let idle { UIApplication.shared.isIdleTimerDisabled = idle; self.idle = nil }
        #if !targetEnvironment(macCatalyst)
        if let brightness { UIScreen.main.brightness = brightness; self.brightness = nil }
        #endif
    }
}

/// What the camera screen shows while a moving code is read (owner, 6 Dec 13:10: option A, "bright neon green circle"):
/// a large glowing ring around the viewfinder that fills as parts arrive, the percentage inside it, and the count
/// below. Then option C (13:10): under the ring, a bar with one segment per part, lit as each arrives, so the parts
/// still missing show at a glance (the code loops, so the last gaps are what you wait for). A complete message gives a success tap and the ring flashes full; a damaged one gives an error tap.
struct ColdScanOverlay: View {
    let note: String
    let have: Int
    let total: Int
    var received: Set<Int> = []
    static let neon = Color(red: 0.22, green: 1.0, blue: 0.08)
    private var fraction: CGFloat { total > 0 ? CGFloat(have) / CGFloat(total) : 0 }
    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            ZStack {
                Circle().stroke(Color.white.opacity(0.14), lineWidth: 14)
                Circle().trim(from: 0, to: max(0.001, fraction))
                    .stroke(Self.neon, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .shadow(color: Self.neon.opacity(0.9), radius: 10)
                    .shadow(color: Self.neon.opacity(0.5), radius: 22)
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: have)
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 2.5, dash: [34, 14]))
                    .frame(width: 190, height: 190)
                VStack(spacing: 2) {
                    Text(total > 0 ? "\(Int((fraction * 100).rounded()))%" : " ")
                        .font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(total > 0 ? Self.neon : .clear)
                        .shadow(color: Self.neon.opacity(0.7), radius: 8)
                }
            }
            .frame(width: 290, height: 290)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(total > 1 ? L10n.f("%@ of %@ parts", String(have), String(total)) : note)
            if total > 1 {
                Canvas { context, size in
                    let gap: CGFloat = total > 60 ? 0 : 2
                    let width = size.width / CGFloat(total)
                    for index in 1...total {
                        let rect = CGRect(x: CGFloat(index - 1) * width, y: 0, width: max(0.5, width - gap), height: size.height)
                        let lit = received.contains(index)
                        context.fill(Path(roundedRect: rect, cornerRadius: min(2, width / 3)), with: .color(lit ? Self.neon : Color.white.opacity(0.18)))
                    }
                }
                .frame(height: 14).frame(maxWidth: 300)
                .shadow(color: Self.neon.opacity(0.6), radius: 6)
                .animation(.easeOut(duration: 0.15), value: have)
                .accessibilityHidden(true)
            }
            VStack(spacing: 6) {
                if total > 1 { Text(L10n.f("%@ of %@ parts", String(have), String(total))).font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(.white) }
                Text(note).font(Theme.subheadline).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 20)
            Spacer(minLength: 0)
        }
    }
    static func done() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func failed() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

/// Camera that keeps reading QR codes and hands every new text to `found` (for multi-part codes).
struct ColdQRScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> ColdQRCamera { ColdQRCamera(found: found) }
    func updateUIViewController(_ controller: ColdQRCamera, context: Context) {}
    static func dismantleUIViewController(_ controller: ColdQRCamera, coordinator: ()) { controller.stop() }
}
final class ColdQRCamera: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let capture = AVCaptureSession()
    private let worker = DispatchQueue(label: "parano1d.cold-camera")
    private var configured = false
    private let preview = AVCaptureVideoPreviewLayer()
    private let note = UILabel()
    private let found: (String) -> Void
    private var last = ""
    init(found: @escaping (String) -> Void) { self.found = found; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("Not supported") }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .black
        preview.session = capture; preview.videoGravity = .resizeAspectFill; view.layer.addSublayer(preview)
        note.textColor = .white; note.numberOfLines = 0; note.textAlignment = .center
        note.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(note)
        NSLayoutConstraint.activate([note.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
                                     note.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
                                     note.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); preview.frame = view.bounds }
    override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); begin() }
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); stop() }
    private func begin() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async { if granted { self?.start() } else { self?.note.text = "Camera access is off. Turn it on in iOS Settings." } }
            }
        default: note.text = "Camera access is off. Turn it on in iOS Settings."
        }
    }
    private func start() {
        worker.async { [weak self] in
            guard let self else { return }
            if !self.configured {
                guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera) else {
                    DispatchQueue.main.async { self.note.text = "No camera is available." }; return
                }
                let output = AVCaptureMetadataOutput()
                self.capture.beginConfiguration()
                guard self.capture.canAddInput(input), self.capture.canAddOutput(output) else { self.capture.commitConfiguration(); return }
                self.capture.addInput(input); self.capture.addOutput(output)
                if output.availableMetadataObjectTypes.contains(.qr) {
                    output.setMetadataObjectsDelegate(self, queue: .main); output.metadataObjectTypes = [.qr]
                }
                self.capture.commitConfiguration(); self.configured = true
            }
            if !self.capture.isRunning { self.capture.startRunning() }
        }
    }
    func stop() { worker.async { [weak self] in if self?.capture.isRunning == true { self?.capture.stopRunning() } } }
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        for object in objects {
            guard let code = object as? AVMetadataMachineReadableCodeObject, code.type == .qr, let text = code.stringValue,
                  text.count <= 4096, text != last else { continue }
            last = text; found(text)
        }
    }
}
