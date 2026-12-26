//! Settings: appearance (local), library updates and downloads (on the server)
//! and app information.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::{Value, json};

use crate::api::{Api, RestoreError, ServerSettings, Tracker};
use crate::i18n::{mark, t, tr};
use crate::theme::{Scheme, Theme};
use crate::{cards, config, fmt, server, theme, tracking};

/// (label, hours) of the automatic update interval. The server requires ≥ 6 h.
const INTERVALS: &[(&str, f64)] = &[
    (mark("Off"), 0.0),
    (mark("Every 6 hours"), 6.0),
    (mark("Every 12 hours"), 12.0),
    (mark("Once a day"), 24.0),
    (mark("Every 2 days"), 48.0),
    (mark("Once a week"), 168.0),
];

pub struct SettingsPage {
    pub widget: adw::ToolbarView,
    api: RefCell<Option<Api>>,
    toasts: adw::ToastOverlay,
    skip_unread: adw::SwitchRow,
    skip_not_started: adw::SwitchRow,
    skip_completed: adw::SwitchRow,
    interval: adw::ComboRow,
    update_info: adw::SwitchRow,
    auto_download: adw::SwitchRow,
    cbz: adw::SwitchRow,
    server_version: adw::ActionRow,
    trackers: adw::PreferencesGroup,
    tracker_rows: RefCell<Vec<adw::ActionRow>>,
    restore_row: adw::ActionRow,
    /// A restore whose end was not seen (the server stopped answering, it stalled, or it
    /// was sent without an answer): it may still run, so another one does not start
    /// before asking the server about it, or the user saying so (see [`unconfirmed_after`]).
    unconfirmed_restore: RefCell<Option<Unconfirmed>>,
    on_restored: RefCell<Option<Box<dyn Fn()>>>,
    /// While filling the controls with the server's values, does not write anything back.
    loading: Cell<bool>,
    /// Only the answer to the latest load of the server's settings, or of the trackers, is
    /// used; a change made by the user also leaves the loads before it unused.
    settings_loads: cards::Loads,
    tracker_loads: cards::Loads,
    /// Changes not sent yet, and whether the controls load again once they are.
    saving: RefCell<Saving>,
    /// Groups of server settings: disabled until their values arrive, so a change is
    /// never shown as made while it would be ignored.
    server_groups: [adw::PreferencesGroup; 2],
}

impl SettingsPage {
    pub fn new(toasts: &adw::ToastOverlay) -> Rc<Self> {
        let switch = |title: &str, subtitle: &str| {
            adw::SwitchRow::builder()
                .title(title)
                .subtitle(subtitle)
                .build()
        };

        let skip_unread = switch(
            t("Skip manga with unread chapters"),
            t("Does not check for new chapters while there are some left to read"),
        );
        let skip_not_started = switch(
            t("Skip manga you haven't started"),
            t("Manga of which you have not read any chapter yet"),
        );
        let skip_completed = switch(
            t("Skip completed manga"),
            t("Titles with “Completed” status on the source"),
        );
        let interval = adw::ComboRow::builder()
            .title(t("Automatic update"))
            .model(&gtk::StringList::new(
                &INTERVALS.iter().map(|&(l, _)| t(l)).collect::<Vec<_>>(),
            ))
            .build();
        let update_info = switch(
            t("Update covers and details"),
            t("Along with the chapters (slower)"),
        );
        let library = adw::PreferencesGroup::builder()
            .title(t("Library update"))
            .description(t(
                "These apply to the refresh button and to the automatic update.",
            ))
            .build();
        for row in [
            skip_unread.upcast_ref::<gtk::Widget>(),
            skip_not_started.upcast_ref(),
            skip_completed.upcast_ref(),
            interval.upcast_ref(),
            update_info.upcast_ref(),
        ] {
            library.add(row);
        }

        let auto_download = switch(
            t("Download new chapters"),
            t("When an update finds new chapters"),
        );
        let cbz = switch(
            t("Save as CBZ"),
            t("One file per chapter instead of a folder of images"),
        );
        let downloads = adw::PreferencesGroup::builder()
            .title(t("Downloads"))
            .build();
        downloads.add(&auto_download);
        downloads.add(&cbz);

        let data_dir = server::root_dir();
        let folder = adw::ActionRow::builder()
            .title(t("Data folder"))
            .subtitle(glib::markup_escape_text(&data_dir.display().to_string()))
            .activatable(true)
            .build();
        folder.add_suffix(&gtk::Image::from_icon_name("folder-open-symbolic"));
        folder.connect_activated(move |row| {
            let window = row.root().and_downcast::<gtk::Window>();
            let file = gio::File::for_path(&data_dir);
            gtk::FileLauncher::new(Some(&file)).launch(
                window.as_ref(),
                gio::Cancellable::NONE,
                |_| {},
            );
        });
        let app_version = adw::ActionRow::builder()
            .title("Traçô")
            .subtitle(env!("CARGO_PKG_VERSION"))
            .tooltip_text(t("See what's new in this version"))
            .activatable(true)
            .build();
        app_version.add_suffix(&gtk::Image::from_icon_name("go-next-symbolic"));
        app_version.connect_activated(|row| crate::changelog::show(row));
        let server_version = adw::ActionRow::builder()
            .title("Suwayomi-Server")
            .subtitle("…")
            .build();
        let about = adw::PreferencesGroup::builder().title(t("About")).build();
        about.add(&app_version);
        about.add(&server_version);
        about.add(&folder);

        let trackers = adw::PreferencesGroup::builder()
            .title(t("Tracking"))
            .description(t("Syncs your reading progress with external services. Link each manga from its own page."))
            .build();

        let restore_row = adw::ActionRow::builder()
            .title(t("Restore backup"))
            .subtitle(t("A .tachibk file from Mihon, Tachiyomi or Suwayomi"))
            .activatable(true)
            .build();
        restore_row.add_suffix(&gtk::Image::from_icon_name("document-open-symbolic"));
        let create_row = adw::ActionRow::builder()
            .title(t("Create backup"))
            .subtitle(t("Library, categories, progress, history and tracking"))
            .activatable(true)
            .build();
        create_row.add_suffix(&gtk::Image::from_icon_name("document-save-symbolic"));
        let backup = adw::PreferencesGroup::builder().title(t("Backup")).build();
        backup.add(&restore_row);
        backup.add(&create_row);

        let prefs = adw::PreferencesPage::new();
        prefs.add(&appearance());
        prefs.add(&library);
        prefs.add(&downloads);
        prefs.add(&trackers);
        prefs.add(&backup);
        prefs.add(&about);

        let widget = adw::ToolbarView::new();
        widget.add_top_bar(
            &adw::HeaderBar::builder()
                .title_widget(
                    &gtk::Label::builder()
                        .label(t("Settings"))
                        .css_classes(["page-title"])
                        .build(),
                )
                .build(),
        );
        widget.set_content(Some(&prefs));

        let this = Rc::new(Self {
            widget,
            api: RefCell::default(),
            toasts: toasts.clone(),
            skip_unread,
            skip_not_started,
            skip_completed,
            interval,
            update_info,
            auto_download,
            cbz,
            server_version,
            trackers,
            tracker_rows: RefCell::default(),
            restore_row: restore_row.clone(),
            unconfirmed_restore: RefCell::default(),
            on_restored: RefCell::default(),
            loading: Cell::new(true),
            settings_loads: cards::Loads::default(),
            tracker_loads: cards::Loads::default(),
            saving: RefCell::default(),
            server_groups: [library.clone(), downloads.clone()],
        });
        for group in &this.server_groups {
            group.set_sensitive(false);
        }
        let weak = Rc::downgrade(&this);
        restore_row.connect_activated(move |_| {
            if let Some(this) = weak.upgrade() {
                this.start_restore();
            }
        });
        let weak = Rc::downgrade(&this);
        create_row.connect_activated(move |_| {
            if let Some(this) = weak.upgrade() {
                this.save_backup();
            }
        });

        for (row, key) in [
            (&this.skip_unread, "excludeUnreadChapters"),
            (&this.skip_not_started, "excludeNotStarted"),
            (&this.skip_completed, "excludeCompleted"),
            (&this.update_info, "updateMangas"),
            (&this.auto_download, "autoDownloadNewChapters"),
            (&this.cbz, "downloadAsCbz"),
        ] {
            let weak = Rc::downgrade(&this);
            row.connect_active_notify(move |r| {
                if let Some(this) = weak.upgrade() {
                    this.save(key, json!(r.is_active()));
                }
            });
        }
        let weak = Rc::downgrade(&this);
        this.interval.connect_selected_notify(move |r| {
            if let Some(this) = weak.upgrade()
                && let Some((_, hours)) = INTERVALS.get(r.selected() as usize)
            {
                this.save("globalUpdateInterval", json!(hours));
            }
        });
        let weak = Rc::downgrade(&this);
        this.widget.connect_map(move |_| {
            if let Some(this) = weak.upgrade() {
                this.load();
                this.load_trackers();
            }
        });
        this
    }

    pub fn set_api(&self, api: Api) {
        *self.api.borrow_mut() = Some(api);
    }

    /// Called after a successful restore (to reload everything).
    pub fn connect_restored(&self, f: impl Fn() + 'static) {
        *self.on_restored.borrow_mut() = Some(Box::new(f));
    }

    fn toast(&self, msg: &str) {
        self.toasts.add_toast(adw::Toast::new(msg));
    }

    fn run<T: Send + 'static>(
        self: &Rc<Self>,
        f: impl FnOnce(&Api) -> Result<T, String> + Send + 'static,
        done: impl FnOnce(&Rc<Self>, T) + 'static,
    ) {
        self.run_then(f, |this, result| match result {
            Ok(v) => done(this, v),
            Err(e) => this.toast(&tr!("Error: {e}", e)),
        });
    }

    /// Like `run`, but `finish` also receives the failure, to undo what the start
    /// changed in the interface. Without a server it fails at once.
    fn run_then<T: Send + 'static>(
        self: &Rc<Self>,
        f: impl FnOnce(&Api) -> Result<T, String> + Send + 'static,
        finish: impl FnOnce(&Rc<Self>, Result<T, String>) + 'static,
    ) {
        let Some(api) = self.api.borrow().clone() else {
            finish(self, Err(t("The server is not running").into()));
            return;
        };
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || f(&api))
                .await
                .unwrap_or_else(|_| Err(t("internal error").into()));
            finish(&this, result);
        });
    }

    // ---- Tracking -----------------------------------------------------------

    fn load_trackers(self: &Rc<Self>) {
        let load = self.tracker_loads.start();
        self.run_then(
            |api| api.trackers(),
            move |this, result| match result {
                _ if !this.tracker_loads.is_latest(load) => {}
                Ok(trackers) => this.fill_trackers(trackers),
                Err(e) => this.toast(&tr!("Error: {e}", e)),
            },
        );
    }

    fn fill_trackers(self: &Rc<Self>, trackers: Vec<Tracker>) {
        for row in self.tracker_rows.borrow_mut().drain(..) {
            self.trackers.remove(&row);
        }
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        for tracker in trackers {
            let row = adw::ActionRow::builder()
                .title(&tracker.name)
                .subtitle(if tracker.is_logged_in {
                    t("Connected")
                } else {
                    t("Not connected")
                })
                .build();
            row.add_prefix(&cards::icon(&api, tracker.icon.as_deref(), 28));
            let button = gtk::Button::builder()
                .label(if tracker.is_logged_in {
                    t("Log out")
                } else {
                    t("Log in")
                })
                .valign(gtk::Align::Center)
                .css_classes(if tracker.is_logged_in {
                    vec!["pill", "small-pill"]
                } else {
                    vec!["pill", "small-pill", "suggested-action"]
                })
                .build();
            let weak = Rc::downgrade(self);
            button.connect_clicked(move |b| {
                let Some(this) = weak.upgrade() else { return };
                if tracker.is_logged_in {
                    let id = tracker.id;
                    this.run(
                        move |api| api.logout_tracker(id),
                        |this, _| this.load_trackers(),
                    );
                } else if let Some(api) = this.api.borrow().clone() {
                    let w = Rc::downgrade(&this);
                    tracking::login(&api, &tracker, b, &this.toasts, move || {
                        if let Some(this) = w.upgrade() {
                            this.load_trackers();
                        }
                    });
                }
            });
            row.add_suffix(&button);
            self.trackers.add(&row);
            self.tracker_rows.borrow_mut().push(row);
        }
    }

    // ---- Backup -------------------------------------------------------------

    fn window(&self) -> Option<gtk::Window> {
        self.widget.root().and_downcast()
    }

    /// Starts choosing a backup, unless a restore whose end was not seen may still run: the
    /// server is asked about it first. Still running, it is followed again; ended, or not
    /// known to the server any more, the new one goes ahead; with no answer, only if the
    /// user says so.
    fn start_restore(self: &Rc<Self>) {
        let unconfirmed = self.unconfirmed_restore.borrow().clone();
        let id = match unconfirmed {
            None => return self.pick_backup(),
            // No id to ask about.
            Some(Unconfirmed::Sent) => return self.confirm_over_unconfirmed(),
            Some(Unconfirmed::Started(id)) => id,
        };
        self.restore_row.set_sensitive(false);
        let asked = id.clone();
        self.run_then(
            move |api| api.restore_status(&asked),
            move |this, status| match previous_restore(
                status
                    .as_ref()
                    .map(|s| s.as_ref().map(|s| s.state.as_str())),
            ) {
                Previous::Ended => {
                    this.note(RestoreEvent::PreviousEnded);
                    this.restore_row.set_sensitive(true);
                    this.pick_backup();
                }
                Previous::Running => {
                    let (dialog, progress) = this.progress_dialog(t("Restoring…"));
                    this.follow_restore(id, dialog, progress);
                }
                Previous::Unknown => this.confirm_over_unconfirmed(),
            },
        );
    }

    fn confirm_over_unconfirmed(self: &Rc<Self>) {
        let dialog = adw::AlertDialog::builder()
            .heading(t("Restore backup"))
            .body(t("The end of the previous restore could not be confirmed: it may still be running on the server, and another one now could mix with it. Restore anyway?"))
            .build();
        dialog.add_responses(&[("cancel", t("Cancel")), ("restore", t("Restore anyway"))]);
        dialog.set_response_appearance("restore", adw::ResponseAppearance::Destructive);
        let weak = Rc::downgrade(self);
        dialog.connect_response(None, move |_, response| {
            let Some(this) = weak.upgrade() else { return };
            this.restore_row.set_sensitive(true);
            if response == "restore" {
                // For this attempt only: given up before it starts, the previous one is
                // still asked about next time.
                this.note(RestoreEvent::Overridden);
                this.pick_backup();
            }
        });
        dialog.present(self.window().as_ref());
    }

    fn pick_backup(self: &Rc<Self>) {
        let filter = gtk::FileFilter::new();
        filter.set_name(Some(t("Backups (.tachibk, .proto.gz)")));
        for pattern in ["*.tachibk", "*.proto.gz"] {
            filter.add_pattern(pattern);
        }
        let filters = gio::ListStore::new::<gtk::FileFilter>();
        filters.append(&filter);
        let dialog = gtk::FileDialog::builder()
            .title(t("Restore backup"))
            .filters(&filters)
            .modal(true)
            .build();
        let weak = Rc::downgrade(self);
        dialog.open(
            self.window().as_ref(),
            gio::Cancellable::NONE,
            move |result| {
                let Some(this) = weak.upgrade() else { return };
                match result.ok().and_then(|file| file.path()) {
                    Some(path) => this.validate_backup(path),
                    None => this.note(RestoreEvent::Abandoned),
                }
            },
        );
    }

    /// The restore row stays off from the validation until the restore reaches a known
    /// end (or is not confirmed): a second restore cannot start over a running one, also
    /// when the progress dialog was hidden.
    fn validate_backup(self: &Rc<Self>, path: std::path::PathBuf) {
        self.restore_row.set_sensitive(false);
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        let read_name = name.clone();
        self.run_then(
            move |api| {
                let bytes = std::fs::read(&path).map_err(|e| e.to_string())?;
                let missing = api.validate_backup(&read_name, &bytes)?;
                Ok((bytes, missing))
            },
            move |this, result| match result {
                Ok((bytes, (sources, trackers))) => {
                    this.confirm_restore(name, bytes, sources, trackers)
                }
                Err(e) => {
                    this.note(RestoreEvent::Abandoned);
                    this.restore_row.set_sensitive(true);
                    this.toast(&tr!("Error: {e}", e));
                }
            },
        );
    }

    /// Records what happened to a restore, for the next one (see [`unconfirmed_after`]).
    fn note(&self, event: RestoreEvent) {
        let before = self.unconfirmed_restore.take();
        *self.unconfirmed_restore.borrow_mut() = unconfirmed_after(before, event);
    }

    fn confirm_restore(
        self: &Rc<Self>,
        name: String,
        bytes: Vec<u8>,
        sources: Vec<String>,
        trackers: Vec<String>,
    ) {
        let mut body = tr!(
            "Restore “{name}”? The backup's manga, categories and progress will be merged with your current library.",
            name
        );
        if !sources.is_empty() {
            body.push_str(&format!(
                "\n\n{}",
                tr!("Sources that are not installed (their manga are added, but only open after you install the extension): {names}", names = sources.join(", "))
            ));
        }
        if !trackers.is_empty() {
            body.push_str(&format!(
                "\n\n{}",
                tr!(
                    "Tracking services not connected: {names}",
                    names = trackers.join(", ")
                )
            ));
        }
        let dialog = adw::AlertDialog::builder()
            .heading(t("Restore backup"))
            .body(&body)
            .build();
        dialog.add_responses(&[("cancel", t("Cancel")), ("restore", t("Restore"))]);
        dialog.set_response_appearance("restore", adw::ResponseAppearance::Suggested);
        let weak = Rc::downgrade(self);
        let bytes = RefCell::new(Some(bytes));
        // Any answer but "restore" (also closing the dialog) gives the row back.
        dialog.connect_response(None, move |_, response| {
            let Some(this) = weak.upgrade() else { return };
            match (response, bytes.take()) {
                ("restore", Some(bytes)) => this.restore(name.clone(), bytes),
                _ => {
                    this.note(RestoreEvent::Abandoned);
                    this.restore_row.set_sensitive(true);
                }
            }
        });
        dialog.present(self.window().as_ref());
    }

    fn progress_dialog(&self, text: &str) -> (adw::AlertDialog, gtk::ProgressBar) {
        let progress = gtk::ProgressBar::builder()
            .show_text(true)
            .text(text)
            .build();
        let dialog = adw::AlertDialog::builder()
            .heading(t("Restoring backup"))
            .extra_child(&progress)
            .build();
        dialog.add_response("hide", t("Continue in the background"));
        dialog.present(self.window().as_ref());
        (dialog, progress)
    }

    fn restore(self: &Rc<Self>, name: String, bytes: Vec<u8>) {
        let Some(api) = self.api.borrow().clone() else {
            self.note(RestoreEvent::Refused);
            self.restore_row.set_sensitive(true);
            self.toast(&tr!("Error: {e}", e = t("The server is not running")));
            return;
        };
        let (dialog, progress) = self.progress_dialog(t("Uploading…"));
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || api.restore_backup(&name, &bytes))
                .await
                .unwrap_or_else(|_| Err(RestoreError::Unconfirmed(t("internal error").into())));
            match result {
                Ok(id) => {
                    this.note(RestoreEvent::Started);
                    this.follow_restore(id, dialog, progress);
                }
                Err(e) => {
                    this.note(match e {
                        RestoreError::Refused(_) => RestoreEvent::Refused,
                        RestoreError::Unconfirmed(_) => RestoreEvent::Unanswered,
                    });
                    dialog.force_close();
                    this.restore_row.set_sensitive(true);
                    this.toast(&tr!("Error: {e}", e = e.message()));
                }
            }
        });
    }

    /// Follows the restore until it ends. It stops following, saying so, when the
    /// server stops answering or the restore stops advancing for too long, instead
    /// of showing the progress forever.
    fn follow_restore(
        self: &Rc<Self>,
        id: String,
        dialog: adw::AlertDialog,
        progress: gtk::ProgressBar,
    ) {
        const POLL: std::time::Duration = std::time::Duration::from_millis(800);
        const MAX_ERRORS: u32 = 15;
        const MAX_STALL: std::time::Duration = std::time::Duration::from_secs(10 * 60);
        let this = self.clone();
        glib::spawn_future_local(async move {
            let (mut errors, mut last, mut changed) = (0, None, std::time::Instant::now());
            let outcome = loop {
                glib::timeout_future(POLL).await;
                let Some(api) = this.api.borrow().clone() else {
                    break Followed::Lost(t("The server is not running").to_owned());
                };
                let id = id.clone();
                let status = match gio::spawn_blocking(move || api.restore_status(&id)).await {
                    Ok(Ok(Some(status))) => status,
                    // Not known to the server: it started again, and the restore stopped with it.
                    Ok(Ok(None)) => break Followed::Ended(t("restore not found").to_owned()),
                    Ok(Err(e)) => {
                        errors += 1;
                        if errors >= MAX_ERRORS {
                            break Followed::Lost(e);
                        }
                        continue;
                    }
                    Err(_) => break Followed::Lost(t("internal error").to_owned()),
                };
                errors = 0;
                let now = (status.state.clone(), status.manga_progress);
                if last.as_ref() != Some(&now) {
                    (last, changed) = (Some(now), std::time::Instant::now());
                } else if changed.elapsed() > MAX_STALL {
                    break Followed::Lost(t("Timed out").to_owned());
                }
                match status.state.as_str() {
                    "SUCCESS" => break Followed::Restored(status.total_manga),
                    "FAILURE" => {
                        break Followed::Ended(
                            t("The restore failed; check the server log").to_owned(),
                        );
                    }
                    state => {
                        let step = match state {
                            "RESTORING_CATEGORIES" => t("Categories"),
                            "RESTORING_MANGA" => t("Manga"),
                            "RESTORING_META" => t("Extra data"),
                            "RESTORING_SETTINGS" => t("Settings"),
                            _ => t("Preparing"),
                        };
                        let total = status.total_manga.max(1);
                        progress.set_fraction(status.manga_progress as f64 / total as f64);
                        progress.set_text(Some(&format!(
                            "{step} · {}",
                            tr!(
                                "{a} of {b}",
                                a = status.manga_progress,
                                b = status.total_manga
                            )
                        )));
                    }
                }
            };
            dialog.force_close();
            this.restore_row.set_sensitive(true);
            // Only a restore whose end was seen leaves nothing to ask about.
            this.note(match outcome {
                Followed::Lost(_) => RestoreEvent::Lost(id.clone()),
                Followed::Restored(_) | Followed::Ended(_) => RestoreEvent::Ended,
            });
            match outcome {
                Followed::Restored(total) => {
                    // The server only counts the manga that did not exist yet.
                    this.toast(&match total {
                        0 => t("Backup restored").to_owned(),
                        1 => t("Backup restored: 1 manga").to_owned(),
                        n => tr!("Backup restored: {n} manga", n),
                    });
                    if let Some(cb) = this.on_restored.borrow().as_ref() {
                        cb();
                    }
                }
                Followed::Ended(e) => this.toast(&tr!("Error: {e}", e)),
                Followed::Lost(e) => this.toast(&tr!(
                    "Stopped following the restore: {e}. Check the library later.",
                    e
                )),
            }
        });
    }

    fn save_backup(self: &Rc<Self>) {
        let now = fmt::now_secs();
        let dialog = gtk::FileDialog::builder()
            .title(t("Save backup"))
            .initial_name(format!("traco_{}.tachibk", fmt::iso_date(now)))
            .modal(true)
            .build();
        let weak = Rc::downgrade(self);
        dialog.save(
            self.window().as_ref(),
            gio::Cancellable::NONE,
            move |result| {
                let (Some(this), Ok(file)) = (weak.upgrade(), result) else {
                    return;
                };
                let Some(path) = file.path() else { return };
                this.toast(t("Creating backup…"));
                this.run(
                    move |api| {
                        let bytes = api.create_backup()?;
                        crate::config::write_atomic(&path, &bytes).map_err(|e| e.to_string())?;
                        Ok(bytes.len())
                    },
                    |this, size| this.toast(&tr!("Backup saved ({kb} KB)", kb = size / 1024)),
                );
            },
        );
    }

    fn load(self: &Rc<Self>) {
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        if !self.saving.borrow_mut().may_load() {
            return; // loaded once the changes being sent are
        }
        let load = self.settings_loads.start();
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || api.settings()).await;
            // A later load, or a change made meanwhile, decides what the controls show.
            if !this.settings_loads.is_latest(load) {
                return;
            }
            let error = match result {
                Ok(Ok((settings, version))) => {
                    this.saving.borrow_mut().shown();
                    return this.fill(&settings, &version);
                }
                Ok(Err(e)) => tr!("Error reading settings: {e}", e),
                Err(_) => t("internal error").to_owned(),
            };
            // The server's settings stay disabled until they load: the notification
            // offers to try again, without leaving the page.
            let toast = adw::Toast::builder()
                .title(glib::markup_escape_text(&error))
                .button_label(t("Try again"))
                .timeout(0)
                .build();
            let weak = Rc::downgrade(&this);
            toast.connect_button_clicked(move |_| {
                if let Some(this) = weak.upgrade() {
                    this.load();
                }
            });
            this.toasts.add_toast(toast);
        });
    }

    fn fill(&self, s: &ServerSettings, version: &str) {
        self.loading.set(true);
        self.skip_unread.set_active(s.exclude_unread_chapters);
        self.skip_not_started.set_active(s.exclude_not_started);
        self.skip_completed.set_active(s.exclude_completed);
        self.update_info.set_active(s.update_mangas);
        self.auto_download.set_active(s.auto_download_new_chapters);
        self.cbz.set_active(s.download_as_cbz);
        // Interval not in the list (edited by hand in server.conf): use the nearest one.
        let nearest = INTERVALS
            .iter()
            .enumerate()
            .min_by(|a, b| {
                (a.1.1 - s.global_update_interval)
                    .abs()
                    .total_cmp(&(b.1.1 - s.global_update_interval).abs())
            })
            .map_or(0, |(i, _)| i);
        self.interval.set_selected(nearest as u32);
        self.server_version.set_subtitle(version);
        self.loading.set(false);
        for group in &self.server_groups {
            group.set_sensitive(true);
        }
    }

    fn save(self: &Rc<Self>, key: &'static str, value: Value) {
        if self.loading.get() {
            return;
        }
        // An answer to a load started before this change would put the old value back.
        self.settings_loads.start();
        if !self.saving.borrow_mut().change(key, value) {
            return; // the loop below sends it after what is being sent
        }
        let this = self.clone();
        glib::spawn_future_local(async move {
            loop {
                let next = this.saving.borrow_mut().next();
                let (key, value) = match next {
                    Next::Send(key, value) => (key, value),
                    Next::Done { reload } => {
                        // The server's values: what a failure left, or what a load
                        // asked for meanwhile would have shown.
                        if reload {
                            this.load();
                        }
                        break;
                    }
                };
                let Some(api) = this.api.borrow().clone() else {
                    this.saving.borrow_mut().failed();
                    continue;
                };
                let error = match gio::spawn_blocking(move || api.set_setting(key, value)).await {
                    Ok(Ok(())) => continue,
                    Ok(Err(e)) => e,
                    Err(_) => t("internal error").to_owned(),
                };
                this.saving.borrow_mut().failed();
                this.toast(&tr!("Error saving: {e}", e = error));
            }
        });
    }
}

/// Style and theme: local preferences, applied right away.
fn appearance() -> adw::PreferencesGroup {
    let combo = |title: &str, subtitle: &str, labels: Vec<&str>, selected: usize| {
        adw::ComboRow::builder()
            .title(title)
            .subtitle(subtitle)
            .model(&gtk::StringList::new(&labels))
            .selected(selected as u32)
            .build()
    };
    let scheme = combo(
        t("Style"),
        t("Light or dark"),
        Scheme::ALL.iter().map(|&(_, l)| t(l)).collect(),
        Scheme::ALL
            .iter()
            .position(|(s, _)| *s == config::scheme())
            .unwrap_or(0),
    );
    scheme.connect_selected_notify(|r| {
        if let Some((s, _)) = Scheme::ALL.get(r.selected() as usize) {
            config::set_scheme(*s);
            theme::apply();
        }
    });
    let palette = combo(
        t("Theme"),
        t("Interface colors, in the current style's variant"),
        Theme::ALL.iter().map(|&(_, l)| t(l)).collect(),
        Theme::ALL
            .iter()
            .position(|(t, _)| *t == config::theme())
            .unwrap_or(0),
    );
    palette.connect_selected_notify(|r| {
        if let Some((t, _)) = Theme::ALL.get(r.selected() as usize) {
            config::set_theme(*t);
            theme::apply();
        }
    });
    let group = adw::PreferencesGroup::builder()
        .title(t("Appearance"))
        .build();
    group.add(&scheme);
    group.add(&palette);
    group
}

/// Changes of the server's settings, sent one at a time in order: the server gets the
/// last value chosen for each setting last. A load made while they are sent could answer
/// with the values from before them, even after they were saved, so it waits; and a change
/// may fail: either way the controls load once everything was sent, and show what the
/// server has. A load already under way when a change is made is dropped (`Loads`); if it
/// was one of these, another is made after that change, until one is shown.
#[derive(Default)]
struct Saving {
    unsaved: Vec<(&'static str, Value)>,
    sending: bool,
    /// The controls may not show what the server has, until a load is shown. One that
    /// fails is not repeated by itself: by the user, or after the next change.
    outdated: bool,
}

enum Next {
    Send(&'static str, Value),
    /// Nothing left to send; `reload`: load the controls again.
    Done {
        reload: bool,
    },
}

impl Saving {
    /// Queues a change of `key`. One still waiting is replaced, where it was: only the
    /// last value chosen is sent, and changes are sent in the order they were first made.
    /// Returns whether to start sending (nothing is being sent).
    fn change(&mut self, key: &'static str, value: Value) -> bool {
        match self.unsaved.iter_mut().find(|(k, _)| *k == key) {
            Some(waiting) => waiting.1 = value,
            None => self.unsaved.push((key, value)),
        }
        !std::mem::replace(&mut self.sending, true)
    }

    fn next(&mut self) -> Next {
        if self.unsaved.is_empty() {
            self.sending = false;
            Next::Done {
                reload: self.outdated,
            }
        } else {
            let (key, value) = self.unsaved.remove(0);
            Next::Send(key, value)
        }
    }

    /// The change just sent was not saved.
    fn failed(&mut self) {
        self.outdated = true;
    }

    /// The controls show what a load brought, with nothing changed since it was made.
    fn shown(&mut self) {
        self.outdated = false;
    }

    /// The controls are about to load: whether to do it now. Not while changes are sent:
    /// they load after.
    fn may_load(&mut self) -> bool {
        if self.sending {
            self.outdated = true;
        }
        !self.sending
    }
}

/// How following a restore ended.
enum Followed {
    /// The server says it finished; with the number of manga it added.
    Restored(i32),
    /// The server says it stopped (failed), or no longer knows it: it does not run.
    Ended(String),
    /// Not known: the server stopped answering, or the restore stopped advancing.
    Lost(String),
}

/// A restore whose end was not seen: it may still run.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Unconfirmed {
    /// Started, with the id to ask the server about.
    Started(String),
    /// Sent without a valid answer: whether it started is not known, and there is no id
    /// to ask about.
    Sent,
}

/// What happened to a restore, for the one to ask about before another starts.
#[derive(Debug)]
enum RestoreEvent {
    /// The server says the previous one ended, or no longer knows it.
    PreviousEnded,
    /// The user said to restore anyway over one not confirmed.
    Overridden,
    /// Given up before sending: no file chosen, the backup unreadable or invalid, or the
    /// last confirmation cancelled.
    Abandoned,
    /// The server refused it: it did not start.
    Refused,
    /// Sent, and no valid answer came back.
    Unanswered,
    /// It started: followed from here.
    Started,
    /// Followed to a known end.
    Ended,
    /// Followed until the server stopped answering, or it stalled.
    Lost(String),
}

/// The restore to ask about after `event`. Only a known end, or a new restore that
/// started, leave nothing to ask about; giving up a new one, or having it refused,
/// keeps the one before (saying "restore anyway" counts only for that attempt).
fn unconfirmed_after(before: Option<Unconfirmed>, event: RestoreEvent) -> Option<Unconfirmed> {
    match event {
        RestoreEvent::PreviousEnded | RestoreEvent::Started | RestoreEvent::Ended => None,
        RestoreEvent::Overridden | RestoreEvent::Abandoned | RestoreEvent::Refused => before,
        RestoreEvent::Unanswered => Some(Unconfirmed::Sent),
        RestoreEvent::Lost(id) => Some(Unconfirmed::Started(id)),
    }
}

/// What the server says of a restore whose end was not seen.
#[derive(Debug, PartialEq, Eq)]
enum Previous {
    Ended,
    Running,
    /// No answer: it may still run.
    Unknown,
}

/// `state` is the restore's, `None` if the server does not know it: the server started
/// again since, and the restore stopped with it.
fn previous_restore(state: Result<Option<&str>, &String>) -> Previous {
    match state {
        Ok(None | Some("SUCCESS" | "FAILURE")) => Previous::Ended,
        Ok(Some(_)) => Previous::Running,
        Err(_) => Previous::Unknown,
    }
}

#[cfg(test)]
mod tests {
    use super::{
        Next, Previous, RestoreEvent, Saving, Unconfirmed, previous_restore, unconfirmed_after,
    };
    use serde_json::json;

    /// A restore whose end was not seen is asked about before another starts.
    #[test]
    fn another_restore_waits_for_what_the_server_says_of_the_last() {
        assert_eq!(previous_restore(Ok(Some("SUCCESS"))), Previous::Ended);
        assert_eq!(previous_restore(Ok(Some("FAILURE"))), Previous::Ended);
        assert_eq!(previous_restore(Ok(None)), Previous::Ended);
        for state in [
            "IDLE",
            "RESTORING_CATEGORIES",
            "RESTORING_MANGA",
            "RESTORING_META",
            "RESTORING_SETTINGS",
        ] {
            assert_eq!(
                previous_restore(Ok(Some(state))),
                Previous::Running,
                "{state}"
            );
        }
        assert_eq!(
            previous_restore(Err(&"connection refused".to_owned())),
            Previous::Unknown
        );
    }

    /// What a restore leaves to ask about before the next one.
    fn after(events: Vec<RestoreEvent>) -> Option<Unconfirmed> {
        events.into_iter().fold(None, unconfirmed_after)
    }

    #[test]
    fn a_restore_not_confirmed_is_asked_about_until_known() {
        use RestoreEvent::*;
        let lost = || Lost("7".into());
        let asked = Some(Unconfirmed::Started("7".into()));
        // "Restore anyway", then given up: no file, an invalid backup, the last
        // confirmation cancelled, or refused by the server.
        for given_up in [Abandoned, Refused] {
            assert_eq!(after(vec![lost(), Overridden, given_up]), asked);
        }
        // Hidden behind the progress dialog, or the server silent: still asked about.
        assert_eq!(after(vec![lost(), Overridden]), asked);
        // A known end, or a new restore that started: nothing to ask about.
        assert_eq!(after(vec![lost(), PreviousEnded]), None);
        assert_eq!(after(vec![lost(), Overridden, Started]), None);
        assert_eq!(after(vec![Started, Ended]), None);
        // Sent without an answer: it may have started, with no id to ask about.
        assert_eq!(after(vec![Unanswered]), Some(Unconfirmed::Sent));
        assert_eq!(
            after(vec![Unanswered, Overridden, Abandoned]),
            Some(Unconfirmed::Sent)
        );
        assert_eq!(after(vec![Started, lost()]), asked);
    }

    /// Toggling a setting quickly sends its last value last.
    #[test]
    fn the_last_value_chosen_is_sent_last() {
        let mut saving = Saving::default();
        assert!(
            saving.change("downloadAsCbz", json!(true)),
            "starts sending"
        );
        assert!(!saving.change("updateMangas", json!(true)), "sent after");
        let sent = |saving: &mut Saving| match saving.next() {
            Next::Send(key, value) => Some((key, value)),
            Next::Done { .. } => None,
        };
        assert_eq!(sent(&mut saving), Some(("downloadAsCbz", json!(true))));
        // Changed twice while the first value is being sent: the last value goes after.
        saving.change("downloadAsCbz", json!(false));
        saving.change("downloadAsCbz", json!(true));
        assert_eq!(sent(&mut saving), Some(("updateMangas", json!(true))));
        assert_eq!(sent(&mut saving), Some(("downloadAsCbz", json!(true))));
        assert!(matches!(saving.next(), Next::Done { reload: false }));
    }

    /// A load asked for while a change is being sent (the page left and
    /// opened again) is not made then, whose answer could come after the change was saved
    /// with the value from before it; the controls load once everything was sent.
    #[test]
    fn a_load_during_a_change_waits_for_it() {
        let mut saving = Saving::default();
        assert!(saving.may_load(), "nothing being sent");
        saving.change("downloadAsCbz", json!(true));
        assert!(matches!(saving.next(), Next::Send(..)));
        assert!(!saving.may_load(), "it could read the value from before");
        assert!(!saving.may_load(), "asked again: still one load, after");
        assert!(matches!(saving.next(), Next::Done { reload: true }));
        assert!(saving.may_load(), "the load made once everything was sent");
        saving.shown();
        // Nothing asked for meanwhile: no load.
        saving.change("downloadAsCbz", json!(false));
        assert!(matches!(saving.next(), Next::Send(..)));
        assert!(matches!(saving.next(), Next::Done { reload: false }));
    }

    /// The screen's part in loads and changes, over the same `Saving` and `Loads`, with a
    /// server whose answers the test times. A and B are two settings.
    #[derive(Default)]
    struct Screen {
        saving: Saving,
        loads: crate::cards::Loads,
        shown: [bool; 2],
        server: [bool; 2],
        /// Loads made, whatever became of them.
        made: usize,
    }

    const KEYS: [&str; 2] = ["A", "B"];

    impl Screen {
        /// As `SettingsPage::load`: the load's number and what the server answers, now.
        fn load(&mut self) -> Option<(u64, [bool; 2])> {
            self.saving.may_load().then(|| {
                self.made += 1;
                (self.loads.start(), self.server)
            })
        }

        /// The answer to a load arrives (`None`: it failed).
        fn answer(&mut self, (load, values): (u64, [bool; 2]), ok: bool) {
            if self.loads.is_latest(load) && ok {
                self.saving.shown();
                self.shown = values;
            }
        }

        /// The user changes a setting, and it is sent, accepted or not; returns the load
        /// made once everything was sent, if any.
        fn change(&mut self, key: usize, value: bool, accepted: bool) -> Option<(u64, [bool; 2])> {
            self.shown[key] = value;
            self.loads.start();
            assert!(self.saving.change(KEYS[key], json!(value)));
            loop {
                match self.saving.next() {
                    Next::Send(..) if accepted => self.server[key] = value,
                    Next::Send(..) => self.saving.failed(),
                    Next::Done { reload } => return reload.then(|| self.load()).flatten(),
                }
            }
        }
    }

    /// A is refused, and B changes while the controls load again: that load is
    /// dropped, and another one, after B, shows A as the server has it and keeps B.
    #[test]
    fn a_change_does_not_cancel_the_recovery_of_another() {
        let mut screen = Screen::default();
        let recovery = screen
            .change(0, true, false)
            .expect("A refused: load again");
        let again = screen.change(1, true, true).expect("still to recover");
        screen.answer(recovery, true);
        assert_eq!(
            screen.shown,
            [true, true],
            "the answer from before B is dropped"
        );
        screen.answer(again, true);
        assert_eq!(screen.shown, [false, true]);
        assert_eq!(screen.shown, screen.server);
        assert_eq!(screen.made, 2);
        // Recovered: the next changes load nothing.
        assert!(screen.change(1, false, true).is_none());

        // B changed again and again, each time before the load is answered.
        let mut screen = Screen::default();
        let mut late = vec![screen.change(0, true, false).unwrap()];
        for value in [true, false, true] {
            late.push(screen.change(1, value, true).unwrap());
        }
        let last = late.pop().unwrap();
        late.into_iter().for_each(|load| screen.answer(load, true));
        assert_eq!(
            screen.shown,
            [true, true],
            "all from before the last change"
        );
        screen.answer(last, true);
        assert_eq!(screen.shown, [false, true]);
        assert!(screen.change(1, false, true).is_none());
    }

    /// The recovery's own load fails: not repeated by itself, and still due when
    /// the user tries again, or after the next change.
    #[test]
    fn a_recovery_that_fails_is_still_due() {
        let mut screen = Screen::default();
        let recovery = screen.change(0, true, false).unwrap();
        screen.answer(recovery, false);
        assert_eq!(screen.made, 1, "no loop of loads");
        let again = screen.change(1, true, true).expect("after the next change");
        screen.answer(again, false);
        let retry = screen.load().expect("by the user");
        screen.answer(retry, true);
        assert_eq!(screen.shown, [false, true]);
        assert_eq!(screen.made, 3);
        assert!(screen.change(1, false, true).is_none());
    }
}
