use std::collections::HashSet;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::mpsc;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use base64::Engine as _;
use serde::de::DeserializeOwned;
use windows::core::PWSTR;
use windows::Win32::Foundation::{GlobalFree, HGLOBAL};
use windows::Win32::Networking::WinHttp::{
    WinHttpGetIEProxyConfigForCurrentUser, WINHTTP_CURRENT_USER_IE_PROXY_CONFIG,
};

use crate::diagnose;

const PROXY_ENV_VARS: &[&str] = &[
    "ALL_PROXY",
    "all_proxy",
    "HTTPS_PROXY",
    "https_proxy",
    "HTTP_PROXY",
    "http_proxy",
];

const MAX_CONNECT_HEADER_BYTES: usize = 16 * 1024;
const MAX_RESPONSE_HEADER_BYTES: usize = 64 * 1024;
const MAX_TRAILER_BYTES: usize = 16 * 1024;

/// Provider quota payloads and GitHub release metadata are normally well
/// below one MiB. Keep a generous fixed ceiling so a broken endpoint cannot
/// make this long-running desktop process allocate an unbounded JSON body.
pub const MAX_JSON_RESPONSE_BYTES: u64 = 4 * 1024 * 1024;

struct WindowsUserProxyConfig {
    auto_detect: bool,
    auto_config_url: Option<String>,
    proxy: Option<String>,
}

struct ProxySelection {
    proxy: Option<ureq::Proxy>,
    state_key: String,
    log_message: String,
}

/// Origin-form HTTPS failures. Status bodies are never retained: they can
/// contain account identifiers.
#[derive(Debug, PartialEq, Eq)]
pub enum OriginFormError {
    HttpStatus(u16),
    Transport(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct HttpsTarget {
    host: String,
    port: u16,
    path_and_query: String,
}

impl HttpsTarget {
    fn authority_for_connect(&self) -> String {
        if self.host.contains(':') {
            format!("[{}]:{}", self.host, self.port)
        } else {
            format!("{}:{}", self.host, self.port)
        }
    }

    fn host_header_value(&self) -> String {
        let formatted_host = if self.host.contains(':') {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        };
        if self.port == 443 {
            formatted_host
        } else {
            format!("{formatted_host}:{}", self.port)
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct HttpProxyConfig {
    host: String,
    port: u16,
    basic_auth_header: Option<String>,
}

/// Build the shared HTTPS client used by provider polling and self-updates.
///
/// Explicit proxy environment variables keep their existing precedence. When
/// none is usable, fall back to the current Windows user's static Internet
/// proxy so desktop apps work with the same local proxy as Codex/Claude.
pub fn build_agent(url: &str, timeout: Duration) -> Result<ureq::Agent, String> {
    build_agent_configured(url, timeout, None)
}

/// HTTPS client that never follows redirects.
///
/// Antigravity production quota calls must stay on the configured host.
/// [`build_agent`] keeps ureq's default redirect following for Claude, Codex,
/// Grok, and self-updates.
pub fn build_agent_without_redirects(url: &str, timeout: Duration) -> Result<ureq::Agent, String> {
    build_agent_configured(url, timeout, Some(0))
}

fn build_agent_configured(
    url: &str,
    timeout: Duration,
    redirects: Option<u32>,
) -> Result<ureq::Agent, String> {
    let tls = native_tls::TlsConnector::new().map_err(|error| error.to_string())?;
    let selection = proxy_selection(url);
    log_proxy_selection(&selection.state_key, &selection.log_message);

    let mut builder = ureq::AgentBuilder::new()
        .timeout(timeout)
        .tls_connector(std::sync::Arc::new(tls))
        // Proxy selection is handled here so Windows user settings can be the
        // fallback and the chosen source can be diagnosed without secrets.
        .try_proxy_from_env(false);
    if let Some(redirects) = redirects {
        builder = builder.redirects(redirects);
    }
    if let Some(proxy) = selection.proxy {
        builder = builder.proxy(proxy);
    }
    Ok(builder.build())
}

/// POST JSON over HTTPS using RFC 9112 origin-form (`POST /path HTTP/1.1`).
///
/// `ureq` 2.x sends absolute-form request lines through an HTTP CONNECT
/// tunnel. Cursor's HTTPS front end has been observed to reject that with
/// 403, so Cursor quota calls use this path instead. Redirects are not
/// followed, and the JSON body is bounded by [`MAX_JSON_RESPONSE_BYTES`].
pub fn post_json_origin_form(
    url: &str,
    headers: &[(&str, &str)],
    body: &str,
    timeout: Duration,
) -> Result<String, OriginFormError> {
    let target = parse_https_url(url)?;
    let request_bytes = build_origin_form_post_request(&target, headers, body.as_bytes())?;
    #[cfg(test)]
    if let Some(port) = test_origin_form_loopback_port() {
        return post_json_origin_form_loopback_for_test(port, &request_bytes, timeout);
    }
    let deadline = Instant::now() + timeout;
    let proxy = origin_form_proxy(url)?;

    let tcp_stream = match proxy {
        Some(proxy) => {
            let mut stream = DeadlineStream::new(
                connect_tcp_with_deadline(&proxy.host, proxy.port, deadline)?,
                deadline,
            );
            perform_http_connect(&mut stream, &target, &proxy)?;
            stream
        }
        None => DeadlineStream::new(
            connect_tcp_with_deadline(&target.host, target.port, deadline)?,
            deadline,
        ),
    };

    let tls = native_tls::TlsConnector::new()
        .map_err(|error| OriginFormError::Transport(format!("TLS init failed: {error}")))?;
    let mut tls_stream = tls
        .connect(&target.host, tcp_stream)
        .map_err(|error| OriginFormError::Transport(format!("TLS handshake failed: {error}")))?;

    tls_stream
        .write_all(&request_bytes)
        .and_then(|()| tls_stream.flush())
        .map_err(|error| {
            OriginFormError::Transport(format!("failed to send HTTPS request: {error}"))
        })?;

    read_http_response(tls_stream, MAX_JSON_RESPONSE_BYTES as usize, Some(deadline))
}

#[cfg(test)]
thread_local! {
    static TEST_ORIGIN_FORM_LOOPBACK: std::cell::Cell<Option<u16>> =
        const { std::cell::Cell::new(None) };
}

/// Direct the next origin-form posts on this thread to a loopback test server.
///
/// Production still builds the HTTPS origin-form request and still requires
/// the Cursor allowlist. The override only replaces the TLS connect so a
/// local server can observe the production send without relaxing allowlist
/// or origin-form request construction.
#[cfg(test)]
pub(crate) fn set_test_origin_form_loopback_port(port: Option<u16>) {
    TEST_ORIGIN_FORM_LOOPBACK.with(|slot| slot.set(port));
}

#[cfg(test)]
fn test_origin_form_loopback_port() -> Option<u16> {
    TEST_ORIGIN_FORM_LOOPBACK.with(std::cell::Cell::get)
}

#[cfg(test)]
fn post_json_origin_form_loopback_for_test(
    port: u16,
    request_bytes: &[u8],
    timeout: Duration,
) -> Result<String, OriginFormError> {
    let deadline = Instant::now() + timeout;
    let mut stream = DeadlineStream::new(
        connect_tcp_with_deadline("127.0.0.1", port, deadline)?,
        deadline,
    );
    stream
        .write_all(request_bytes)
        .and_then(|()| stream.flush())
        .map_err(|error| {
            OriginFormError::Transport(format!("failed to send HTTPS request: {error}"))
        })?;
    read_http_response(stream, MAX_JSON_RESPONSE_BYTES as usize, Some(deadline))
}

/// Read and deserialize a JSON response with a hard limit on the decoded body.
///
/// `Content-Length` is only an early rejection hint: proxies and chunked
/// responses can omit or misstate it, so the bounded read remains the source
/// of truth.
pub fn response_json_limited<T: DeserializeOwned>(
    response: ureq::Response,
    description: &str,
) -> Result<T, String> {
    response_json_limited_with(response, MAX_JSON_RESPONSE_BYTES, description)
}

/// Read and deserialize JSON, reporting parse failures without response values.
///
/// `serde_json` type errors include the mismatched string from the body.
/// Antigravity diagnostics must keep only the error category and position.
pub fn response_json_limited_redacted<T: DeserializeOwned>(
    response: ureq::Response,
    description: &str,
) -> Result<T, String> {
    let bytes = read_json_response_bytes(response, MAX_JSON_RESPONSE_BYTES, description)?;
    serde_json::from_slice(&bytes).map_err(|error| redacted_json_parse_error(description, &error))
}

fn response_json_limited_with<T: DeserializeOwned>(
    response: ureq::Response,
    max_bytes: u64,
    description: &str,
) -> Result<T, String> {
    let bytes = read_json_response_bytes(response, max_bytes, description)?;
    serde_json::from_slice(&bytes)
        .map_err(|error| format!("unable to parse {description}: {error}"))
}

fn read_json_response_bytes(
    response: ureq::Response,
    max_bytes: u64,
    description: &str,
) -> Result<Vec<u8>, String> {
    if response
        .header("Content-Length")
        .and_then(|value| value.trim().parse::<u64>().ok())
        .is_some_and(|length| length > max_bytes)
    {
        return Err(format!(
            "{description} exceeds the {} byte safety limit",
            max_bytes
        ));
    }

    let mut bytes = Vec::new();
    response
        .into_reader()
        .take(max_bytes.saturating_add(1))
        .read_to_end(&mut bytes)
        .map_err(|error| format!("unable to read {description}: {error}"))?;
    if bytes.len() as u64 > max_bytes {
        return Err(format!(
            "{description} exceeds the {} byte safety limit",
            max_bytes
        ));
    }
    Ok(bytes)
}

fn redacted_json_parse_error(description: &str, error: &serde_json::Error) -> String {
    let category = match error.classify() {
        serde_json::error::Category::Io => "io",
        serde_json::error::Category::Syntax => "syntax",
        serde_json::error::Category::Data => "data",
        serde_json::error::Category::Eof => "eof",
    };
    format!(
        "unable to parse {description}: {category} error at line {} column {}",
        error.line(),
        error.column()
    )
}

/// Transport diagnostics that omit ureq Display text.
///
/// `ureq` can put raw response-header bytes into a transport error message.
/// Callers that must not log those bytes should record only [`ureq::Error::kind`].
pub fn redacted_ureq_transport_error(error: &ureq::Error) -> String {
    format!("transport error kind={:?}", error.kind())
}

fn proxy_selection(url: &str) -> ProxySelection {
    if let Some((name, proxy)) = environment_proxy() {
        return ProxySelection {
            proxy: Some(proxy),
            state_key: format!("environment:{name}"),
            log_message: format!("network proxy source=environment variable={name}"),
        };
    }

    match windows_user_proxy_config() {
        Ok(config) => {
            if let Some(raw_proxy) = config.proxy.as_deref() {
                if let Some(server) = select_windows_proxy(raw_proxy, url) {
                    match ureq::Proxy::new(&server) {
                        Ok(proxy) => {
                            return ProxySelection {
                                proxy: Some(proxy),
                                state_key: "windows-user".to_string(),
                                log_message: "network proxy source=windows-user".to_string(),
                            };
                        }
                        Err(_) => {
                            return ProxySelection {
                                proxy: None,
                                state_key: "windows-user-invalid".to_string(),
                                log_message: "Windows user proxy has an unsupported format; using a direct connection"
                                    .to_string(),
                            };
                        }
                    }
                }
            }

            if config.auto_detect || config.auto_config_url.is_some() {
                return ProxySelection {
                    proxy: None,
                    state_key: "windows-auto-proxy".to_string(),
                    log_message: "Windows automatic proxy configuration detected but no static proxy was resolved; using a direct connection"
                        .to_string(),
                };
            }

            ProxySelection {
                proxy: None,
                state_key: "direct".to_string(),
                log_message: "network proxy source=direct".to_string(),
            }
        }
        Err(error) => ProxySelection {
            proxy: None,
            state_key: "windows-proxy-query-failed".to_string(),
            log_message: format!(
                "unable to read Windows user proxy settings; using a direct connection: {error}"
            ),
        },
    }
}

fn origin_form_proxy(url: &str) -> Result<Option<HttpProxyConfig>, OriginFormError> {
    if let Some((name, raw)) = environment_proxy_raw() {
        log_proxy_selection(
            &format!("environment:{name}"),
            &format!("network proxy source=environment variable={name}"),
        );
        return classify_origin_form_proxy(&raw).map(Some);
    }

    match windows_user_proxy_config() {
        Ok(config) => {
            if let Some(raw_proxy) = config.proxy.as_deref() {
                if let Some(server) = select_windows_proxy(raw_proxy, url) {
                    log_proxy_selection("windows-user", "network proxy source=windows-user");
                    return classify_origin_form_proxy(&server).map(Some);
                }
            }
            if config.auto_detect || config.auto_config_url.is_some() {
                log_proxy_selection(
                    "windows-auto-proxy",
                    "Windows automatic proxy configuration detected but no static proxy was resolved; using a direct connection",
                );
            } else {
                log_proxy_selection("direct", "network proxy source=direct");
            }
            Ok(None)
        }
        Err(error) => {
            log_proxy_selection(
                "windows-proxy-query-failed",
                &format!(
                    "unable to read Windows user proxy settings; using a direct connection: {error}"
                ),
            );
            Ok(None)
        }
    }
}

fn classify_origin_form_proxy(raw: &str) -> Result<HttpProxyConfig, OriginFormError> {
    if proxy_scheme(raw).is_some_and(|scheme| scheme.to_ascii_lowercase().starts_with("socks")) {
        return Err(OriginFormError::Transport(
            "unsupported proxy scheme for origin-form HTTPS tunnel".to_string(),
        ));
    }
    parse_http_proxy_url(raw)
}

fn proxy_scheme(raw: &str) -> Option<&str> {
    raw.split_once("://").map(|(scheme, _)| scheme)
}

fn environment_proxy() -> Option<(&'static str, ureq::Proxy)> {
    for &name in PROXY_ENV_VARS {
        let Ok(value) = std::env::var(name) else {
            continue;
        };
        let value = value.trim();
        if value.is_empty() {
            continue;
        }
        if let Ok(proxy) = ureq::Proxy::new(value) {
            return Some((name, proxy));
        }
        log_proxy_warning_once(
            &format!("invalid-environment:{name}"),
            &format!("ignored malformed proxy environment variable {name}"),
        );
    }
    None
}

fn environment_proxy_raw() -> Option<(&'static str, String)> {
    for &name in PROXY_ENV_VARS {
        let Ok(value) = std::env::var(name) else {
            continue;
        };
        let value = value.trim();
        if value.is_empty() {
            continue;
        }
        return Some((name, value.to_string()));
    }
    None
}

fn windows_user_proxy_config() -> Result<WindowsUserProxyConfig, String> {
    unsafe {
        let mut raw = WINHTTP_CURRENT_USER_IE_PROXY_CONFIG::default();
        WinHttpGetIEProxyConfigForCurrentUser(&mut raw)
            .map_err(|error| format!("WinHttpGetIEProxyConfigForCurrentUser failed: {error}"))?;

        let auto_config_url = take_global_wide_string(raw.lpszAutoConfigUrl);
        let proxy = take_global_wide_string(raw.lpszProxy);
        // The bypass list is not needed for Gengchou's external HTTPS
        // endpoints, but it is allocated by the same API and must be freed.
        let _proxy_bypass = take_global_wide_string(raw.lpszProxyBypass);
        Ok(WindowsUserProxyConfig {
            auto_detect: raw.fAutoDetect.as_bool(),
            auto_config_url,
            proxy,
        })
    }
}

unsafe fn take_global_wide_string(value: PWSTR) -> Option<String> {
    if value.0.is_null() {
        return None;
    }
    let result = value
        .to_string()
        .ok()
        .filter(|text| !text.trim().is_empty());
    // WinHttpGetIEProxyConfigForCurrentUser allocates these strings with
    // GlobalAlloc; the API contract requires the caller to release them.
    let _ = GlobalFree(HGLOBAL(value.0.cast()));
    result
}

fn select_windows_proxy(raw: &str, url: &str) -> Option<String> {
    let scheme = url
        .split_once("://")
        .map(|(scheme, _)| scheme)
        .unwrap_or("https");
    let mut generic = None;

    for entry in raw
        .split(';')
        .map(str::trim)
        .filter(|entry| !entry.is_empty())
    {
        if let Some((entry_scheme, server)) = entry.split_once('=') {
            if entry_scheme.trim().eq_ignore_ascii_case(scheme) {
                return normalize_windows_proxy(server);
            }
        } else if generic.is_none() {
            generic = normalize_windows_proxy(entry);
        }
    }

    generic
}

fn normalize_windows_proxy(value: &str) -> Option<String> {
    let mut value = value.trim();
    if value
        .get(..6)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("PROXY "))
    {
        value = value[6..].trim();
    }
    if value.is_empty() || value.eq_ignore_ascii_case("DIRECT") {
        None
    } else {
        Some(value.to_string())
    }
}

fn parse_https_url(url: &str) -> Result<HttpsTarget, OriginFormError> {
    if !url.is_ascii() {
        return Err(OriginFormError::Transport(
            "HTTPS URL contains non-ASCII characters".to_string(),
        ));
    }
    if url.bytes().any(|b| b <= 0x1F || b == 0x7F) {
        return Err(OriginFormError::Transport(
            "URL contains forbidden control characters".to_string(),
        ));
    }
    let rest = url
        .get(..8)
        .filter(|prefix| prefix.eq_ignore_ascii_case("https://"))
        .map(|_| &url[8..])
        .ok_or_else(|| {
            OriginFormError::Transport("only https:// URLs are supported".to_string())
        })?;

    let without_fragment = rest.split_once('#').map_or(rest, |(head, _)| head);
    let (authority, path_and_query) = match without_fragment.find(['/', '?']) {
        Some(idx) if without_fragment.as_bytes()[idx] == b'/' => (
            &without_fragment[..idx],
            without_fragment[idx..].to_string(),
        ),
        Some(idx) => (
            &without_fragment[..idx],
            format!("/{}", &without_fragment[idx..]),
        ),
        None => (without_fragment, "/".to_string()),
    };

    if authority.is_empty()
        || authority.contains('@')
        || authority.bytes().any(|b| b.is_ascii_whitespace())
    {
        return Err(OriginFormError::Transport(
            "invalid HTTPS URL authority".to_string(),
        ));
    }
    if !path_and_query.starts_with('/')
        || path_and_query
            .bytes()
            .any(|b| b <= 0x20 || b == 0x7F || b == b'\\')
    {
        return Err(OriginFormError::Transport(
            "HTTPS request path contains invalid characters".to_string(),
        ));
    }

    let (host, port) = split_host_port(authority, 443)?;
    Ok(HttpsTarget {
        host,
        port,
        path_and_query,
    })
}

fn parse_http_proxy_url(raw: &str) -> Result<HttpProxyConfig, OriginFormError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.bytes().any(|b| b <= 0x1F || b == 0x7F) {
        return Err(OriginFormError::Transport(
            "invalid HTTP proxy configuration".to_string(),
        ));
    }

    let after_scheme = if let Some((scheme, rest)) = trimmed.split_once("://") {
        if !scheme.eq_ignore_ascii_case("http") {
            return Err(OriginFormError::Transport(
                "unsupported proxy scheme for origin-form HTTPS tunnel".to_string(),
            ));
        }
        rest
    } else {
        trimmed
    };

    let authority = after_scheme
        .split_once(['/', '?', '#'])
        .map_or(after_scheme, |(head, _)| head);
    if authority.is_empty() {
        return Err(OriginFormError::Transport(
            "HTTP proxy authority is empty".to_string(),
        ));
    }

    let (userinfo, host_port) = match authority.rsplit_once('@') {
        Some((user, hp)) => (Some(user), hp),
        None => (None, authority),
    };
    let (host, port) = split_host_port(host_port, 80)?;
    let basic_auth_header = match userinfo {
        Some(info) => {
            let credentials = match info.split_once(':') {
                Some((user, pass)) => {
                    format!("{}:{}", percent_decode(user)?, percent_decode(pass)?)
                }
                None => format!("{}:", percent_decode(info)?),
            };
            let encoded = base64::engine::general_purpose::STANDARD.encode(credentials.as_bytes());
            Some(format!("Basic {encoded}"))
        }
        None => None,
    };

    Ok(HttpProxyConfig {
        host,
        port,
        basic_auth_header,
    })
}

fn split_host_port(authority: &str, default_port: u16) -> Result<(String, u16), OriginFormError> {
    if let Some(rest) = authority.strip_prefix('[') {
        let Some((ipv6, tail)) = rest.split_once(']') else {
            return Err(OriginFormError::Transport(
                "unterminated IPv6 host literal".to_string(),
            ));
        };
        if ipv6.is_empty() || !ipv6.contains(':') {
            return Err(OriginFormError::Transport("invalid IPv6 host".to_string()));
        }
        let port = if tail.is_empty() {
            default_port
        } else if let Some(port_str) = tail.strip_prefix(':') {
            parse_port(port_str)?
        } else {
            return Err(OriginFormError::Transport(
                "unexpected trailing characters after IPv6 host".to_string(),
            ));
        };
        return Ok((ipv6.to_string(), port));
    }

    let (host, port) = match authority.rsplit_once(':') {
        Some((host, port_str)) if !host.contains(':') => (host, parse_port(port_str)?),
        Some(_) => {
            return Err(OriginFormError::Transport(
                "IPv6 host must be enclosed in brackets".to_string(),
            ));
        }
        None => (authority, default_port),
    };
    if host.is_empty()
        || host
            .bytes()
            .any(|b| b <= 0x20 || b == 0x7F || b == b'/' || b == b'\\')
    {
        return Err(OriginFormError::Transport("invalid host name".to_string()));
    }
    Ok((host.to_string(), port))
}

fn parse_port(port_str: &str) -> Result<u16, OriginFormError> {
    let port = port_str
        .parse::<u16>()
        .map_err(|_| OriginFormError::Transport("invalid port number".to_string()))?;
    if port == 0 {
        return Err(OriginFormError::Transport(
            "port number must be non-zero".to_string(),
        ));
    }
    Ok(port)
}

fn percent_decode(input: &str) -> Result<String, OriginFormError> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err(OriginFormError::Transport(
                    "malformed percent-encoding in proxy credentials".to_string(),
                ));
            }
            let hi = from_hex_digit(bytes[i + 1]).ok_or_else(|| {
                OriginFormError::Transport(
                    "malformed percent-encoding in proxy credentials".to_string(),
                )
            })?;
            let lo = from_hex_digit(bytes[i + 2]).ok_or_else(|| {
                OriginFormError::Transport(
                    "malformed percent-encoding in proxy credentials".to_string(),
                )
            })?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).map_err(|_| {
        OriginFormError::Transport("proxy credentials are not valid UTF-8".to_string())
    })
}

fn from_hex_digit(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn is_valid_header_name(name: &str) -> bool {
    !name.is_empty()
        && name.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(
                    b,
                    b'!' | b'#'
                        | b'$'
                        | b'%'
                        | b'&'
                        | b'\''
                        | b'*'
                        | b'+'
                        | b'-'
                        | b'.'
                        | b'^'
                        | b'_'
                        | b'`'
                        | b'|'
                        | b'~'
                )
        })
}

fn is_valid_header_value(value: &str) -> bool {
    value
        .bytes()
        .all(|b| b == b'\t' || (0x20..=0x7E).contains(&b))
}

fn is_managed_request_header(name: &str) -> bool {
    name.eq_ignore_ascii_case("host")
        || name.eq_ignore_ascii_case("content-length")
        || name.eq_ignore_ascii_case("transfer-encoding")
        || name.eq_ignore_ascii_case("connection")
        || name.eq_ignore_ascii_case("accept-encoding")
}

fn build_origin_form_post_request(
    target: &HttpsTarget,
    headers: &[(&str, &str)],
    body: &[u8],
) -> Result<Vec<u8>, OriginFormError> {
    let mut request = String::with_capacity(256 + body.len());
    request.push_str("POST ");
    request.push_str(&target.path_and_query);
    request.push_str(" HTTP/1.1\r\n");
    request.push_str("Host: ");
    request.push_str(&target.host_header_value());
    request.push_str("\r\n");
    request.push_str(&format!("Content-Length: {}\r\n", body.len()));
    request.push_str("Connection: close\r\n");
    request.push_str("Accept-Encoding: identity\r\n");

    for &(name, value) in headers {
        if !is_valid_header_name(name) {
            return Err(OriginFormError::Transport(
                "HTTP request header name contains invalid characters".to_string(),
            ));
        }
        if is_managed_request_header(name) {
            return Err(OriginFormError::Transport(format!(
                "caller cannot override managed HTTP header {name}"
            )));
        }
        if !is_valid_header_value(value) {
            return Err(OriginFormError::Transport(
                "HTTP request header value contains invalid characters".to_string(),
            ));
        }
        request.push_str(name);
        request.push_str(": ");
        request.push_str(value);
        request.push_str("\r\n");
    }

    request.push_str("\r\n");
    let mut bytes = request.into_bytes();
    bytes.extend_from_slice(body);
    Ok(bytes)
}

fn build_connect_request(target: &HttpsTarget, proxy: &HttpProxyConfig) -> String {
    let authority = target.authority_for_connect();
    let mut req = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n");
    if let Some(auth) = proxy.basic_auth_header.as_deref() {
        req.push_str("Proxy-Authorization: ");
        req.push_str(auth);
        req.push_str("\r\n");
    }
    req.push_str("Proxy-Connection: Keep-Alive\r\n\r\n");
    req
}

fn remaining_timeout(deadline: Instant) -> Result<Duration, OriginFormError> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|duration| !duration.is_zero())
        .ok_or_else(|| OriginFormError::Transport("HTTPS request timed out".to_string()))
}

#[derive(Debug)]
struct DeadlineStream {
    inner: TcpStream,
    deadline: Instant,
}

impl DeadlineStream {
    fn new(inner: TcpStream, deadline: Instant) -> Self {
        Self { inner, deadline }
    }

    fn refresh(&self) -> io::Result<()> {
        let remaining = self
            .deadline
            .checked_duration_since(Instant::now())
            .filter(|duration| !duration.is_zero())
            .ok_or_else(|| io::Error::new(io::ErrorKind::TimedOut, "HTTPS request timed out"))?;
        self.inner.set_read_timeout(Some(remaining))?;
        self.inner.set_write_timeout(Some(remaining))?;
        Ok(())
    }
}

impl Read for DeadlineStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.refresh()?;
        self.inner.read(buf)
    }
}

impl Write for DeadlineStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.refresh()?;
        self.inner.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.refresh()?;
        self.inner.flush()
    }
}

fn resolve_socket_addrs_with_deadline(
    host: &str,
    port: u16,
    deadline: Instant,
) -> Result<Vec<std::net::SocketAddr>, OriginFormError> {
    let remaining = remaining_timeout(deadline)?;
    let host = host.to_string();
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let result = (host.as_str(), port)
            .to_socket_addrs()
            .map(|iter| iter.collect::<Vec<_>>());
        let _ = tx.send(result);
    });
    match rx.recv_timeout(remaining) {
        Ok(Ok(addrs)) => Ok(addrs),
        Ok(Err(error)) => Err(OriginFormError::Transport(format!(
            "DNS resolution failed: {error}"
        ))),
        Err(_) => Err(OriginFormError::Transport(
            "HTTPS request timed out".to_string(),
        )),
    }
}

fn connect_tcp_with_deadline(
    host: &str,
    port: u16,
    deadline: Instant,
) -> Result<TcpStream, OriginFormError> {
    let addrs = resolve_socket_addrs_with_deadline(host, port, deadline)?;
    if addrs.is_empty() {
        return Err(OriginFormError::Transport(
            "DNS resolution returned no addresses".to_string(),
        ));
    }

    let mut last_error = None;
    for addr in addrs {
        let remaining = remaining_timeout(deadline)?;
        match TcpStream::connect_timeout(&addr, remaining) {
            Ok(stream) => return Ok(stream),
            Err(error) => last_error = Some(error),
        }
    }
    Err(OriginFormError::Transport(format!(
        "TCP connect failed: {}",
        last_error
            .map(|error| error.to_string())
            .unwrap_or_else(|| "no reachable address".to_string())
    )))
}

fn perform_http_connect<S: Read + Write>(
    stream: &mut S,
    target: &HttpsTarget,
    proxy: &HttpProxyConfig,
) -> Result<(), OriginFormError> {
    let req = build_connect_request(target, proxy);
    stream
        .write_all(req.as_bytes())
        .and_then(|()| stream.flush())
        .map_err(|error| {
            OriginFormError::Transport(format!("failed to send HTTP proxy CONNECT: {error}"))
        })?;

    let mut header_bytes = Vec::with_capacity(256);
    let mut byte = [0u8; 1];
    loop {
        stream.read_exact(&mut byte).map_err(|error| {
            OriginFormError::Transport(format!(
                "failed to read HTTP proxy CONNECT response: {error}"
            ))
        })?;
        header_bytes.push(byte[0]);
        if header_bytes.ends_with(b"\r\n\r\n") {
            break;
        }
        if header_bytes.len() >= MAX_CONNECT_HEADER_BYTES {
            return Err(OriginFormError::Transport(
                "HTTP proxy CONNECT response header exceeded size limit".to_string(),
            ));
        }
    }

    let header_text = std::str::from_utf8(&header_bytes).map_err(|_| {
        OriginFormError::Transport("HTTP proxy CONNECT response is not valid UTF-8".to_string())
    })?;
    let status_line = header_text
        .split_once("\r\n")
        .map_or(header_text, |(line, _)| line);
    let status = parse_http_status_line(status_line).map_err(|_| {
        OriginFormError::Transport("malformed HTTP proxy CONNECT status line".to_string())
    })?;
    if status != 200 {
        return Err(OriginFormError::Transport(format!(
            "HTTP proxy CONNECT rejected tunnel with status {status}"
        )));
    }
    Ok(())
}

fn parse_http_status_line(line: &str) -> Result<u16, OriginFormError> {
    let rest = line
        .strip_prefix("HTTP/1.1 ")
        .or_else(|| line.strip_prefix("HTTP/1.0 "))
        .ok_or_else(|| {
            OriginFormError::Transport("unsupported or malformed HTTP status line".to_string())
        })?;
    if rest.len() < 3 || !rest.as_bytes()[..3].iter().all(u8::is_ascii_digit) {
        return Err(OriginFormError::Transport(
            "invalid HTTP status code".to_string(),
        ));
    }
    rest[..3]
        .parse::<u16>()
        .map_err(|_| OriginFormError::Transport("invalid HTTP status code".to_string()))
}

fn read_crlf_line_limited<R: BufRead>(
    reader: &mut R,
    max_bytes: usize,
    deadline: Option<Instant>,
) -> Result<String, OriginFormError> {
    let mut buf = Vec::new();
    loop {
        if let Some(deadline) = deadline {
            let _ = remaining_timeout(deadline)?;
        }
        let available = reader.fill_buf().map_err(|error| {
            OriginFormError::Transport(format!("failed to read HTTP response: {error}"))
        })?;
        if available.is_empty() {
            return Err(OriginFormError::Transport(
                "unexpected EOF while reading HTTP response line".to_string(),
            ));
        }
        if let Some(pos) = available.iter().position(|&b| b == b'\n') {
            if buf.len() + pos > max_bytes {
                return Err(OriginFormError::Transport(
                    "HTTP response header exceeded size limit".to_string(),
                ));
            }
            buf.extend_from_slice(&available[..pos]);
            reader.consume(pos + 1);
            break;
        }
        let take = available.len();
        if buf.len() + take > max_bytes {
            return Err(OriginFormError::Transport(
                "HTTP response header exceeded size limit".to_string(),
            ));
        }
        buf.extend_from_slice(available);
        reader.consume(take);
    }

    if buf.ends_with(b"\r") {
        buf.pop();
    } else {
        return Err(OriginFormError::Transport(
            "HTTP response line is not CRLF-terminated".to_string(),
        ));
    }
    String::from_utf8(buf).map_err(|_| {
        OriginFormError::Transport("HTTP response header is not valid UTF-8".to_string())
    })
}

fn read_http_response<R: Read>(
    stream: R,
    max_body_bytes: usize,
    deadline: Option<Instant>,
) -> Result<String, OriginFormError> {
    let mut reader = BufReader::new(stream);
    let mut header_budget = MAX_RESPONSE_HEADER_BYTES;
    let mut informational = 0usize;
    const MAX_INFORMATIONAL_RESPONSES: usize = 8;

    let (status, content_length, transfer_encodings, content_encoding) = loop {
        let status_line = read_crlf_line_limited(&mut reader, header_budget, deadline)?;
        header_budget = header_budget.saturating_sub(status_line.len() + 2);
        let status = parse_http_status_line(&status_line)?;
        if status == 101 {
            return Err(OriginFormError::Transport(
                "HTTP 101 Switching Protocols is not supported".to_string(),
            ));
        }

        let mut content_length: Option<usize> = None;
        let mut transfer_encodings: Vec<String> = Vec::new();
        let mut content_encoding: Option<String> = None;

        loop {
            if header_budget == 0 {
                return Err(OriginFormError::Transport(
                    "HTTP response headers exceeded size limit".to_string(),
                ));
            }
            let line = read_crlf_line_limited(&mut reader, header_budget, deadline)?;
            header_budget = header_budget.saturating_sub(line.len() + 2);
            if line.is_empty() {
                break;
            }
            let Some((name, value)) = line.split_once(':') else {
                return Err(OriginFormError::Transport(
                    "malformed HTTP response header".to_string(),
                ));
            };
            if name != name.trim() || !is_valid_header_name(name) {
                return Err(OriginFormError::Transport(
                    "malformed HTTP response header name".to_string(),
                ));
            }
            let value = value.trim();
            if name.eq_ignore_ascii_case("content-length") {
                let parsed = value.parse::<usize>().map_err(|_| {
                    OriginFormError::Transport("invalid Content-Length header".to_string())
                })?;
                if let Some(previous) = content_length {
                    if previous != parsed {
                        return Err(OriginFormError::Transport(
                            "conflicting Content-Length headers".to_string(),
                        ));
                    }
                } else {
                    content_length = Some(parsed);
                }
            } else if name.eq_ignore_ascii_case("transfer-encoding") {
                for token in value
                    .split(',')
                    .map(str::trim)
                    .filter(|token| !token.is_empty())
                {
                    transfer_encodings.push(token.to_ascii_lowercase());
                }
            } else if name.eq_ignore_ascii_case("content-encoding") {
                content_encoding = Some(value.to_ascii_lowercase());
            }
        }

        if (100..200).contains(&status) {
            informational += 1;
            if informational > MAX_INFORMATIONAL_RESPONSES {
                return Err(OriginFormError::Transport(
                    "too many HTTP informational responses".to_string(),
                ));
            }
            continue;
        }
        break (status, content_length, transfer_encodings, content_encoding);
    };

    if !(200..=599).contains(&status) {
        return Err(OriginFormError::Transport(
            "HTTP status code is outside 200..=599".to_string(),
        ));
    }
    if !(200..300).contains(&status) {
        return Err(OriginFormError::HttpStatus(status));
    }

    if let Some(encoding) = content_encoding.as_deref() {
        if !encoding.is_empty() && encoding != "identity" {
            return Err(OriginFormError::Transport(
                "unsupported Content-Encoding".to_string(),
            ));
        }
    }

    let body = if status == 204 || status == 304 {
        Vec::new()
    } else if !transfer_encodings.is_empty() {
        let Some(last) = transfer_encodings.last() else {
            unreachable!();
        };
        if last != "chunked"
            || transfer_encodings[..transfer_encodings.len() - 1]
                .iter()
                .any(|token| token != "identity")
        {
            return Err(OriginFormError::Transport(
                "unsupported Transfer-Encoding".to_string(),
            ));
        }
        read_chunked_body(&mut reader, max_body_bytes, deadline)?
    } else if let Some(len) = content_length {
        if len > max_body_bytes {
            return Err(OriginFormError::Transport(
                "HTTP response body exceeds size limit".to_string(),
            ));
        }
        let mut buf = vec![0u8; len];
        if let Some(deadline) = deadline {
            let _ = remaining_timeout(deadline)?;
        }
        reader.read_exact(&mut buf).map_err(|error| {
            OriginFormError::Transport(format!("truncated HTTP response body: {error}"))
        })?;
        buf
    } else {
        read_close_delimited_body(&mut reader, max_body_bytes, deadline)?
    };

    String::from_utf8(body).map_err(|_| {
        OriginFormError::Transport("HTTP response body is not valid UTF-8".to_string())
    })
}

fn read_chunked_body<R: BufRead>(
    reader: &mut R,
    max_body_bytes: usize,
    deadline: Option<Instant>,
) -> Result<Vec<u8>, OriginFormError> {
    let mut out = Vec::new();
    loop {
        let size_line = read_crlf_line_limited(reader, 1024, deadline)?;
        let size_hex = size_line
            .split_once(';')
            .map_or(size_line.as_str(), |(head, _)| head)
            .trim();
        if size_hex.is_empty() {
            return Err(OriginFormError::Transport(
                "empty chunk size in chunked response".to_string(),
            ));
        }
        let chunk_size = usize::from_str_radix(size_hex, 16).map_err(|_| {
            OriginFormError::Transport("invalid chunk size in chunked response".to_string())
        })?;

        if chunk_size == 0 {
            let mut trailer_budget = MAX_TRAILER_BYTES;
            loop {
                if trailer_budget == 0 {
                    return Err(OriginFormError::Transport(
                        "HTTP chunked trailers exceeded size limit".to_string(),
                    ));
                }
                let trailer_line = read_crlf_line_limited(reader, trailer_budget, deadline)?;
                trailer_budget = trailer_budget.saturating_sub(trailer_line.len() + 2);
                if trailer_line.is_empty() {
                    break;
                }
            }
            return Ok(out);
        }

        if out
            .len()
            .checked_add(chunk_size)
            .is_none_or(|total| total > max_body_bytes)
        {
            return Err(OriginFormError::Transport(
                "HTTP chunked response body exceeds size limit".to_string(),
            ));
        }

        let start = out.len();
        out.resize(start + chunk_size, 0);
        if let Some(deadline) = deadline {
            let _ = remaining_timeout(deadline)?;
        }
        reader.read_exact(&mut out[start..]).map_err(|error| {
            OriginFormError::Transport(format!("truncated chunked response body: {error}"))
        })?;

        let mut crlf = [0u8; 2];
        reader.read_exact(&mut crlf).map_err(|error| {
            OriginFormError::Transport(format!("missing CRLF after chunk data: {error}"))
        })?;
        if crlf != *b"\r\n" {
            return Err(OriginFormError::Transport(
                "invalid chunk terminator in chunked response".to_string(),
            ));
        }
    }
}

fn read_close_delimited_body<R: Read>(
    reader: &mut R,
    max_body_bytes: usize,
    deadline: Option<Instant>,
) -> Result<Vec<u8>, OriginFormError> {
    let mut out = Vec::new();
    let mut buf = [0u8; 8192];
    loop {
        if let Some(deadline) = deadline {
            let _ = remaining_timeout(deadline)?;
        }
        let read = reader.read(&mut buf).map_err(|error| {
            OriginFormError::Transport(format!("failed to read HTTP response body: {error}"))
        })?;
        if read == 0 {
            return Ok(out);
        }
        if out.len() + read > max_body_bytes {
            return Err(OriginFormError::Transport(
                "HTTP response body exceeds size limit".to_string(),
            ));
        }
        out.extend_from_slice(&buf[..read]);
    }
}

fn log_proxy_selection(state_key: &str, message: &str) {
    static LAST_PROXY_STATE: OnceLock<Mutex<Option<String>>> = OnceLock::new();
    let state = LAST_PROXY_STATE.get_or_init(|| Mutex::new(None));
    let mut last = match state.lock() {
        Ok(last) => last,
        Err(poisoned) => poisoned.into_inner(),
    };
    if last.as_deref() == Some(state_key) {
        return;
    }
    *last = Some(state_key.to_string());
    diagnose::log(message);
}

fn log_proxy_warning_once(key: &str, message: &str) {
    static LOGGED_PROXY_WARNINGS: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    let warnings = LOGGED_PROXY_WARNINGS.get_or_init(|| Mutex::new(HashSet::new()));
    let mut warnings = match warnings.lock() {
        Ok(warnings) => warnings,
        Err(poisoned) => poisoned.into_inner(),
    };
    if warnings.insert(key.to_string()) {
        diagnose::log(message);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Debug, Deserialize, PartialEq, Eq)]
    struct TestPayload {
        ok: bool,
    }

    fn response(body: &str) -> ureq::Response {
        ureq::Response::new(200, "OK", body).expect("synthetic response")
    }

    #[test]
    fn selects_generic_windows_proxy() {
        assert_eq!(
            select_windows_proxy("127.0.0.1:7897", "https://chatgpt.com/test"),
            Some("127.0.0.1:7897".to_string())
        );
    }

    #[test]
    fn selects_proxy_matching_request_scheme() {
        let raw = "http=127.0.0.1:8080;https=127.0.0.1:7897;socks=127.0.0.1:1080";
        assert_eq!(
            select_windows_proxy(raw, "https://chatgpt.com/test"),
            Some("127.0.0.1:7897".to_string())
        );
        assert_eq!(
            select_windows_proxy(raw, "http://example.com/test"),
            Some("127.0.0.1:8080".to_string())
        );
    }

    #[test]
    fn does_not_apply_another_protocols_proxy() {
        assert_eq!(
            select_windows_proxy("http=127.0.0.1:8080", "https://chatgpt.com/test"),
            None
        );
    }

    #[test]
    fn accepts_winhttp_proxy_prefix_and_rejects_direct() {
        assert_eq!(
            normalize_windows_proxy("PROXY 127.0.0.1:7897"),
            Some("127.0.0.1:7897".to_string())
        );
        assert_eq!(normalize_windows_proxy("DIRECT"), None);
    }

    #[test]
    fn bounded_json_accepts_a_body_at_the_exact_limit() {
        let body = r#"{"ok":true}"#;
        assert_eq!(
            response_json_limited_with::<TestPayload>(
                response(body),
                body.len() as u64,
                "test response",
            )
            .expect("body at the limit"),
            TestPayload { ok: true }
        );
    }

    #[test]
    fn bounded_json_rejects_a_body_one_byte_over_the_limit() {
        let body = r#"{"ok":true}"#;
        let error = response_json_limited_with::<TestPayload>(
            response(body),
            body.len() as u64 - 1,
            "test response",
        )
        .expect_err("oversized response");
        assert!(error.contains("exceeds"));
    }

    #[test]
    fn bounded_json_rejects_an_oversized_declared_length_before_parsing() {
        let raw = "HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n{\"ok\":true}";
        let response: ureq::Response = raw.parse().expect("synthetic response with header");
        let error = response_json_limited_with::<TestPayload>(response, 12, "test response")
            .expect_err("oversized declared length");
        assert!(error.contains("exceeds"));
    }

    #[test]
    fn origin_form_post_request_never_emits_absolute_uri() {
        let target = parse_https_url(
            "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage",
        )
        .expect("parse https url");
        let raw = build_origin_form_post_request(
            &target,
            &[
                ("Authorization", "Bearer test-token"),
                ("Content-Type", "application/json"),
                ("Connect-Protocol-Version", "1"),
            ],
            b"{}",
        )
        .expect("build request");
        let text = String::from_utf8(raw).expect("utf-8 request");
        let (first_line, _) = text.split_once("\r\n").expect("request line");
        assert_eq!(
            first_line,
            "POST /aiserver.v1.DashboardService/GetCurrentPeriodUsage HTTP/1.1"
        );
        assert!(!first_line.contains("https://"));
        assert!(!first_line.contains("api2.cursor.sh"));
        assert!(text.contains("\r\nHost: api2.cursor.sh\r\n"));
        assert!(text.ends_with("\r\n\r\n{}"));
    }

    #[test]
    fn origin_form_rejects_header_injection_and_invalid_urls() {
        assert!(parse_https_url("http://api2.cursor.sh/path").is_err());
        assert!(parse_https_url("https://user:pass@api2.cursor.sh/path").is_err());
        let target = parse_https_url("https://api2.cursor.sh/test").unwrap();
        assert!(
            build_origin_form_post_request(&target, &[("Host", "evil.example")], b"{}").is_err()
        );
        assert!(
            build_origin_form_post_request(&target, &[("X-Test", "ok\r\nEvil: 1")], b"{}").is_err()
        );
    }

    #[test]
    fn origin_form_proxy_rejects_socks() {
        assert!(classify_origin_form_proxy("socks5://127.0.0.1:1080").is_err());
        let proxy = classify_origin_form_proxy("http://127.0.0.1:7897").expect("http proxy");
        assert_eq!(proxy.host, "127.0.0.1");
        assert_eq!(proxy.port, 7897);
    }

    #[test]
    fn redacted_json_parse_error_omits_mismatched_field_values() {
        const SYNTHETIC_VALUE: &str = "synthetic-quota-field-9f3a";
        let body = format!(r#"{{"ok":"{SYNTHETIC_VALUE}"}}"#);
        let unredacted = response_json_limited_with::<TestPayload>(
            response(&body),
            body.len() as u64,
            "test response",
        )
        .expect_err("type mismatch");
        assert!(
            unredacted.contains(SYNTHETIC_VALUE),
            "shared parser still reports serde detail for Claude/Codex"
        );

        let redacted = response_json_limited_redacted::<TestPayload>(
            response(&body),
            "Antigravity test response",
        )
        .expect_err("type mismatch");
        assert!(
            !redacted.contains(SYNTHETIC_VALUE),
            "redacted diagnostic leaked a response field value: {redacted}"
        );
        assert!(redacted.contains("data error"));
        assert!(redacted.contains("line "));
        assert!(redacted.contains("column "));
    }

    #[test]
    fn redacted_ureq_transport_error_omits_response_header_bytes() {
        const SYNTHETIC_HEADER: &str = "synthetic-header-bytes-9f3a";
        let listener =
            std::net::TcpListener::bind("127.0.0.1:0").expect("bind malformed header server");
        let port = listener.local_addr().expect("malformed header port").port();
        let thread = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept malformed header client");
            let mut reader = BufReader::new(stream.try_clone().expect("clone stream"));
            let mut request_line = String::new();
            let _ = reader.read_line(&mut request_line);
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).is_err() {
                    break;
                }
                if line == "\r\n" || line == "\n" || line.is_empty() {
                    break;
                }
            }
            let response = format!("HTTP/1.1 200 OK\r\nX-Synthetic: {SYNTHETIC_HEADER}");
            let _ = stream.write_all(response.as_bytes());
            let _ = stream.flush();
        });

        let url = format!("http://127.0.0.1:{port}/quota");
        let error = ureq::AgentBuilder::new()
            .timeout(Duration::from_secs(5))
            .try_proxy_from_env(false)
            .redirects(0)
            .build()
            .get(&url)
            .call()
            .expect_err("unterminated response header");
        let _ = thread.join();

        let raw = error.to_string();
        let header_line = format!("X-Synthetic: {SYNTHETIC_HEADER}");
        let leaked_bytes = format!("{:?}", header_line.as_bytes());
        assert!(
            raw.contains(SYNTHETIC_HEADER) || raw.contains(&leaked_bytes),
            "control path must observe ureq embedding header bytes: {raw}"
        );
        let redacted = redacted_ureq_transport_error(&error);
        assert!(
            !redacted.contains(SYNTHETIC_HEADER) && !redacted.contains(&leaked_bytes),
            "redacted transport diagnostic leaked header bytes: {redacted}"
        );
        assert!(redacted.contains("transport error kind="));
    }

    struct LocalRedirectServer {
        port: u16,
        hits: std::sync::Arc<std::sync::Mutex<Vec<String>>>,
        stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
        thread: Option<std::thread::JoinHandle<()>>,
    }

    impl LocalRedirectServer {
        fn start() -> Self {
            let listener =
                std::net::TcpListener::bind("127.0.0.1:0").expect("bind local redirect server");
            listener
                .set_nonblocking(true)
                .expect("nonblocking local redirect server");
            let port = listener.local_addr().expect("local redirect port").port();
            let hits = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
            let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            let thread_hits = hits.clone();
            let thread_stop = stop.clone();
            let thread = std::thread::spawn(move || {
                while !thread_stop.load(std::sync::atomic::Ordering::SeqCst) {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            let _ = handle_redirect_client(stream, port, &thread_hits);
                        }
                        Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                            std::thread::sleep(Duration::from_millis(10));
                        }
                        Err(_) => break,
                    }
                }
            });
            Self {
                port,
                hits,
                stop,
                thread: Some(thread),
            }
        }

        fn url(&self, path: &str) -> String {
            format!("http://127.0.0.1:{}{path}", self.port)
        }

        fn recorded_paths(&self) -> Vec<String> {
            self.hits.lock().expect("redirect hits").clone()
        }
    }

    impl Drop for LocalRedirectServer {
        fn drop(&mut self) {
            self.stop.store(true, std::sync::atomic::Ordering::SeqCst);
            let _ = std::net::TcpStream::connect(("127.0.0.1", self.port));
            if let Some(thread) = self.thread.take() {
                let _ = thread.join();
            }
        }
    }

    fn handle_redirect_client(
        mut stream: std::net::TcpStream,
        port: u16,
        hits: &std::sync::Mutex<Vec<String>>,
    ) -> io::Result<()> {
        stream.set_read_timeout(Some(Duration::from_secs(2)))?;
        stream.set_write_timeout(Some(Duration::from_secs(2)))?;
        let mut reader = BufReader::new(stream.try_clone()?);
        let mut request_line = String::new();
        reader.read_line(&mut request_line)?;
        let path = request_line
            .split_whitespace()
            .nth(1)
            .unwrap_or("/")
            .to_string();
        let mut content_length = 0usize;
        loop {
            let mut line = String::new();
            reader.read_line(&mut line)?;
            if line == "\r\n" || line == "\n" || line.is_empty() {
                break;
            }
            if let Some((name, value)) = line.split_once(':') {
                if name.eq_ignore_ascii_case("content-length") {
                    content_length = value.trim().parse().unwrap_or(0);
                }
            }
        }
        if content_length > 0 {
            let mut body = vec![0u8; content_length];
            reader.read_exact(&mut body)?;
        }
        hits.lock().expect("redirect hits").push(path.clone());

        let response = if path == "/redirect-target" {
            "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}"
                .to_string()
        } else {
            format!(
                "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{port}/redirect-target\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            )
        };
        stream.write_all(response.as_bytes())?;
        stream.flush()
    }

    fn local_http_agent(redirects: Option<u32>) -> ureq::Agent {
        let mut builder = ureq::AgentBuilder::new()
            .timeout(Duration::from_secs(5))
            .try_proxy_from_env(false);
        if let Some(redirects) = redirects {
            builder = builder.redirects(redirects);
        }
        builder.build()
    }

    #[test]
    fn default_agent_follows_http_redirects() {
        let server = LocalRedirectServer::start();
        let start = server.url("/start");
        let agent = build_agent(&start, Duration::from_secs(5)).expect("default agent");
        assert!(
            format!("{agent:?}").contains("redirects: 5"),
            "shared agent must keep ureq's default redirect count"
        );
        let response = local_http_agent(None)
            .get(&start)
            .call()
            .expect("default client follows redirect");
        assert_eq!(response.status(), 200);
        let paths = server.recorded_paths();
        assert!(
            paths.iter().any(|path| path == "/redirect-target"),
            "control request must reach the redirect target: {paths:?}"
        );
    }

    #[test]
    fn agent_without_redirects_does_not_issue_a_second_request() {
        let server = LocalRedirectServer::start();
        let start = server.url("/start");
        let agent = build_agent_without_redirects(&start, Duration::from_secs(5))
            .expect("no-redirect agent");
        assert!(
            format!("{agent:?}").contains("redirects: 0"),
            "Antigravity agent must disable redirects"
        );
        let response = local_http_agent(Some(0))
            .get(&start)
            .call()
            .expect("3xx is returned when redirects are disabled");
        assert_eq!(response.status(), 302);
        let paths = server.recorded_paths();
        assert_eq!(paths, vec!["/start".to_string()]);
        assert!(!paths.iter().any(|path| path == "/redirect-target"));
    }
}
