//! Updates: new library chapters, grouped by day, and the button that fetches
//! new chapters from all sources (with progress).

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, MangaChapter, UpdateJobs};
use crate::cards;
use crate::fmt;
use crate::i18n::{t, tr};

const LIMIT: usize = 200;
const POLL_INTERVAL: Duration = Duration::from_millis(1500);
pub const THUMB_WIDTH: i32 = 40;
pub const THUMB_HEIGHT: i32 = 60;

type ChapterCallback = Box<dyn Fn(i32, i32)>;
type MangaCallback = Box<dyn Fn(i32, String)>;

/// "Cover + manga + chapter" row used in updates and history.
/// The cover opens the manga; the rest of the row is activatable (up to the caller).
pub fn chapter_row(
    api: &Api,
    item: &MangaChapter,
    subtitle: &str,
    trailing: &[gtk::Widget],
    on_cover: impl Fn() + 'static,
) -> gtk::ListBoxRow {
    let cover = gtk::Button::builder()
        .child(&cards::thumb(
            api,
            &item.manga.cover_path(),
            THUMB_WIDTH,
            THUMB_HEIGHT,
        ))
        .tooltip_text(t("Open manga"))
        .css_classes(["flat", "thumb-button"])
        .valign(gtk::Align::Center)
        .build();
    cover.connect_clicked(move |_| on_cover());

    let title = gtk::Label::builder()
        .label(&item.manga.title)
        .xalign(0.0)
        .ellipsize(gtk::pango::EllipsizeMode::End)
        .css_classes(["heading"])
        .build();
    let sub = gtk::Label::builder()
        .label(subtitle)
        .xalign(0.0)
        .ellipsize(gtk::pango::EllipsizeMode::End)
        .css_classes(["caption", "dim-label"])
        .build();
    let text = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(2)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .build();
    text.append(&title);
    text.append(&sub);

    let row_box = gtk::Box::builder()
        .spacing(12)
        .css_classes(["chapter-row"])
        .build();
    row_box.append(&cover);
    row_box.append(&text);
    for w in trailing {
        row_box.append(w);
    }
    if item.chapter.is_read {
        row_box.add_css_class("read");
    }
    gtk::ListBoxRow::builder()
        .child(&row_box)
        .activatable(true)
        .build()
}

/// Day header + list, from items already sorted newest to oldest.
pub fn group_by_day<T>(
    container: &gtk::Box,
    items: &[T],
    when: impl Fn(&T) -> i64,
    mut make_row: impl FnMut(&T) -> gtk::ListBoxRow,
) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
    let mut current: Option<(i64, gtk::ListBox)> = None;
    for item in items {
        let day = fmt::day_number(when(item));
        if current.as_ref().is_none_or(|(d, _)| *d != day) {
            let list = gtk::ListBox::builder()
                .selection_mode(gtk::SelectionMode::None)
                .css_classes(["boxed-list", "chapter-list-box"])
                .build();
            list.connect_row_activated(|_, row| {
                // Each row's action is stored in it (see `set_activate`).
                // SAFETY: always stored as `Rc<dyn Fn()>` by `set_activate`.
                if let Some(f) = unsafe { row.data::<Rc<dyn Fn()>>("activate") } {
                    let f = unsafe { f.as_ref() }.clone();
                    f();
                }
            });
            let group = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(8)
                .build();
            group.append(
                &gtk::Label::builder()
                    .label(fmt::relative_day(when(item)))
                    .xalign(0.0)
                    .css_classes(["heading"])
                    .build(),
            );
            group.append(&list);
            container.append(&group);
            current = Some((day, list));
        }
        current.as_ref().unwrap().1.append(&make_row(item));
    }
}

/// Defines what happens when the row is activated (click or Enter).
pub fn set_activate(row: &gtk::ListBoxRow, f: impl Fn() + 'static) {
    let f: Rc<dyn Fn()> = Rc::new(f);
    // SAFETY: always read as `Rc<dyn Fn()>` in `group_by_day`.
    unsafe { row.set_data("activate", f) };
}

pub struct UpdatesPage {
    pub page: adw::NavigationPage,
    api: RefCell<Option<Api>>,
    toasts: adw::ToastOverlay,
    groups: gtk::Box,
    stack: gtk::Stack,
    error: cards::LoadError,
    loads: cards::Loads,
    empty: adw::StatusPage,
    refresh: gtk::Button,
    /// Without manga in the library there is nothing to update: the button is disabled.
    library_has_content: Cell<bool>,
    /// Update triggered or in progress (the button is disabled).
    updating: Cell<bool>,
    progress: gtk::ProgressBar,
    progress_label: gtk::Label,
    progress_revealer: gtk::Revealer,
    polling: Cell<bool>,
    /// The request to update is on its way: the button stays disabled until its answer,
    /// also when a following under way ends meanwhile.
    asking: Cell<bool>,
    /// An update the user asked for, and whether the server said it runs: taken by the
    /// following under way, which may have started before it (see [`follow_update`]).
    requested: Cell<Option<bool>>,
    on_read: RefCell<Option<ChapterCallback>>,
    on_manga: RefCell<Option<MangaCallback>>,
    on_library_changed: RefCell<Option<Box<dyn Fn()>>>,
}

impl UpdatesPage {
    pub fn new(toasts: &adw::ToastOverlay) -> Rc<Self> {
        let refresh = gtk::Button::builder()
            .icon_name("view-refresh-symbolic")
            .tooltip_text(t("Check for new chapters  (F5)"))
            .sensitive(false)
            .build();
        let header = adw::HeaderBar::builder()
            .title_widget(
                &gtk::Label::builder()
                    .label(t("Updates"))
                    .css_classes(["page-title"])
                    .build(),
            )
            .build();
        header.pack_end(&refresh);

        let progress_label = gtk::Label::builder()
            .xalign(0.0)
            .css_classes(["caption"])
            .build();
        let progress = gtk::ProgressBar::builder()
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        let progress_box = gtk::Box::builder()
            .spacing(12)
            .margin_start(16)
            .margin_end(16)
            .margin_bottom(8)
            .build();
        progress_box.append(&progress_label);
        progress_box.append(&progress);
        let progress_revealer = gtk::Revealer::builder().child(&progress_box).build();

        let groups = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(18)
            .margin_top(12)
            .margin_bottom(24)
            .margin_start(16)
            .margin_end(16)
            .build();
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(
                &adw::Clamp::builder()
                    .maximum_size(900)
                    .child(&groups)
                    .build(),
            )
            .vexpand(true)
            .build();
        let empty = adw::StatusPage::builder()
            .icon_name("emblem-synchronizing-symbolic")
            .build();
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::Crossfade)
            .build();
        stack.add_named(&cards::spinner(36), Some("loading"));
        stack.add_named(&scroller, Some("list"));
        stack.add_named(&empty, Some("empty"));
        stack.set_visible_child_name("empty");
        let error = cards::LoadError::new(&stack);

        let view = adw::ToolbarView::new();
        view.add_top_bar(&header);
        view.add_top_bar(&progress_revealer);
        view.set_content(Some(&stack));
        let page = adw::NavigationPage::builder()
            .title(t("Updates"))
            .tag("updates")
            .child(&view)
            .build();

        let this = Rc::new(Self {
            page,
            api: RefCell::default(),
            toasts: toasts.clone(),
            groups,
            stack,
            error,
            loads: cards::Loads::default(),
            empty,
            refresh,
            library_has_content: Cell::new(false),
            updating: Cell::new(false),
            progress,
            progress_label,
            progress_revealer,
            polling: Cell::new(false),
            asking: Cell::new(false),
            requested: Cell::new(None),
            on_read: RefCell::default(),
            on_manga: RefCell::default(),
            on_library_changed: RefCell::default(),
        });
        let weak = Rc::downgrade(&this);
        this.error.connect_retry(move || {
            if let Some(this) = weak.upgrade() {
                this.stack.set_visible_child_name("loading");
                this.reload();
            }
        });
        let weak = Rc::downgrade(&this);
        this.refresh.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.update_library();
            }
        });
        this.sync_state();
        this
    }

    /// Notified by the library whenever it reloads.
    pub fn set_library_has_content(&self, has_content: bool) {
        self.library_has_content.set(has_content);
        self.sync_state();
    }

    fn set_updating(&self, updating: bool) {
        self.updating.set(updating);
        self.sync_state();
    }

    fn sync_state(&self) {
        let has_content = self.library_has_content.get();
        self.refresh
            .set_sensitive(has_content && !self.updating.get());
        if has_content {
            self.empty.set_title(t("No new chapters"));
            self.empty.set_description(Some(t(
                "Use the refresh button to check for new chapters of the manga in your library.",
            )));
        } else {
            self.empty.set_title(t("Your library is empty"));
            self.empty.set_description(Some(
                t("New chapters of the manga in your library appear here. Use <b>Browse</b> to add manga."),
            ));
        }
    }

    pub fn connect_read(&self, f: impl Fn(i32, i32) + 'static) {
        *self.on_read.borrow_mut() = Some(Box::new(f));
    }

    pub fn connect_manga(&self, f: impl Fn(i32, String) + 'static) {
        *self.on_manga.borrow_mut() = Some(Box::new(f));
    }

    /// Called when a library update finishes.
    pub fn connect_library_changed(&self, f: impl Fn() + 'static) {
        *self.on_library_changed.borrow_mut() = Some(Box::new(f));
    }

    pub fn set_api(self: &Rc<Self>, api: Api) {
        *self.api.borrow_mut() = Some(api);
        // An update may already be running (scheduled by the server).
        self.poll_status();
    }

    fn toast(&self, msg: &str) {
        self.toasts.add_toast(adw::Toast::new(msg));
    }

    pub fn reload(self: &Rc<Self>) {
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        if self.groups.first_child().is_none() {
            self.stack.set_visible_child_name("loading");
        }
        let (this, load) = (self.clone(), self.loads.start());
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || api.updates(LIMIT)).await;
            if !this.loads.is_latest(load) {
                return;
            }
            match result {
                Ok(Ok(items)) => this.populate(items),
                Ok(Err(e)) => {
                    if !this.error.show(&this.stack, &e) {
                        this.toast(&tr!("Error listing updates: {e}", e));
                    }
                }
                Err(_) => {
                    this.error.show(&this.stack, t("internal error"));
                }
            }
        });
    }

    fn populate(self: &Rc<Self>, items: Vec<MangaChapter>) {
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        self.stack
            .set_visible_child_name(if items.is_empty() { "empty" } else { "list" });
        group_by_day(&self.groups, &items, MangaChapter::fetched_at, |item| {
            let subtitle = format!("{} · {}", item.chapter.name, fmt::time(item.fetched_at()));
            let trailing: gtk::Widget = if item.chapter.is_downloaded {
                gtk::Image::builder()
                    .icon_name("folder-download-symbolic")
                    .tooltip_text(t("Downloaded"))
                    .css_classes(["dim-label"])
                    .build()
                    .upcast()
            } else {
                let button = gtk::Button::builder()
                    .icon_name("folder-download-symbolic")
                    .tooltip_text(t("Download"))
                    .valign(gtk::Align::Center)
                    .css_classes(["flat", "circular"])
                    .build();
                let (weak, id) = (Rc::downgrade(self), item.chapter.id);
                button.connect_clicked(move |b| {
                    if let Some(this) = weak.upgrade() {
                        b.set_sensitive(false);
                        this.download(id);
                    }
                });
                button.upcast()
            };
            let (weak, manga_id, title) =
                (Rc::downgrade(self), item.manga.id, item.manga.title.clone());
            let row = chapter_row(&api, item, &subtitle, &[trailing], move || {
                if let Some(this) = weak.upgrade()
                    && let Some(cb) = this.on_manga.borrow().as_ref()
                {
                    cb(manga_id, title.clone());
                }
            });
            let (weak, chapter_id) = (Rc::downgrade(self), item.chapter.id);
            set_activate(&row, move || {
                if let Some(this) = weak.upgrade()
                    && let Some(cb) = this.on_read.borrow().as_ref()
                {
                    cb(manga_id, chapter_id);
                }
            });
            row
        });
    }

    fn download(self: &Rc<Self>, chapter_id: i32) {
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        let this = self.clone();
        glib::spawn_future_local(async move {
            match gio::spawn_blocking(move || api.enqueue_downloads(&[chapter_id])).await {
                Ok(Ok(())) => this.toast(t("Chapter queued for download")),
                Ok(Err(e)) => this.toast(&tr!("Error: {e}", e)),
                Err(_) => {}
            }
        });
    }

    pub fn update_library(self: &Rc<Self>) {
        if !self.library_has_content.get() || self.updating.get() {
            return;
        }
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        self.asking.set(true);
        self.set_updating(true);
        let this = self.clone();
        glib::spawn_future_local(async move {
            let answer = gio::spawn_blocking(move || api.update_library()).await;
            this.asking.set(false);
            match answer {
                // The server may say right away that it is running: then a job that ends
                // before the first check still counts as an update that ran. A following
                // already under way (the one started with the app) takes it over.
                Ok(Ok(running)) => {
                    this.requested.set(Some(running));
                    this.poll_status();
                }
                Ok(Err(e)) => {
                    this.set_updating(false);
                    this.toast(&tr!("Error updating: {e}", e));
                }
                Err(_) => this.set_updating(false),
            }
        });
    }

    /// Follows the library update until it ends, and says how it ended. Only one follows
    /// at a time; an update asked for meanwhile (`requested`) joins it.
    fn poll_status(self: &Rc<Self>) {
        if self.polling.replace(true) {
            return;
        }
        let this = self.clone();
        glib::spawn_future_local(async move {
            let query = async || {
                let Some(api) = this.api.borrow().clone() else {
                    return Err(Failure::Final(t("The server is not running").to_owned()));
                };
                match gio::spawn_blocking(move || api.library_update_status()).await {
                    Ok(answer) => answer.map_err(Failure::Answer),
                    Err(_) => Err(Failure::Final(t("internal error").to_owned())),
                }
            };
            let pause = || glib::timeout_future(POLL_INTERVAL);
            let (follow, last, lost) = follow_update(&this.requested, query, pause, |jobs| {
                this.show_progress(jobs)
            })
            .await;
            this.polling.set(false);
            this.set_updating(this.asking.get());
            this.progress_revealer.set_reveal_child(false);
            let result = outcome(follow.was_running, follow.triggered, last, lost);
            if let Some(message) = result.message() {
                this.toast(&message);
            }
            if needs_reload(follow.was_running, follow.triggered) {
                this.reload();
                if let Some(cb) = this.on_library_changed.borrow().as_ref() {
                    cb();
                }
            }
        });
    }

    fn show_progress(&self, jobs: &UpdateJobs) {
        let (finished, total) = (jobs.finished_jobs, jobs.total_jobs);
        self.set_updating(true);
        self.progress_revealer.set_reveal_child(true);
        self.progress_label
            .set_label(&tr!("Updating {finished} of {total}", finished, total));
        self.progress.set_fraction(if total > 0 {
            finished as f64 / total as f64
        } else {
            0.0
        });
    }
}

/// Failed checks in a row after which the following gives up.
const MAX_ERRORS: u32 = 5;

/// Why a check of the update gave no answer.
enum Failure {
    /// The server did not answer, or answered with an error: asked again.
    Answer(String),
    /// Asking again would not help.
    Final(String),
}

/// Asks for the state of the library update, `pause` after `pause`, until it ends: how it
/// went, the last answer, and why it was lost, if it was. An update asked for meanwhile
/// (`requested`) is followed from there on, with its own count of failures: whatever a
/// check made before it says, an answer or a failure, is not about it, so there is always
/// one made after it.
async fn follow_update<P: Future<Output = ()>>(
    requested: &Cell<Option<bool>>,
    query: impl AsyncFn() -> Result<UpdateJobs, Failure>,
    pause: impl Fn() -> P,
    show: impl Fn(&UpdateJobs),
) -> (Follow, Option<UpdateJobs>, Option<String>) {
    let mut follow = Follow::default();
    let mut last = None;
    let mut errors = 0;
    loop {
        if let Some(running) = requested.take() {
            follow.asked(running);
            errors = 0;
        }
        let answer = query().await;
        if requested.get().is_some() {
            continue;
        }
        match answer {
            Ok(jobs) => {
                errors = 0;
                last = Some(jobs);
                match follow.status(jobs.is_running) {
                    Step::Wait => {}
                    Step::Running => show(&jobs),
                    Step::Ended => return (follow, last, None),
                }
            }
            Err(Failure::Answer(e)) => {
                errors += 1;
                if errors >= MAX_ERRORS {
                    return (follow, last, Some(e));
                }
            }
            Err(Failure::Final(e)) => return (follow, last, Some(e)),
        }
        pause().await;
    }
}

/// Idle answers taken as "not started yet" right after an update was asked for.
const GRACE: u32 = 3;

/// Following a library update, answer after answer.
#[derive(Debug, Default, PartialEq)]
struct Follow {
    /// Seen running, or said to run when asked for.
    was_running: bool,
    /// The user asked for an update.
    triggered: bool,
    /// Idle answers still taken as "not started yet".
    grace: u32,
}

#[derive(Debug, PartialEq)]
enum Step {
    /// Not started yet, maybe: ask again.
    Wait,
    Running,
    Ended,
}

impl Follow {
    /// The user asked for an update; `running`: the server said it runs.
    fn asked(&mut self, running: bool) {
        self.triggered = true;
        self.grace = GRACE;
        self.was_running |= running;
    }

    /// The server's answer: whether an update runs.
    fn status(&mut self, running: bool) -> Step {
        if running {
            self.was_running = true;
            Step::Running
        } else if !self.was_running && self.grace > 0 {
            self.grace -= 1;
            Step::Wait
        } else {
            Step::Ended
        }
    }
}

/// How following a library update ended.
#[derive(Debug, PartialEq)]
enum Outcome {
    /// Nothing to report: no update was running or requested.
    Idle,
    Done,
    /// Done, but the server's filters left some manga out.
    Skipped(i32),
    /// It stopped before going through every manga (cancelled or failed).
    Stopped {
        finished: i32,
        total: i32,
    },
    /// Requested, but never seen running: it may have ended between two checks, or not
    /// started. The lists are reloaded either way.
    Unconfirmed,
    /// The server stopped answering; the update may still be running.
    Lost(String),
}

/// Whether the lists reload after following an update: after one seen running, or one
/// the user asked for, whatever its message says (it may have ended before the first
/// check, with some manga skipped and others updated). A check that found nothing
/// running, unasked, changes nothing.
fn needs_reload(was_running: bool, triggered: bool) -> bool {
    was_running || triggered
}

fn outcome(
    was_running: bool,
    triggered: bool,
    last: Option<UpdateJobs>,
    lost: Option<String>,
) -> Outcome {
    if let Some(e) = lost {
        return if was_running || triggered {
            Outcome::Lost(e)
        } else {
            Outcome::Idle
        };
    }
    let Some(jobs) = last else {
        return Outcome::Idle;
    };
    if !was_running {
        return match (triggered, jobs.skipped_mangas_count) {
            (false, _) => Outcome::Idle,
            (true, 0) => Outcome::Unconfirmed,
            (true, skipped) => Outcome::Skipped(skipped),
        };
    }
    if jobs.finished_jobs < jobs.total_jobs {
        Outcome::Stopped {
            finished: jobs.finished_jobs,
            total: jobs.total_jobs,
        }
    } else if jobs.skipped_mangas_count > 0 {
        Outcome::Skipped(jobs.skipped_mangas_count)
    } else {
        Outcome::Done
    }
}

impl Outcome {
    fn message(&self) -> Option<String> {
        Some(match self {
            Outcome::Idle => return None,
            Outcome::Done => t("Library updated").to_owned(),
            Outcome::Skipped(skipped) => tr!("{skipped} manga skipped by the update filters (change them in Settings)", skipped),
            Outcome::Stopped { finished, total } => tr!("The update stopped after {finished} of {total} manga", finished, total),
            Outcome::Unconfirmed => t("The update ended before it could be followed, or did not start; the lists were reloaded").to_owned(),
            Outcome::Lost(e) => tr!("Lost contact with the server during the update: {e}", e),
        })
    }
}

#[cfg(test)]
mod outcome_tests {
    use super::*;

    fn jobs(finished: i32, total: i32, skipped: i32) -> Option<UpdateJobs> {
        Some(UpdateJobs {
            is_running: false,
            finished_jobs: finished,
            total_jobs: total,
            skipped_mangas_count: skipped,
        })
    }

    #[test]
    fn says_how_the_update_ended() {
        assert_eq!(outcome(true, true, jobs(5, 5, 0), None), Outcome::Done);
        assert_eq!(
            outcome(true, true, jobs(5, 5, 2), None),
            Outcome::Skipped(2)
        );
        assert_eq!(
            outcome(true, false, jobs(2, 5, 0), None),
            Outcome::Stopped {
                finished: 2,
                total: 5
            }
        );
        assert_eq!(
            outcome(false, true, jobs(0, 0, 0), None),
            Outcome::Unconfirmed
        );
        // Seen running only in the answer to the request, done by the first check.
        assert_eq!(outcome(true, true, jobs(4, 4, 0), None), Outcome::Done);
        assert_eq!(
            outcome(false, true, jobs(0, 0, 3), None),
            Outcome::Skipped(3)
        );
        assert_eq!(
            outcome(true, false, jobs(1, 5, 0), Some("down".into())),
            Outcome::Lost("down".into())
        );
        assert_eq!(outcome(false, false, jobs(0, 0, 0), None), Outcome::Idle);
        assert_eq!(
            outcome(false, false, None, Some("down".into())),
            Outcome::Idle
        );
    }

    /// What happens at each check, in order; when they are over, the server is idle.
    enum Check {
        Says(bool),
        Fails,
        Breaks,
        /// The user's request is accepted (the server said whether it runs) while this
        /// check is on its way; then the check ends as the next one in the list.
        Asked(bool),
        /// The request is accepted in the pause after the check before it.
        AskedInPause(bool),
    }
    use Check::*;

    /// Follows an update through `checks`: how it ended, whether the lists reload, and how
    /// many checks were made after the last request.
    fn followed(checks: Vec<Check>) -> (Outcome, bool, usize) {
        let requested = Cell::new(None);
        let checks = RefCell::new(std::collections::VecDeque::from(checks));
        let since = Cell::new(0);
        let accept = |running| {
            requested.set(Some(running));
            since.set(0);
        };
        let query = async || {
            since.set(since.get() + 1);
            let mut next = checks.borrow_mut().pop_front();
            if let Some(Asked(running)) = next {
                accept(running);
                next = checks.borrow_mut().pop_front();
            }
            match next {
                Some(Fails) => Err(Failure::Answer("down".into())),
                Some(Breaks) => Err(Failure::Final("internal".into())),
                Some(Says(running)) => Ok(UpdateJobs {
                    is_running: running,
                    ..jobs(4, 4, 0).unwrap()
                }),
                None => Ok(jobs(4, 4, 0).unwrap()),
                Some(Asked(_) | AskedInPause(_)) => unreachable!("two requests in a row"),
            }
        };
        let pause = || {
            let mut checks = checks.borrow_mut();
            if let Some(&AskedInPause(running)) = checks.front() {
                checks.pop_front();
                accept(running);
            }
            std::future::ready(())
        };
        let (follow, last, lost) =
            glib::MainContext::new().block_on(follow_update(&requested, query, pause, |_| {}));
        (
            outcome(follow.was_running, follow.triggered, last, lost),
            needs_reload(follow.was_running, follow.triggered),
            since.get(),
        )
    }

    /// A check made before the request was accepted decides
    /// nothing about it, whether it answers, fails for the last time or breaks: the update
    /// is asked about again, and followed to its end.
    #[test]
    fn a_check_from_before_the_request_does_not_end_its_following() {
        for said in [true, false] {
            for (case, before) in [
                ("idle", vec![Asked(said), Says(false)]),
                (
                    "fifth failure",
                    vec![Fails, Fails, Fails, Fails, Asked(said), Fails],
                ),
                ("broken", vec![Asked(said), Breaks]),
            ] {
                let checks = before
                    .into_iter()
                    .chain([Says(true), Says(false)])
                    .collect();
                assert_eq!(followed(checks), (Outcome::Done, true, 2), "{case}, {said}");
            }
        }
        // Over by the first check made after it: said to run, it is done; not said to, it
        // gets the usual tolerance.
        let quick = |said| followed(vec![Asked(said), Fails]);
        assert_eq!(quick(true), (Outcome::Done, true, 1));
        assert_eq!(quick(false), (Outcome::Unconfirmed, true, 4));
    }

    /// The failures before the request do not count against it, and those after it
    /// are limited as always, reported, and reload the lists.
    #[test]
    fn a_request_has_its_own_count_of_failures() {
        let fails = |n| (0..n).map(|_| Fails);
        let lost = |checks| (Outcome::Lost("down".into()), true, checks);
        // Accepted in the pause after four failures: four more are not the end of it.
        let mut checks: Vec<Check> = fails(4).chain([AskedInPause(true)]).collect();
        checks.extend(fails(4).chain([Says(true), Says(false)]));
        assert_eq!(followed(checks), (Outcome::Done, true, 6));
        for asked in [AskedInPause(true), AskedInPause(false)] {
            let checks = fails(4).chain([asked]).chain(fails(9)).collect();
            assert_eq!(followed(checks), lost(5));
        }
        let checks = fails(4).chain([Asked(true)]).chain(fails(9)).collect();
        assert_eq!(
            followed(checks),
            lost(5),
            "the one under way does not count"
        );
        // Nothing asked for: given up in silence, after five.
        assert_eq!(followed(fails(9).collect()), (Outcome::Idle, false, 5));
    }

    /// An update over before the first check, with some manga skipped.
    #[test]
    fn an_update_over_before_the_first_check_is_reported() {
        // Ended before the first check: still reported and reloaded.
        let mut follow = Follow::default();
        follow.asked(false);
        let steps: Vec<Step> = (0..4).map(|_| follow.status(false)).collect();
        assert_eq!(steps, [Step::Wait, Step::Wait, Step::Wait, Step::Ended]);
        assert_eq!(
            outcome(follow.was_running, follow.triggered, jobs(0, 0, 2), None),
            Outcome::Skipped(2)
        );
        assert!(needs_reload(follow.was_running, follow.triggered));
    }

    /// A check with nothing asked for ends at the first idle answer and reloads nothing.
    #[test]
    fn a_check_unasked_ends_quietly() {
        let mut follow = Follow::default();
        assert_eq!(follow.status(false), Step::Ended);
        assert_eq!(
            outcome(follow.was_running, follow.triggered, jobs(0, 0, 0), None),
            Outcome::Idle
        );
        assert!(!needs_reload(follow.was_running, follow.triggered));
        // A scheduled update seen running is followed to its end.
        let mut follow = Follow::default();
        assert_eq!(follow.status(true), Step::Running);
        assert_eq!(follow.status(false), Step::Ended);
        assert!(needs_reload(follow.was_running, follow.triggered));
    }

    /// A server answering `updateLibrary` without `isRunning` (`update_library`
    /// gives `false`, see the API tests): not reported as done, still followed, and the
    /// lists reload.
    #[test]
    fn an_update_not_said_to_run_is_still_followed() {
        let mut follow = Follow::default();
        follow.asked(false);
        let steps: Vec<Step> = (0..4).map(|_| follow.status(false)).collect();
        assert_eq!(
            steps,
            [Step::Wait, Step::Wait, Step::Wait, Step::Ended],
            "asked again three times"
        );
        let result = outcome(follow.was_running, follow.triggered, jobs(0, 0, 0), None);
        assert_eq!(result, Outcome::Unconfirmed, "never \"Library updated\"");
        assert!(needs_reload(follow.was_running, follow.triggered));
        // When it turns out to run, it is followed like any other.
        let mut follow = Follow::default();
        follow.asked(false);
        assert_eq!(follow.status(false), Step::Wait);
        assert_eq!(follow.status(true), Step::Running);
        assert_eq!(follow.status(false), Step::Ended);
        assert_eq!(
            outcome(follow.was_running, follow.triggered, jobs(3, 3, 0), None),
            Outcome::Done
        );
    }

    #[test]
    fn an_update_asked_for_always_reloads_the_lists() {
        assert_eq!(
            outcome(false, true, jobs(0, 0, 3), None),
            Outcome::Skipped(3)
        );
        // Asked for and not seen running: skipped, unconfirmed or lost, the lists reload
        // all the same; the message is decided apart, by `outcome`.
        assert!(needs_reload(false, true));
        assert!(needs_reload(true, false), "seen running");
        assert!(
            !needs_reload(false, false),
            "a check that found nothing running"
        );
    }
}
