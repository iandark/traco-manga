//! Downloads: server queue with live progress, pause/resume and clear.
//!
//! The queue is polled every second only while the page is on screen. If the
//! items have not changed, the existing rows only get their progress updated.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, Download, DownloadState, DownloadStatus};
use crate::cards;
use crate::i18n::{t, tr};
use crate::updates::{THUMB_HEIGHT, THUMB_WIDTH};

const POLL_INTERVAL: Duration = Duration::from_secs(1);

struct Row {
    chapter_id: i32,
    progress: gtk::ProgressBar,
    state: gtk::Label,
}

pub struct DownloadsPage {
    pub widget: adw::ToolbarView,
    api: RefCell<Option<Api>>,
    toasts: adw::ToastOverlay,
    list: gtk::ListBox,
    rows: RefCell<Vec<Row>>,
    stack: gtk::Stack,
    toggle: gtk::Button,
    clear: gtk::Button,
    summary: gtk::Label,
    running: Cell<bool>,
    polling: Cell<bool>,
    /// The last check of the queue failed, and said so: not again until one works.
    poll_failed: Cell<bool>,
    /// Called when chapters finish downloading (to update counters).
    on_finished: RefCell<Option<Box<dyn Fn()>>>,
}

impl DownloadsPage {
    pub fn new(toasts: &adw::ToastOverlay) -> Rc<Self> {
        let toggle = gtk::Button::builder().sensitive(false).build();
        let clear = gtk::Button::builder()
            .icon_name("edit-clear-all-symbolic")
            .tooltip_text(t("Clear queue"))
            .sensitive(false)
            .build();
        let header = adw::HeaderBar::builder()
            .title_widget(
                &gtk::Label::builder()
                    .label(t("Downloads"))
                    .css_classes(["page-title"])
                    .build(),
            )
            .build();
        header.pack_end(&clear);
        header.pack_end(&toggle);

        let summary = gtk::Label::builder()
            .xalign(0.0)
            .css_classes(["heading"])
            .build();
        let list = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .css_classes(["boxed-list", "chapter-list-box"])
            .build();
        let column = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .margin_top(12)
            .margin_bottom(24)
            .margin_start(16)
            .margin_end(16)
            .build();
        column.append(&summary);
        column.append(&list);
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(
                &adw::Clamp::builder()
                    .maximum_size(900)
                    .child(&column)
                    .build(),
            )
            .vexpand(true)
            .build();
        let empty = adw::StatusPage::builder()
            .icon_name("folder-download-symbolic")
            .title(t("No downloads in the queue"))
            .description(t(
                "Download chapters from the manga page or from Updates to read offline.",
            ))
            .build();
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::Crossfade)
            .build();
        stack.add_named(&empty, Some("empty"));
        stack.add_named(&scroller, Some("list"));

        let widget = adw::ToolbarView::new();
        widget.add_top_bar(&header);
        widget.set_content(Some(&stack));

        let this = Rc::new(Self {
            widget,
            api: RefCell::default(),
            toasts: toasts.clone(),
            list,
            rows: RefCell::default(),
            stack,
            toggle,
            clear,
            summary,
            running: Cell::new(false),
            polling: Cell::new(false),
            poll_failed: Cell::new(false),
            on_finished: RefCell::default(),
        });
        this.update_toggle();

        let weak = Rc::downgrade(&this);
        this.toggle.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                let run = !this.running.get();
                this.act(move |api| api.set_downloader(run));
            }
        });
        let weak = Rc::downgrade(&this);
        this.clear.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.act(|api| api.clear_downloads());
            }
        });
        // Polls the queue only while the page is visible.
        let weak = Rc::downgrade(&this);
        this.widget.connect_map(move |_| {
            if let Some(this) = weak.upgrade() {
                this.start_polling();
            }
        });
        this
    }

    pub fn connect_finished(&self, f: impl Fn() + 'static) {
        *self.on_finished.borrow_mut() = Some(Box::new(f));
    }

    pub fn set_api(self: &Rc<Self>, api: Api) {
        *self.api.borrow_mut() = Some(api);
        if self.widget.is_mapped() {
            self.start_polling();
        }
    }

    fn update_toggle(&self) {
        let running = self.running.get();
        self.toggle.set_icon_name(if running {
            "media-playback-pause-symbolic"
        } else {
            "media-playback-start-symbolic"
        });
        self.toggle.set_tooltip_text(Some(if running {
            t("Pause downloads")
        } else {
            t("Resume downloads")
        }));
    }

    /// Performs an action on the queue and updates the list right away.
    fn act(self: &Rc<Self>, f: impl FnOnce(&Api) -> Result<(), String> + Send + 'static) {
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || f(&api).and_then(|_| api.downloads())).await;
            match result {
                Ok(Ok(status)) => this.show(status),
                Ok(Err(e)) => this
                    .toasts
                    .add_toast(adw::Toast::new(&tr!("Error: {e}", e))),
                Err(_) => {}
            }
        });
    }

    fn start_polling(self: &Rc<Self>) {
        if self.polling.replace(true) {
            return;
        }
        let this = self.clone();
        glib::spawn_future_local(async move {
            while this.widget.is_mapped() {
                let Some(api) = this.api.borrow().clone() else {
                    break;
                };
                match gio::spawn_blocking(move || api.downloads()).await {
                    Ok(Ok(status)) => {
                        this.poll_failed.set(false);
                        this.show(status);
                    }
                    Ok(Err(e)) => {
                        if !this.poll_failed.replace(true) {
                            this.toasts.add_toast(adw::Toast::new(&tr!(
                                "Could not check the downloads: {e}",
                                e
                            )));
                        }
                    }
                    Err(_) => {}
                }
                glib::timeout_future(POLL_INTERVAL).await;
            }
            this.polling.set(false);
        });
    }

    fn show(self: &Rc<Self>, status: DownloadStatus) {
        let running = status.running();
        self.running.set(running);
        self.update_toggle();
        let queue = status.queue;
        let pending = queue
            .iter()
            .filter(|d| d.state != DownloadState::Finished)
            .count();
        self.toggle.set_sensitive(pending > 0);
        self.clear.set_sensitive(!queue.is_empty());
        self.summary.set_label(&match (pending, running) {
            (0, _) => t("Queue finished").to_owned(),
            (1, true) => t("Downloading 1 chapter").to_owned(),
            (n, true) => tr!("Downloading {n} chapters", n),
            (1, false) => t("1 chapter paused").to_owned(),
            (n, false) => tr!("{n} chapters paused", n),
        });
        self.stack
            .set_visible_child_name(if queue.is_empty() { "empty" } else { "list" });

        let same = {
            let rows = self.rows.borrow();
            rows.len() == queue.len()
                && rows
                    .iter()
                    .zip(&queue)
                    .all(|(r, d)| r.chapter_id == d.chapter.id)
        };
        if !same {
            let finished_before = self.rows.borrow().len();
            self.rebuild(&queue);
            if finished_before > queue.len()
                && let Some(cb) = self.on_finished.borrow().as_ref()
            {
                cb();
            }
        }
        for (row, d) in self.rows.borrow().iter().zip(&queue) {
            row.progress.set_fraction(d.progress.clamp(0.0, 1.0));
            row.state.set_label(&state_label(d, running));
            if d.state == DownloadState::Error {
                row.state.add_css_class("error");
            } else {
                row.state.remove_css_class("error");
            }
        }
    }

    fn rebuild(self: &Rc<Self>, queue: &[Download]) {
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        self.list.remove_all();
        let mut rows = Vec::with_capacity(queue.len());
        for d in queue {
            let title = gtk::Label::builder()
                .label(&d.manga.title)
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["heading"])
                .build();
            let chapter = gtk::Label::builder()
                .label(&d.chapter.name)
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["caption", "dim-label"])
                .build();
            let state = gtk::Label::builder()
                .xalign(1.0)
                .css_classes(["caption", "numeric"])
                .build();
            let line = gtk::Box::builder().spacing(8).build();
            chapter.set_hexpand(true);
            line.append(&chapter);
            line.append(&state);
            let progress = gtk::ProgressBar::new();
            let text = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(4)
                .hexpand(true)
                .valign(gtk::Align::Center)
                .build();
            text.append(&title);
            text.append(&line);
            text.append(&progress);

            let remove = gtk::Button::builder()
                .icon_name("window-close-symbolic")
                .tooltip_text(t("Remove from queue"))
                .valign(gtk::Align::Center)
                .css_classes(["flat", "circular"])
                .build();
            let (weak, id) = (Rc::downgrade(self), d.chapter.id);
            remove.connect_clicked(move |b| {
                if let Some(this) = weak.upgrade() {
                    b.set_sensitive(false);
                    this.act(move |api| api.dequeue_downloads(&[id]));
                }
            });

            let row_box = gtk::Box::builder()
                .spacing(12)
                .css_classes(["chapter-row"])
                .build();
            row_box.append(&cards::thumb(
                &api,
                &d.manga.cover_path(),
                THUMB_WIDTH,
                THUMB_HEIGHT,
            ));
            row_box.append(&text);
            row_box.append(&remove);
            self.list.append(
                &gtk::ListBoxRow::builder()
                    .child(&row_box)
                    .activatable(false)
                    .build(),
            );
            rows.push(Row {
                chapter_id: d.chapter.id,
                progress,
                state,
            });
        }
        *self.rows.borrow_mut() = rows;
    }
}

fn state_label(d: &Download, running: bool) -> String {
    match d.state {
        DownloadState::Downloading => format!("{}%", (d.progress * 100.0).round() as i32),
        DownloadState::Queued if running => t("Queued").into(),
        DownloadState::Queued => t("Paused").into(),
        DownloadState::Finished => t("Finished").into(),
        DownloadState::Error if d.tries > 0 => tr!("Error ({n} attempts)", n = d.tries),
        DownloadState::Error => t("Error").into(),
    }
}
