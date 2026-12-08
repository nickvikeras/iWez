//! The `open_url` user var (DESIGN §4.9). A program on a host asks one attached client to open a
//! URL in that client's browser by setting its pane's `open_url` user var (OSC 1337 SetUserVar)
//! to `"<client hostname>\t<url>"` or `"<client hostname>\t<url>\t<ports>"`; the mux delivers the
//! value already base64-decoded. Every attached client receives it (F4), and a client acts only
//! when the hostname is exactly its own `SetClientId` hostname (§4.3). An empty hostname means the
//! host could not list its clients: that case belongs to the desktop GUI, so this client ignores
//! it. Any output in a pane can set a user var (`cat` of a hostile file), so only `https://` URLs
//! are opened.
//!
//! `<ports>` lists the loopback TCP ports the program that asked is listening on (its login
//! callback), comma-separated, possibly empty: those are the ports to forward while the login is
//! shown. When it is absent or lists no usable port, the URL's loopback `redirect_uri` port is
//! forwarded instead.
//!
//! The hosts' sender changes on its own schedule, and the app only when it is reinstalled, so the
//! parser is lenient: every value that is not exactly `<this client's hostname>\t<https URL>`,
//! optionally followed by `\t<ports>`, is ignored silently, with no warning. That covers a bare URL
//! with no tab (an older sender; the desktop opens those), a ports field with anything but digits
//! and commas, a fourth field, any other shape, and non-https URLs.

/// The user var's name.
pub const OPEN_URL_VAR: &str = "open_url";

/// A URL this client opens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UrlToOpen {
    pub url: String,
    /// The loopback ports on the host to forward while the login is shown, in the order the
    /// value lists them, without repeats; empty: none.
    pub callback_ports: Vec<u16>,
}

/// The URL `value` (the decoded user var) asks the client whose `SetClientId` hostname is
/// `client_hostname` to open, or None: ignore it. The value is two or three tab-separated fields.
/// The hostname (the first) must equal `client_hostname` byte for byte; the URL (the second) must
/// be `https://` followed by at least one character, with no whitespace or control character
/// anywhere; the ports (the optional third) must be only digits and commas.
pub fn decide(value: &str, client_hostname: &str) -> Option<UrlToOpen> {
    let mut fields = value.split('\t');
    let (Some(target), Some(url)) = (fields.next(), fields.next()) else {
        return None;
    };
    let ports = fields.next();
    if fields.next().is_some() {
        return None;
    }
    if target.is_empty() || target != client_hostname {
        return None;
    }
    let https = url
        .strip_prefix("https://")
        .is_some_and(|rest| !rest.is_empty());
    if !https || url.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let listed = match ports {
        Some(field) => listed_ports(field)?,
        None => Vec::new(),
    };
    let callback_ports = if listed.is_empty() {
        loopback_redirect_port(url).into_iter().collect()
    } else {
        listed
    };
    Some(UrlToOpen {
        url: url.to_owned(),
        callback_ports,
    })
}

/// The ports field: comma-separated decimal ports, or None when it holds anything but digits and
/// commas. Empty entries, ports outside 1–65535 and repeats are dropped.
fn listed_ports(field: &str) -> Option<Vec<u16>> {
    if !field.bytes().all(|b| b.is_ascii_digit() || b == b',') {
        return None;
    }
    let mut ports = Vec::new();
    for entry in field.split(',') {
        if let Ok(port @ 1..) = entry.parse::<u16>() {
            if !ports.contains(&port) {
                ports.push(port);
            }
        }
    }
    Some(ports)
}

/// The port of the loopback OAuth redirect `url` names, as the desktop's
/// `bin/wezterm-open-remote-url` finds it: the first `redirect_uri=http://127.0.0.1:PORT` or
/// `redirect_uri=http://localhost:PORT` in `url` after one round of percent-decoding, so an encoded
/// `redirect_uri=http%3A%2F%2F…` matches too. PORT is the run of digits after the colon and must be
/// 1–65535.
pub fn loopback_redirect_port(url: &str) -> Option<u16> {
    const KEY: &str = "redirect_uri=http://";
    let decoded = percent_decode(url);
    let mut rest = decoded.as_str();
    while let Some(at) = rest.find(KEY) {
        rest = &rest[at + KEY.len()..];
        for host in ["127.0.0.1", "localhost"] {
            let Some(after) = rest.strip_prefix(host).and_then(|r| r.strip_prefix(':')) else {
                continue;
            };
            let digits = after
                .find(|c: char| !c.is_ascii_digit())
                .map_or(after, |end| &after[..end]);
            if let Ok(port @ 1..) = digits.parse::<u16>() {
                return Some(port);
            }
        }
    }
    None
}

/// `%XX` (two hex digits, either case) becomes that byte; anything else stays as it is. Bytes that
/// do not form UTF-8 become U+FFFD.
fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let hex = |b: u8| (b as char).to_digit(16);
        match (
            bytes[i],
            bytes.get(i + 1).copied().and_then(hex),
            bytes.get(i + 2).copied().and_then(hex),
        ) {
            (b'%', Some(high), Some(low)) => {
                out.push((high * 16 + low) as u8);
                i += 3;
            }
            (b, _, _) => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    const ME: &str = "iWez (iPhone)";

    fn open(url: &str, callback_ports: &[u16]) -> Option<UrlToOpen> {
        Some(UrlToOpen {
            url: url.to_owned(),
            callback_ports: callback_ports.to_vec(),
        })
    }

    #[test]
    fn opens_an_https_url_that_names_this_client_exactly() {
        assert_eq!(
            decide("iWez (iPhone)\thttps://example.com/", ME),
            open("https://example.com/", &[])
        );
    }

    #[test]
    fn ignores_values_that_name_another_client_or_none() {
        for value in [
            "Other-Mac\thttps://example.com/",
            // Empty: the host could not list its clients, which the desktop GUI handles.
            "\thttps://example.com/",
            "iwez (iphone)\thttps://example.com/",
            "iWez (iPhone) \thttps://example.com/",
            "iWez\thttps://example.com/",
            "iWez (iPhone) (via proxy pid 12)\thttps://example.com/",
        ] {
            assert_eq!(decide(value, ME), None, "{value:?}");
        }
    }

    #[test]
    fn ignores_a_bare_url_from_an_older_sender() {
        // No tab, so no hostname: the desktop opens those.
        for value in [
            "https://example.com/",
            "https://login.example.com/authorize?redirect_uri=http://127.0.0.1:17846/callback",
            "iWez (iPhone) https://example.com/",
        ] {
            assert_eq!(decide(value, ME), None, "{value:?}");
        }
    }

    #[test]
    fn ignores_malformed_values_whatever_their_shape() {
        for value in [
            "",
            "\t",
            "\t\t",
            "iWez (iPhone)",
            "iWez (iPhone)\t",
            // A ports field with anything but digits and commas.
            "iWez (iPhone)\thttps://example.com/\textra",
            "iWez (iPhone)\thttps://example.com/\t80a",
            "iWez (iPhone)\thttps://example.com/\t8085 ",
            "iWez (iPhone)\thttps://example.com/\t-1",
            "iWez (iPhone)\thttps://example.com/\t+8085",
            // A fourth field, however plausible.
            "iWez (iPhone)\thttps://example.com/\t8085\t",
            "iWez (iPhone)\thttps://example.com/\t8085\t9000",
            "iWez (iPhone)\thttps://example.com/\t\t",
            "v2\tiWez (iPhone)\thttps://example.com/",
            r#"{"target":"iWez (iPhone)","url":"https://example.com/"}"#,
            "iWez (iPhone)\t\u{0}https://example.com/",
            "iWez (iPhone)\t\u{FFFD}",
        ] {
            assert_eq!(decide(value, ME), None, "{value:?}");
        }
    }

    #[test]
    fn ignores_anything_but_an_https_url_for_this_client() {
        for url in [
            "http://example.com/",
            "HTTPS://example.com/",
            "https://",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "iwez-login://x",
            "https://exa mple.com/",
            "https://example.com/\n",
            "https://example.com/\u{7}",
            "https://example.com/\u{85}",
        ] {
            assert_eq!(decide(&format!("{ME}\t{url}"), ME), None, "{url:?}");
        }
    }

    #[test]
    fn forwards_the_listed_ports() {
        let url = "https://example.com/";
        assert_eq!(decide(&format!("{ME}\t{url}\t8085"), ME), open(url, &[8085]));
        assert_eq!(
            decide(&format!("{ME}\t{url}\t38965,41657"), ME),
            open(url, &[38965, 41657])
        );
        // The listed ports win over the URL's redirect.
        let redirecting = "https://a.example/auth?redirect_uri=http://127.0.0.1:17846/cb";
        assert_eq!(
            decide(&format!("{ME}\t{redirecting}\t41657,38965"), ME),
            open(redirecting, &[41657, 38965])
        );
    }

    #[test]
    fn drops_empty_out_of_range_and_repeated_ports() {
        let url = "https://example.com/";
        for (ports, expected) in [
            (",8085,,", &[8085][..]),
            ("0,8085", &[8085]),
            ("70000,8085,65536", &[8085]),
            ("65535,1,00080", &[65535, 1, 80]),
            ("8085,9000,8085", &[8085, 9000]),
            ("99999999999999999999,8085", &[8085]),
        ] {
            assert_eq!(
                decide(&format!("{ME}\t{url}\t{ports}"), ME),
                open(url, expected),
                "{ports:?}"
            );
        }
    }

    #[test]
    fn an_absent_or_empty_ports_field_falls_back_to_the_redirect_port() {
        let url = "https://login.example.com/oauth2/v1/authorize?client_id=x\
                   &redirect_uri=http://127.0.0.1:17846/callback&state=s";
        for value in [
            format!("{ME}\t{url}"),
            format!("{ME}\t{url}\t"),
            // No usable port listed counts as none.
            format!("{ME}\t{url}\t,0,70000"),
        ] {
            assert_eq!(decide(&value, ME), open(url, &[17846]), "{value:?}");
        }
        // No redirect either: a login with nothing to forward.
        assert_eq!(
            decide(&format!("{ME}\thttps://example.com/\t"), ME),
            open("https://example.com/", &[])
        );
    }

    #[test]
    fn finds_a_percent_encoded_loopback_redirect_port() {
        assert_eq!(
            loopback_redirect_port(
                "https://a.example/auth?redirect_uri=http%3A%2F%2Flocalhost%3A8085%2Fcallback&x=1"
            ),
            Some(8085)
        );
        assert_eq!(
            loopback_redirect_port(
                "https://a.example/auth?redirect_uri=http%3a%2f%2f127.0.0.1%3a17846"
            ),
            Some(17846)
        );
        // The key itself encoded, as some clients write the whole query encoded.
        assert_eq!(
            loopback_redirect_port(
                "https://a.example/auth?redirect_uri%3Dhttp%3A%2F%2F127.0.0.1%3A9000%2F"
            ),
            Some(9000)
        );
    }

    #[test]
    fn needs_a_loopback_http_redirect_with_a_valid_port() {
        for url in [
            "https://a.example/auth",
            "https://a.example/auth?redirect_uri=https://127.0.0.1:17846/cb",
            "https://a.example/auth?redirect_uri=http://10.0.0.1:17846/cb",
            "https://a.example/auth?redirect_uri=http://127.0.0.1/cb",
            "https://a.example/auth?redirect_uri=http://127.0.0.1:/cb",
            "https://a.example/auth?redirect_uri=http://127.0.0.1:0/cb",
            "https://a.example/auth?redirect_uri=http://127.0.0.1:65536/cb",
            "https://a.example/auth?redirect_uri=http://127.0.0.10:8000/cb",
            "https://a.example/auth?redirect_uri=http://localhost.example.com:8000/cb",
            "https://a.example/auth?redirect=http://127.0.0.1:8000/cb",
        ] {
            assert_eq!(loopback_redirect_port(url), None, "{url:?}");
        }
    }

    #[test]
    fn the_first_usable_loopback_redirect_wins() {
        let url = "https://a.example/?redirect_uri=http://127.0.0.1:99999/x\
                   &next=%3Fredirect_uri%3Dhttp%3A%2F%2Flocalhost%3A4000\
                   &redirect_uri=http://127.0.0.1:5000";
        assert_eq!(loopback_redirect_port(url), Some(4000));
    }
}
