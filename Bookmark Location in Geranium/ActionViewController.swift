//
//  Share-sheet extension: "Location Simulator" in Apple Maps / Google Maps / any app.
//  Reads the shared place (Apple Maps links, Google Maps links incl. maps.app.goo.gl short links,
//  geo: links, or coordinates in text), shows a small card, then opens the app to simulate or save it.
//

import UIKit
import SwiftUI
import CoreLocation
import UniformTypeIdentifiers

private let vi = (Locale.preferredLanguages.first ?? "").hasPrefix("vi")
private func T(_ v: String, _ e: String) -> String { vi ? v : e }

final class SharedPlaceModel: ObservableObject {
    enum State { case loading, found, failed(String) }
    @Published var state: State = .loading
    @Published var name = ""
    @Published var lat = 0.0
    @Published var long = 0.0
}

@objc(ActionViewController)
class ActionViewController: UIViewController {
    private let model = SharedPlaceModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let card = SharedPlaceView(model: model,
                                   onSimulate: { [weak self] in self?.openApp("sim") },
                                   onSave: { [weak self] in self?.openApp("save") },
                                   onCancel: { [weak self] in self?.finish() })
        let host = UIHostingController(rootView: card)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        Task { await readShared() }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    /// Opens the main app: locationsimulator://sim?lat=..&lng=..&name=..  (or //save?...)
    private func openApp(_ action: String) {
        var c = URLComponents()
        c.scheme = "locationsimulator"
        c.host = action
        c.queryItems = [URLQueryItem(name: "lat", value: String(model.lat)),
                        URLQueryItem(name: "lng", value: String(model.long)),
                        URLQueryItem(name: "name", value: model.name)]
        guard let url = c.url else { return }
        var r: UIResponder? = self
        let sel = NSSelectorFromString("openURL:")
        while let cur = r {
            if cur.responds(to: sel), cur is UIApplication {
                _ = cur.perform(sel, with: url)
                break
            }
            r = cur.next
        }
        extensionContext?.open(url, completionHandler: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.finish() }
    }

    // MARK: - Reading what was shared

    private func readShared() async {
        var urls: [URL] = []
        var texts: [String] = []
        for item in (extensionContext?.inputItems as? [NSExtensionItem]) ?? [] {
            if let t = item.attributedContentText?.string { texts.append(t) }
            for p in item.attachments ?? [] {
                if p.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let v = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier) {
                    if let u = v as? URL { urls.append(u) } else if let s = v as? String, let u = URL(string: s) { urls.append(u) }
                }
                if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let v = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) {
                    if let s = v as? String { texts.append(s) } else if let d = v as? Data, let s = String(data: d, encoding: .utf8) { texts.append(s) }
                }
                if p.hasItemConformingToTypeIdentifier(UTType.vCard.identifier),
                   let v = try? await p.loadItem(forTypeIdentifier: UTType.vCard.identifier),
                   let d = v as? Data, let s = String(data: d, encoding: .utf8) {
                    texts.append(s)
                }
            }
        }
        // links written inside the text too
        for t in texts {
            let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
            det?.enumerateMatches(in: t, range: NSRange(t.startIndex..., in: t)) { m, _, _ in
                if let u = m?.url, !urls.contains(u) { urls.append(u) }
            }
        }
        let name = Self.placeName(texts: texts, urls: urls)

        for u in urls {
            var target = u
            if Self.isShortLink(u) {
                if let full = await Self.expand(u) { target = full }
            }
            if let c = Self.coordinate(in: target) ?? Self.coordinate(inText: target.absoluteString.removingPercentEncoding ?? "") {
                await show(name: name.isEmpty ? (Self.queryName(in: target) ?? "") : name, c)
                return
            }
            // a Google link that only names the place: look the name up
            if let q = Self.queryName(in: target), let c = await Self.geocode(q) {
                await show(name: name.isEmpty ? q : name, c)
                return
            }
        }
        for t in texts { if let c = Self.coordinate(inText: t) { await show(name: name, c); return } }
        if !name.isEmpty, let c = await Self.geocode(name) { await show(name: name, c); return }

        await MainActor.run {
            model.state = .failed(urls.isEmpty
                ? T("Không tìm thấy địa điểm trong nội dung được chia sẻ.", "No place found in what was shared.")
                : T("Không đọc được toạ độ từ link này. Hãy kiểm tra mạng rồi thử lại.", "Couldn't read coordinates from this link. Check the internet connection and try again."))
        }
    }

    @MainActor private func show(name: String, _ c: CLLocationCoordinate2D) {
        model.name = name.isEmpty ? String(format: "%.6f, %.6f", c.latitude, c.longitude) : name
        model.lat = c.latitude
        model.long = c.longitude
        model.state = .found
    }

    // MARK: - Helpers

    static func isShortLink(_ u: URL) -> Bool {
        let h = (u.host ?? "").lowercased()
        return h.contains("goo.gl") || h == "g.co" || h.hasSuffix("page.link") || h == "maps.apple" || h.hasPrefix("maps.apple.") && u.path.hasPrefix("/p/")
    }

    /// Follows redirects (short link → full Google Maps link).
    static func expand(_ u: URL) async -> URL? {
        var req = URLRequest(url: u)
        req.timeoutInterval = 10
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.3 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        let final = resp.url ?? u
        if coordinate(in: final) != nil || queryName(in: final) != nil { return final }
        // some pages carry the full link only in the HTML
        if let html = String(data: data.prefix(400_000), encoding: .utf8) {
            if let r = html.range(of: #"https://www\.google\.[a-z.]+/maps/[^"'\s<>]+"#, options: .regularExpression),
               let link = URL(string: String(html[r]).replacingOccurrences(of: "\\u0026", with: "&").replacingOccurrences(of: "&amp;", with: "&")) {
                return link
            }
            if let c = coordinate(inText: html, strictPairsOnly: true) {
                return URL(string: "https://maps.google.com/?q=\(c.latitude),\(c.longitude)")
            }
        }
        return final
    }

    /// Coordinates inside a map link (Apple Maps or Google Maps formats).
    static func coordinate(in u: URL) -> CLLocationCoordinate2D? {
        let s = u.absoluteString.removingPercentEncoding ?? u.absoluteString
        // Google: exact place "!3d<lat>!4d<lng>"
        if let m = s.range(of: #"!3d(-?\d+\.\d+)!4d(-?\d+\.\d+)"#, options: .regularExpression) {
            let parts = s[m].replacingOccurrences(of: "!3d", with: "").components(separatedBy: "!4d")
            if parts.count == 2, let c = pair(parts[0], parts[1]) { return c }
        }
        // query parameters (Apple: ll, sll, coordinate; Google: q, query, destination, center, ll)
        if let comps = URLComponents(url: u, resolvingAgainstBaseURL: false) {
            for key in ["ll", "coordinate", "q", "query", "destination", "daddr", "center", "sll", "saddr"] {
                if let v = comps.queryItems?.first(where: { $0.name == key })?.value, let c = coordinate(inText: v, strictPairsOnly: true) { return c }
            }
        }
        // geo:lat,lng
        if u.scheme == "geo", let c = coordinate(inText: String(s.dropFirst(4)), strictPairsOnly: true) { return c }
        // Google: map centre "/@<lat>,<lng>,"
        if let m = s.range(of: #"@(-?\d+\.\d+),(-?\d+\.\d+)"#, options: .regularExpression) {
            let parts = s[m].dropFirst().components(separatedBy: ",")
            if parts.count >= 2, let c = pair(parts[0], parts[1]) { return c }
        }
        return nil
    }

    /// "lat, lng" written as text.
    static func coordinate(inText t: String, strictPairsOnly: Bool = false) -> CLLocationCoordinate2D? {
        guard let m = t.range(of: #"(-?\d{1,2}\.\d{3,})\s*,\s*(-?\d{1,3}\.\d{3,})"#, options: .regularExpression) else { return nil }
        let parts = t[m].components(separatedBy: ",")
        return parts.count == 2 ? pair(parts[0], parts[1]) : nil
    }

    static func pair(_ a: String, _ b: String) -> CLLocationCoordinate2D? {
        guard let la = Double(a.trimmingCharacters(in: .whitespaces)), let lo = Double(b.trimmingCharacters(in: .whitespaces)),
              abs(la) <= 90, abs(lo) <= 180, !(la == 0 && lo == 0) else { return nil }
        return CLLocationCoordinate2D(latitude: la, longitude: lo)
    }

    /// Place name from a link: Apple "q=" / Google "/place/<name>/" or "q=<name>".
    static func queryName(in u: URL) -> String? {
        let s = u.absoluteString
        if let r = s.range(of: #"/place/([^/@?]+)"#, options: .regularExpression) {
            let n = String(s[r].dropFirst(7)).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            if !n.isEmpty, coordinate(inText: n, strictPairsOnly: true) == nil { return n }
        }
        if let comps = URLComponents(url: u, resolvingAgainstBaseURL: false) {
            for key in ["q", "query", "address", "name"] {
                if let v = comps.queryItems?.first(where: { $0.name == key })?.value?.replacingOccurrences(of: "+", with: " "),
                   !v.isEmpty, coordinate(inText: v, strictPairsOnly: true) == nil { return v }
            }
        }
        return nil
    }

    /// Name from the shared text: the first line that is not a link.
    static func placeName(texts: [String], urls: [URL]) -> String {
        for t in texts {
            if t.hasPrefix("BEGIN:VCARD") {
                for line in t.components(separatedBy: .newlines) where line.hasPrefix("FN:") || line.hasPrefix("FN;") {
                    if let v = line.split(separator: ":", maxSplits: 1).last { return String(v).trimmingCharacters(in: .whitespaces) }
                }
                continue
            }
            for line in t.components(separatedBy: .newlines) {
                let l = line.trimmingCharacters(in: .whitespaces)
                if l.isEmpty || l.lowercased().hasPrefix("http") || l.contains("://") { continue }
                if coordinate(inText: l, strictPairsOnly: true) != nil { continue }
                return l
            }
        }
        for u in urls { if let n = queryName(in: u) { return n } }
        return ""
    }

    static func geocode(_ q: String) async -> CLLocationCoordinate2D? {
        await withCheckedContinuation { cont in
            CLGeocoder().geocodeAddressString(q) { marks, _ in cont.resume(returning: marks?.first?.location?.coordinate) }
        }
    }
}

struct SharedPlaceView: View {
    @ObservedObject var model: SharedPlaceModel
    var onSimulate: () -> Void
    var onSave: () -> Void
    var onCancel: () -> Void

    var body: some View {
        NavigationView {
            VStack(spacing: 18) {
                switch model.state {
                case .loading:
                    Spacer()
                    ProgressView()
                    Text(T("Đang đọc địa điểm…", "Reading the place…")).foregroundColor(.secondary)
                    Spacer()
                case .failed(let msg):
                    Spacer()
                    Image(systemName: "mappin.slash").font(.system(size: 40)).foregroundColor(.secondary)
                    Text(msg).multilineTextAlignment(.center).padding(.horizontal)
                    Spacer()
                case .found:
                    VStack(spacing: 6) {
                        Image(systemName: "mappin.circle.fill").font(.system(size: 44)).foregroundColor(.red)
                        Text(model.name).font(.title3.weight(.semibold)).multilineTextAlignment(.center).lineLimit(3)
                        Text(String(format: "%.6f, %.6f", model.lat, model.long))
                            .font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
                    }
                    .padding(.top, 24)
                    VStack(spacing: 12) {
                        Button(action: onSimulate) {
                            Label(T("Giả lập ngay", "Simulate now"), systemImage: "location.fill")
                                .font(.body.weight(.semibold)).foregroundColor(.white)
                                .frame(maxWidth: .infinity).padding(.vertical, 14)
                                .background(RoundedRectangle(cornerRadius: 14).fill(Color.red))
                        }
                        Button(action: onSave) {
                            Label(T("Lưu vào Đánh dấu", "Save to Bookmarks"), systemImage: "bookmark.fill")
                                .font(.body.weight(.semibold)).foregroundColor(.red)
                                .frame(maxWidth: .infinity).padding(.vertical, 14)
                                .background(RoundedRectangle(cornerRadius: 14).stroke(Color.red, lineWidth: 1.5))
                        }
                    }
                    .padding(.horizontal, 24)
                    Spacer()
                }
            }
            .navigationTitle("Location Simulator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button(T("Đóng", "Close"), action: onCancel) }
            }
        }
        .accentColor(.red)
    }
}
