//! `ListPanesResponse` to the `iwez-proto` model (DESIGN §4.4).

use codec::ListPanesResponse;
use iwez_proto as p;
use mux::tab::{PaneEntry, PaneNode};
use wezterm_term::TerminalSize;

fn leaves<'a>(node: &'a PaneNode, out: &mut Vec<&'a PaneEntry>) {
    match node {
        PaneNode::Empty => {}
        PaneNode::Leaf(e) => out.push(e),
        PaneNode::Split { left, right, .. } => {
            leaves(left, out);
            leaves(right, out);
        }
    }
}

/// Per-pane values from a `ListPanes` that the session also tracks outside the model.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ListedPane {
    pub pane_id: u64,
    pub tab_id: u64,
    pub title: String,
    pub cursor_row: i64,
    pub physical_top: i64,
    pub is_active: bool,
    pub is_zoomed: bool,
    /// The pane's own size, pixels and dpi included (§10.6 resize to phone).
    pub size: TerminalSize,
}

/// Workspaces in order of first appearance; tabs in window order, then tab order (the order
/// the server lists them); panes in split-tree order.
pub(crate) fn build_model(resp: &ListPanesResponse) -> (Vec<p::Workspace>, Vec<ListedPane>) {
    let mut workspaces: Vec<p::Workspace> = Vec::new();
    let mut listed = Vec::new();
    for (i, node) in resp.tabs.iter().enumerate() {
        let mut entries = Vec::new();
        leaves(node, &mut entries);
        let Some(first) = entries.first() else {
            continue;
        };
        let panes = entries
            .iter()
            .map(|e| {
                listed.push(ListedPane {
                    pane_id: e.pane_id as u64,
                    tab_id: e.tab_id as u64,
                    title: e.title.clone(),
                    cursor_row: e.cursor_pos.y as i64,
                    physical_top: e.physical_top as i64,
                    is_active: e.is_active_pane,
                    is_zoomed: e.is_zoomed_pane,
                    size: e.size,
                });
                p::Pane {
                    pane_id: e.pane_id as u64,
                    title: e.title.clone(),
                    cwd: e.working_dir.as_ref().map(|u| u.url.as_str().to_string()),
                    cols: e.size.cols.min(u16::MAX as usize) as u16,
                    rows: e.size.rows.min(u16::MAX as usize) as u16,
                    left: e.left_col.min(u16::MAX as usize) as u16,
                    top: e.top_row.min(u16::MAX as usize) as u16,
                    is_active: e.is_active_pane,
                    is_zoomed: e.is_zoomed_pane,
                }
            })
            .collect();
        let tab = p::Tab {
            tab_id: first.tab_id as u64,
            window_id: first.window_id as u64,
            title: resp.tab_titles.get(i).cloned().unwrap_or_default(),
            panes,
        };
        match workspaces.iter_mut().find(|w| w.name == first.workspace) {
            Some(w) => w.tabs.push(tab),
            None => workspaces.push(p::Workspace {
                name: first.workspace.clone(),
                tabs: vec![tab],
            }),
        }
    }
    (workspaces, listed)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use mux::renderable::StableCursorPosition;
    use wezterm_term::TerminalSize;

    pub(crate) fn entry(window: usize, tab: usize, pane: usize, ws: &str) -> PaneEntry {
        PaneEntry {
            window_id: window,
            tab_id: tab,
            pane_id: pane,
            title: format!("t{pane}"),
            size: TerminalSize {
                rows: 24,
                cols: 80,
                pixel_width: 0,
                pixel_height: 0,
                dpi: 0,
            },
            working_dir: None,
            is_active_pane: true,
            is_zoomed_pane: false,
            workspace: ws.to_string(),
            cursor_pos: StableCursorPosition::default(),
            physical_top: 0,
            top_row: 0,
            left_col: 0,
            tty_name: None,
        }
    }

    pub(crate) fn list(tabs: Vec<Vec<PaneEntry>>) -> ListPanesResponse {
        let mut nodes = vec![];
        let mut titles = vec![];
        for panes in tabs {
            titles.push(format!("tab{}", panes.first().map_or(0, |e| e.tab_id)));
            let mut it = panes.into_iter().map(PaneNode::Leaf);
            let first = it.next().unwrap_or(PaneNode::Empty);
            nodes.push(it.fold(first, |left, right| PaneNode::Split {
                left: Box::new(left),
                right: Box::new(right),
                node: mux::tab::SplitDirectionAndSize {
                    direction: mux::tab::SplitDirection::Horizontal,
                    first: TerminalSize::default(),
                    second: TerminalSize::default(),
                },
            }));
        }
        ListPanesResponse {
            tabs: nodes,
            tab_titles: titles,
            window_titles: Default::default(),
        }
    }

    #[test]
    fn workspaces_keep_first_appearance_order_and_split_order() {
        let resp = list(vec![
            vec![entry(0, 1, 1, "b"), entry(0, 1, 2, "b")],
            vec![entry(0, 2, 3, "a")],
            vec![entry(1, 3, 4, "b")],
        ]);
        let (model, listed) = build_model(&resp);
        assert_eq!(
            model.iter().map(|w| w.name.as_str()).collect::<Vec<_>>(),
            ["b", "a"]
        );
        assert_eq!(
            model[0].tabs.iter().map(|t| t.tab_id).collect::<Vec<_>>(),
            [1, 3]
        );
        assert_eq!(
            model[0].tabs[0]
                .panes
                .iter()
                .map(|p| p.pane_id)
                .collect::<Vec<_>>(),
            [1, 2]
        );
        assert_eq!(model[0].tabs[0].title, "tab1");
        assert_eq!(listed.len(), 4);
    }
}
