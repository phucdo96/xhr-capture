import SwiftUI
import WebKit
import Combine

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
    var reqHeaders: [String: String] = [:]
    var reqBody: String = ""
    var respSize: Int = 0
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
  const hdrs = (h) => {
    const o = {};
    try {
      if (!h) return o;
      if (h instanceof Headers) { h.forEach((v, k) => o[k] = v); }
      else if (Array.isArray(h)) { h.forEach(([k, v]) => o[k] = v); }
      else { Object.assign(o, h); }
    } catch(_){}
    return o;
  };
  const nf = window.fetch;
  window.fetch = function(input, init={}) {
    const url = typeof input === "string" ? input : (input && input.url) || "";
    const method = (init.method || (input && input.method) || "GET").toUpperCase();
    const headers = hdrs(init.headers || (input && input.headers));
    const body = typeof init.body === "string" ? init.body.slice(0, 4000) : "";
    const t0 = performance.now();
    return nf.apply(this, arguments).then(r => {
      const size = parseInt(r.headers.get("content-length") || "0");
      emit({kind:"fetch", method, url: r.url || url, status: r.status,
            ms: Math.round(performance.now() - t0), headers, body, size});
      return r;
    });
  };
  const xo = XMLHttpRequest.prototype.open, xs = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function(method, url) {
    this.__muni = {method: String(method).toUpperCase(), url: String(url), headers: {}};
    return xo.apply(this, arguments);
  };
  const xh = XMLHttpRequest.prototype.setRequestHeader;
  XMLHttpRequest.prototype.setRequestHeader = function(k, v) {
    if (this.__muni) this.__muni.headers[k] = v;
    return xh.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function(body) {
    const x = this, m = x.__muni || {};
    const t0 = performance.now();
    const body = typeof arguments[0] === "string" ? arguments[0].slice(0, 4000) : "";
    x.addEventListener("loadend", () => emit({kind:"xhr", method:m.method,
      url:m.url, status:x.status, ms:Math.round(performance.now()-t0),
      headers: m.headers || {}, body,
      size: (x.responseText || "").length}), {once:true});
    return xs.apply(this, arguments);
  };
  ["log", "warn", "error"].forEach(level => {
    const orig = console[level].bind(console);
    console[level] = function(...args) {
      try {
        window.webkit.messageHandlers.console.postMessage(
          {level, text: args.map(a => {
            try { return typeof a === "string" ? a : JSON.stringify(a); }
            catch(_) { return String(a); }
          }).join(" ").slice(0, 1000)});
      } catch(_){}
      return orig(...args);
    };
  });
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
    @Published var consoleLines: [String] = []
    @Published var pickedElement: String = ""
    @Published var pageTitle: String = ""
    @Published var currentURL: String = ""
    var recording = false
    var isPrivate: Bool
    @Published var desktopMode = false
    let webView: WKWebView

    init(isPrivate: Bool = false) {
        self.isPrivate = isPrivate
        let config = WKWebViewConfiguration()
        if isPrivate {
            config.websiteDataStore = .nonPersistent()
        }
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: hooksJS,
                                       injectionTime: .atDocumentStart,
                                       forMainFrameOnly: false))
        config.userContentController = ucc
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        ucc.add(self, name: "muni")
        ucc.add(self, name: "steps")
        ucc.add(self, name: "console")
        ucc.add(self, name: "picker")
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        AdBlock.apply(to: config.userContentController)
    }

    func toggleDesktop() {
        desktopMode.toggle()
        webView.customUserAgent = desktopMode
            ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
            : nil
        webView.reload()
    }

    func findInPage(_ text: String) {
        let escaped = text.replacingOccurrences(of: "'", with: "\\'")
        webView.evaluateJavaScript("window.find('\(escaped)')", completionHandler: nil)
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
                    if let h = dict["headers"] as? [String: String], !h.isEmpty {
                        self.requests[i].reqHeaders = h
                    }
                    if let b = dict["body"] as? String, !b.isEmpty {
                        self.requests[i].reqBody = b
                    }
                    self.requests[i].respSize = dict["size"] as? Int ?? 0
                } else {
                    var req = CapturedRequest(
                        method: method, url: url, pattern: pat,
                        status: dict["status"] as? Int ?? 0,
                        ms: dict["ms"] as? Int ?? 0,
                        kind: kind, label: classify(kind: kind, url: url))
                    req.reqHeaders = dict["headers"] as? [String: String] ?? [:]
                    req.reqBody = dict["body"] as? String ?? ""
                    req.respSize = dict["size"] as? Int ?? 0
                    self.requests.append(req)
                }
            } else if message.name == "console" {
                let level = dict["level"] as? String ?? "log"
                let text = dict["text"] as? String ?? ""
                self.consoleLines.append("[\(level)] \(text)")
                if self.consoleLines.count > 200 {
                    self.consoleLines.removeFirst(self.consoleLines.count - 200)
                }
            } else if message.name == "picker" {
                let sel = dict["selector"] as? String ?? ""
                let html = dict["html"] as? String ?? ""
                self.pickedElement = sel + "\n" + html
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
        if !isPrivate, let url = webView.url?.absoluteString {
            Library.shared.addHistory(title: webView.title ?? url, url: url)
        }
        pageTitle = webView.title ?? ""
        currentURL = webView.url?.absoluteString ?? ""
        if recording {
            webView.evaluateJavaScript(recorderJS, completionHandler: nil)
        }
    }

    func evalJS(_ code: String) {
        consoleLines.append("> " + code)
        webView.evaluateJavaScript(code) { [weak self] result, error in
            DispatchQueue.main.async {
                if let error = error {
                    self?.consoleLines.append("Lỗi: " + error.localizedDescription)
                } else if let result = result {
                    self?.consoleLines.append(String(describing: result))
                } else {
                    self?.consoleLines.append("undefined")
                }
            }
        }
    }

    func startPicker() {
        let js = """
        (() => {
          if (window.__MUNI_PICK__) return;
          window.__MUNI_PICK__ = true;
          const sel = (el) => {
            if (el.id) return '#' + el.id;
            let parts = [], node = el;
            while (node && node !== document.body && parts.length < 5) {
              let part = node.tagName.toLowerCase();
              if (node.className && typeof node.className === 'string') {
                const cls = node.className.trim().split(/\\s+/).filter(c => c && !/^[0-9]/.test(c))[0];
                if (cls) part += '.' + cls;
              }
              parts.unshift(part);
              node = node.parentElement;
            }
            return parts.join(' > ');
          };
          document.addEventListener('click', (e) => {
            e.preventDefault(); e.stopPropagation();
            window.webkit.messageHandlers.picker.postMessage({
              selector: sel(e.target),
              html: (e.target.outerHTML || '').slice(0, 600)});
          }, true);
        })()
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func dumpStorage() {
        let js = """
        (() => {
          const out = {cookie: document.cookie, localStorage: {}, sessionStorage: {}};
          for (let i = 0; i < localStorage.length; i++) {
            const k = localStorage.key(i);
            out.localStorage[k] = String(localStorage.getItem(k)).slice(0, 200);
          }
          for (let i = 0; i < sessionStorage.length; i++) {
            const k = sessionStorage.key(i);
            out.sessionStorage[k] = String(sessionStorage.getItem(k)).slice(0, 200);
          }
          return JSON.stringify(out, null, 1);
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            DispatchQueue.main.async {
                if let text = result as? String {
                    self?.consoleLines.append(text)
                }
            }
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

// MARK: - Chan quang cao (kieu Brave Shields)

enum AdBlock {
    static let rulesJSON = """
    [
      {"trigger": {"url-filter": "doubleclick\\.net|googlesyndication|googleadservices|adservice\\.google|amazon-adsystem|adsystem|adnxs\\.com|criteo|taboola|outbrain|scorecardresearch|quantserve|moatads|pubmatic|rubiconproject|openx\\.net|smartadserver|yieldmo|sharethrough|teads|triplelift|33across|districtm|emxdgt|gumgum|indexexchange|kargo|media\\.net|onetag|prebid|pubnative|smaato|spotx|stickyadstv|tealium|tiqcdn|trustarc|consensu|onetrust|cookielaw|hotjar|fullstory|mouseflow|clarity\\.ms|bing\\.com/bat|bat\\.bing|connect\\.facebook\\.net|analytics\\.twitter|ads-twitter|snap\\.licdn|px\\.ads|ads\\.linkedin|analytics\\.tiktok|business\\.tiktok|yandex\\.metrica|mc\\.yandex|googletagmanager|google-analytics|analytics\\.google|stats\\.g\\.doubleclick|app-measurement|firebase-settings|crashlytics|adjust\\.com|appsflyer|branch\\.io|amplitude|mixpanel|segment\\.io|segment\\.com|heap\\.io|intercom|drift\\.com|crisp\\.chat|tawk\\.to|zendesk|freshchat|olark|livechat|hubspot|marketo|pardot|eloqua|salesforce|optimizely|vwo\\.com|abtest|split\\.io|launchdarkly|statsig|growthbook|posthog|sentry\\.io|bugsnag|rollbar|loggly|datadog|newrelic|nr-data|pingdom|statuspage|uptimerobot"},
       "action": {"type": "block"}},
      {"trigger": {"url-filter": ".*", "resource-type": ["popup"]},
       "action": {"type": "block"}}
    ]
    """

    static func apply(to ucc: WKUserContentController) {
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "xhr-adblock", encodedContentRuleList: rulesJSON) { list, _ in
            DispatchQueue.main.async {
                if let list = list { ucc.add(list) }
            }
        }
    }
}

// MARK: - Thu vien: dau trang + lich su

struct LibraryItem: Identifiable, Codable {
    var id = UUID()
    var title: String
    var url: String
}

final class Library: ObservableObject {
    static let shared = Library()
    @Published var bookmarks: [LibraryItem] = []
    @Published var history: [LibraryItem] = []

    init() {
        bookmarks = Self.load("bookmarks")
        history = Self.load("history")
    }

    static func load(_ key: String) -> [LibraryItem] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([LibraryItem].self, from: data)
        else { return [] }
        return items
    }

    func save() {
        if let d = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(d, forKey: "bookmarks")
        }
        if let d = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(d, forKey: "history")
        }
    }

    func addBookmark(title: String, url: String) {
        guard !url.isEmpty, !bookmarks.contains(where: { $0.url == url }) else { return }
        bookmarks.insert(LibraryItem(title: title.isEmpty ? url : title, url: url), at: 0)
        save()
    }

    func addHistory(title: String, url: String) {
        history.removeAll { $0.url == url }
        history.insert(LibraryItem(title: title.isEmpty ? url : title, url: url), at: 0)
        if history.count > 100 { history = Array(history.prefix(100)) }
        save()
    }
}

// MARK: - Nhieu tab

struct BrowserTab: Identifiable {
    let id = UUID()
    let store: WebStore
}

final class BrowserTabs: ObservableObject {
    @Published var tabs: [BrowserTab] = [BrowserTab(store: WebStore())]
    @Published var activeIndex = 0
    private var cancellable: AnyCancellable?

    var active: BrowserTab { tabs[min(activeIndex, tabs.count - 1)] }

    init() { bind() }

    func bind() {
        cancellable = active.store.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func newTab(isPrivate: Bool = false) {
        tabs.append(BrowserTab(store: WebStore(isPrivate: isPrivate)))
        activeIndex = tabs.count - 1
        bind()
    }

    func switchTo(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        activeIndex = index
        bind()
    }

    func close(_ index: Int) {
        guard tabs.count > 1, tabs.indices.contains(index) else { return }
        tabs.remove(at: index)
        activeIndex = min(activeIndex, tabs.count - 1)
        bind()
    }
}

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - UI

struct ContentView: View {
    @StateObject var tabs = BrowserTabs()
    @ObservedObject var library = Library.shared
    @State var showTabs = false
    @State var showLibrary = false
    @State var showFind = false
    @State var findText = ""

    var store: WebStore { tabs.active.store }
    @State var urlText = "https://jp.mercari.com/search?keyword=151+BOX"
    @State var filter: String? = nil
    @State var tab = 0
    @State var webRatio: Double = 0.40
    @State var status = ""
    @State var selected: CapturedRequest? = nil
    @State var consoleInput = ""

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
                HStack(spacing: 8) {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundColor(.orange)
                    Text("\(store.requests.filter { $0.label == "theo-doi" }.reduce(0) { $0 + $1.count })")
                        .font(.caption.bold())
                    Text(store.isPrivate ? "Riêng tư" :
                         (store.pageTitle.isEmpty ? "XHR Capture" : store.pageTitle))
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    Spacer()
                    if store.desktopMode {
                        Image(systemName: "desktopcomputer").foregroundColor(.orange)
                    }
                }
                .padding(.horizontal, 12)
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
                    Text("Console").tag(2)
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
                        .contentShape(Rectangle())
                        .onTapGesture { selected = r }
                    }
                    .listStyle(.plain)
                } else if tab == 1 {
                    List(store.steps) { s in
                        Text(stepText(s)).font(.caption)
                    }
                    .listStyle(.plain)
                } else {
                    VStack(spacing: 6) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(store.consoleLines.enumerated()), id: \.offset) { _, line in
                                    Text(line).font(.caption.monospaced())
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                if !store.pickedElement.isEmpty {
                                    Text("Phần tử đã chọn:\n" + store.pickedElement)
                                        .font(.caption.monospaced())
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(.horizontal, 10)
                        }
                        HStack {
                            TextField("Gõ JavaScript rồi Enter", text: $consoleInput)
                                .textFieldStyle(.roundedBorder)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                                .onSubmit {
                                    store.evalJS(consoleInput)
                                    consoleInput = ""
                                }
                            Button("Chạy") {
                                store.evalJS(consoleInput)
                                consoleInput = ""
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 10)
                        HStack {
                            Button("Chọn phần tử") {
                                store.startPicker()
                                status = "Chạm vào phần tử trên trang để lấy selector"
                            }
                            .buttonStyle(.bordered)
                            Button("Xem storage") {
                                store.dumpStorage()
                            }
                            .buttonStyle(.bordered)
                            Button("Xóa console") {
                                store.consoleLines.removeAll()
                                store.pickedElement = ""
                            }
                            .buttonStyle(.bordered).tint(.gray)
                        }
                    }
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
                        let lines = visible.flatMap { r -> [String] in
                            var curl = "curl -X \(r.method) '\(r.url)'"
                            for (k, v) in r.reqHeaders.sorted(by: { $0.key < $1.key }) {
                                curl += " -H '\(k): \(v)'"
                            }
                            if !r.reqBody.isEmpty {
                                curl += " --data-raw '\(r.reqBody)'"
                            }
                            return ["[\(r.label)] \(r.method) \(r.status) ×\(r.count) \(r.url)", curl]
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

                if showFind {
                    HStack {
                        TextField("Tìm trong trang", text: $findText)
                            .textFieldStyle(.roundedBorder)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .onSubmit { store.findInPage(findText) }
                        Button("Tìm") { store.findInPage(findText) }
                            .buttonStyle(.bordered)
                        Button("Đóng") { showFind = false }
                            .buttonStyle(.bordered).tint(.gray)
                    }
                    .padding(.horizontal, 10)
                }

                // Thanh địa chỉ dưới đáy kiểu Brave
                HStack(spacing: 10) {
                    Button { store.webView.goBack() } label: {
                        Image(systemName: "chevron.left")
                    }
                    Button { store.webView.goForward() } label: {
                        Image(systemName: "chevron.right")
                    }
                    TextField("Tìm kiếm hoặc nhập URL", text: $urlText)
                        .textFieldStyle(.roundedBorder)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .onSubmit { store.load(urlText) }
                    Button { showTabs = true } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(Color.orange, lineWidth: 1.6)
                                .frame(width: 22, height: 22)
                            Text("\(tabs.tabs.count)").font(.caption.bold())
                        }
                    }
                    Menu {
                        Button("Tab mới") { tabs.newTab() }
                        Button("Tab riêng tư") { tabs.newTab(isPrivate: true) }
                        Button(store.desktopMode ? "Chế độ di động" : "Chế độ máy tính") {
                            store.toggleDesktop()
                        }
                        Button("Tìm trong trang") { showFind = true }
                        Button("Thêm dấu trang") {
                            library.addBookmark(title: store.pageTitle,
                                                url: store.currentURL)
                            status = "Đã thêm dấu trang"
                        }
                        Button("Dấu trang & lịch sử") { showLibrary = true }
                        Button("Tải lại trang") { store.webView.reload() }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.headline)
                            .frame(width: 28, height: 28)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.systemGray6))
            }
        }
        .sheet(isPresented: $showTabs) {
            NavigationView {
                List {
                    ForEach(Array(tabs.tabs.enumerated()), id: \.element.id) { index, t in
                        HStack {
                            Image(systemName: t.store.isPrivate ? "eye.slash" : "globe")
                                .foregroundColor(.orange)
                            VStack(alignment: .leading) {
                                Text(t.store.pageTitle.isEmpty ? "Tab mới" : t.store.pageTitle)
                                    .lineLimit(1)
                                Text(t.store.currentURL)
                                    .font(.caption).foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if index == tabs.activeIndex {
                                Image(systemName: "checkmark").foregroundColor(.orange)
                            }
                            Button {
                                tabs.close(index)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.gray)
                            }
                            .buttonStyle(.plain)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            tabs.switchTo(index)
                            urlText = tabs.active.store.currentURL
                            showTabs = false
                        }
                    }
                }
                .navigationTitle("Tab (\(tabs.tabs.count))")
                .toolbar {
                    Button("Tab mới") { tabs.newTab(); showTabs = false }
                }
            }
        }
        .sheet(isPresented: $showLibrary) {
            NavigationView {
                List {
                    Section("Dấu trang") {
                        ForEach(library.bookmarks) { item in
                            Button(item.title) {
                                urlText = item.url
                                store.load(item.url)
                                showLibrary = false
                            }
                        }
                    }
                    Section("Lịch sử") {
                        ForEach(library.history) { item in
                            Button(item.title) {
                                urlText = item.url
                                store.load(item.url)
                                showLibrary = false
                            }
                        }
                    }
                }
                .navigationTitle("Thư viện")
                .toolbar {
                    Button("Đóng") { showLibrary = false }
                }
            }
        }
        .sheet(item: $selected) { r in
            NavigationView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("\(r.method) \(r.status) · \(r.ms)ms · \(r.respSize) byte · ×\(r.count)")
                            .font(.headline)
                        Text(r.url).font(.caption.monospaced())
                        Text("Headers gửi đi").font(.subheadline.bold())
                        Text(r.reqHeaders.isEmpty ? "(không bắt được)" :
                             r.reqHeaders.sorted(by: { $0.key < $1.key })
                                .map { "\($0.key): \($0.value)" }.joined(separator: "\n"))
                            .font(.caption.monospaced())
                        Text("Body gửi đi").font(.subheadline.bold())
                        Text(r.reqBody.isEmpty ? "(trống)" : r.reqBody)
                            .font(.caption.monospaced())
                        Button("Copy cURL đầy đủ") {
                            var curl = "curl -X \(r.method) '\(r.url)'"
                            for (k, v) in r.reqHeaders.sorted(by: { $0.key < $1.key }) {
                                curl += " -H '\(k): \(v)'"
                            }
                            if !r.reqBody.isEmpty {
                                curl += " --data-raw '\(r.reqBody)'"
                            }
                            UIPasteboard.general.string = curl
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .navigationTitle("Chi tiết request")
                .toolbar {
                    Button("Đóng") { selected = nil }
                }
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
