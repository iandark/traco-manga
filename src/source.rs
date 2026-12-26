//! Browsing inside a source: popular, latest or search, with infinite scrolling.

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, BrowseKind, Source, SourceManga};
use crate::cards::{self, CardItem};
use crate::config;
use crate::i18n::{t, tr};

/// Pages in a row with only repeated manga after which the list ends.
const MAX_REPEATED_PAGES: u32 = 3;

/// How many screens before the end the next page starts loading.
const PREFETCH_SCREENS: f64 = 1.5;

impl CardItem for SourceManga {
    fn id(&self) -> i32 {
        self.id
    }
    fn title(&self) -> &str {
        &self.title
    }
    fn subtitle(&self) -> &str {
        &self.source
    }
    fn cover_path(&self) -> String {
        SourceManga::cover_path(self)
    }
    fn caption(&self) -> Option<&str> {
        self.caption.as_deref()
    }
    fn library_badge(&self) -> bool {
        true
    }
}

pub struct SourcePage {
    pub page: adw::NavigationPage,
    api: Api,
    source: Source,
    kind: RefCell<BrowseKind>,
    next_page: Cell<i32>,
    has_next: Cell<bool>,
    loading: Cell<bool>,
    generation: Cell<u64>,
    seen: RefCell<HashSet<i32>>,
    /// Pages in a row that brought only repeats.
    repeated_pages: Cell<u32>,
    store: gio::ListStore,
    stack: gtk::Stack,
    status: adw::StatusPage,
    scroller: gtk::ScrolledWindow,
    footer: gtk::Revealer,
    popular: gtk::ToggleButton,
    search: gtk::SearchEntry,
    on_open: RefCell<Option<Box<dyn Fn(SourceManga)>>>,
}

impl SourcePage {
    pub fn new(api: Api, source: Source, query: Option<String>) -> Rc<Self> {
        let title =
            adw::WindowTitle::new(&source.display_name, &config::language_name(&source.lang));
        let search = gtk::SearchEntry::builder()
            .placeholder_text(t("Search this source"))
            .width_chars(24)
            .build();
        let header = adw::HeaderBar::builder().title_widget(&title).build();
        header.pack_end(&search);

        let popular = gtk::ToggleButton::builder()
            .label(t("Popular"))
            .active(true)
            .build();
        let latest = gtk::ToggleButton::builder()
            .label(t("Latest"))
            .group(&popular)
            .build();
        latest.set_visible(source.supports_latest);
        let tabs = gtk::Box::builder()
            .spacing(6)
            .css_classes(["tab-row"])
            .build();
        tabs.append(&popular);
        tabs.append(&latest);

        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .build();
        let more = cards::spinner(28);
        more.set_margin_top(8);
        more.set_margin_bottom(8);
        let footer = gtk::Revealer::builder()
            .child(&more)
            .transition_type(gtk::RevealerTransitionType::Crossfade)
            .build();
        let column = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .build();
        column.append(&scroller);
        column.append(&footer);

        let status = adw::StatusPage::builder().build();
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::Crossfade)
            .build();
        stack.add_named(&column, Some("grid"));
        stack.add_named(&status, Some("status"));

        let view = adw::ToolbarView::new();
        view.add_top_bar(&header);
        view.add_top_bar(&tabs);
        view.set_content(Some(&stack));
        let page = adw::NavigationPage::builder()
            .title(&source.display_name)
            .child(&view)
            .build();

        let this = Rc::new(Self {
            page,
            api,
            source,
            kind: RefCell::new(BrowseKind::Popular),
            next_page: Cell::new(1),
            has_next: Cell::new(false),
            loading: Cell::new(false),
            generation: Cell::new(0),
            seen: RefCell::default(),
            repeated_pages: Cell::new(0),
            store,
            stack,
            status,
            scroller,
            footer,
            popular: popular.clone(),
            search,
            on_open: RefCell::default(),
        });

        let api = this.api.clone();
        let weak = Rc::downgrade(&this);
        let grid = cards::grid::<SourceManga>(
            &this.store,
            move || Some(api.clone()),
            move |manga| {
                if let Some(this) = weak.upgrade()
                    && let Some(cb) = this.on_open.borrow().as_ref()
                {
                    cb(manga);
                }
            },
        );
        this.scroller.set_child(Some(&grid));

        let weak = Rc::downgrade(&this);
        popular.connect_toggled(move |b| {
            if let (true, Some(this)) = (b.is_active(), weak.upgrade()) {
                this.search.set_text("");
                this.start(BrowseKind::Popular);
            }
        });
        let weak = Rc::downgrade(&this);
        latest.connect_toggled(move |b| {
            if let (true, Some(this)) = (b.is_active(), weak.upgrade()) {
                this.search.set_text("");
                this.start(BrowseKind::Latest);
            }
        });
        let weak = Rc::downgrade(&this);
        this.search.connect_activate(move |entry| {
            let Some(this) = weak.upgrade() else { return };
            let query = entry.text().trim().to_owned();
            if query.is_empty() {
                this.popular.set_active(true);
                this.start(BrowseKind::Popular);
            } else {
                // Search is not one of the tabs: unchecks both.
                this.popular.set_active(false);
                latest.set_active(false);
                this.start(BrowseKind::Search(query));
            }
        });

        let vadj = this.scroller.vadjustment();
        let weak = Rc::downgrade(&this);
        vadj.connect_value_changed(move |_| {
            if let Some(this) = weak.upgrade() {
                this.maybe_load_more();
            }
        });
        let weak = Rc::downgrade(&this);
        vadj.connect_upper_notify(move |_| {
            if let Some(this) = weak.upgrade() {
                this.maybe_load_more();
            }
        });

        match query {
            Some(q) => {
                this.search.set_text(&q);
                this.popular.set_active(false);
                this.start(BrowseKind::Search(q));
            }
            None => this.start(BrowseKind::Popular),
        }
        this
    }

    pub fn connect_open(&self, f: impl Fn(SourceManga) + 'static) {
        *self.on_open.borrow_mut() = Some(Box::new(f));
    }

    fn start(self: &Rc<Self>, kind: BrowseKind) {
        *self.kind.borrow_mut() = kind;
        self.generation.set(self.generation.get() + 1);
        self.store.remove_all();
        self.seen.borrow_mut().clear();
        self.repeated_pages.set(0);
        self.next_page.set(1);
        self.has_next.set(true);
        self.loading.set(false);
        self.scroller.vadjustment().set_value(0.0);
        self.status.set_title(t("Loading…"));
        self.status.set_description(None);
        self.status.set_icon_name(None);
        self.status.set_child(Some(&cards::spinner(36)));
        self.stack.set_visible_child_name("status");
        self.load_more();
    }

    fn maybe_load_more(self: &Rc<Self>) {
        let vadj = self.scroller.vadjustment();
        let near_end = vadj.value() + vadj.page_size() * (1.0 + PREFETCH_SCREENS) >= vadj.upper();
        if near_end && self.has_next.get() && !self.loading.get() && self.store.n_items() > 0 {
            self.load_more();
        }
    }

    fn load_more(self: &Rc<Self>) {
        self.loading.set(true);
        self.footer.set_reveal_child(self.store.n_items() > 0);
        let generation = self.generation.get();
        let (api, id, kind, page) = (
            self.api.clone(),
            self.source.id.clone(),
            self.kind.borrow().clone(),
            self.next_page.get(),
        );
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || api.browse(&id, &kind, page))
                .await
                .unwrap_or_else(|_| Err(t("internal error").into()));
            if this.generation.get() != generation {
                return;
            }
            this.loading.set(false);
            this.footer.set_reveal_child(false);
            match result {
                Ok((mangas, has_next)) => {
                    let (fresh, repeated, more) = take_page(
                        &mut this.seen.borrow_mut(),
                        mangas,
                        has_next,
                        this.repeated_pages.get(),
                    );
                    let fresh: Vec<SourceManga> = fresh
                        .into_iter()
                        .map(|mut m| {
                            m.source = this.source.display_name.clone();
                            m
                        })
                        .collect();
                    this.store.extend_from_slice(&cards::boxed(fresh));
                    this.next_page.set(page + 1);
                    this.repeated_pages.set(repeated);
                    this.has_next.set(more);
                    if this.store.n_items() == 0 {
                        this.show_status("system-search-symbolic", t("Nothing found"), None);
                    } else {
                        this.stack.set_visible_child_name("grid");
                        // The first page may not fill the screen.
                        let weak = Rc::downgrade(&this);
                        glib::idle_add_local_once(move || {
                            if let Some(this) = weak.upgrade() {
                                this.maybe_load_more();
                            }
                        });
                    }
                }
                Err(e) if this.store.n_items() == 0 => {
                    this.show_status(
                        "dialog-error-symbolic",
                        t("Could not load the source"),
                        Some(&e),
                    );
                }
                Err(e) => {
                    this.has_next.set(false);
                    if let Some(overlay) = this.page.ancestor(adw::ToastOverlay::static_type()) {
                        overlay
                            .downcast::<adw::ToastOverlay>()
                            .unwrap()
                            .add_toast(adw::Toast::new(&tr!("Error: {e}", e)));
                    }
                }
            }
        });
    }

    fn show_status(self: &Rc<Self>, icon: &str, title: &str, error: Option<&str>) {
        self.status.set_icon_name(Some(icon));
        self.status.set_title(title);
        self.status.set_description(
            error
                .map(|e| glib::markup_escape_text(e).to_string())
                .as_deref(),
        );
        if error.is_some() {
            let retry = gtk::Button::builder()
                .label(t("Try again"))
                .halign(gtk::Align::Center)
                .css_classes(["pill", "suggested-action"])
                .build();
            let weak = Rc::downgrade(self);
            retry.connect_clicked(move |_| {
                if let Some(this) = weak.upgrade() {
                    let kind = this.kind.borrow().clone();
                    this.start(kind);
                }
            });
            self.status.set_child(Some(&retry));
        } else {
            self.status.set_child(gtk::Widget::NONE);
        }
        self.stack.set_visible_child_name("status");
    }
}

/// What a page of results adds to the list: the manga not `seen` before (sources sometimes
/// repeat items across pages); with the count of pages in a row that added nothing
/// (`repeated` before this one), and whether to ask for the next page. A page of repeats
/// does not end the list while the source says there is more; only
/// [`MAX_REPEATED_PAGES`] in a row do, so a source that keeps sending the same page
/// cannot load forever.
fn take_page(
    seen: &mut HashSet<i32>,
    mangas: Vec<SourceManga>,
    has_next: bool,
    repeated: u32,
) -> (Vec<SourceManga>, u32, bool) {
    let fresh: Vec<SourceManga> = mangas.into_iter().filter(|m| seen.insert(m.id)).collect();
    let repeated = if fresh.is_empty() { repeated + 1 } else { 0 };
    (fresh, repeated, has_next && repeated < MAX_REPEATED_PAGES)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page(ids: &[i32]) -> Vec<SourceManga> {
        ids.iter()
            .map(|&id| SourceManga {
                id,
                title: id.to_string(),
                thumbnail_url: None,
                source: String::new(),
                caption: None,
            })
            .collect()
    }

    fn ids(mangas: &[SourceManga]) -> Vec<i32> {
        mangas.iter().map(|m| m.id).collect()
    }

    /// Repeated items and pages of repeats.
    #[test]
    fn repeated_pages_do_not_end_or_loop_the_list() {
        let mut seen = HashSet::new();
        let (fresh, repeated, more) = take_page(&mut seen, page(&[1, 2, 3]), true, 0);
        assert_eq!((ids(&fresh), repeated, more), (vec![1, 2, 3], 0, true));
        // Items already shown are left out; the new ones count.
        let (fresh, repeated, more) = take_page(&mut seen, page(&[3, 4]), true, repeated);
        assert_eq!((ids(&fresh), repeated, more), (vec![4], 0, true));
        // A page of repeats does not end the list while the source says there is more.
        let (fresh, repeated, more) = take_page(&mut seen, page(&[1, 2]), true, repeated);
        assert_eq!((fresh.len(), repeated, more), (0, 1, true));
        let (_, repeated, more) = take_page(&mut seen, page(&[1, 2]), true, repeated);
        assert_eq!((repeated, more), (2, true));
        // New items reset the count.
        let (fresh, repeated, more) = take_page(&mut seen, page(&[2, 5]), true, repeated);
        assert_eq!((ids(&fresh), repeated, more), (vec![5], 0, true));
        // A source that keeps sending the same page stops after MAX_REPEATED_PAGES.
        let mut repeated = repeated;
        for _ in 0..MAX_REPEATED_PAGES {
            let (_, r, more) = take_page(&mut seen, page(&[5]), true, repeated);
            repeated = r;
            assert_eq!(more, repeated < MAX_REPEATED_PAGES);
        }
        assert_eq!(repeated, MAX_REPEATED_PAGES);
        // The source says there is no more: the list ends, new items or not.
        assert!(!take_page(&mut seen, page(&[6]), false, 0).2);
    }
}
