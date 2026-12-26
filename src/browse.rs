//! Browse section: installed sources, extensions and repositories, plus the global search entry.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, HashSet};
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, Extension, ExtensionAction, ExtensionStore, Source};
use crate::cards;
use crate::config;
use crate::i18n::{t, tr};

type SourceCallback = Box<dyn Fn(Source)>;
type SearchCallback = Box<dyn Fn(String, Vec<Source>)>;

/// Row of the extension list: section header or extension.
#[derive(Clone)]
enum ExtItem {
    Header(String),
    Ext(Extension),
}

pub struct BrowsePage {
    pub page: adw::NavigationPage,
    api: RefCell<Option<Api>>,
    toasts: adw::ToastOverlay,
    view_stack: adw::ViewStack,
    global_search: gtk::SearchEntry,

    sources: RefCell<Vec<Source>>,
    sources_box: gtk::Box,
    sources_stack: gtk::Stack,
    sources_error: cards::LoadError,

    extensions: RefCell<Vec<Extension>>,
    ext_store: gio::ListStore,
    ext_stack: gtk::Stack,
    ext_status: adw::StatusPage,
    ext_filter: gtk::SearchEntry,
    ext_refresh: gtk::Button,
    /// Extensions with an install/update/removal in progress.
    busy: RefCell<HashSet<String>>,
    ext_loaded: Cell<bool>,
    has_stores: Cell<bool>,

    languages_box: gtk::ListBox,

    on_source: RefCell<Option<SourceCallback>>,
    on_search: RefCell<Option<SearchCallback>>,
}

impl BrowsePage {
    pub fn new(toasts: &adw::ToastOverlay) -> Rc<Self> {
        let view_stack = adw::ViewStack::new();
        let switcher = adw::ViewSwitcher::builder()
            .stack(&view_stack)
            .policy(adw::ViewSwitcherPolicy::Wide)
            .build();
        let global_search = gtk::SearchEntry::builder()
            .placeholder_text(t("Search all sources"))
            .width_chars(26)
            .build();

        // Side panel (on the right), like the global search one: 18+ content and languages
        let panel_button = gtk::ToggleButton::builder()
            .icon_name("sidebar-show-right-symbolic")
            .tooltip_text(t("18+ content and languages"))
            .build();
        let nsfw = adw::SwitchRow::builder()
            .title(t("Show 18+ content"))
            .subtitle(t("Sources and extensions marked as 18+"))
            .active(config::show_nsfw())
            .build();
        let display = adw::PreferencesGroup::builder().title(t("Display")).build();
        display.add(&nsfw);
        let languages_box = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .css_classes(["boxed-list"])
            .build();
        let languages = adw::PreferencesGroup::builder()
            .title(t("Languages"))
            .description(t("Of the sources and extensions shown"))
            .build();
        languages.add(&languages_box);
        let panel_page = adw::PreferencesPage::new();
        panel_page.add(&display);
        panel_page.add(&languages);

        let header = adw::HeaderBar::builder().title_widget(&switcher).build();
        header.pack_end(&panel_button);
        header.pack_end(&global_search);

        // Sources tab
        let sources_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(18)
            .margin_top(18)
            .margin_bottom(24)
            .margin_start(16)
            .margin_end(16)
            .build();
        let sources_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(
                &adw::Clamp::builder()
                    .maximum_size(860)
                    .child(&sources_box)
                    .build(),
            )
            .vexpand(true)
            .build();
        let go_extensions = gtk::Button::builder()
            .label(t("View extensions"))
            .halign(gtk::Align::Center)
            .css_classes(["pill", "suggested-action"])
            .build();
        let sources_empty = adw::StatusPage::builder()
            .icon_name("application-x-addon-symbolic")
            .title(t("No sources"))
            .description(t("Install extensions to get sources to read from."))
            .child(&go_extensions)
            .build();
        let sources_stack = gtk::Stack::builder().vhomogeneous(false).build();
        sources_stack.add_named(&cards::spinner(36), Some("loading"));
        sources_stack.add_named(&sources_scroll, Some("list"));
        sources_stack.add_named(&sources_empty, Some("empty"));
        let sources_error = cards::LoadError::new(&sources_stack);
        view_stack.add_titled_with_icon(
            &sources_stack,
            Some("sources"),
            t("Sources"),
            "system-search-symbolic",
        );

        // Extensions tab
        let ext_filter = gtk::SearchEntry::builder()
            .placeholder_text(t("Filter extensions"))
            .hexpand(true)
            .build();
        let ext_refresh = gtk::Button::builder()
            .icon_name("view-refresh-symbolic")
            .tooltip_text(t("Check the repositories for updates"))
            .build();
        let repos = gtk::Button::builder().label(t("Repositories")).build();
        let ext_toolbar = gtk::Box::builder()
            .spacing(8)
            .margin_top(12)
            .margin_bottom(6)
            .margin_start(16)
            .margin_end(16)
            .build();
        ext_toolbar.append(&ext_filter);
        ext_toolbar.append(&ext_refresh);
        ext_toolbar.append(&repos);

        let ext_store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let ext_list = gtk::ListView::builder()
            .model(&gtk::NoSelection::new(Some(ext_store.clone())))
            .css_classes(["extension-list"])
            .build();
        let ext_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(
                &adw::ClampScrollable::builder()
                    .maximum_size(860)
                    .child(&ext_list)
                    .build(),
            )
            .vexpand(true)
            .build();
        let open_repos = gtk::Button::builder()
            .label(t("Add repository"))
            .halign(gtk::Align::Center)
            .css_classes(["pill", "suggested-action"])
            .build();
        let ext_status = adw::StatusPage::builder().child(&open_repos).build();
        let ext_stack = gtk::Stack::new();
        ext_stack.add_named(&cards::spinner(36), Some("loading"));
        ext_stack.add_named(&ext_scroll, Some("list"));
        ext_stack.add_named(&ext_status, Some("status"));
        let ext_page = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .build();
        ext_page.append(&ext_toolbar);
        ext_page.append(&ext_stack);
        view_stack.add_titled_with_icon(
            &ext_page,
            Some("extensions"),
            t("Extensions"),
            "application-x-addon-symbolic",
        );

        let split = adw::OverlaySplitView::builder()
            .sidebar_position(gtk::PackType::End)
            .sidebar(&panel_page)
            .content(&view_stack)
            .show_sidebar(false)
            .min_sidebar_width(280.0)
            .max_sidebar_width(320.0)
            .build();
        split
            .bind_property("show-sidebar", &panel_button, "active")
            .bidirectional()
            .sync_create()
            .build();

        let view = adw::ToolbarView::new();
        view.add_top_bar(&header);
        view.set_content(Some(&split));
        let page = adw::NavigationPage::builder()
            .title(t("Browse"))
            .tag("browse")
            .child(&view)
            .build();

        let this = Rc::new(Self {
            page,
            api: RefCell::default(),
            toasts: toasts.clone(),
            view_stack,
            global_search,
            sources: RefCell::default(),
            sources_box,
            sources_stack,
            sources_error,
            extensions: RefCell::default(),
            ext_store,
            ext_stack,
            ext_status,
            ext_filter,
            ext_refresh,
            busy: RefCell::default(),
            ext_loaded: Cell::new(false),
            has_stores: Cell::new(false),
            languages_box,
            on_source: RefCell::default(),
            on_search: RefCell::default(),
        });
        ext_list.set_factory(Some(&this.extension_factory()));

        let weak = Rc::downgrade(&this);
        go_extensions.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.view_stack.set_visible_child_name("extensions");
            }
        });
        let weak = Rc::downgrade(&this);
        this.view_stack
            .connect_visible_child_name_notify(move |stack| {
                if let Some(this) = weak.upgrade()
                    && stack.visible_child_name().as_deref() == Some("extensions")
                    && !this.ext_loaded.get()
                {
                    this.load_extensions(false);
                }
            });
        let weak = Rc::downgrade(&this);
        this.ext_filter.connect_search_changed(move |_| {
            if let Some(this) = weak.upgrade() {
                this.fill_extensions();
            }
        });
        let weak = Rc::downgrade(&this);
        this.ext_refresh.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.load_extensions(true);
            }
        });
        for button in [&repos, &open_repos] {
            let weak = Rc::downgrade(&this);
            button.connect_clicked(move |b| {
                if let Some(this) = weak.upgrade() {
                    this.show_repos(b);
                }
            });
        }
        let weak = Rc::downgrade(&this);
        nsfw.connect_active_notify(move |row| {
            config::set_show_nsfw(row.is_active());
            if let Some(this) = weak.upgrade() {
                this.fill_sources();
                this.fill_extensions();
            }
        });
        let weak = Rc::downgrade(&this);
        split.connect_show_sidebar_notify(move |split| {
            if let (true, Some(this)) = (split.shows_sidebar(), weak.upgrade()) {
                this.fill_languages();
            }
        });
        let weak = Rc::downgrade(&this);
        this.global_search.connect_activate(move |entry| {
            let Some(this) = weak.upgrade() else { return };
            let query = entry.text().trim().to_owned();
            if query.is_empty() {
                return;
            }
            // All sources in the chosen languages, 18+ included: the global search
            // queries only the allowed ones and offers to show the 18+ ones in its panel.
            let sources: Vec<Source> = this
                .sources
                .borrow()
                .iter()
                .filter(|s| {
                    config::language_enabled(&s.lang) && s.id != crate::api::LOCAL_SOURCE_ID
                })
                .cloned()
                .collect();
            if sources.is_empty() {
                this.toast(t("No sources installed in the chosen languages"));
                return;
            }
            if let Some(cb) = this.on_search.borrow().as_ref() {
                cb(query, sources);
            }
        });
        let weak = Rc::downgrade(&this);
        this.sources_error.connect_retry(move || {
            if let Some(this) = weak.upgrade() {
                this.sources_stack.set_visible_child_name("loading");
                this.load_sources();
            }
        });
        this
    }

    pub fn connect_source(&self, f: impl Fn(Source) + 'static) {
        *self.on_source.borrow_mut() = Some(Box::new(f));
    }

    pub fn connect_search(&self, f: impl Fn(String, Vec<Source>) + 'static) {
        *self.on_search.borrow_mut() = Some(Box::new(f));
    }

    pub fn set_api(self: &Rc<Self>, api: Api) {
        *self.api.borrow_mut() = Some(api);
        self.load_sources();
    }

    pub fn focus_search(&self) {
        self.global_search.grab_focus();
    }

    fn toast(&self, msg: &str) {
        self.toasts.add_toast(adw::Toast::new(msg));
    }

    fn api(&self) -> Option<Api> {
        self.api.borrow().clone()
    }

    // ---- Sources ------------------------------------------------------------

    pub fn load_sources(self: &Rc<Self>) {
        let Some(api) = self.api() else { return };
        if self.sources.borrow().is_empty() {
            self.sources_stack.set_visible_child_name("loading");
        }
        let this = self.clone();
        glib::spawn_future_local(async move {
            match gio::spawn_blocking(move || api.sources()).await {
                Ok(Ok(sources)) => {
                    *this.sources.borrow_mut() = sources;
                    this.fill_sources();
                }
                Ok(Err(e)) => {
                    if !this.sources_error.show(&this.sources_stack, &e) {
                        this.toast(&tr!("Error listing sources: {e}", e));
                    }
                }
                Err(_) => {
                    this.sources_error
                        .show(&this.sources_stack, t("internal error"));
                }
            }
        });
    }

    fn visible_sources(&self) -> Vec<Source> {
        let nsfw = config::show_nsfw();
        self.sources
            .borrow()
            .iter()
            .filter(|s| config::language_enabled(&s.lang) && (nsfw || !s.is_nsfw))
            .cloned()
            .collect()
    }

    fn fill_sources(self: &Rc<Self>) {
        while let Some(child) = self.sources_box.first_child() {
            self.sources_box.remove(&child);
        }
        let Some(api) = self.api() else { return };
        let mut groups: BTreeMap<(u8, String), Vec<Source>> = BTreeMap::new();
        for source in self.visible_sources() {
            // Local source first, then the languages in alphabetical order by name.
            let key = if source.id == crate::api::LOCAL_SOURCE_ID {
                0
            } else {
                1
            };
            groups
                .entry((key, config::language_name(&source.lang)))
                .or_default()
                .push(source);
        }
        let only_local = groups.keys().all(|(k, _)| *k == 0);
        for ((_, lang), sources) in groups {
            let list = gtk::ListBox::builder()
                .selection_mode(gtk::SelectionMode::None)
                .css_classes(["boxed-list"])
                .build();
            for source in sources {
                let row = adw::ActionRow::builder()
                    .title(&source.display_name)
                    .activatable(true)
                    .build();
                row.add_prefix(&cards::icon(&api, source.icon_url.as_deref(), 32));
                if source.id == crate::api::LOCAL_SOURCE_ID {
                    let dir = crate::server::root_dir().join("local");
                    row.set_subtitle(&glib::markup_escape_text(&tr!(
                        "Files in {dir}",
                        dir = dir.display()
                    )));
                } else if source.supports_latest {
                    row.set_subtitle(t("Popular and latest"));
                }
                if source.is_nsfw {
                    row.add_suffix(
                        &gtk::Label::builder()
                            .label("18+")
                            .valign(gtk::Align::Center)
                            .css_classes(["nsfw-tag"])
                            .build(),
                    );
                }
                row.add_suffix(&gtk::Image::from_icon_name("go-next-symbolic"));
                let weak = Rc::downgrade(self);
                row.connect_activated(move |_| {
                    if let Some(this) = weak.upgrade()
                        && let Some(cb) = this.on_source.borrow().as_ref()
                    {
                        cb(source.clone());
                    }
                });
                list.append(&row);
            }
            let group = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(8)
                .build();
            group.append(
                &gtk::Label::builder()
                    .label(&lang)
                    .xalign(0.0)
                    .css_classes(["heading"])
                    .build(),
            );
            group.append(&list);
            self.sources_box.append(&group);
        }
        self.sources_stack
            .set_visible_child_name(if only_local { "empty" } else { "list" });
    }

    // ---- Languages ----------------------------------------------------------

    fn fill_languages(self: &Rc<Self>) {
        self.languages_box.remove_all();
        // Known languages: from the extensions (if already loaded), the sources and the chosen ones.
        let mut langs: Vec<String> = config::languages();
        let known = self
            .extensions
            .borrow()
            .iter()
            .map(|e| e.lang.clone())
            .chain(self.sources.borrow().iter().map(|s| s.lang.clone()))
            .collect::<Vec<_>>();
        for lang in known {
            if !config::ALWAYS_SHOWN_LANGS.contains(&lang.as_str()) && !langs.contains(&lang) {
                langs.push(lang);
            }
        }
        let enabled = config::languages();
        langs.sort_by_cached_key(|l| (!enabled.contains(l), config::language_name(l)));
        for lang in langs {
            let check = gtk::CheckButton::builder()
                .active(enabled.contains(&lang))
                .valign(gtk::Align::Center)
                .build();
            let row = adw::ActionRow::builder()
                .title(config::language_name(&lang))
                .tooltip_text(&lang)
                .activatable_widget(&check)
                .build();
            row.add_prefix(&check);
            let weak = Rc::downgrade(self);
            check.connect_toggled(move |b| {
                let mut langs = config::languages();
                langs.retain(|l| *l != lang);
                if b.is_active() {
                    langs.push(lang.clone());
                }
                config::set_languages(langs);
                if let Some(this) = weak.upgrade() {
                    this.fill_sources();
                    this.fill_extensions();
                }
            });
            self.languages_box.append(&row);
        }
    }

    // ---- Extensions ---------------------------------------------------------

    fn load_extensions(self: &Rc<Self>, refresh: bool) {
        let Some(api) = self.api() else { return };
        if self.extensions.borrow().is_empty() {
            self.ext_stack.set_visible_child_name("loading");
        }
        self.ext_refresh.set_sensitive(false);
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || {
                let stores = api.stores()?;
                // No local cache yet: the server only knows extensions after reading the indexes.
                let mut list = api.extensions(refresh)?;
                if list.is_empty() && !stores.is_empty() && !refresh {
                    list = api.extensions(true)?;
                }
                Ok::<_, String>((stores, list))
            })
            .await
            .unwrap_or_else(|_| Err(t("internal error").into()));
            this.ext_refresh.set_sensitive(true);
            match result {
                Ok((stores, list)) => {
                    this.ext_loaded.set(true);
                    let updates = list.iter().filter(|e| e.has_update).count();
                    *this.extensions.borrow_mut() = list;
                    this.has_stores.set(!stores.is_empty());
                    this.fill_extensions();
                    if refresh {
                        this.toast(&match updates {
                            0 => t("Extensions are up to date").to_owned(),
                            1 => t("1 update available").to_owned(),
                            n => tr!("{n} updates available", n),
                        });
                    }
                }
                Err(e) => {
                    let e = glib::markup_escape_text(&e);
                    this.show_ext_status(
                        "dialog-error-symbolic",
                        t("Could not list the extensions"),
                        &e,
                        false,
                    );
                }
            }
        });
    }

    fn show_ext_status(&self, icon: &str, title: &str, description: &str, add_button: bool) {
        self.ext_status.set_icon_name(Some(icon));
        self.ext_status.set_title(title);
        self.ext_status.set_description(Some(description));
        if let Some(button) = self.ext_status.child() {
            button.set_visible(add_button);
        }
        self.ext_stack.set_visible_child_name("status");
    }

    fn fill_extensions(&self) {
        if !self.ext_loaded.get() {
            return;
        }
        if !self.has_stores.get() {
            self.show_ext_status(
                "folder-remote-symbolic",
                t("No repositories"),
                t("Extensions come from repositories maintained by the Mihon community. Add a repository's index URL to get started."),
                true,
            );
            return;
        }
        let query = self.ext_filter.text().to_lowercase();
        let nsfw = config::show_nsfw();
        let all = self.extensions.borrow();
        let matches = |e: &&Extension| {
            query.is_empty()
                || e.name.to_lowercase().contains(&query)
                || e.pkg_name.contains(&query)
        };
        // Installed ones always show (even outside the languages); available ones follow the filter.
        let updates: Vec<&Extension> = all
            .iter()
            .filter(|e| e.is_installed && e.has_update)
            .filter(matches)
            .collect();
        let installed: Vec<&Extension> = all
            .iter()
            .filter(|e| e.is_installed && !e.has_update)
            .filter(matches)
            .collect();
        let available: Vec<&Extension> = all
            .iter()
            .filter(|e| {
                !e.is_installed && config::language_enabled(&e.lang) && (nsfw || !e.is_nsfw)
            })
            .filter(matches)
            .collect();

        let mut items = Vec::new();
        for (title, list) in [
            (t("Updates"), &updates),
            (t("Installed"), &installed),
            (t("Available"), &available),
        ] {
            if list.is_empty() {
                continue;
            }
            items.push(glib::BoxedAnyObject::new(ExtItem::Header(format!(
                "{title} · {}",
                list.len()
            ))));
            items.extend(
                list.iter()
                    .map(|e| glib::BoxedAnyObject::new(ExtItem::Ext((*e).clone()))),
            );
        }
        let empty = items.is_empty();
        self.ext_store.splice(0, self.ext_store.n_items(), &items);
        if empty {
            self.show_ext_status(
                "system-search-symbolic",
                t("No extensions"),
                t("Nothing matches the filter or the chosen languages."),
                false,
            );
        } else {
            self.ext_stack.set_visible_child_name("list");
        }
    }

    fn run_action(self: &Rc<Self>, ext: Extension, action: ExtensionAction) {
        let Some(api) = self.api() else { return };
        self.busy.borrow_mut().insert(ext.pkg_name.clone());
        self.fill_extensions();
        let this = self.clone();
        glib::spawn_future_local(async move {
            let pkg = ext.pkg_name.clone();
            let result = gio::spawn_blocking(move || {
                api.extension_action(&pkg, action)?;
                api.extensions(false)
            })
            .await
            .unwrap_or_else(|_| Err(t("internal error").into()));
            this.busy.borrow_mut().remove(&ext.pkg_name);
            match result {
                Ok(list) => {
                    *this.extensions.borrow_mut() = list;
                    this.toast(&match action {
                        ExtensionAction::Install => tr!("{name} installed", name = ext.name),
                        ExtensionAction::Update => tr!("{name} updated", name = ext.name),
                        ExtensionAction::Uninstall => tr!("{name} removed", name = ext.name),
                    });
                    this.load_sources();
                }
                Err(e) => this.toast(&format!("{}: {e}", ext.name)),
            }
            this.fill_extensions();
        });
    }

    fn extension_factory(self: &Rc<Self>) -> gtk::SignalListItemFactory {
        let factory = gtk::SignalListItemFactory::new();
        factory.connect_setup(|_, item| {
            let item = item.downcast_ref::<gtk::ListItem>().unwrap();
            item.set_activatable(false);
            item.set_child(Some(&gtk::Box::new(gtk::Orientation::Horizontal, 0)));
        });
        let weak = Rc::downgrade(self);
        factory.connect_bind(move |_, item| {
            let item = item.downcast_ref::<gtk::ListItem>().unwrap();
            let (Some(this), Some(obj), Some(container)) = (
                weak.upgrade(),
                item.item(),
                item.child().and_downcast::<gtk::Box>(),
            ) else {
                return;
            };
            // Rows are simple and cheap: rebuilt on every bind.
            while let Some(child) = container.first_child() {
                container.remove(&child);
            }
            let entry = obj
                .downcast_ref::<glib::BoxedAnyObject>()
                .unwrap()
                .borrow::<ExtItem>()
                .clone();
            match entry {
                ExtItem::Header(title) => {
                    container.set_css_classes(&["extension-header"]);
                    container.append(
                        &gtk::Label::builder()
                            .label(&title)
                            .xalign(0.0)
                            .hexpand(true)
                            .css_classes(["heading"])
                            .build(),
                    );
                }
                ExtItem::Ext(ext) => {
                    container.set_css_classes(&["extension-row"]);
                    container.set_spacing(12);
                    if let Some(api) = this.api() {
                        container.append(&cards::icon(&api, ext.icon_url.as_deref(), 36));
                    }
                    let text = gtk::Box::builder()
                        .orientation(gtk::Orientation::Vertical)
                        .hexpand(true)
                        .valign(gtk::Align::Center)
                        .build();
                    text.append(
                        &gtk::Label::builder()
                            .label(&ext.name)
                            .xalign(0.0)
                            .ellipsize(gtk::pango::EllipsizeMode::End)
                            .css_classes(["heading"])
                            .build(),
                    );
                    let mut subtitle = format!(
                        "{} · v{}",
                        config::language_name(&ext.lang),
                        ext.version_name
                    );
                    if ext.is_obsolete {
                        subtitle.push_str(&format!(" · {}", t("obsolete")));
                    }
                    text.append(
                        &gtk::Label::builder()
                            .label(&subtitle)
                            .xalign(0.0)
                            .css_classes(["dim-label", "caption"])
                            .build(),
                    );
                    container.append(&text);
                    if ext.is_nsfw {
                        container.append(
                            &gtk::Label::builder()
                                .label("18+")
                                .valign(gtk::Align::Center)
                                .css_classes(["nsfw-tag"])
                                .build(),
                        );
                    }

                    if this.busy.borrow().contains(&ext.pkg_name) {
                        container.append(&cards::spinner(24));
                        return;
                    }
                    let mut actions = Vec::new();
                    if ext.is_installed && ext.has_update {
                        actions.push((t("Update"), ExtensionAction::Update, "suggested-action"));
                    }
                    if ext.is_installed {
                        actions.push((t("Remove"), ExtensionAction::Uninstall, "flat"));
                    } else {
                        actions.push((t("Install"), ExtensionAction::Install, "suggested-action"));
                    }
                    for (label, action, class) in actions {
                        let button = gtk::Button::builder()
                            .label(label)
                            .valign(gtk::Align::Center)
                            .css_classes(["pill", "small-pill", class])
                            .build();
                        let (weak, ext) = (Rc::downgrade(&this), ext.clone());
                        button.connect_clicked(move |_| {
                            if let Some(this) = weak.upgrade() {
                                this.run_action(ext.clone(), action);
                            }
                        });
                        container.append(&button);
                    }
                }
            }
        });
        factory
    }

    // ---- Repositories -------------------------------------------------------

    fn show_repos(self: &Rc<Self>, parent: &gtk::Button) {
        let Some(api) = self.api() else { return };
        let list = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .css_classes(["boxed-list"])
            .build();
        let entry = adw::EntryRow::builder()
            .title(t("Repository index URL"))
            .show_apply_button(true)
            .build();
        let hint = gtk::Label::builder()
            .label(t("Use the index URL published by the repository (it ends in <tt>index.min.json</tt> or <tt>index.pb</tt>)."))
            .use_markup(true)
            .wrap(true)
            .xalign(0.0)
            .css_classes(["dim-label", "caption"])
            .build();
        let add_list = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .css_classes(["boxed-list"])
            .build();
        add_list.append(&entry);
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(12)
            .margin_top(12)
            .margin_bottom(18)
            .margin_start(18)
            .margin_end(18)
            .build();
        content.append(&list);
        content.append(&add_list);
        content.append(&hint);
        let view = adw::ToolbarView::new();
        view.add_top_bar(&adw::HeaderBar::new());
        view.set_content(Some(&content));
        let dialog = adw::Dialog::builder()
            .title(t("Repositories"))
            .content_width(560)
            .child(&view)
            .build();
        crate::dialogs::close_on_escape(&dialog);

        let refresh_list: Rc<dyn Fn()> = {
            let (api, list, this) = (api.clone(), list.clone(), Rc::downgrade(self));
            Rc::new(move || {
                let (api, list, this) = (api.clone(), list.clone(), this.clone());
                glib::spawn_future_local(async move {
                    let stores: Vec<ExtensionStore> = gio::spawn_blocking(move || api.stores())
                        .await
                        .ok()
                        .and_then(Result::ok)
                        .unwrap_or_default();
                    list.remove_all();
                    list.set_visible(!stores.is_empty());
                    for store in stores {
                        let row = adw::ActionRow::builder()
                            .title(store.name.as_deref().unwrap_or(t("Repository")))
                            .subtitle(&store.index_url)
                            .subtitle_selectable(true)
                            .build();
                        let remove = gtk::Button::builder()
                            .icon_name("user-trash-symbolic")
                            .tooltip_text(t("Remove repository"))
                            .valign(gtk::Align::Center)
                            .css_classes(["flat", "circular"])
                            .build();
                        let (this, url) = (this.clone(), store.index_url.clone());
                        remove.connect_clicked(move |b| {
                            let Some(this) = this.upgrade() else { return };
                            b.set_sensitive(false);
                            this.change_store(url.clone(), false, b.clone().upcast());
                        });
                        row.add_suffix(&remove);
                        list.append(&row);
                    }
                });
            })
        };
        refresh_list();

        let weak = Rc::downgrade(self);
        entry.connect_apply(move |entry| {
            let Some(this) = weak.upgrade() else { return };
            let url = entry.text().trim().to_owned();
            if url.is_empty() {
                return;
            }
            entry.set_sensitive(false);
            this.change_store(url, true, entry.clone().upcast());
        });

        // When a repository changes, the dialog itself updates.
        let weak = Rc::downgrade(self);
        let refresh = refresh_list.clone();
        let entry_weak = entry.downgrade();
        let handler = self.ext_store.connect_items_changed(move |_, _, _, _| {
            if weak.upgrade().is_some() {
                refresh();
                if let Some(entry) = entry_weak.upgrade() {
                    entry.set_sensitive(true);
                    entry.set_text("");
                }
            }
        });
        let store = self.ext_store.clone();
        let handler = RefCell::new(Some(handler));
        dialog.connect_closed(move |_| {
            if let Some(h) = handler.take() {
                store.disconnect(h);
            }
        });
        dialog.present(Some(parent));
    }

    fn change_store(self: &Rc<Self>, url: String, add: bool, widget: gtk::Widget) {
        let Some(api) = self.api() else { return };
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || {
                if add {
                    api.add_store(&url)
                } else {
                    api.remove_store(&url)
                }?;
                Ok::<_, String>((api.stores()?, api.extensions(true)?))
            })
            .await
            .unwrap_or_else(|_| Err(t("internal error").into()));
            widget.set_sensitive(true);
            match result {
                Ok((stores, list)) => {
                    *this.extensions.borrow_mut() = list;
                    this.ext_loaded.set(true);
                    this.has_stores.set(!stores.is_empty());
                    this.toast(if add {
                        t("Repository added")
                    } else {
                        t("Repository removed")
                    });
                    this.fill_extensions();
                    this.load_sources();
                    // Ensures the dialog is notified even if the list stayed the same.
                    let n = this.ext_store.n_items();
                    this.ext_store.items_changed(0, n, n);
                }
                Err(e) => this.toast(&tr!("Error: {e}", e)),
            }
        });
    }
}
