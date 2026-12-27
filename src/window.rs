//! Main window: navigation sidebar, content pages and reader.

use std::any::Any;
use std::cell::{Cell, RefCell};
use std::path::PathBuf;
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gio, glib};

use crate::APP_ID;
use crate::api::{Api, Source};
use crate::book;
use crate::browse::BrowsePage;
use crate::cards;
use crate::details::DetailsPage;
use crate::downloads::DownloadsPage;
use crate::history::HistoryPage;
use crate::i18n::{mark, t, tr};
use crate::library::LibraryPage;
use crate::reader::{self, Reader};
use crate::search::GlobalSearchPage;
use crate::server::{self, Event};
use crate::settings::SettingsPage;
use crate::source::SourcePage;
use crate::updates::UpdatesPage;

/// (id, title, icon)
/// How long quitting waits for the reading progress to reach the server.
const SHUTDOWN_WAIT: std::time::Duration = std::time::Duration::from_secs(5);
/// How long the screens wait, after the reader closes, for the server to confirm the
/// progress before they reload anyway.
const PROGRESS_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

const PAGES: &[(&str, &str, &str)] = &[
    ("library", mark("Library"), "view-grid-symbolic"),
    ("updates", mark("Updates"), "emblem-synchronizing-symbolic"),
    ("history", mark("History"), "document-open-recent-symbolic"),
    ("browse", mark("Browse"), "system-search-symbolic"),
    ("downloads", mark("Downloads"), "folder-download-symbolic"),
    ("settings", mark("Settings"), "emblem-system-symbolic"),
];

/// The server runs once at a time, and only from the first screen that needs it.
#[derive(Clone, Copy, PartialEq, Eq)]
enum ServerState {
    /// Nothing needed it yet: only local files were opened.
    NotStarted,
    /// Starting or in use; an external one too.
    Active,
    /// Failed or exited: only the "Try again" button starts it. Also while quitting.
    Stopped,
}

struct Ui {
    root: gtk::Stack,
    /// Screen the server's state asks for; a local file may be open over it.
    screen: Cell<&'static str>,
    loading: adw::StatusPage,
    progress: gtk::ProgressBar,
    error: adw::StatusPage,
    library: Rc<LibraryPage>,
    browse: Rc<BrowsePage>,
    updates: Rc<UpdatesPage>,
    history: Rc<HistoryPage>,
    downloads: Rc<DownloadsPage>,
    settings: Rc<SettingsPage>,
    content: gtk::Stack,
    library_nav: adw::NavigationView,
    updates_nav: adw::NavigationView,
    history_nav: adw::NavigationView,
    browse_nav: adw::NavigationView,
    toasts: adw::ToastOverlay,
    api: RefCell<Option<Api>>,
    /// Open details pages (in any navigation stack).
    details: RefCell<Vec<Rc<DetailsPage>>>,
    /// Keeps the other stacked pages (sources, search) alive until they leave the stack.
    pushed: RefCell<Vec<(adw::NavigationPage, Rc<dyn Any>)>>,
    reader: RefCell<Option<Rc<Reader>>>,
    server: Cell<ServerState>,
    server_pid: Cell<Option<u32>>,
    /// Counts navigations (opening a page or the reader, changing section): an
    /// answer that arrives after a newer one is dropped instead of replacing it.
    navigation: Cell<u64>,
}

impl Ui {
    /// Records a navigation and returns its number.
    fn navigate(&self) -> u64 {
        self.navigation.set(self.navigation.get() + 1);
        self.navigation.get()
    }

    fn is_current(&self, navigation: u64) -> bool {
        self.navigation.get() == navigation
    }
}

thread_local! {
    /// There is a single window; files opened by the system arrive from outside it.
    static UI: RefCell<Weak<Ui>> = RefCell::new(Weak::new());
}

/// Opened without a file: shows the window, with the library and the server it needs.
pub fn activate(app: &adw::Application) {
    build(app);
    if let Some(ui) = UI.with_borrow(Weak::upgrade) {
        ensure_server(&ui);
    }
}

/// Opens the first file received (command line or file manager) in the reader,
/// creating the window if needed. The server waits until the reader is closed.
pub fn open_files(app: &adw::Application, files: &[gio::File]) {
    build(app);
    let Some(ui) = UI.with_borrow(Weak::upgrade) else {
        return;
    };
    if let Some(path) = files.iter().find_map(|f| f.path()) {
        open_file(&ui, path);
    }
    // Without a local path among them, the window is on the library.
    ensure_server(&ui);
}

fn build(app: &adw::Application) {
    if let Some(window) = app.active_window() {
        window.present();
        return;
    }

    let window = adw::ApplicationWindow::builder()
        .application(app)
        .title("Traçô")
        .icon_name(APP_ID)
        .default_width(1280)
        .default_height(820)
        .width_request(420)
        .height_request(400)
        .build();
    let toasts = adw::ToastOverlay::new();
    let root = gtk::Stack::builder()
        .transition_type(gtk::StackTransitionType::Crossfade)
        .build();

    // Loading screen
    let progress = gtk::ProgressBar::builder()
        .visible(false)
        .width_request(320)
        .halign(gtk::Align::Center)
        .build();
    let loading_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(24)
        .build();
    loading_box.append(&cards::spinner(40));
    loading_box.append(&progress);
    let loading = adw::StatusPage::builder()
        .icon_name(APP_ID)
        .title("Traçô")
        .description(t("Starting server…"))
        .child(&loading_box)
        .css_classes(["brand-status"])
        .build();
    root.add_named(&with_header(&loading), Some("loading"));

    // Error screen
    let retry = gtk::Button::builder()
        .label(t("Try again"))
        .halign(gtk::Align::Center)
        .css_classes(["pill", "suggested-action"])
        .build();
    let error = adw::StatusPage::builder()
        .icon_name("dialog-error-symbolic")
        .title(t("Could not start the server"))
        .child(&retry)
        .build();
    root.add_named(&with_header(&error), Some("error"));

    // Main content: library and browse are roots of navigation stacks
    // (library → details; browse → source/search → details).
    let library = LibraryPage::new(&toasts);
    let library_nav = adw::NavigationView::new();
    library_nav.add(
        &adw::NavigationPage::builder()
            .title(t("Library"))
            .tag("library")
            .child(&library.widget)
            .build(),
    );
    let browse = BrowsePage::new(&toasts);
    let browse_nav = adw::NavigationView::new();
    browse_nav.add(&browse.page);
    let updates = UpdatesPage::new(&toasts);
    let updates_nav = adw::NavigationView::new();
    updates_nav.add(&updates.page);
    let history = HistoryPage::new(&toasts);
    let history_nav = adw::NavigationView::new();
    history_nav.add(&history.page);
    let downloads = DownloadsPage::new(&toasts);
    let settings = SettingsPage::new(&toasts);
    let content = gtk::Stack::builder()
        .transition_type(gtk::StackTransitionType::Crossfade)
        .transition_duration(120)
        .build();
    for (name, title, icon) in PAGES {
        match *name {
            "library" => content.add_named(&library_nav, Some(name)),
            "updates" => content.add_named(&updates_nav, Some(name)),
            "history" => content.add_named(&history_nav, Some(name)),
            "browse" => content.add_named(&browse_nav, Some(name)),
            "downloads" => content.add_named(&downloads.widget, Some(name)),
            "settings" => content.add_named(&settings.widget, Some(name)),
            _ => content.add_named(&placeholder(t(title), icon), Some(name)),
        };
    }
    let (sidebar, sidebar_list) = build_sidebar(&content);
    let split = adw::OverlaySplitView::builder()
        .sidebar(&sidebar)
        .content(&content)
        .min_sidebar_width(200.0)
        .max_sidebar_width(232.0)
        .build();
    root.add_named(&split, Some("main"));

    // Narrow window: the sidebar becomes a drawer, opened by the button in the library.
    let sidebar_toggle = gtk::ToggleButton::builder()
        .icon_name("sidebar-show-symbolic")
        .tooltip_text(t("Show menu"))
        .build();
    split
        .bind_property("show-sidebar", &sidebar_toggle, "active")
        .bidirectional()
        .sync_create()
        .build();
    split
        .bind_property("collapsed", &sidebar_toggle, "visible")
        .sync_create()
        .build();
    library.header.pack_start(&sidebar_toggle);
    let breakpoint =
        adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 860sp").unwrap());
    breakpoint.add_setter(&split, "collapsed", Some(&true.to_value()));
    window.add_breakpoint(breakpoint);

    toasts.set_child(Some(&root));
    window.set_content(Some(&toasts));

    let ui = Rc::new(Ui {
        root,
        screen: Cell::new("loading"),
        loading,
        progress,
        error,
        library,
        browse,
        updates,
        history,
        downloads,
        settings,
        content: content.clone(),
        library_nav,
        updates_nav,
        history_nav,
        browse_nav,
        toasts,
        api: RefCell::default(),
        details: RefCell::default(),
        pushed: RefCell::default(),
        reader: RefCell::default(),
        server: Cell::new(ServerState::NotStarted),
        server_pid: Cell::new(None),
        navigation: Cell::new(0),
    });
    let weak = Rc::downgrade(&ui);
    ui.content.connect_visible_child_notify(move |_| {
        if let Some(ui) = weak.upgrade() {
            ui.navigate();
        }
    });
    UI.with_borrow_mut(|w| *w = Rc::downgrade(&ui));
    install_open_actions(app, &window, &ui);

    let weak = Rc::downgrade(&ui);
    ui.library.connect_open(move |manga| {
        if let Some(ui) = weak.upgrade() {
            open_details(&ui, &ui.library_nav, manga.id, &manga.title);
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.browse.connect_source(move |source| {
        if let Some(ui) = weak.upgrade() {
            open_source(&ui, source, None);
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.browse.connect_search(move |query, sources| {
        let Some(ui) = weak.upgrade() else { return };
        let Some(api) = ui.api.borrow().clone() else {
            return;
        };
        let page = GlobalSearchPage::new(api, &query, sources);
        let w = Rc::downgrade(&ui);
        page.connect_open(move |manga| {
            if let Some(ui) = w.upgrade() {
                open_details(&ui, &ui.browse_nav, manga.id, &manga.title);
            }
        });
        let w = Rc::downgrade(&ui);
        page.connect_source(move |source, query| {
            if let Some(ui) = w.upgrade() {
                open_source(&ui, source, Some(query));
            }
        });
        push(&ui, &ui.browse_nav, &page.page, page.clone());
    });
    let weak = Rc::downgrade(&ui);
    crate::cards::connect_library_added(move || {
        if let Some(ui) = weak.upgrade() {
            ui.library.reload();
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.library.connect_content_changed(move |has_content| {
        if let Some(ui) = weak.upgrade() {
            ui.updates.set_library_has_content(has_content);
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.library.connect_update(move || {
        if let Some(ui) = weak.upgrade() {
            ui.updates.update_library();
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.updates.connect_library_changed(move || {
        if let Some(ui) = weak.upgrade() {
            ui.library.reload();
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.settings.connect_restored(move || {
        if let Some(ui) = weak.upgrade() {
            ui.library.reload();
            ui.browse.load_sources();
            ui.updates.reload();
            ui.history.reload();
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.downloads.connect_finished(move || {
        if let Some(ui) = weak.upgrade() {
            ui.library.reload();
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.updates.connect_read(move |manga, chapter| {
        if let Some(ui) = weak.upgrade() {
            open_reader_at(&ui, manga, chapter);
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.updates.connect_manga(move |id, title| {
        if let Some(ui) = weak.upgrade() {
            open_details(&ui, &ui.updates_nav, id, &title);
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.history.connect_read(move |manga, chapter| {
        if let Some(ui) = weak.upgrade() {
            open_reader_at(&ui, manga, chapter);
        }
    });
    let weak = Rc::downgrade(&ui);
    ui.history.connect_manga(move |id, title| {
        if let Some(ui) = weak.upgrade() {
            open_details(&ui, &ui.history_nav, id, &title);
        }
    });
    // Sections whose data changes from outside (reading, updating) reload when shown.
    let weak = Rc::downgrade(&ui);
    content.connect_visible_child_name_notify(move |stack| {
        let Some(ui) = weak.upgrade() else { return };
        match stack.visible_child_name().as_deref() {
            Some("updates") => ui.updates.reload(),
            Some("history") => ui.history.reload(),
            _ => {}
        }
    });

    for nav in [
        &ui.library_nav,
        &ui.updates_nav,
        &ui.history_nav,
        &ui.browse_nav,
    ] {
        let weak = Rc::downgrade(&ui);
        nav.connect_popped(move |_, popped| {
            let Some(ui) = weak.upgrade() else { return };
            ui.pushed.borrow_mut().retain(|(page, _)| page != popped);
            let mut changed = false;
            ui.details.borrow_mut().retain(|d| {
                let gone = &d.page == popped;
                changed |= gone && d.changed();
                !gone
            });
            if changed {
                ui.library.reload();
            }
        });
    }

    let weak = Rc::downgrade(&ui);
    retry.connect_clicked(move |_| {
        if let Some(ui) = weak.upgrade() {
            start_server(&ui);
        }
    });

    install_shortcuts(&window, &ui, &sidebar_list, &content);
    install_section_home(&ui, &sidebar_list);

    // This closure holds the strong reference that keeps the `Ui` alive along with the app.
    let ui_owner = ui.clone();
    app.connect_shutdown(move |_| {
        let ui = &ui_owner;
        // Closing the reader below must not start the server now.
        ui.server.set(ServerState::Stopped);
        if let Some(reader) = ui.reader.take() {
            reader.close();
        }
        // The last page read and the trackers must reach the server before it stops;
        // a server that does not answer only delays quitting by this much.
        match crate::progress::wait(SHUTDOWN_WAIT) {
            crate::progress::Outcome::Saved => {}
            crate::progress::Outcome::Failed => {
                eprintln!("traco: quitting with reading progress that could not be saved")
            }
            crate::progress::Outcome::TimedOut | crate::progress::Outcome::Pending => {
                eprintln!("traco: quitting before the server confirmed the reading progress")
            }
        }
        if let Some(pid) = ui.server_pid.take() {
            // SIGTERM lets the server close the database cleanly.
            unsafe { libc::kill(pid as i32, libc::SIGTERM) };
        }
    });

    window.present();
    // Problems with the preferences file: rare, and worth reading in full.
    let parent = window.downgrade();
    crate::config::on_problem(move |message| {
        let dialog = adw::AlertDialog::builder()
            .heading(t("Preferences"))
            .body(message)
            .build();
        dialog.add_response("close", t("Close"));
        dialog.present(parent.upgrade().as_ref());
    });
}

fn push(ui: &Ui, nav: &adw::NavigationView, page: &adw::NavigationPage, owner: Rc<dyn Any>) {
    ui.pushed.borrow_mut().push((page.clone(), owner));
    nav.push(page);
}

fn open_source(ui: &Rc<Ui>, source: Source, query: Option<String>) {
    let Some(api) = ui.api.borrow().clone() else {
        return;
    };
    let page = SourcePage::new(api, source, query);
    let weak = Rc::downgrade(ui);
    page.connect_open(move |manga| {
        if let Some(ui) = weak.upgrade() {
            open_details(&ui, &ui.browse_nav, manga.id, &manga.title);
        }
    });
    push(ui, &ui.browse_nav, &page.page, page.clone());
}

fn open_details(ui: &Rc<Ui>, nav: &adw::NavigationView, manga_id: i32, title: &str) {
    let Some(api) = ui.api.borrow().clone() else {
        return;
    };
    ui.navigate();
    let details = DetailsPage::new(api, manga_id, title, &ui.toasts);
    let (weak_ui, weak_details) = (Rc::downgrade(ui), Rc::downgrade(&details));
    details.connect_read(move |manga, chapters, index| {
        if let Some(ui) = weak_ui.upgrade() {
            let Some(api) = ui.api.borrow().clone() else {
                return;
            };
            open_reader(
                &ui,
                weak_details.clone(),
                reader::Source::Server {
                    api,
                    manga,
                    chapters,
                    index,
                },
            );
        }
    });
    let weak_ui = Rc::downgrade(ui);
    details.connect_library_changed(move || {
        if let Some(ui) = weak_ui.upgrade() {
            ui.library.reload();
        }
    });
    nav.push(&details.page);
    ui.details.borrow_mut().push(details);
}

/// Opens the reader straight at a chapter (updates, history).
fn open_reader_at(ui: &Rc<Ui>, manga_id: i32, chapter_id: i32) {
    let Some(api) = ui.api.borrow().clone() else {
        return;
    };
    let ui = ui.clone();
    let navigation = ui.navigate();
    glib::spawn_future_local(async move {
        let result = gio::spawn_blocking(move || api.manga(manga_id, false)).await;
        // The user went elsewhere meanwhile, or asked for another chapter.
        if !ui.is_current(navigation) {
            return;
        }
        match result {
            Ok(Ok((manga, chapters))) => {
                // The chapter may have left the source; opening another would be a surprise.
                let Some(index) = chapters.iter().position(|c| c.id == chapter_id) else {
                    ui.toasts
                        .add_toast(adw::Toast::new(t("This chapter is no longer available")));
                    return;
                };
                let Some(api) = ui.api.borrow().clone() else {
                    return;
                };
                open_reader(
                    &ui,
                    Weak::new(),
                    reader::Source::Server {
                        api,
                        manga,
                        chapters,
                        index,
                    },
                );
            }
            Ok(Err(e)) => ui.toasts.add_toast(adw::Toast::new(&tr!("Error: {e}", e))),
            Err(_) => ui.toasts.add_toast(adw::Toast::new(t("internal error"))),
        }
    });
}

/// Details visible now, if any.
fn visible_details(ui: &Ui) -> Option<Rc<DetailsPage>> {
    ui.details
        .borrow()
        .iter()
        .find(|d| d.page.is_mapped())
        .cloned()
}

fn open_file(ui: &Rc<Ui>, path: PathBuf) {
    open_reader(ui, Weak::new(), reader::Source::File(path));
}

fn open_reader(ui: &Rc<Ui>, from: Weak<DetailsPage>, source: reader::Source) {
    ui.navigate();
    if let Some(old) = ui.reader.take() {
        old.close_silently();
    }
    if let Some(old) = ui.root.child_by_name("reader") {
        ui.root.remove(&old);
    }
    let reader = Reader::new(source);
    let manga_id = reader.manga_id();
    let (weak, closed) = (Rc::downgrade(ui), Rc::downgrade(&reader));
    reader.connect_close(move || {
        let Some(ui) = weak.upgrade() else { return };
        ui.root.set_visible_child_name(ui.screen.get());
        ensure_server(&ui);
        // The progress saved on closing is already queued: the screens reload once the
        // server has it, or they would show the state from before.
        // Asked about this manga only: a failure in another one is not this reader's.
        let flushed = crate::progress::flush(manga_id);
        // Sends the progress to the linked tracking services (if any), after the
        // progress saved on closing. Also on quitting, when `ui.reader` is already gone.
        if let (Some(api), Some(manga_id)) = (ui.api.borrow().clone(), manga_id) {
            crate::progress::track(api, manga_id);
        }
        let (weak, from) = (Rc::downgrade(&ui), from.clone());
        glib::spawn_future_local(async move {
            let outcome =
                gio::spawn_blocking(move || crate::progress::outcome(&flushed, PROGRESS_WAIT))
                    .await;
            let Some(ui) = weak.upgrade() else { return };
            match outcome {
                Ok(crate::progress::Outcome::Saved) => {}
                Ok(crate::progress::Outcome::Failed) => ui
                    .toasts
                    .add_toast(adw::Toast::new(t("Could not save the reading progress"))),
                Ok(crate::progress::Outcome::TimedOut | crate::progress::Outcome::Pending)
                | Err(_) => ui.toasts.add_toast(adw::Toast::new(t(
                    "The server has not confirmed the reading progress yet",
                ))),
            }
            if let Some(details) = from.upgrade() {
                details.mark_changed();
                details.reload();
            }
            // Reading changes counters, history and the read state in the updates.
            ui.library.reload();
            ui.history.reload();
            ui.updates.reload();
        });
        // The reader is still on the call stack; release it on the next cycle. A file that
        // arrives before that already replaced it, and its reader is not this one's to remove.
        let closed = closed.clone();
        glib::idle_add_local_once(move || {
            let old = ui
                .reader
                .borrow_mut()
                .take_if(|current| closed.ptr_eq(&Rc::downgrade(current)));
            if let Some(old) = old {
                ui.root.remove(&old.widget);
            }
        });
    });
    ui.root.add_named(&reader.widget, Some("reader"));
    ui.root.set_visible_child_name("reader");
    reader.widget.grab_focus();
    *ui.reader.borrow_mut() = Some(reader);
}

/// "Open file" (Ctrl+O) and "Open folder" (Ctrl+Shift+O): work on any
/// screen, including while the server starts.
fn install_open_actions(app: &adw::Application, window: &adw::ApplicationWindow, ui: &Rc<Ui>) {
    let open_file_action = gio::SimpleAction::new("open-file", None);
    let (w, weak) = (window.clone(), Rc::downgrade(ui));
    open_file_action.connect_activate(move |_, _| {
        let filter = gtk::FileFilter::new();
        filter.set_name(Some(t("Comics, PDF and images")));
        for ext in book::ARCHIVE_EXTENSIONS
            .iter()
            .chain(book::IMAGE_EXTENSIONS)
        {
            filter.add_suffix(ext);
        }
        let filters = gio::ListStore::new::<gtk::FileFilter>();
        filters.append(&filter);
        let dialog = gtk::FileDialog::builder()
            .title(t("Open file"))
            .filters(&filters)
            .default_filter(&filter)
            .build();
        let weak = weak.clone();
        dialog.open(Some(&w), gio::Cancellable::NONE, move |result| {
            if let (Ok(file), Some(ui)) = (result, weak.upgrade())
                && let Some(path) = file.path()
            {
                open_file(&ui, path);
            }
        });
    });
    window.add_action(&open_file_action);

    let open_folder_action = gio::SimpleAction::new("open-folder", None);
    let (w, weak) = (window.clone(), Rc::downgrade(ui));
    open_folder_action.connect_activate(move |_, _| {
        let dialog = gtk::FileDialog::builder()
            .title(t("Open image folder"))
            .build();
        let weak = weak.clone();
        dialog.select_folder(Some(&w), gio::Cancellable::NONE, move |result| {
            if let (Ok(file), Some(ui)) = (result, weak.upgrade())
                && let Some(path) = file.path()
            {
                open_file(&ui, path);
            }
        });
    });
    window.add_action(&open_folder_action);
    app.set_accels_for_action("win.open-file", &["<Control>o"]);
    app.set_accels_for_action("win.open-folder", &["<Control><Shift>o"]);

    let menu = gio::Menu::new();
    menu.append(Some(t("Open image folder…")), Some("win.open-folder"));
    let open = adw::SplitButton::builder()
        .icon_name("document-open-symbolic")
        .tooltip_text(t("Open file: CBZ, CBR, CB7, CBT, PDF or images  (Ctrl+O)"))
        .dropdown_tooltip(t("More ways to open"))
        .menu_model(&menu)
        .action_name("win.open-file")
        .build();
    ui.library.header.pack_end(&open);
}

fn with_header(child: &impl IsA<gtk::Widget>) -> adw::ToolbarView {
    let view = adw::ToolbarView::new();
    view.add_top_bar(&adw::HeaderBar::builder().show_title(false).build());
    view.set_content(Some(child));
    view
}

fn placeholder(title: &str, icon: &str) -> adw::ToolbarView {
    let view = adw::ToolbarView::new();
    view.add_top_bar(
        &adw::HeaderBar::builder()
            .title_widget(
                &gtk::Label::builder()
                    .label(title)
                    .css_classes(["page-title"])
                    .build(),
            )
            .build(),
    );
    view.set_content(Some(
        &adw::StatusPage::builder()
            .icon_name(icon)
            .title(title)
            .description(t("Under construction"))
            .build(),
    ));
    view
}

fn build_sidebar(content: &gtk::Stack) -> (adw::ToolbarView, gtk::ListBox) {
    let list = gtk::ListBox::builder()
        .css_classes(["navigation-sidebar"])
        .build();
    for (name, title, icon) in PAGES {
        let row_box = gtk::Box::builder().spacing(12).build();
        row_box.append(&gtk::Image::from_icon_name(icon));
        row_box.append(&gtk::Label::new(Some(t(title))));
        let row = gtk::ListBoxRow::builder()
            .child(&row_box)
            .name(*name)
            .build();
        list.append(&row);
    }
    let content = content.clone();
    list.connect_row_selected(move |_, row| {
        if let Some(row) = row {
            content.set_visible_child_name(&row.widget_name());
        }
    });
    list.select_row(list.row_at_index(0).as_ref());

    let brand = gtk::Box::builder().spacing(8).build();
    brand.append(
        &gtk::Image::builder()
            .icon_name(APP_ID)
            .pixel_size(26)
            .build(),
    );
    brand.append(
        &gtk::Label::builder()
            .label("traçô")
            .css_classes(["brand"])
            .build(),
    );
    let header = adw::HeaderBar::builder().title_widget(&brand).build();
    // The brand already shows the app icon: removes "icon" from the system button layout
    // (e.g. "icon:minimize,maximize,close") so that it does not appear twice.
    if let Some(settings) = gtk::Settings::default() {
        let sync = {
            let header = header.downgrade();
            move |s: &gtk::Settings| {
                if let Some(header) = header.upgrade() {
                    let layout = s.gtk_decoration_layout().unwrap_or_default();
                    header.set_decoration_layout(Some(&strip_icon(&layout)));
                }
            }
        };
        sync(&settings);
        settings.connect_gtk_decoration_layout_notify(sync);
    }
    let view = adw::ToolbarView::new();
    view.add_top_bar(&header);
    view.set_content(Some(
        &gtk::ScrolledWindow::builder()
            .child(&list)
            .vexpand(true)
            .build(),
    ));
    view.add_css_class("sidebar-pane");
    (view, list)
}

/// Removes the "icon" item from both sides of a GTK decoration layout.
fn strip_icon(layout: &str) -> String {
    layout
        .split(':')
        .map(|side| {
            side.split(',')
                .filter(|b| b.trim() != "icon")
                .collect::<Vec<_>>()
                .join(",")
        })
        .collect::<Vec<_>>()
        .join(":")
}

/// Clicking again on the section that is already open goes back to its home page
/// (closes stacked searches, sources and manga), like the tabs on a phone.
fn install_section_home(ui: &Rc<Ui>, nav: &gtk::ListBox) {
    // The click that switches sections also activates the row; that activation does not count.
    // The mark only lasts until the end of the current event: switching with the keyboard
    // (Alt+N) does not cause the next activation to be ignored.
    let just_selected = Rc::new(Cell::new(false));
    let flag = just_selected.clone();
    nav.connect_row_selected(move |_, _| {
        flag.set(true);
        let flag = flag.clone();
        glib::idle_add_local_once(move || flag.set(false));
    });
    let weak = Rc::downgrade(ui);
    nav.connect_row_activated(move |_, row| {
        if just_selected.replace(false) {
            return;
        }
        let Some(ui) = weak.upgrade() else { return };
        let (stack, tag) = match row.widget_name().as_str() {
            "library" => (&ui.library_nav, "library"),
            "updates" => (&ui.updates_nav, "updates"),
            "history" => (&ui.history_nav, "history"),
            "browse" => (&ui.browse_nav, "browse"),
            _ => return,
        };
        stack.pop_to_tag(tag);
    });
}

fn install_shortcuts(
    window: &adw::ApplicationWindow,
    ui: &Rc<Ui>,
    nav: &gtk::ListBox,
    content: &gtk::Stack,
) {
    let controller = gtk::ShortcutController::new();
    controller.set_scope(gtk::ShortcutScope::Global);
    // Navigation shortcuts only work outside the reader, which has its own.
    let add = |trigger: &str, f: Box<dyn Fn() + 'static>| {
        let weak = Rc::downgrade(ui);
        controller.add_shortcut(gtk::Shortcut::new(
            gtk::ShortcutTrigger::parse_string(trigger),
            Some(gtk::CallbackAction::new(move |_, _| {
                let in_main = weak
                    .upgrade()
                    .is_some_and(|ui| ui.root.visible_child_name().as_deref() == Some("main"));
                if !in_main {
                    return glib::Propagation::Proceed;
                }
                f();
                glib::Propagation::Stop
            })),
        ));
    };

    for i in 0..PAGES.len() {
        let nav = nav.clone();
        add(
            &format!("<Alt>{}", i + 1),
            Box::new(move || nav.select_row(nav.row_at_index(i as i32).as_ref())),
        );
    }
    {
        // In Browse, Ctrl+F goes to the global search; in the other sections, to the library.
        let (ui, nav, content) = (Rc::downgrade(ui), nav.clone(), content.clone());
        add(
            "<Control>f|slash",
            Box::new(move || {
                let Some(ui) = ui.upgrade() else { return };
                if content.visible_child_name().as_deref() == Some("browse") {
                    ui.browse_nav.pop_to_tag("browse");
                    ui.browse.focus_search();
                    return;
                }
                if !ui.library.has_content() {
                    return;
                }
                if content.visible_child_name().as_deref() != Some("library") {
                    nav.select_row(nav.row_at_index(0).as_ref());
                }
                ui.library_nav.pop_to_tag("library");
                ui.library.search.grab_focus();
            }),
        );
    }
    {
        let ui = Rc::downgrade(ui);
        add(
            "F5|<Control>r",
            Box::new(move || {
                let Some(ui) = ui.upgrade() else { return };
                if let Some(details) = visible_details(&ui) {
                    details.load(true);
                } else {
                    match ui.content.visible_child_name().as_deref() {
                        Some("browse") => ui.browse.load_sources(),
                        Some("history") => ui.history.reload(),
                        Some("library") => ui.library.update_library(),
                        _ => ui.updates.update_library(),
                    }
                }
            }),
        );
    }
    window.add_controller(controller);

    // Ctrl+Q closes the window from anywhere, including the reader.
    let quit = gtk::ShortcutController::new();
    quit.set_scope(gtk::ShortcutScope::Global);
    let w = window.clone();
    quit.add_shortcut(gtk::Shortcut::new(
        gtk::ShortcutTrigger::parse_string("<Control>q"),
        Some(gtk::CallbackAction::new(move |_, _| {
            w.close();
            glib::Propagation::Stop
        })),
    ));
    window.add_controller(quit);
}

/// Shows the screen for the server's current state. Local files do not depend on
/// the server: one that is open stays, and the screen appears when it is closed.
fn show_screen(ui: &Ui, name: &'static str) {
    ui.screen.set(name);
    let reading_file = ui.root.visible_child_name().as_deref() == Some("reader")
        && ui
            .reader
            .borrow()
            .as_ref()
            .is_some_and(|r| r.manga_id().is_none());
    if !reading_file {
        ui.root.set_visible_child_name(name);
    }
}

/// Starts the server the first time a screen other than the reader is shown: a local
/// file does not need it, and a chapter only opens with it already running.
fn ensure_server(ui: &Rc<Ui>) {
    let reading = ui.root.visible_child_name().as_deref() == Some("reader");
    if ui.server.get() == ServerState::NotStarted && !reading {
        start_server(ui);
    }
}

fn start_server(ui: &Rc<Ui>) {
    if ui.server.replace(ServerState::Active) == ServerState::Active {
        return;
    }
    show_screen(ui, "loading");
    ui.loading.set_description(Some(t("Starting server…")));
    ui.progress.set_visible(false);

    let (tx, rx) = async_channel::unbounded();
    server::spawn(tx);
    let ui = ui.clone();
    glib::spawn_future_local(async move {
        while let Ok(event) = rx.recv().await {
            match event {
                Event::Status(msg) => ui.loading.set_description(Some(&msg)),
                Event::Progress(fraction) => {
                    ui.progress.set_visible(true);
                    ui.progress.set_fraction(fraction);
                }
                Event::Ready(api, pid) => {
                    ui.server_pid.set(pid);
                    *ui.api.borrow_mut() = Some(api.clone());
                    ui.library.set_api(api.clone());
                    ui.updates.set_api(api.clone());
                    ui.history.set_api(api.clone());
                    ui.downloads.set_api(api.clone());
                    ui.settings.set_api(api.clone());
                    ui.browse.set_api(api);
                    show_screen(&ui, "main");
                }
                Event::Failed(msg) => {
                    ui.server.set(ServerState::Stopped);
                    ui.error
                        .set_description(Some(&glib::markup_escape_text(&msg)));
                    show_screen(&ui, "error");
                }
                Event::Exited(status) => {
                    ui.server.set(ServerState::Stopped);
                    ui.server_pid.set(None);
                    ui.error.set_title(t("The server has stopped"));
                    ui.error
                        .set_description(Some(&glib::markup_escape_text(&status)));
                    show_screen(&ui, "error");
                }
            }
        }
    });
}
