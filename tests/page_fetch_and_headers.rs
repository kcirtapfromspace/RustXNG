//! `server.page_fetch` and `server.default_http_headers`: an instance can
//! serve search without fetching pages for callers, and every response
//! carries the configured headers. Nothing leaves the test process.

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use axum::Router;
use axum::body::Body;
use axum::http::{HeaderMap, Method, Request, StatusCode, header};
use axum::routing::get;
use http_body_util::BodyExt;
use tower::ServiceExt;

use rustxng::aggregator::Searcher;
use rustxng::fetch::PageReader;
use rustxng::settings::{EngineConfig, Settings};
use rustxng::web::{AppState, router};

/// The routes that fetch a page a caller names, each with a request the
/// mounted route answers with something other than 404. The URLs are
/// loopback, which the fetcher refuses before connecting, and the one engine
/// points at a closed loopback port: nothing leaves the machine.
const PAGE_FETCH_REQUESTS: [(&str, &str); 6] = [
    ("GET", "/scrape?url=http://127.0.0.1/"),
    ("POST", "/scrape"),
    ("GET", "/crawl?url=http://127.0.0.1/"),
    ("GET", "/map?url=http://127.0.0.1/"),
    ("GET", "/extract?url=http://127.0.0.1/"),
    ("GET", "/research?q=rust"),
];

fn settings() -> Settings {
    let mut settings = Settings::defaults();
    settings.search.wikipedia_index_path = String::new();
    settings.search.local_index_path = String::new();
    let mut engine = EngineConfig::new("mwmbl", "mwmbl", "mwm", &["general"]);
    engine.base_url = Some("http://127.0.0.1:1".to_string());
    engine.timeout = Some(1.0);
    settings.engines = vec![engine];
    settings.search.autocomplete = "none".to_string();
    settings.search.timeout_limit = 1.0;
    settings.server.secret_key = "test".to_string();
    settings
}

fn app(settings: Settings) -> Router {
    router(AppState::new(Searcher::new(settings).expect("searcher")))
}

async fn send(app: &Router, method: &str, uri: &str) -> (StatusCode, HeaderMap, String) {
    let method = Method::from_bytes(method.as_bytes()).unwrap();
    let mut request = Request::builder().method(method.clone()).uri(uri);
    let body = if method == Method::POST {
        request = request.header(header::CONTENT_TYPE, "application/json");
        Body::from(r#"{"urls":["http://127.0.0.1/"]}"#)
    } else {
        Body::empty()
    };
    let response = app
        .clone()
        .oneshot(request.body(body).unwrap())
        .await
        .unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, headers, String::from_utf8_lossy(&bytes).to_string())
}

#[tokio::test]
async fn page_fetch_routes_are_mounted_by_default() {
    let app = app(settings());
    for (method, uri) in PAGE_FETCH_REQUESTS {
        let (status, _, _) = send(&app, method, uri).await;
        assert_ne!(status, StatusCode::NOT_FOUND, "{method} {uri}");
    }
}

#[tokio::test]
async fn page_fetch_off_unmounts_every_page_fetch_route() {
    let mut settings = settings();
    settings.server.page_fetch = false;
    let app = app(settings);
    for (method, uri) in PAGE_FETCH_REQUESTS {
        let (status, _, _) = send(&app, method, uri).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{method} {uri}");
    }
    // Search itself keeps working.
    let (status, _, _) = send(&app, "GET", "/").await;
    assert_eq!(status, StatusCode::OK);
    let (status, _, _) = send(&app, "GET", "/healthz").await;
    assert_eq!(status, StatusCode::OK);
}

/// A fake mwmbl API whose one result points at a page on the same server,
/// and a counter of how often that page was fetched.
async fn start_fixture() -> (SocketAddr, Arc<AtomicUsize>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let url = format!("http://example.com:{}/article", address.port());
    let fetches = Arc::new(AtomicUsize::new(0));
    let counter = fetches.clone();
    let upstream = Router::new()
        .route("/robots.txt", get(|| async { "User-agent: *\nAllow: /\n" }))
        .route(
            "/api/v1/search/",
            get(move || async move {
                axum::Json(serde_json::json!([{
                    "url": url,
                    "title": [{"value": "Article"}],
                    "extract": [{"value": "Article text."}]
                }]))
            }),
        )
        .route(
            "/article",
            get(move || {
                counter.fetch_add(1, Ordering::SeqCst);
                async {
                    (
                        [(header::CONTENT_TYPE, "text/html")],
                        "<article>Body.</article>",
                    )
                }
            }),
        );
    tokio::spawn(async move { axum::serve(listener, upstream).await.unwrap() });
    (address, fetches)
}

async fn raw_content_search(page_fetch: bool) -> (serde_json::Value, usize) {
    let (address, fetches) = start_fixture().await;
    let mut settings = settings();
    settings.engines[0].base_url = Some(format!("http://{address}/api/v1"));
    settings.server.page_fetch = page_fetch;
    let mut searcher = Searcher::new(settings).unwrap();
    searcher.page_reader = PageReader::new(
        &searcher.settings.outgoing,
        &[("example.com".into(), address)],
    )
    .unwrap();
    let app = router(AppState::new(searcher));
    let (status, _, body) = send(
        &app,
        "GET",
        "/search?q=article&format=json&full=1&include_raw_content=1",
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let json: serde_json::Value = serde_json::from_str(&body).unwrap();
    (json, fetches.load(Ordering::SeqCst))
}

#[tokio::test]
async fn raw_content_is_fetched_when_page_fetch_is_on() {
    // The control for the test below: the fixture does count a fetch.
    let (json, fetches) = raw_content_search(true).await;
    assert_eq!(json["results"][0]["raw_content_status"], "ok", "{json}");
    assert_eq!(fetches, 1);
}

#[tokio::test]
async fn raw_content_is_not_fetched_when_page_fetch_is_off() {
    let (json, fetches) = raw_content_search(false).await;
    let result = &json["results"][0];
    assert_eq!(
        result["url"].as_str().map(|url| url.ends_with("/article")),
        Some(true)
    );
    assert_eq!(result["raw_content_status"], "not_requested", "{json}");
    assert!(
        result["raw_content_error"]
            .as_str()
            .is_some_and(|error| error.contains("server.page_fetch")),
        "{json}"
    );
    assert!(
        result
            .get("raw_content")
            .is_none_or(|value| value.is_null()),
        "{json}"
    );
    assert_eq!(fetches, 0);
}

#[tokio::test]
async fn upstream_default_headers_are_on_every_response() {
    let app = app(settings());
    for (method, uri) in [
        ("GET", "/"),
        ("GET", "/search?q=rust&format=json"),
        ("GET", "/healthz"),
        ("GET", "/no-such-page"),
    ] {
        let (_, headers, _) = send(&app, method, uri).await;
        for (name, value) in [
            ("x-content-type-options", "nosniff"),
            ("x-download-options", "noopen"),
            ("x-robots-tag", "noindex, nofollow"),
            ("referrer-policy", "no-referrer"),
        ] {
            assert_eq!(
                headers.get(name).and_then(|value| value.to_str().ok()),
                Some(value),
                "{name} on {method} {uri}"
            );
        }
    }
}

#[tokio::test]
async fn a_settings_file_extends_replaces_and_removes_default_headers() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("settings.toml");
    std::fs::write(
        &path,
        r#"[server.default_http_headers]
Content-Security-Policy = "default-src 'self'; frame-ancestors 'none'"
X-Frame-Options = "DENY"
Referrer-Policy = "same-origin"
X-Download-Options = ""
"#,
    )
    .unwrap();
    let mut settings = Settings::load(Some(&path)).unwrap();
    settings.validate().unwrap();
    settings.search.wikipedia_index_path = String::new();
    settings.search.local_index_path = String::new();
    let app = app(settings);
    let (status, headers, _) = send(&app, "GET", "/").await;
    assert_eq!(status, StatusCode::OK);
    let header = |name: &str| {
        headers
            .get(name)
            .and_then(|value| value.to_str().ok())
            .map(str::to_string)
    };
    assert_eq!(
        header("content-security-policy").as_deref(),
        Some("default-src 'self'; frame-ancestors 'none'")
    );
    assert_eq!(header("x-frame-options").as_deref(), Some("DENY"));
    assert_eq!(header("referrer-policy").as_deref(), Some("same-origin"));
    assert_eq!(header("x-download-options"), None);
    // Shipped defaults the file did not mention are kept.
    assert_eq!(header("x-content-type-options").as_deref(), Some("nosniff"));
    assert_eq!(headers.get_all("referrer-policy").iter().count(), 1);
}

#[tokio::test]
async fn a_handler_header_wins_over_a_default() {
    // The fallback page sets its own Content-Type; a default must not replace it.
    let mut settings = settings();
    settings
        .server
        .default_http_headers
        .insert("Content-Type".into(), "application/x-default".into());
    let app = app(settings);
    let (_, headers, _) = send(&app, "GET", "/healthz").await;
    let content_type = headers.get(header::CONTENT_TYPE).unwrap().to_str().unwrap();
    assert_ne!(content_type, "application/x-default");
}

#[test]
fn bad_default_headers_fail_validation() {
    for (name, value) in [
        ("Bad Header", "x"),
        ("X-Ok", "line\nbreak"),
        ("referrer-policy", "same-origin"),
    ] {
        let mut settings = Settings::defaults();
        settings
            .server
            .default_http_headers
            .insert(name.into(), value.into());
        let error = settings.validate().expect_err(name).to_string();
        assert!(error.contains("server.default_http_headers"), "{error}");
    }
}
