import SwiftUI
import WebKit

// MARK: - Model

struct CapturedRequest: Identifiable {
    let id = UUID()
    var method: String
    var url: String
    var pattern: String
    var status: Int
    var ms: Int
    var kind: String
    var label: String
    var count: Int = 1
}

struct RecordedStep: Identifiable {
    let id = UUID()
    var type: String          // click | input | scroll
    var selector: String = ""
    var text: String = ""
    var value: String = ""
    var y: Int = 0
}

func classify(kind: String, url: String) -> String {
    let u = URL(string: url)
    let host = u?.host ?? ""
    let path = u?.path ?? ""
    let hay = (host + path).lowercased()
    if ["auth", "login", "token", "oauth", "session"].contains(where: hay.contains) {
        return "xac-thuc"
    }
    if kind == "beacon" || ["track", "analytics", "beacon", "/event", "collect", "telemetry"].contains(where: hay.contains) {
        return "theo-doi"
    }
    if host.hasPrefix("api.") || ["/api/", "graphql", "search", "items", "products", "entities"].contains(where: path.lowercased().contains) {
        return "du-lieu"
    }
    return "khac"
}

func patternOf(_ url: String) -> String {
    guard let u = URL(string: url) else { return url }
    let segs = u.path.split(separator: "/").map { seg -> String in
        let s = String(seg)
        if s.count >= 4, s.allSatisfy({ $0.isNumber }) { return "{id}" }
        if s.count >= 16, s.allSatisfy({ $0.isHexDigit }) { return "{id}" }
        return s
    }
    return (u.host ?? "") + "/" + segs.joined(separator: "/")
}

// MARK: - JS hooks (tiem tu dau trang)

let hooksJS = """
(() => {
  if (window.__MUNI_INSTALLED__) return;
  Object.defineProperty(window, "__MUNI_INSTALLED__", {value:true});
  const emit = (e) => { try { window.webkit.messageHandlers.muni.postMessage(e); } catch(_){} };
  const nf = window.fetch;
  window.fetch = function(input, init={}) {
    const url = typeof input === "string" ? input : (input && input.url) || "";
    const method = (init.method || (input && input.method) || "GET").toUpperCase();
    const t0 = performance.now();
    return nf.apply(this, arguments).then(r => {
      emit({kind:"fetch", method, url: r.url || url, status: r.status,
            ms: Math.round(performance.now() - t0)});
      return r;
    });
  };
  const xo = XMLHttpRequest.prototype.open, xs = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function(method, url) {
    this.__muni = {method: String(method).toUpperCase(), url: String(url)};
    return xo.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function(body) {
    const x = this, m = x.__muni || {};
    const t0 = performance.now();
    x.addEventListener("loadend", () => emit({kind:"xhr", method:m.method,
      url:m.url, status:x.status, ms:Math.round(performance.now()-t0)}), {once:true});
    return xs.apply(this, arguments);
  };
  const bc = navigator.sendBeacon.bind(navigator);
  navigator.sendBeacon = function(url, data) {
    emit({kind:"beacon", method:"POST", url:String(url), status:0, ms:0});
    return bc(url, data);
  };
})();
"""

let recorderJS = """
(() => {
  if (window.__MUNI_REC__) return 'da-ghi';
  window.__MUNI_REC__ = true;
  const sel = (el) => {
    if (!el || el === document.body) return 'body';
    if (el.id) return '#' + el.id;
    let parts = [], node = el;
    while (node && node !== document.body && parts.length < 5) {
      let part = node.tagName.toLowerCase();
      if (node.className && typeof node.className === 'string') {
        const cls = node.className.trim().split(/\\s+/).filter(c => c && !/^[0-9]/.test(c))[0];
        if (cls) part += '.' + cls;
      }
      const parent = node.parentElement;
      if (parent) {
        const same = [...parent.children].filter(c => c.tagName === node.tagName);
        if (same.length > 1) part += ':nth-of-type(' + (same.indexOf(node) + 1) + ')';
      }
      parts.unshift(part);
      node = parent;
    }
    return parts.join(' > ');
  };
  const push = (s) => { try { window.webkit.messageHandlers.steps.postMessage(s); } catch(_){} };
  document.addEventListener('click', (e) => {
    push({type:'click', selector: sel(e.target),
          text: (e.target.innerText || '').trim().slice(0, 40)});
  }, true);
  document.addEventListener('change', (e) => {
    const el = e.target;
    if (['INPUT','TEXTAREA','SELECT'].includes(el.tagName)) {
      push({type:'input', selector: sel(el), value: String(el.value || '').slice(0, 100)});
    }
  }, true);
  let t = null;
  window.addEventListener('scroll', () => {
    clearTimeout(t);
    t = setTimeout(() => push({type:'scroll', y: Math.round(window.scrollY)}), 400);
  }, true);
  return 'bat-dau-ghi';
})()
"""

// MARK: - WebView

final class WebStore: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    @Published var requests: [CapturedRequest] = []
    @Published var steps: [RecordedStep] = []
    @Published var pageTitle: String = ""
    @Published var currentURL: String = ""
    var recording = false
    let webView: WKWebView

    override init() {
        let config = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: hooksJS,
                                       injectionTime: .atDocumentStart,
                                       forMainFrameOnly: false))
        config.userContentController = ucc
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        ucc.add(self, name: "muni")
        ucc.add(self, name: "steps")
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    func load(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespaces)
        if !s.hasPrefix("http") { s = "https://" + s }
        if let url = URL(string: s) {
            requests.removeAll()
            webView.load(URLRequest(url: url))
        }
    }

    func userContentController(_ ucc: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else { return }
        DispatchQueue.main.async {
            if message.name == "muni" {
                let method = dict["method"] as? String ?? "?"
                let url = dict["url"] as? String ?? ""
                let kind = dict["kind"] as? String ?? ""
                let pat = patternOf(url)
                if let i = self.requests.firstIndex(where: { $0.method == method && $0.pattern == pat }) {
                    self.requests[i].count += 1
                    self.requests[i].status = dict["status"] as? Int ?? 0
                    self.requests[i].ms = dict["ms"] as? Int ?? 0
                    if classify(kind: kind, url: url) == "du-lieu" {
                        self.requests[i].label = "du-lieu"
                    }
                } else {
                    self.requests.append(CapturedRequest(
                        method: method, url: url, pattern: pat,
                        status: dict["status"] as? Int ?? 0,
                        ms: dict["ms"] as? Int ?? 0,
                        kind: kind, label: classify(kind: kind, url: url)))
                }
            } else if message.name == "steps", self.recording {
                var step = RecordedStep(type: dict["type"] as? String ?? "")
                step.selector = dict["selector"] as? String ?? ""
                step.text = dict["text"] as? String ?? ""
                step.value = dict["value"] as? String ?? ""
                step.y = dict["y"] as? Int ?? 0
                self.steps.append(step)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageTitle = webView.title ?? ""
        currentURL = webView.url?.absoluteString ?? ""
        if recording {
            webView.evaluateJavaScript(recorderJS, completionHandler: nil)
        }
    }

    func startRecording() {
        recording = true
        steps.removeAll()
        webView.evaluateJavaScript(recorderJS, completionHandler: nil)
    }

    func replay() {
        var delay = 0.5
        for step in steps {
            let js: String
            switch step.type {
            case "click":
                js = "(() => { const el = document.querySelector(\(jsonString(step.selector))); if (el) { el.scrollIntoView(); el.click(); } })()"
            case "input":
                js = "(() => { const el = document.querySelector(\(jsonString(step.selector))); if (el) { el.focus(); el.value = \(jsonString(step.value)); el.dispatchEvent(new Event('input', {bubbles:true})); el.dispatchEvent(new Event('change', {bubbles:true})); } })()"
            default:
                js = "window.scrollTo(0, \(step.y))"
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.webView.evaluateJavaScript(js, completionHandler: nil)
            }
            delay += 0.8
        }
    }

    private func jsonString(_ s: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [s])
        let arr = String(data: data, encoding: .utf8)!
        return String(arr.dropFirst().dropLast())
    }
}

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - UI

struct ContentView: View {
    @StateObject var store = WebStore()
    @State var urlText = "https://jp.mercari.com/search?keyword=151+BOX"
    @State var filter: String? = nil
    @State var tab = 0
    @State var webRatio: Double = 0.40
    @State var status = ""

    let filters: [(String, String?)] = [
        ("Tất cả", nil), ("Dữ liệu", "du-lieu"), ("Xác thực", "xac-thuc"),
        ("Theo dõi", "theo-doi"), ("Khác", "khac")
    ]

    var visible: [CapturedRequest] {
        store.requests.filter { filter == nil || $0.label == filter }
    }

    func labelColor(_ label: String) -> Color {
        switch label {
        case "du-lieu": return .green
        case "xac-thuc": return .orange
        case "theo-doi": return .gray
        default: return .blue
        }
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 8) {
                HStack {
                    TextField("URL", text: $urlText)
                        .textFieldStyle(.roundedBorder)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Button("Mở") { store.load(urlText) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)

                WebViewContainer(webView: store.webView)
                    .frame(height: geo.size.height * webRatio)
                    .cornerRadius(12)
                    .padding(.horizontal, 10)

                // Thanh co giãn
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color(.systemGray5))
                    Text("═  kéo để co giãn khung web  ═")
                        .font(.caption).foregroundColor(.secondary)
                }
                .frame(height: 24)
                .padding(.horizontal, 10)
                .gesture(DragGesture().onChanged { v in
                    webRatio = min(0.80, max(0.0, webRatio + v.translation.height / geo.size.height * 0.02))
                })

                Picker("", selection: $tab) {
                    Text("Request (\(store.requests.count))").tag(0)
                    Text("Thao tác (\(store.steps.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 10)

                if tab == 0 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(filters, id: \.0) { name, label in
                                Button(name) { filter = label }
                                    .buttonStyle(.bordered)
                                    .tint(filter == label ? .blue : .gray)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                    List(visible) { r in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(r.method).font(.caption.bold())
                                Text("[\(r.label)]")
                                    .font(.caption.bold())
                                    .foregroundColor(labelColor(r.label))
                                Text("\(r.status)").font(.caption)
                                Text("×\(r.count)").font(.caption).foregroundColor(.secondary)
                                Text("\(r.ms)ms").font(.caption).foregroundColor(.secondary)
                            }
                            Text(r.pattern).font(.caption).lineLimit(2)
                        }
                    }
                    .listStyle(.plain)
                } else {
                    List(store.steps) { s in
                        Text(stepText(s)).font(.caption)
                    }
                    .listStyle(.plain)
                }

                if !status.isEmpty {
                    Text(status).font(.caption).foregroundColor(.secondary)
                }

                HStack {
                    Button(store.recording ? "Dừng ghi" : "Ghi thao tác") {
                        if store.recording {
                            store.recording = false
                            status = "Đã ghi \(store.steps.count) bước"
                        } else {
                            store.startRecording()
                            status = "Đang ghi thao tác..."
                        }
                    }
                    .buttonStyle(.bordered).tint(.red)
                    Button("Chạy lại") {
                        store.replay()
                        status = "Chạy lại \(store.steps.count) bước"
                    }
                    .buttonStyle(.bordered).tint(.green)
                    Button("Copy XHR") {
                        let lines = visible.flatMap { r in
                            ["[\(r.label)] \(r.method) \(r.status) ×\(r.count) \(r.url)",
                             "curl -X \(r.method) '\(r.url)'"]
                        }
                        UIPasteboard.general.string = lines.joined(separator: "\n")
                        status = "Đã copy \(visible.count) XHR"
                    }
                    .buttonStyle(.bordered)
                    Button("Xóa") {
                        store.requests.removeAll()
                        store.steps.removeAll()
                        status = ""
                    }
                    .buttonStyle(.bordered).tint(.gray)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
    }

    func stepText(_ s: RecordedStep) -> String {
        switch s.type {
        case "click": return "Bấm \(s.selector) '\(s.text)'"
        case "input": return "Nhập \(s.selector) = '\(s.value)'"
        default: return "Cuộn tới y=\(s.y)"
        }
    }
}

@main
struct XHRCaptureApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
