//! Library page: category tabs, instant search and virtualized cover grid.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, Library, LibraryManga};
use crate::cards::{self, CardItem};
use crate::i18n::{t, tr};

/// Active category filter.
#[derive(Clone, Copy, PartialEq)]
enum CategoryFilter {
    All,
    /// Manga without any category (the server's default category).
    Uncategorized,
    Id(i32),
}

pub struct LibraryPage {
    pub widget: adw::ToolbarView,
    pub header: adw::HeaderBar,
    pub search: gtk::SearchEntry,
    refresh: gtk::Button,
    api: RefCell<Option<Api>>,
    store: gio::ListStore,
    filter: gtk::CustomFilter,
    filtered: gtk::FilterListModel,
    query: RefCell<String>,
    category: Cell<CategoryFilter>,
    tabs: gtk::Box,
    tabs_revealer: gtk::Revealer,
    stack: gtk::Stack,
    empty: adw::StatusPage,
    error: cards::LoadError,
    loads: cards::Loads,
    toasts: adw::ToastOverlay,
    on_open: RefCell<Option<Box<dyn Fn(&LibraryManga)>>>,
    on_update: RefCell<Option<Box<dyn Fn()>>>,
    on_content_changed: RefCell<Option<Box<dyn Fn(bool)>>>,
}

impl LibraryPage {
    pub fn new(toasts: &adw::ToastOverlay) -> Rc<Self> {
        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let filter = gtk::CustomFilter::new(|_| true);
        let filtered = gtk::FilterListModel::new(Some(store.clone()), Some(filter.clone()));

        // Search and update only make sense with manga in the library; they stay
        // disabled until it loads with content (see update_empty_state).
        let search = gtk::SearchEntry::builder()
            .placeholder_text(t("Search the library  (Ctrl+F)"))
            .width_chars(28)
            .sensitive(false)
            .build();
        let refresh = gtk::Button::builder()
            .icon_name("view-refresh-symbolic")
            .tooltip_text(t("Update library  (F5)"))
            .sensitive(false)
            .build();

        let header = adw::HeaderBar::builder()
            .title_widget(
                &gtk::Label::builder()
                    .label(t("Library"))
                    .css_classes(["page-title"])
                    .build(),
            )
            .build();
        let manage_categories = gtk::Button::builder()
            .icon_name("view-list-symbolic")
            .tooltip_text(t("Manage categories"))
            .build();
        header.pack_end(&refresh);
        header.pack_end(&manage_categories);
        header.pack_end(&search);

        let tabs = gtk::Box::builder()
            .spacing(6)
            .css_classes(["tab-row"])
            .build();
        let tabs_scroll = gtk::ScrolledWindow::builder()
            .vscrollbar_policy(gtk::PolicyType::Never)
            .child(&tabs)
            .build();
        let tabs_revealer = gtk::Revealer::builder().child(&tabs_scroll).build();

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .build();

        let empty = adw::StatusPage::builder()
            .icon_name("view-grid-symbolic")
            .title(t("Your library is empty"))
            .description(t("Use <b>Browse</b> to find manga and add them here."))
            .build();
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::Crossfade)
            .build();
        stack.add_named(&cards::spinner(36), Some("loading"));
        stack.add_named(&scroller, Some("grid"));
        stack.add_named(&empty, Some("empty"));
        let error = cards::LoadError::new(&stack);

        let widget = adw::ToolbarView::new();
        widget.add_top_bar(&header);
        widget.add_top_bar(&tabs_revealer);
        widget.set_content(Some(&stack));

        let page = Rc::new(Self {
            widget,
            header,
            search,
            refresh: refresh.clone(),
            api: RefCell::default(),
            store,
            filter,
            filtered,
            query: RefCell::default(),
            category: Cell::new(CategoryFilter::All),
            tabs,
            tabs_revealer,
            stack,
            empty,
            error,
            loads: cards::Loads::default(),
            toasts: toasts.clone(),
            on_open: RefCell::default(),
            on_update: RefCell::default(),
            on_content_changed: RefCell::default(),
        });

        let weak = Rc::downgrade(&page);
        page.filter.set_filter_func(move |obj| {
            let Some(page) = weak.upgrade() else {
                return true;
            };
            let manga = obj
                .downcast_ref::<glib::BoxedAnyObject>()
                .unwrap()
                .borrow::<LibraryManga>();
            page.matches(&manga)
        });

        let weak = Rc::downgrade(&page);
        page.filtered.connect_items_changed(move |_, _, _, _| {
            if let Some(page) = weak.upgrade() {
                page.update_empty_state();
            }
        });

        let weak = Rc::downgrade(&page);
        page.search.connect_search_changed(move |entry| {
            if let Some(page) = weak.upgrade() {
                *page.query.borrow_mut() = entry.text().to_lowercase();
                page.filter.changed(gtk::FilterChange::Different);
                page.update_empty_state();
            }
        });

        let weak = Rc::downgrade(&page);
        manage_categories.connect_clicked(move |b| {
            let Some(page) = weak.upgrade() else { return };
            let Some(api) = page.api.borrow().clone() else {
                return;
            };
            let weak = Rc::downgrade(&page);
            crate::categories::manage(&api, b, move || {
                if let Some(page) = weak.upgrade() {
                    page.reload();
                }
            });
        });

        let weak = Rc::downgrade(&page);
        page.error.connect_retry(move || {
            if let Some(page) = weak.upgrade() {
                page.stack.set_visible_child_name("loading");
                page.reload();
            }
        });

        let weak = Rc::downgrade(&page);
        refresh.connect_clicked(move |_| {
            if let Some(page) = weak.upgrade() {
                page.update_library();
            }
        });

        let (weak_api, weak_open) = (Rc::downgrade(&page), Rc::downgrade(&page));
        let grid = cards::grid::<LibraryManga>(
            &page.filtered,
            move || weak_api.upgrade().and_then(|p| p.api.borrow().clone()),
            move |manga| {
                if let Some(page) = weak_open.upgrade()
                    && let Some(cb) = page.on_open.borrow().as_ref()
                {
                    cb(&manga);
                }
            },
        );
        scroller.set_child(Some(&grid));
        page
    }

    pub fn connect_open(&self, f: impl Fn(&LibraryManga) + 'static) {
        *self.on_open.borrow_mut() = Some(Box::new(f));
    }

    pub fn set_api(self: &Rc<Self>, api: Api) {
        *self.api.borrow_mut() = Some(api);
        self.reload();
    }

    fn matches(&self, manga: &LibraryManga) -> bool {
        let in_category = match self.category.get() {
            CategoryFilter::All => true,
            CategoryFilter::Uncategorized => manga.categories.iter().all(|&c| c == 0),
            CategoryFilter::Id(id) => manga.categories.contains(&id),
        };
        let query = self.query.borrow();
        in_category && (query.is_empty() || manga.title.to_lowercase().contains(query.as_str()))
    }

    pub fn has_content(&self) -> bool {
        self.store.n_items() > 0
    }

    fn update_empty_state(&self) {
        let has_content = self.has_content();
        self.refresh.set_sensitive(has_content);
        self.search.set_sensitive(has_content);
        if !has_content && !self.search.text().is_empty() {
            // Library emptied with a search active: the search goes away too.
            self.search.set_text("");
        }
        if self.filtered.n_items() > 0 {
            self.stack.set_visible_child_name("grid");
            return;
        }
        if self.store.n_items() == 0 {
            self.empty.set_icon_name(Some("view-grid-symbolic"));
            self.empty.set_title(t("Your library is empty"));
            self.empty.set_description(Some(t(
                "Use <b>Browse</b> to find manga and add them here.",
            )));
        } else {
            self.empty.set_icon_name(Some("system-search-symbolic"));
            self.empty.set_title(t("Nothing found"));
            self.empty
                .set_description(Some(t("No manga in this category matches your search.")));
        }
        self.stack.set_visible_child_name("empty");
    }

    pub fn reload(self: &Rc<Self>) {
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        let (page, load) = (self.clone(), self.loads.start());
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || api.library()).await;
            if !page.loads.is_latest(load) {
                return;
            }
            let error = match result {
                Ok(Ok(library)) => return page.populate(library),
                Ok(Err(e)) => tr!("Error loading the library: {e}", e),
                Err(_) => t("Error loading the library").to_owned(),
            };
            // A first load that failed gets the error page with a retry button; with
            // the library already on screen, it stays, and a notification says so.
            if !page.error.show(&page.stack, &error) {
                page.toast(&error);
            }
        });
    }

    /// Who handles the library update (the Updates page, which shows the progress).
    pub fn connect_update(&self, f: impl Fn() + 'static) {
        *self.on_update.borrow_mut() = Some(Box::new(f));
    }

    /// Notified on every reload with `true` if the library has manga.
    pub fn connect_content_changed(&self, f: impl Fn(bool) + 'static) {
        *self.on_content_changed.borrow_mut() = Some(Box::new(f));
    }

    pub fn update_library(&self) {
        if !self.has_content() {
            return;
        }
        if let Some(cb) = self.on_update.borrow().as_ref() {
            self.toast(t("Checking for new chapters… (progress in Updates)"));
            cb();
        }
    }

    fn toast(&self, msg: &str) {
        self.toasts.add_toast(adw::Toast::new(msg));
    }

    fn populate(self: &Rc<Self>, library: Library) {
        cards::set_library_ids(library.mangas.iter().map(|m| m.id));
        self.store.splice(
            0,
            self.store.n_items(),
            &cards::boxed(library.mangas.iter().cloned()),
        );
        self.build_tabs(&library);
        self.filter.changed(gtk::FilterChange::Different);
        self.update_empty_state();
        if let Some(cb) = self.on_content_changed.borrow().as_ref() {
            cb(self.has_content());
        }
    }

    fn build_tabs(self: &Rc<Self>, library: &Library) {
        while let Some(child) = self.tabs.first_child() {
            self.tabs.remove(&child);
        }
        let user_categories: Vec<_> = library.categories.iter().filter(|c| !c.default).collect();
        let uncategorized = library
            .mangas
            .iter()
            .filter(|m| m.categories.iter().all(|&c| c == 0))
            .count();

        let mut entries = vec![(
            CategoryFilter::All,
            t("All").to_owned(),
            library.mangas.len(),
        )];
        for c in &user_categories {
            let count = library
                .mangas
                .iter()
                .filter(|m| m.categories.contains(&c.id))
                .count();
            entries.push((CategoryFilter::Id(c.id), c.name.clone(), count));
        }
        if !user_categories.is_empty() && uncategorized > 0 {
            entries.push((
                CategoryFilter::Uncategorized,
                t("Uncategorized").to_owned(),
                uncategorized,
            ));
        }
        // The selected category may be gone after a reload.
        if !entries.iter().any(|(f, _, _)| *f == self.category.get()) {
            self.category.set(CategoryFilter::All);
        }

        let mut group: Option<gtk::ToggleButton> = None;
        for (filter, name, count) in entries {
            let label = gtk::Box::builder().spacing(8).build();
            label.append(&gtk::Label::new(Some(&name)));
            label.append(
                &gtk::Label::builder()
                    .label(count.to_string())
                    .css_classes(["tab-count"])
                    .build(),
            );
            let button = gtk::ToggleButton::builder()
                .child(&label)
                .active(filter == self.category.get())
                .css_classes(["flat"])
                .build();
            button.set_group(group.as_ref());
            group.get_or_insert(button.clone());

            let weak = Rc::downgrade(self);
            button.connect_toggled(move |b| {
                if let (true, Some(page)) = (b.is_active(), weak.upgrade()) {
                    page.category.set(filter);
                    page.filter.changed(gtk::FilterChange::Different);
                    page.update_empty_state();
                }
            });
            self.tabs.append(&button);
        }
        self.tabs_revealer
            .set_reveal_child(!user_categories.is_empty());
    }
}

impl CardItem for LibraryManga {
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
        LibraryManga::cover_path(self)
    }
    fn unread(&self) -> i32 {
        self.unread
    }
    fn downloaded(&self) -> i32 {
        self.downloaded
    }
}
