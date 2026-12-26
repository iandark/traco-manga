//! Manga details: cover and information on the left, chapter list on the right.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, Chapter, MangaDetails};
use crate::cards;
use crate::fmt;
use crate::i18n::{t, tr};
use crate::images;

const COVER_WIDTH: i32 = 240;
const COVER_HEIGHT: i32 = 360;

type ReadCallback = Box<dyn Fn(MangaDetails, Vec<Chapter>, usize)>;

pub struct DetailsPage {
    pub page: adw::NavigationPage,
    api: Api,
    manga_id: i32,
    details: RefCell<Option<MangaDetails>>,
    /// Ascending order (oldest to newest), as it comes from the API.
    chapters: RefCell<Vec<Chapter>>,
    newest_first: Cell<bool>,
    unread_only: Cell<bool>,
    changed: Cell<bool>,

    stack: gtk::Stack,
    error: adw::StatusPage,
    loads: cards::Loads,
    window_title: adw::WindowTitle,
    refresh: gtk::Button,
    browser: gtk::Button,
    cover: gtk::Picture,
    /// Visible while the cover loads.
    cover_spinner: gtk::Widget,
    /// Visible when the cover could not be loaded.
    cover_missing: gtk::Image,
    cover_generation: Arc<AtomicU64>,
    title: gtk::Label,
    authors: gtk::Label,
    meta: gtk::Label,
    read_button: gtk::Button,
    library_button: gtk::Button,
    categories_button: gtk::Button,
    genres: gtk::FlowBox,
    description: gtk::Label,
    description_text: RefCell<String>,
    description_expanded: Cell<bool>,
    more: gtk::Button,
    count: gtk::Label,
    sort: gtk::Button,
    store: gio::ListStore,
    toasts: adw::ToastOverlay,
    on_read: RefCell<Option<ReadCallback>>,
    /// Notified when the manga enters or leaves the library.
    on_library_changed: RefCell<Option<Box<dyn Fn()>>>,
}

struct ChapterRow {
    name: gtk::Label,
    subtitle: gtk::Label,
    downloaded: gtk::Image,
    bookmarked: gtk::Image,
    chapter: RefCell<Option<Chapter>>,
    toggle_read: gtk::Button,
}

impl DetailsPage {
    pub fn new(api: Api, manga_id: i32, title: &str, toasts: &adw::ToastOverlay) -> Rc<Self> {
        let window_title = adw::WindowTitle::new(title, "");
        let refresh = gtk::Button::builder()
            .icon_name("view-refresh-symbolic")
            .tooltip_text(t("Refresh from source  (F5)"))
            .build();
        let browser = gtk::Button::builder()
            .icon_name("web-browser-symbolic")
            .tooltip_text(t("Open in browser"))
            .sensitive(false)
            .build();
        let header = adw::HeaderBar::builder()
            .title_widget(&window_title)
            .build();
        header.pack_end(&refresh);
        header.pack_end(&browser);

        // Information column
        let cover = gtk::Picture::builder()
            .content_fit(gtk::ContentFit::Cover)
            .can_shrink(true)
            .build();
        let cover_frame = gtk::Box::builder()
            .width_request(COVER_WIDTH)
            .height_request(COVER_HEIGHT)
            .build();
        let cover_overlay = gtk::Overlay::builder()
            .child(&cover_frame)
            .halign(gtk::Align::Center)
            .overflow(gtk::Overflow::Hidden)
            .css_classes(["card", "details-cover"])
            .build();
        cover_overlay.add_overlay(&cover);
        cover_overlay.set_clip_overlay(&cover, true);
        let cover_spinner = cards::image_spinner(32);
        cover_spinner.set_visible(false);
        cover_overlay.add_overlay(&cover_spinner);
        let cover_missing = cards::missing_icon(48);
        cover_missing.set_visible(false);
        cover_overlay.add_overlay(&cover_missing);

        let label = |classes: &[&str]| {
            gtk::Label::builder()
                .wrap(true)
                .wrap_mode(gtk::pango::WrapMode::WordChar)
                .xalign(0.0)
                .selectable(true)
                .css_classes(classes.to_vec())
                .build()
        };
        let title_label = label(&["title-2"]);
        title_label.set_label(title);
        let authors = label(&["details-authors"]);
        let meta = label(&["dim-label", "caption"]);

        let read_button = gtk::Button::builder()
            .label(t("Start reading"))
            .css_classes(["pill", "suggested-action"])
            .sensitive(false)
            .build();
        let library_button = gtk::Button::builder().css_classes(["pill"]).build();
        let buttons = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(8)
            .build();
        buttons.append(&read_button);
        buttons.append(&library_button);
        let categories_button = gtk::Button::builder()
            .child(
                &adw::ButtonContent::builder()
                    .icon_name("view-list-symbolic")
                    .label(t("Categories"))
                    .build(),
            )
            .hexpand(true)
            .css_classes(["pill", "small-pill"])
            .build();
        let tracking_button = gtk::Button::builder()
            .child(
                &adw::ButtonContent::builder()
                    .icon_name("emblem-synchronizing-symbolic")
                    .label(t("Tracking"))
                    .build(),
            )
            .hexpand(true)
            .css_classes(["pill", "small-pill"])
            .build();
        let extra_buttons = gtk::Box::builder().spacing(8).homogeneous(true).build();
        extra_buttons.append(&categories_button);
        extra_buttons.append(&tracking_button);
        buttons.append(&extra_buttons);

        let genres = gtk::FlowBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .column_spacing(6)
            .row_spacing(6)
            .max_children_per_line(10)
            .css_classes(["genres"])
            .build();
        let description = label(&["details-description"]);
        let more = gtk::Button::builder()
            .label(t("Show more"))
            .halign(gtk::Align::Start)
            .css_classes(["flat", "more-button"])
            .visible(false)
            .build();

        let info = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .margin_top(24)
            .margin_bottom(24)
            .margin_start(24)
            .margin_end(24)
            .build();
        info.append(&cover_overlay);
        info.append(&title_label);
        info.append(&authors);
        info.append(&meta);
        info.append(&buttons);
        info.append(&genres);
        info.append(&description);
        info.append(&more);
        let info_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(&info)
            .width_request(COVER_WIDTH + 48 + 40)
            .css_classes(["details-info"])
            .build();

        // Chapter column
        let count = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .css_classes(["title-4"])
            .build();
        let unread = gtk::ToggleButton::builder()
            .icon_name("view-conceal-symbolic")
            .tooltip_text(t("Unread only"))
            .css_classes(["flat"])
            .build();
        let sort = gtk::Button::builder().css_classes(["flat"]).build();
        let chapter_header = gtk::Box::builder()
            .spacing(6)
            .margin_start(20)
            .margin_end(14)
            .margin_top(14)
            .margin_bottom(8)
            .build();
        let download_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .build();
        let download_menu = gtk::MenuButton::builder()
            .icon_name("folder-download-symbolic")
            .tooltip_text(t("Download chapters"))
            .css_classes(["flat"])
            .popover(
                &gtk::Popover::builder()
                    .child(&download_box)
                    .has_arrow(false)
                    .build(),
            )
            .build();
        chapter_header.append(&count);
        chapter_header.append(&download_menu);
        chapter_header.append(&unread);
        chapter_header.append(&sort);

        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let list = gtk::ListView::builder()
            .model(&gtk::NoSelection::new(Some(store.clone())))
            .single_click_activate(true)
            .css_classes(["chapter-list"])
            .build();
        let list_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(&list)
            .vexpand(true)
            .build();
        let chapters_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .build();
        chapters_box.append(&chapter_header);
        chapters_box.append(&list_scroll);

        let main = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        main.append(&info_scroll);
        main.append(&gtk::Separator::new(gtk::Orientation::Vertical));
        main.append(&chapters_box);

        let spinner = cards::spinner(40);
        let retry = gtk::Button::builder()
            .label(t("Try again"))
            .halign(gtk::Align::Center)
            .css_classes(["pill", "suggested-action"])
            .build();
        let error = adw::StatusPage::builder()
            .icon_name("dialog-error-symbolic")
            .title(t("Could not load"))
            .child(&retry)
            .build();
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::Crossfade)
            .build();
        stack.add_named(&spinner, Some("loading"));
        stack.add_named(&error, Some("error"));
        stack.add_named(&main, Some("main"));

        let view = adw::ToolbarView::new();
        view.add_top_bar(&header);
        view.set_content(Some(&stack));
        let page = adw::NavigationPage::builder()
            .title(title)
            .child(&view)
            .build();

        let this = Rc::new(Self {
            page,
            api,
            manga_id,
            details: RefCell::default(),
            chapters: RefCell::default(),
            newest_first: Cell::new(true),
            unread_only: Cell::new(false),
            changed: Cell::new(false),
            stack,
            error,
            loads: cards::Loads::default(),
            window_title,
            refresh,
            browser,
            cover,
            cover_spinner,
            cover_missing,
            cover_generation: Arc::default(),
            title: title_label,
            authors,
            meta,
            read_button,
            library_button,
            categories_button: categories_button.clone(),
            genres,
            description,
            description_text: RefCell::default(),
            description_expanded: Cell::new(false),
            more,
            count,
            sort,
            store,
            toasts: toasts.clone(),
            on_read: RefCell::default(),
            on_library_changed: RefCell::default(),
        });
        this.update_sort_button();

        let weak = Rc::downgrade(&this);
        this.refresh.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.load(true);
            }
        });
        let weak = Rc::downgrade(&this);
        retry.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.load(false);
            }
        });
        let weak = Rc::downgrade(&this);
        this.browser.connect_clicked(move |b| {
            let Some(this) = weak.upgrade() else { return };
            let Some(url) = this.details.borrow().as_ref().and_then(|d| d.url.clone()) else {
                return;
            };
            let window = b.root().and_downcast::<gtk::Window>();
            gtk::UriLauncher::new(&url).launch(window.as_ref(), gio::Cancellable::NONE, |_| {});
        });
        let weak = Rc::downgrade(&this);
        this.read_button.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade()
                && let Some(index) = this.next_to_read()
            {
                this.open(index);
            }
        });
        let weak = Rc::downgrade(&this);
        categories_button.connect_clicked(move |b| {
            if let Some(this) = weak.upgrade() {
                this.edit_categories(b);
            }
        });
        let weak = Rc::downgrade(&this);
        tracking_button.connect_clicked(move |b| {
            if let Some(this) = weak.upgrade() {
                let title = this
                    .details
                    .borrow()
                    .as_ref()
                    .map(|d| d.title.clone())
                    .unwrap_or_default();
                crate::tracking::manga_dialog(&this.api, b, this.manga_id, &title);
            }
        });
        let weak = Rc::downgrade(&this);
        this.library_button.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.toggle_library();
            }
        });
        let weak = Rc::downgrade(&this);
        this.more.connect_clicked(move |b| {
            let Some(this) = weak.upgrade() else { return };
            let expanded = !this.description_expanded.get();
            this.description_expanded.set(expanded);
            this.show_description();
            b.set_label(if expanded {
                t("Show less")
            } else {
                t("Show more")
            });
        });
        let weak = Rc::downgrade(&this);
        this.sort.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.newest_first.set(!this.newest_first.get());
                this.update_sort_button();
                this.fill_list();
            }
        });
        let weak = Rc::downgrade(&this);
        unread.connect_toggled(move |b| {
            if let Some(this) = weak.upgrade() {
                this.unread_only.set(b.is_active());
                this.fill_list();
            }
        });
        let weak = Rc::downgrade(&this);
        list.connect_activate(move |list, pos| {
            let Some(this) = weak.upgrade() else { return };
            let Some(item) = list.model().and_then(|m| m.item(pos)) else {
                return;
            };
            let id = item
                .downcast_ref::<glib::BoxedAnyObject>()
                .unwrap()
                .borrow::<Chapter>()
                .id;
            let index = this.chapters.borrow().iter().position(|c| c.id == id);
            if let Some(index) = index {
                this.open(index);
            }
        });
        list.set_factory(Some(&this.row_factory()));

        for (label, amount) in [
            (t("Next chapter"), Some(1)),
            (t("Next 5"), Some(5)),
            (t("Next 10"), Some(10)),
            (t("All unread"), None),
        ] {
            let button = gtk::Button::builder()
                .label(label)
                .css_classes(["flat"])
                .build();
            let (weak, menu) = (Rc::downgrade(&this), download_menu.clone());
            button.connect_clicked(move |_| {
                menu.popdown();
                if let Some(this) = weak.upgrade() {
                    this.download_unread(amount);
                }
            });
            download_box.append(&button);
        }

        this.load(false);
        this
    }

    pub fn connect_read(&self, f: impl Fn(MangaDetails, Vec<Chapter>, usize) + 'static) {
        *self.on_read.borrow_mut() = Some(Box::new(f));
    }

    pub fn connect_library_changed(&self, f: impl Fn() + 'static) {
        *self.on_library_changed.borrow_mut() = Some(Box::new(f));
    }

    /// Marks the page as changed and notifies the window: the Library reloads right
    /// away, even if this page stays open in another section.
    fn library_changed(&self) {
        self.changed.set(true);
        if let Some(cb) = self.on_library_changed.borrow().as_ref() {
            cb();
        }
    }

    /// Whether anything changed (library, reading) since the page opened.
    pub fn changed(&self) -> bool {
        self.changed.get()
    }

    pub fn mark_changed(&self) {
        self.changed.set(true);
    }

    fn toast(&self, msg: &str) {
        self.toasts.add_toast(adw::Toast::new(msg));
    }

    pub fn load(self: &Rc<Self>, refresh: bool) {
        let has_content = self.details.borrow().is_some();
        if !has_content {
            self.stack.set_visible_child_name("loading");
        }
        self.refresh.set_sensitive(false);
        let first_load = !has_content;
        let (api, id, this, load) = (
            self.api.clone(),
            self.manga_id,
            self.clone(),
            self.loads.start(),
        );
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || {
                let (details, chapters) = api.manga(id, refresh)?;
                // Outside the library, the database only has what the source listing brought
                // (no chapters, status etc.): on first opening, fetch from the source.
                let stale = chapters.is_empty() || (first_load && !details.in_library);
                if stale && !refresh {
                    api.manga(id, true)
                } else {
                    Ok((details, chapters))
                }
            })
            .await
            .unwrap_or_else(|_| Err(t("internal error").into()));
            // A newer load (a refresh, the reader closing) answers for itself.
            if !this.loads.is_latest(load) {
                return;
            }
            this.refresh.set_sensitive(true);
            match result {
                Ok((details, chapters)) => {
                    if refresh {
                        this.toast(&tr!("{n} chapters", n = chapters.len()));
                    }
                    this.populate(details, chapters);
                }
                Err(e) if has_content => this.toast(&tr!("Error: {e}", e)),
                Err(e) => {
                    this.error
                        .set_description(Some(&glib::markup_escape_text(&e)));
                    this.stack.set_visible_child_name("error");
                }
            }
        });
    }

    fn populate(self: &Rc<Self>, details: MangaDetails, chapters: Vec<Chapter>) {
        self.window_title.set_title(&details.title);
        self.window_title.set_subtitle(&details.source);
        self.page.set_title(&details.title);
        self.title.set_label(&details.title);

        let people: Vec<&str> = [details.author.as_deref(), details.artist.as_deref()]
            .into_iter()
            .flatten()
            .collect();
        let mut people = people;
        people.dedup();
        self.authors.set_label(&people.join(" · "));
        self.authors.set_visible(!people.is_empty());
        self.meta.set_label(&format!(
            "{} · {}",
            status_label(&details.status),
            details.source
        ));

        while let Some(child) = self.genres.first_child() {
            self.genres.remove(&child);
        }
        for genre in &details.genres {
            self.genres.append(
                &gtk::Label::builder()
                    .label(genre)
                    .css_classes(["genre-chip"])
                    .build(),
            );
        }
        self.genres.set_visible(!details.genres.is_empty());

        let description = details
            .description
            .clone()
            .unwrap_or_default()
            .trim()
            .to_owned();
        self.description.set_visible(!description.is_empty());
        self.more.set_visible(collapse(&description).is_some());
        *self.description_text.borrow_mut() = description;
        self.show_description();
        self.browser.set_sensitive(details.url.is_some());

        self.load_cover(&details);
        *self.details.borrow_mut() = Some(details);
        *self.chapters.borrow_mut() = chapters;
        self.update_library_button();
        self.update_read_button();
        self.fill_list();
        self.stack.set_visible_child_name("main");
    }

    fn show_description(&self) {
        let text = self.description_text.borrow();
        match collapse(&text) {
            Some(short) if !self.description_expanded.get() => self.description.set_label(&short),
            _ => self.description.set_label(&text),
        }
    }

    fn load_cover(&self, details: &MangaDetails) {
        let scale = self.cover.scale_factor().max(1) as u32;
        let (w, h) = (COVER_WIDTH as u32 * scale, COVER_HEIGHT as u32 * scale);
        let path = details.cover_path();
        self.cover_missing.set_visible(false);
        if let Some(tex) = images::cached_cover(&path, w, h) {
            self.cover.set_paintable(Some(&tex));
            self.cover_spinner.set_visible(false);
            return;
        }
        // Reload with the cover already on screen: it stays, without the indicator on top.
        let showing = self.cover.paintable().is_some();
        self.cover_spinner.set_visible(!showing);
        let (api, picture, generation) = (
            self.api.clone(),
            self.cover.downgrade(),
            self.cover_generation.clone(),
        );
        let (spinner, missing) = (
            self.cover_spinner.downgrade(),
            self.cover_missing.downgrade(),
        );
        glib::spawn_future_local(async move {
            let expected = generation.load(std::sync::atomic::Ordering::Relaxed);
            let tex = images::cover(&api, &path, w, h, &generation, expected).await;
            let (Some(picture), Some(spinner), Some(missing)) =
                (picture.upgrade(), spinner.upgrade(), missing.upgrade())
            else {
                return;
            };
            spinner.set_visible(false);
            match tex {
                Some(tex) => picture.set_paintable(Some(&tex)),
                None => missing.set_visible(!showing),
            }
        });
    }

    /// Updates the read state after the reader closes, without going to the source.
    pub fn reload(self: &Rc<Self>) {
        self.load(false);
    }

    fn next_to_read(&self) -> Option<usize> {
        let chapters = self.chapters.borrow();
        if chapters.is_empty() {
            return None;
        }
        Some(chapters.iter().position(|c| !c.is_read).unwrap_or(0))
    }

    fn open(&self, index: usize) {
        let details = self.details.borrow().clone();
        let chapters = self.chapters.borrow().clone();
        if let (Some(details), Some(cb)) = (details, self.on_read.borrow().as_ref()) {
            self.changed.set(true);
            cb(details, chapters, index);
        }
    }

    fn update_read_button(&self) {
        let chapters = self.chapters.borrow();
        let label = match chapters.iter().position(|c| !c.is_read) {
            _ if chapters.is_empty() => t("No chapters").to_owned(),
            Some(0) if chapters[0].last_page_read == 0 => t("Start reading").to_owned(),
            Some(i) => tr!("Continue · {name}", name = chapters[i].name),
            None => t("Read again").to_owned(),
        };
        self.read_button.set_label(&label);
        self.read_button.set_sensitive(!chapters.is_empty());
    }

    fn edit_categories(self: &Rc<Self>, parent: &gtk::Button) {
        let weak = Rc::downgrade(self);
        crate::categories::assign(&self.api, parent, self.manga_id, move || {
            if let Some(this) = weak.upgrade() {
                this.changed.set(true);
            }
        });
    }

    fn update_library_button(&self) {
        let in_library = self.details.borrow().as_ref().is_some_and(|d| d.in_library);
        self.categories_button.set_sensitive(in_library);
        let content = adw::ButtonContent::builder()
            .icon_name(if in_library {
                "starred-symbolic"
            } else {
                "non-starred-symbolic"
            })
            .label(if in_library {
                t("In library")
            } else {
                t("Add to library")
            })
            .build();
        self.library_button.set_child(Some(&content));
        if in_library {
            self.library_button.add_css_class("in-library");
        } else {
            self.library_button.remove_css_class("in-library");
        }
    }

    fn update_sort_button(&self) {
        let newest = self.newest_first.get();
        self.sort.set_icon_name(if newest {
            "view-sort-descending-symbolic"
        } else {
            "view-sort-ascending-symbolic"
        });
        self.sort.set_tooltip_text(Some(if newest {
            t("Newest first")
        } else {
            t("Oldest first")
        }));
    }

    fn toggle_library(self: &Rc<Self>) {
        let Some(current) = self.details.borrow().as_ref().map(|d| d.in_library) else {
            return;
        };
        let (api, id, this) = (self.api.clone(), self.manga_id, self.clone());
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || api.set_in_library(id, !current)).await;
            match result {
                Ok(Ok(())) => {
                    if let Some(d) = this.details.borrow_mut().as_mut() {
                        d.in_library = !current;
                    }
                    this.library_changed();
                    this.update_library_button();
                    this.toast(if current {
                        t("Removed from the library")
                    } else {
                        t("Added to the library")
                    });
                    // When adding, asks for the categories (if there are any), like Mihon.
                    if !current {
                        let (api, weak) = (this.api.clone(), Rc::downgrade(&this));
                        glib::spawn_future_local(async move {
                            let any = gio::spawn_blocking(move || crate::categories::any(&api))
                                .await
                                .unwrap_or(false);
                            if let (true, Some(this)) = (any, weak.upgrade()) {
                                let button = this.library_button.clone();
                                this.edit_categories(&button);
                            }
                        });
                    }
                }
                Ok(Err(e)) => this.toast(&tr!("Error: {e}", e)),
                Err(_) => {}
            }
        });
    }

    fn fill_list(&self) {
        let chapters = self.chapters.borrow();
        let unread = chapters.iter().filter(|c| !c.is_read).count();
        self.count.set_label(&match (chapters.len(), unread) {
            (0, _) => t("No chapters").to_owned(),
            (1, _) => t("1 chapter").to_owned(),
            (n, 0) => tr!("{n} chapters", n),
            (n, u) => tr!("{n} chapters · {u} unread", n, u),
        });
        let mut items: Vec<glib::BoxedAnyObject> = chapters
            .iter()
            .filter(|c| !self.unread_only.get() || !c.is_read)
            .cloned()
            .map(glib::BoxedAnyObject::new)
            .collect();
        if self.newest_first.get() {
            items.reverse();
        }
        self.store.splice(0, self.store.n_items(), &items);
    }

    /// Marks chapters as read/unread on the server and updates the local list.
    fn set_read(self: &Rc<Self>, ids: Vec<i32>, read: bool) {
        let (api, this) = (self.api.clone(), self.clone());
        glib::spawn_future_local(async move {
            let ids_for_api = ids.clone();
            // Through the progress queue: a page saved just before must not undo this.
            match gio::spawn_blocking(move || crate::progress::set_read(api, ids_for_api, read))
                .await
            {
                Ok(Ok(())) => {
                    for c in this
                        .chapters
                        .borrow_mut()
                        .iter_mut()
                        .filter(|c| ids.contains(&c.id))
                    {
                        c.is_read = read;
                        c.last_page_read = 0;
                    }
                    this.changed.set(true);
                    this.update_read_button();
                    this.fill_list();
                }
                Ok(Err(e)) => this.toast(&tr!("Error: {e}", e)),
                Err(_) => {}
            }
        });
    }

    /// Downloads the next `amount` unread chapters (all with `None`), starting from the next to read.
    fn download_unread(self: &Rc<Self>, amount: Option<usize>) {
        let ids: Vec<i32> = {
            let chapters = self.chapters.borrow();
            let start = chapters
                .iter()
                .position(|c| !c.is_read)
                .unwrap_or(chapters.len());
            chapters[start..]
                .iter()
                .filter(|c| !c.is_read && !c.is_downloaded)
                .take(amount.unwrap_or(usize::MAX))
                .map(|c| c.id)
                .collect()
        };
        if ids.is_empty() {
            self.toast(t("Nothing to download"));
            return;
        }
        self.download(ids);
    }

    /// Queues the download. A manga outside the library is added to it first (without
    /// asking for categories, so as not to interrupt): the library is how the
    /// downloaded chapters are reached.
    fn download(self: &Rc<Self>, ids: Vec<i32>) {
        let in_library = self.details.borrow().as_ref().is_some_and(|d| d.in_library);
        let (api, this, n, manga_id) = (self.api.clone(), self.clone(), ids.len(), self.manga_id);
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || -> (bool, Result<(), String>) {
                if !in_library && let Err(e) = api.set_in_library(manga_id, true) {
                    return (false, Err(e));
                }
                (!in_library, api.enqueue_downloads(&ids))
            })
            .await;
            let Ok((added, result)) = result else { return };
            if added {
                if let Some(d) = this.details.borrow_mut().as_mut() {
                    d.in_library = true;
                }
                this.library_changed();
                this.update_library_button();
            }
            let queued = if n == 1 {
                t("1 chapter queued for download").to_owned()
            } else {
                tr!("{n} chapters queued for download", n)
            };
            match result {
                Ok(()) if added => {
                    let toast = adw::Toast::builder()
                        .title(tr!(
                            "Manga added to the library. {queued}: follow them in Downloads.",
                            queued
                        ))
                        .timeout(6)
                        .build();
                    this.toasts.add_toast(toast);
                }
                Ok(()) => this.toast(&tr!("{queued}: see Downloads", queued)),
                Err(e) if added => this.toast(&tr!(
                    "Manga added to the library, but the download failed: {e}",
                    e
                )),
                Err(e) => this.toast(&tr!("Error: {e}", e)),
            }
        });
    }

    fn delete_download(self: &Rc<Self>, id: i32) {
        let (api, this) = (self.api.clone(), self.clone());
        glib::spawn_future_local(async move {
            match gio::spawn_blocking(move || api.delete_downloads(&[id])).await {
                Ok(Ok(())) => {
                    if let Some(c) = this.chapters.borrow_mut().iter_mut().find(|c| c.id == id) {
                        c.is_downloaded = false;
                    }
                    this.changed.set(true);
                    this.fill_list();
                    this.toast(t("Download deleted"));
                }
                Ok(Err(e)) => this.toast(&tr!("Error: {e}", e)),
                Err(_) => {}
            }
        });
    }

    fn row_factory(self: &Rc<Self>) -> gtk::SignalListItemFactory {
        let factory = gtk::SignalListItemFactory::new();
        let weak = Rc::downgrade(self);
        factory.connect_setup(move |_, item| {
            let item = item.downcast_ref::<gtk::ListItem>().unwrap();
            let name = gtk::Label::builder()
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["chapter-name"])
                .build();
            let subtitle = gtk::Label::builder()
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["dim-label", "caption"])
                .build();
            let text = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(2)
                .hexpand(true)
                .build();
            text.append(&name);
            text.append(&subtitle);
            let bookmarked = gtk::Image::builder()
                .icon_name("user-bookmarks-symbolic")
                .tooltip_text(t("Bookmarked"))
                .css_classes(["accent"])
                .build();
            let downloaded = gtk::Image::builder()
                .icon_name("folder-download-symbolic")
                .tooltip_text(t("Downloaded"))
                .css_classes(["dim-label"])
                .build();
            let toggle_read = gtk::Button::builder()
                .icon_name("object-select-symbolic")
                .valign(gtk::Align::Center)
                .css_classes(["flat", "circular", "toggle-read"])
                .build();
            let row = gtk::Box::builder()
                .spacing(12)
                .css_classes(["chapter-row"])
                .build();
            row.append(&text);
            row.append(&bookmarked);
            row.append(&downloaded);
            row.append(&toggle_read);

            // Context menu (right click)
            let mark = gtk::Button::builder().css_classes(["flat"]).build();
            let mark_previous = gtk::Button::builder()
                .label(t("Mark previous as read"))
                .css_classes(["flat"])
                .build();
            let download = gtk::Button::builder().css_classes(["flat"]).build();
            let menu_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .build();
            menu_box.append(&mark);
            menu_box.append(&mark_previous);
            menu_box.append(&download);
            let popover = gtk::Popover::builder()
                .child(&menu_box)
                .has_arrow(false)
                .build();
            popover.set_parent(&row);

            let data = Rc::new(ChapterRow {
                name,
                subtitle,
                downloaded,
                bookmarked,
                chapter: RefCell::default(),
                toggle_read: toggle_read.clone(),
            });

            let click = gtk::GestureClick::builder()
                .button(gtk::gdk::BUTTON_SECONDARY)
                .build();
            let (d, p, m, dl) = (
                data.clone(),
                popover.clone(),
                mark.clone(),
                download.clone(),
            );
            click.connect_pressed(move |_, _, x, y| {
                let read = d.chapter.borrow().as_ref().is_some_and(|c| c.is_read);
                let downloaded = d.chapter.borrow().as_ref().is_some_and(|c| c.is_downloaded);
                m.set_label(if read {
                    t("Mark as unread")
                } else {
                    t("Mark as read")
                });
                dl.set_label(if downloaded {
                    t("Delete download")
                } else {
                    t("Download")
                });
                p.set_pointing_to(Some(&gtk::gdk::Rectangle::new(x as i32, y as i32, 1, 1)));
                p.popup();
            });
            row.add_controller(click);

            let (d, p, w) = (data.clone(), popover.clone(), weak.clone());
            mark.connect_clicked(move |_| {
                p.popdown();
                let (Some(this), Some(c)) = (w.upgrade(), d.chapter.borrow().clone()) else {
                    return;
                };
                this.set_read(vec![c.id], !c.is_read);
            });
            let (d, p, w) = (data.clone(), popover.clone(), weak.clone());
            mark_previous.connect_clicked(move |_| {
                p.popdown();
                let (Some(this), Some(c)) = (w.upgrade(), d.chapter.borrow().clone()) else {
                    return;
                };
                let ids: Vec<i32> = this
                    .chapters
                    .borrow()
                    .iter()
                    .filter(|o| o.source_order < c.source_order && !o.is_read)
                    .map(|o| o.id)
                    .collect();
                if !ids.is_empty() {
                    this.set_read(ids, true);
                }
            });
            let (d, p, w) = (data.clone(), popover.clone(), weak.clone());
            download.connect_clicked(move |_| {
                p.popdown();
                let (Some(this), Some(c)) = (w.upgrade(), d.chapter.borrow().clone()) else {
                    return;
                };
                if c.is_downloaded {
                    this.delete_download(c.id);
                } else {
                    this.download(vec![c.id]);
                }
            });
            let (d, w) = (data.clone(), weak.clone());
            toggle_read.connect_clicked(move |_| {
                let (Some(this), Some(c)) = (w.upgrade(), d.chapter.borrow().clone()) else {
                    return;
                };
                this.set_read(vec![c.id], !c.is_read);
            });

            item.set_child(Some(&row));
            // SAFETY: always read as `Rc<ChapterRow>` in connect_bind.
            unsafe { row.set_data("row", data) };
        });

        factory.connect_bind(|_, item| {
            let item = item.downcast_ref::<gtk::ListItem>().unwrap();
            let (Some(child), Some(obj)) = (item.child(), item.item()) else {
                return;
            };
            // SAFETY: stored as `Rc<ChapterRow>` in connect_setup.
            let row = unsafe {
                child
                    .data::<Rc<ChapterRow>>("row")
                    .unwrap()
                    .as_ref()
                    .clone()
            };
            let chapter = obj
                .downcast_ref::<glib::BoxedAnyObject>()
                .unwrap()
                .borrow::<Chapter>()
                .clone();

            row.name.set_label(&chapter.name);
            let mut parts = Vec::new();
            let date = fmt::relative_day(chapter.upload_ms() / 1000);
            if !date.is_empty() {
                parts.push(date);
            }
            if let Some(s) = chapter.scanlator.as_ref().filter(|s| !s.is_empty()) {
                parts.push(s.clone());
            }
            if !chapter.is_read && chapter.last_page_read > 0 {
                parts.push(tr!("Page {n}", n = chapter.last_page_read + 1));
            }
            row.subtitle.set_label(&parts.join(" · "));
            row.subtitle.set_visible(!parts.is_empty());
            row.downloaded.set_visible(chapter.is_downloaded);
            row.bookmarked.set_visible(chapter.is_bookmarked);
            row.toggle_read.set_tooltip_text(Some(if chapter.is_read {
                t("Mark as unread")
            } else {
                t("Mark as read")
            }));
            if chapter.is_read {
                child.add_css_class("read");
            } else {
                child.remove_css_class("read");
            }
            *row.chapter.borrow_mut() = Some(chapter);
        });
        factory
    }
}

const DESCRIPTION_MAX_CHARS: usize = 320;
const DESCRIPTION_MAX_LINES: usize = 5;

/// Short version of the description, or `None` if it is already short. Cuts by lines
/// and characters (Pango's line limit applies per paragraph, not to the whole text).
fn collapse(text: &str) -> Option<String> {
    let lines: Vec<&str> = text.lines().collect();
    let mut short = lines[..lines.len().min(DESCRIPTION_MAX_LINES)].join("\n");
    let mut cut = lines.len() > DESCRIPTION_MAX_LINES;
    if short.chars().count() > DESCRIPTION_MAX_CHARS {
        short = short.chars().take(DESCRIPTION_MAX_CHARS).collect();
        if let Some(space) = short.rfind(' ') {
            short.truncate(space);
        }
        cut = true;
    }
    cut.then(|| format!("{}…", short.trim_end()))
}

fn status_label(status: &str) -> &'static str {
    match status {
        "ONGOING" => t("Ongoing"),
        "COMPLETED" => t("Completed"),
        "LICENSED" => t("Licensed"),
        "PUBLISHING_FINISHED" => t("Publishing finished"),
        "CANCELLED" => t("Cancelled"),
        "ON_HIATUS" => t("On hiatus"),
        _ => t("Unknown status"),
    }
}
