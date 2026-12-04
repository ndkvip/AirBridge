import SwiftUI
import AppKit
import WebKit

enum YouTubeMode: String, CaseIterable, Identifiable {
    case music = "YT Music"
    case video = "YouTube"

    var id: String { rawValue }
    var homeURL: URL {
        switch self {
        case .music: return URL(string: "https://music.youtube.com")!
        case .video: return URL(string: "https://www.youtube.com")!
        }
    }
}

@MainActor
final class YouTubePlayerStore: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var mode: YouTubeMode = .music
    @Published var currentTitle: String = "YouTube Music"
    @Published var currentURL: String = "https://music.youtube.com"
    @Published var isPlaying: Bool = false
    @Published var isLoading: Bool = false
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var hasLoadedOnce: Bool = false

    let webView: WKWebView
    private var stateTimer: Timer?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"
        wv.allowsBackForwardNavigationGestures = true
        self.webView = wv
        super.init()
        wv.navigationDelegate = self
        wv.uiDelegate = self
    }

    func ensureLoaded() {
        guard !hasLoadedOnce else { return }
        hasLoadedOnce = true
        webView.load(URLRequest(url: mode.homeURL))
        startStatePolling()
    }

    func switchMode(_ newMode: YouTubeMode) {
        mode = newMode
        hasLoadedOnce = true
        webView.load(URLRequest(url: newMode.homeURL))
        startStatePolling()
    }

    func openQueryOrURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        hasLoadedOnce = true
        startStatePolling()

        if let url = parseDirectURL(trimmed) {
            webView.load(URLRequest(url: url))
            return
        }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        let searchStr = mode == .music
            ? "https://music.youtube.com/search?q=\(encoded)"
            : "https://www.youtube.com/results?search_query=\(encoded)"
        if let url = URL(string: searchStr) {
            webView.load(URLRequest(url: url))
        }
    }

    private func parseDirectURL(_ input: String) -> URL? {
        let lower = input.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return URL(string: input)
        }
        if lower.contains("youtube.com/") || lower.contains("youtu.be/") {
            return URL(string: "https://" + input)
        }
        return nil
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }

    func togglePlayPause() {
        let js = """
        (function() {
            var v = document.querySelector('video');
            if (v) {
                if (v.paused) { v.play(); } else { v.pause(); }
                return !v.paused;
            }
            var btn = document.querySelector('#play-pause-button, .ytp-play-button');
            if (btn) btn.click();
            return false;
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] res, _ in
            Task { @MainActor in
                if let playing = res as? Bool {
                    self?.isPlaying = playing
                }
            }
        }
    }

    func nextTrack() {
        let js = """
        (function() {
            var btn = document.querySelector('.next-button, tp-yt-paper-icon-button.next-button, .ytp-next-button');
            if (btn) btn.click();
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func previousTrack() {
        let js = """
        (function() {
            var btn = document.querySelector('.previous-button, tp-yt-paper-icon-button.previous-button, .ytp-prev-button');
            if (btn) { btn.click(); return; }
            var v = document.querySelector('video');
            if (v && v.currentTime > 3) { v.currentTime = 0; }
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func startStatePolling() {
        guard stateTimer == nil else { return }
        stateTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPlaybackState()
            }
        }
    }

    private func refreshPlaybackState() {
        guard hasLoadedOnce else { return }
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if let urlStr = webView.url?.absoluteString, !urlStr.isEmpty {
            currentURL = urlStr
        }
        let js = """
        (function() {
            var v = document.querySelector('video');
            var playing = !!(v && !v.paused && !v.ended && v.readyState > 2);
            var titleEl = document.querySelector('yt-formatted-string.title.style-scope.ytmusic-player-bar, h1.ytd-watch-metadata yt-formatted-string');
            var title = (titleEl && titleEl.textContent && titleEl.textContent.trim()) || document.title || '';
            title = title.replace(/\\s*-\\s*YouTube(\\s*Music)?$/i, '').trim();
            return { playing: playing, title: title };
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let dict = result as? [String: Any] else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let playing = dict["playing"] as? Bool {
                    self.isPlaying = playing
                }
                if let title = dict["title"] as? String, !title.isEmpty {
                    self.currentTitle = title
                }
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            self.isLoading = true
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.isLoading = false
            self.refreshPlaybackState()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.isLoading = false
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}

struct YouTubeWebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView {
        webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct YouTubeDashboardTabView: View {
    @ObservedObject var player: YouTubePlayerStore
    @State private var queryText: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Button { player.goBack() } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(!player.canGoBack)
                    .buttonStyle(.borderless)

                    Button { player.goForward() } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(!player.canGoForward)
                    .buttonStyle(.borderless)

                    Button { player.reload() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                }

                Picker("", selection: Binding(
                    get: { player.mode },
                    set: { player.switchMode($0) }
                )) {
                    ForEach(YouTubeMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Tìm bài hát hoặc dán link YouTube...", text: $queryText)
                        .textFieldStyle(.plain)
                        .onSubmit {
                            player.openQueryOrURL(queryText)
                        }
                    if !queryText.isEmpty {
                        Button {
                            queryText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )

                HStack(spacing: 6) {
                    Button { player.previousTrack() } label: {
                        Image(systemName: "backward.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button { player.nextTrack() } label: {
                        Image(systemName: "forward.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            ZStack(alignment: .top) {
                YouTubeWebViewRepresentable(webView: player.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if player.isLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
            }
        }
        .onAppear {
            player.ensureLoaded()
        }
    }
}
