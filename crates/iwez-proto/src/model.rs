//! Model and event types shared by `iwez-mux`, `iwez-core` and a relay (DESIGN §4.7, §5).
//! Names and titles are carried verbatim; mapping them for display is the app's job (§7.1).

use serde::{Deserialize, Serialize};

/// Level of detail of a pane subscription.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Lod {
    /// Text and style runs.
    Full,
    /// Text only (`FRAME_TEXT_ONLY`), for thumbnails.
    Thumb,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Pane {
    pub pane_id: u64,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    pub cols: u16,
    pub rows: u16,
    pub left: u16,
    pub top: u16,
    pub is_active: bool,
    pub is_zoomed: bool,
}

/// One tab; a workspace lists its tabs in desktop order.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Tab {
    pub tab_id: u64,
    pub window_id: u64,
    pub title: String,
    pub panes: Vec<Pane>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Workspace {
    /// Raw workspace name as the mux reports it.
    pub name: String,
    pub tabs: Vec<Tab>,
}

/// A pane's colors as 0xRRGGBB; `colors` has 256 entries (the palette that
/// `color_index` values refer to).
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Palette {
    pub fg: u32,
    pub bg: u32,
    pub cursor_fg: u32,
    pub cursor_bg: u32,
    pub cursor_border: u32,
    pub selection_fg: u32,
    pub selection_bg: u32,
    pub colors: Vec<u32>,
}

/// Terminal progress report (OSC 9;4).
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Progress {
    None,
    Percent(u8),
    Error(u8),
    Indeterminate,
}

/// Snapshot of one pane's activity marks (§4.7).
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct PaneActivity {
    pub pane: u64,
    pub bell: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notification: Option<String>,
    pub progress: Progress,
    pub new_output: bool,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum AlertKind {
    Bell,
    Notification {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        body: String,
    },
    Progress(Progress),
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Alert {
    pub pane: u64,
    /// Unix time in milliseconds.
    pub ts_ms: u64,
    pub kind: AlertKind,
}

/// A program in `pane` asked this client to open `url` (§4.9: the pane's `open_url` user var named
/// this client).
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct OpenUrl {
    pub pane: u64,
    /// Unix time in milliseconds.
    pub ts_ms: u64,
    /// `https://` followed by at least one character, none of them whitespace or control.
    pub url: String,
    /// The loopback ports on the host to forward while the login is shown: the ports the value
    /// listed, or else the URL's loopback `redirect_uri` port; empty: none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub callback_ports: Vec<u16>,
}

/// Hyperlink side-table entry; `Run::link` refers to `id` (0 = no link).
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Link {
    pub id: u16,
    pub url: String,
}

/// The pixels of an inline image that rows place by id (`ImagePlacement::image`, §5), sent once
/// the client asks for them.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Image {
    pub id: u64,
    pub content: ImageContent,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ImageContent {
    /// Straight-alpha sRGB RGBA8, rows top-down, `width * height * 4` bytes per frame; more than
    /// one frame is an animation.
    Rgba {
        width: u32,
        height: u32,
        frames: Vec<ImageFrame>,
    },
    /// The image file as the program sent it (PNG, JPEG, GIF, …), for the client to decode.
    Encoded(Vec<u8>),
    /// The mux no longer holds the image, or it is too large to send.
    Unavailable(String),
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ImageFrame {
    pub rgba: Vec<u8>,
    pub duration_ms: u32,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct IngestPane {
    pub pane: u64,
    pub bytes_per_s: f64,
}

/// Ingest meter sample (§4.5); `top_panes` holds at most 5 panes, busiest first.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct IngestSample {
    pub bytes_per_s: f64,
    pub messages_per_s: f64,
    pub top_panes: Vec<IngestPane>,
}
