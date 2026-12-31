//! Reader: single page, double page and continuous scrolling (webtoon), for
//! server chapters and local files (see `book`).
//!
//! In paged mode the textures of nearby pages are kept in a small map.
//! In webtoon mode each page is a `gtk::Picture` in a column; only the pages near
//! the visible area stay at full resolution, the others become a thumbnail with the
//! same aspect ratio, which keeps the column height stable and memory low.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use adw::prelude::*;
use gtk::{gdk, gio, glib};

use crate::api::{Api, Chapter, MangaDetails, ReadingPosition};
use crate::book::{self, Book};
use crate::cards;
use crate::config::{self, Direction, Fit, Mode, ReaderPrefs};
use crate::i18n::{mark, t, tr};
use crate::images::{self, PageRef};

const HUD_TIMEOUT: Duration = Duration::from_millis(2500);
const SAVE_DELAY: Duration = Duration::from_millis(800);
/// How long opening a chapter waits for its position still queued to reach the server.
const SETTLE_WAIT: Duration = Duration::from_secs(10);
const WHEEL_COOLDOWN_US: i64 = 180_000;
const SCROLL_STEP: f64 = 120.0;
const ZOOM_STEP: i32 = 80;
/// (fit, label) in the order of the HUD selector.
const FITS: [(Fit, &str); 4] = [
    (Fit::Page, mark("Fit page")),
    (Fit::Width, mark("Fit width")),
    (Fit::Height, mark("Fit height")),
    (Fit::Original, mark("Original size")),
];

#[derive(Clone, Copy)]
enum Start {
    /// Where the reading stopped, or the first page (a chapter not started, or read).
    Resume,
    Last,
}

#[derive(Clone, Copy, PartialEq)]
enum SlotState {
    Empty,
    Loading,
    Full,
    Mini,
}

/// What to open in the reader.
pub enum Source {
    /// Chapters of a manga on the server, starting at `index`.
    Server {
        api: Api,
        manga: MangaDetails,
        chapters: Vec<Chapter>,
        index: usize,
    },
    /// Local file or folder.
    File(PathBuf),
}

enum Content {
    Server {
        api: Api,
        manga: MangaDetails,
        chapters: RefCell<Vec<Chapter>>,
    },
    /// The `Book` holds the temporary extraction folder; it lives as long as the reader.
    File {
        path: PathBuf,
        book: RefCell<Option<Rc<Book>>>,
    },
}

struct Slot {
    picture: gtk::Picture,
    state: SlotState,
    mini: Option<gdk::Texture>,
}

pub struct Reader {
    pub widget: gtk::Overlay,
    content: Content,
    index: Cell<usize>,
    prefs: Cell<ReaderPrefs>,
    pages: RefCell<Vec<PageRef>>,
    current: Cell<usize>,
    /// Pages shown in the current step of paged mode (1 or 2).
    shown: Cell<usize>,
    generation: Arc<AtomicU64>,
    marked_read: Cell<bool>,
    /// The chapter's position the server has, or was last sent: the same one is not sent
    /// again, so opening a chapter writes nothing until the reader moves.
    /// What was sent of the server chapter shown, and where it opened.
    session: Cell<Session>,

    stack: gtk::Stack,
    status: adw::StatusPage,
    /// Visible while the current page loads.
    page_spinner: gtk::Widget,
    toasts: adw::ToastOverlay,

    // Paged
    fit: Cell<Fit>,
    paged_scroller: gtk::ScrolledWindow,
    spread: gtk::Box,
    /// New page in a scrolling fit: goes back to its start when the size settles.
    reset_scroll: Cell<bool>,
    fit_idle: Cell<bool>,
    frames: [gtk::AspectFrame; 2],
    pictures: [gtk::Picture; 2],
    textures: RefCell<HashMap<usize, gdk::Texture>>,
    requested: RefCell<HashSet<usize>>,
    wheel_at: Cell<i64>,

    // Webtoon
    scroller: gtk::ScrolledWindow,
    clamp: adw::Clamp,
    strip: gtk::Box,
    slots: RefCell<Vec<Slot>>,
    pending_shift: Cell<f64>,
    /// The page to bring to the top once the strip has its new layout.
    pending_anchor: Cell<Option<usize>>,
    /// The scroll is being moved by the reader's own code, to keep the page in place.
    placing: Cell<bool>,
    /// Height of the strip and of the screen in the last layout seen.
    extent: Cell<(f64, f64)>,
    /// Layouts of the strip asked for and not known to be done (see `await_layout`).
    layouts: Cell<u32>,

    // HUD
    hud_top: gtk::Revealer,
    hud_bottom: gtk::Revealer,
    chapter_label: gtk::Label,
    page_label: gtk::Label,
    slider: gtk::Scale,
    slider_lock: Cell<bool>,
    mode_select: gtk::DropDown,
    fit_select: gtk::DropDown,
    direction_button: gtk::Button,
    prev_chapter: gtk::Button,
    next_chapter: gtk::Button,
    hud_timer: RefCell<Option<glib::SourceId>>,
    save_timer: RefCell<Option<glib::SourceId>>,
    pointer: Cell<(f64, f64)>,

    on_close: RefCell<Option<Box<dyn Fn()>>>,
}

thread_local! {
    /// Provisional aspect ratio (2:3) for pages not loaded yet.
    static PLACEHOLDER: gdk::Texture = gdk::MemoryTexture::new(
        2, 3, gdk::MemoryFormat::R8g8b8, &glib::Bytes::from_static(&[20u8; 18]), 6,
    ).upcast();
}

fn placeholder() -> gdk::Texture {
    PLACEHOLDER.with(Clone::clone)
}

impl Reader {
    pub fn new(source: Source) -> Rc<Self> {
        let (content, index, prefs, title) = match source {
            Source::Server {
                api,
                manga,
                chapters,
                index,
            } => {
                let prefs = config::reader_prefs(manga.id, &manga.genres);
                let title = manga.title.clone();
                (
                    Content::Server {
                        api,
                        manga,
                        chapters: RefCell::new(chapters),
                    },
                    index,
                    prefs,
                    title,
                )
            }
            Source::File(path) => {
                let title = path
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default();
                (
                    Content::File {
                        path,
                        book: RefCell::default(),
                    },
                    0,
                    config::file_reader_prefs(),
                    title,
                )
            }
        };

        // Paged: two pages side by side, each in an AspectFrame so that they
        // touch at the center instead of being centered in halves.
        let make_page = |xalign: f32| {
            let picture = gtk::Picture::builder()
                .content_fit(gtk::ContentFit::Contain)
                .can_shrink(true)
                .build();
            let frame = gtk::AspectFrame::builder()
                .ratio(0.7)
                .obey_child(false)
                .xalign(xalign)
                .hexpand(true)
                .vexpand(true)
                .child(&picture)
                .build();
            (frame, picture)
        };
        let (frame_a, picture_a) = make_page(0.5);
        let (frame_b, picture_b) = make_page(0.0);
        let spread = gtk::Box::builder().homogeneous(true).build();
        spread.append(&frame_a);
        spread.append(&frame_b);
        // In the width, height and original size fits the page can exceed the
        // screen; in "fit page" scrolling is off (see apply_fit).
        let paged_scroller = gtk::ScrolledWindow::builder()
            .child(&gtk::Viewport::builder().child(&spread).build())
            .build();

        // Webtoon
        let strip = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .build();
        let clamp = adw::Clamp::builder()
            .maximum_size(config::webtoon_width())
            .tightening_threshold(config::webtoon_width())
            .child(&strip)
            .build();
        // Natural policy: by default the viewport uses the child's minimum height,
        // which is 0 for shrinkable images, and all pages would be squashed.
        let viewport = gtk::Viewport::builder()
            .vscroll_policy(gtk::ScrollablePolicy::Natural)
            .child(&clamp)
            .build();
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(&viewport)
            .build();

        let status = adw::StatusPage::builder().build();
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::Crossfade)
            .build();
        stack.add_named(&status, Some("status"));
        stack.add_named(&paged_scroller, Some("paged"));
        stack.add_named(&scroller, Some("webtoon"));

        // Top HUD
        let back = gtk::Button::builder()
            .icon_name("go-previous-symbolic")
            .tooltip_text(t("Back  (Esc)"))
            .css_classes(["flat", "circular"])
            .build();
        let title = gtk::Label::builder()
            .label(&title)
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["heading"])
            .build();
        let chapter_label = gtk::Label::builder()
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["caption", "dim-label"])
            .build();
        let titles = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .build();
        titles.append(&title);
        titles.append(&chapter_label);
        let mode_select =
            gtk::DropDown::from_strings(&[t("Single page"), t("Double page"), "Webtoon"]);
        mode_select.set_tooltip_text(Some(t("Reading mode  (M)")));
        let fit_select = gtk::DropDown::from_strings(&FITS.map(|(_, l)| t(l)));
        fit_select.set_tooltip_text(Some(t("Page fit  (Z)")));
        let direction_button = gtk::Button::builder().css_classes(["flat"]).build();
        let fullscreen = gtk::Button::builder()
            .icon_name("view-fullscreen-symbolic")
            .tooltip_text(t("Full screen  (F)"))
            .css_classes(["flat", "circular"])
            .build();
        let top = gtk::Box::builder()
            .spacing(10)
            .css_classes(["reader-hud", "top"])
            .build();
        top.append(&back);
        top.append(&titles);
        top.append(&direction_button);
        top.append(&fit_select);
        top.append(&mode_select);
        top.append(&fullscreen);
        let hud_top = gtk::Revealer::builder()
            .child(&top)
            .valign(gtk::Align::Start)
            .transition_type(gtk::RevealerTransitionType::Crossfade)
            .reveal_child(true)
            .build();

        // Bottom HUD
        let prev_chapter = gtk::Button::builder()
            .icon_name("media-skip-backward-symbolic")
            .tooltip_text(t("Previous chapter  ([)"))
            .css_classes(["flat", "circular"])
            .build();
        let next_chapter = gtk::Button::builder()
            .icon_name("media-skip-forward-symbolic")
            .tooltip_text(t("Next chapter  (])"))
            .css_classes(["flat", "circular"])
            .build();
        let page_label = gtk::Label::builder()
            .width_chars(9)
            .css_classes(["numeric"])
            .build();
        let slider = gtk::Scale::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .draw_value(false)
            .build();
        slider.set_increments(1.0, 1.0);
        let bottom = gtk::Box::builder()
            .spacing(10)
            .css_classes(["reader-hud", "bottom"])
            .build();
        bottom.append(&prev_chapter);
        bottom.append(&page_label);
        bottom.append(&slider);
        bottom.append(&next_chapter);
        let hud_bottom = gtk::Revealer::builder()
            .child(&bottom)
            .valign(gtk::Align::End)
            .transition_type(gtk::RevealerTransitionType::Crossfade)
            .reveal_child(true)
            .build();

        let toasts = adw::ToastOverlay::new();
        toasts.set_child(Some(&stack));
        let widget = gtk::Overlay::builder()
            .child(&toasts)
            .focusable(true)
            .css_classes(["reader"])
            .build();
        let page_spinner = cards::image_spinner(48);
        page_spinner.set_can_target(false);
        page_spinner.set_visible(false);
        widget.add_overlay(&page_spinner);
        widget.add_overlay(&hud_top);
        widget.add_overlay(&hud_bottom);

        let this = Rc::new(Self {
            widget,
            page_spinner,
            content,
            index: Cell::new(index),
            prefs: Cell::new(prefs),
            pages: RefCell::default(),
            current: Cell::new(0),
            shown: Cell::new(1),
            generation: Arc::default(),
            marked_read: Cell::new(false),
            session: Cell::default(),
            stack,
            status,
            toasts,
            fit: Cell::new(config::fit()),
            paged_scroller,
            spread,
            reset_scroll: Cell::new(false),
            fit_idle: Cell::new(false),
            frames: [frame_a, frame_b],
            pictures: [picture_a, picture_b],
            textures: RefCell::default(),
            requested: RefCell::default(),
            wheel_at: Cell::new(0),
            scroller,
            clamp,
            strip,
            slots: RefCell::default(),
            pending_shift: Cell::new(0.0),
            pending_anchor: Cell::new(None),
            placing: Cell::new(false),
            extent: Cell::new((0.0, 0.0)),
            layouts: Cell::new(0),
            hud_top,
            hud_bottom,
            chapter_label,
            page_label,
            slider,
            slider_lock: Cell::new(false),
            mode_select,
            fit_select,
            direction_button,
            prev_chapter,
            next_chapter,
            hud_timer: RefCell::default(),
            save_timer: RefCell::default(),
            pointer: Cell::new((-1.0, -1.0)),
            on_close: RefCell::default(),
        });

        // Chapter status or mode switch: the indicator follows the visible screen.
        let weak = Rc::downgrade(&this);
        this.stack.connect_visible_child_name_notify(move |_| {
            if let Some(this) = weak.upgrade() {
                this.update_page_spinner();
            }
        });

        this.mode_select.set_selected(match prefs.mode {
            Mode::Single => 0,
            Mode::Double => 1,
            Mode::Webtoon => 2,
        });
        this.fit_select.set_selected(
            FITS.iter()
                .position(|(f, _)| *f == this.fit.get())
                .unwrap_or(0) as u32,
        );
        this.update_direction_button();
        this.connect_signals(&back, &fullscreen);
        this.load(Start::Resume);
        this.schedule_hud_hide();
        this
    }

    /// Server manga being read; `None` for local files.
    pub fn manga_id(&self) -> Option<i32> {
        match &self.content {
            Content::Server { manga, .. } => Some(manga.id),
            Content::File { .. } => None,
        }
    }

    fn save_prefs(&self, prefs: ReaderPrefs) {
        self.prefs.set(prefs);
        match &self.content {
            Content::Server { manga, .. } => config::set_reader_prefs(manga.id, prefs),
            Content::File { .. } => config::set_file_reader_prefs(prefs),
        }
    }

    pub fn connect_close(&self, f: impl Fn() + 'static) {
        *self.on_close.borrow_mut() = Some(Box::new(f));
    }

    fn connect_signals(self: &Rc<Self>, back: &gtk::Button, fullscreen: &gtk::Button) {
        let weak = Rc::downgrade(self);
        back.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.close();
            }
        });
        let weak = Rc::downgrade(self);
        fullscreen.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.toggle_fullscreen();
            }
        });
        let weak = Rc::downgrade(self);
        self.prev_chapter.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.go_chapter(-1, Start::Resume);
            }
        });
        let weak = Rc::downgrade(self);
        self.next_chapter.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.go_chapter(1, Start::Resume);
            }
        });
        let weak = Rc::downgrade(self);
        self.mode_select.connect_selected_notify(move |d| {
            let Some(this) = weak.upgrade() else { return };
            let mode = match d.selected() {
                0 => Mode::Single,
                1 => Mode::Double,
                _ => Mode::Webtoon,
            };
            this.set_mode(mode);
        });
        let weak = Rc::downgrade(self);
        self.fit_select.connect_selected_notify(move |d| {
            let Some(this) = weak.upgrade() else { return };
            if let Some((fit, _)) = FITS.get(d.selected() as usize) {
                this.set_fit(*fit);
            }
        });
        // Window resized: recomputes the page sizes for the current fit.
        for adj in [
            self.paged_scroller.hadjustment(),
            self.paged_scroller.vadjustment(),
        ] {
            let weak = Rc::downgrade(self);
            adj.connect_page_size_notify(move |_| {
                if let Some(this) = weak.upgrade() {
                    this.schedule_fit();
                }
            });
            let weak = Rc::downgrade(self);
            adj.connect_changed(move |_| {
                if let Some(this) = weak.upgrade()
                    && this.reset_scroll.get()
                {
                    this.scroll_to_page_start();
                }
            });
        }
        let weak = Rc::downgrade(self);
        self.direction_button.connect_clicked(move |_| {
            let Some(this) = weak.upgrade() else { return };
            let mut prefs = this.prefs.get();
            prefs.direction = match prefs.direction {
                Direction::Ltr => Direction::Rtl,
                Direction::Rtl => Direction::Ltr,
            };
            this.save_prefs(prefs);
            this.update_direction_button();
            this.show_paged();
        });
        let weak = Rc::downgrade(self);
        self.slider.connect_value_changed(move |s| {
            let Some(this) = weak.upgrade() else { return };
            if this.slider_lock.get() {
                return;
            }
            this.go_to(s.value().round() as usize);
        });

        // Keyboard (capture phase: the reader's keys work even with the HUD focused)
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, key, _, state| match weak.upgrade() {
            Some(this) => this.on_key(key, state),
            None => glib::Propagation::Proceed,
        });
        self.widget.add_controller(keys);

        // Mouse: show the HUD on move, clicking the sides turns the page
        let motion = gtk::EventControllerMotion::new();
        let weak = Rc::downgrade(self);
        motion.connect_motion(move |_, x, y| {
            let Some(this) = weak.upgrade() else { return };
            let (px, py) = this.pointer.get();
            this.pointer.set((x, y));
            if (x - px).abs() + (y - py).abs() > 3.0 {
                this.show_hud();
            }
        });
        self.widget.add_controller(motion);

        let click = gtk::GestureClick::new();
        let weak = Rc::downgrade(self);
        click.connect_released(move |gesture, n, x, _| {
            let Some(this) = weak.upgrade() else { return };
            if n == 2 {
                this.toggle_fullscreen();
                return;
            }
            let width = gesture.widget().map(|w| w.width() as f64).unwrap_or(1.0);
            let paged = this.prefs.get().mode != Mode::Webtoon;
            let zone = x / width;
            if paged && zone < 0.3 {
                this.left();
            } else if paged && zone > 0.7 {
                this.right();
            } else {
                this.toggle_hud();
            }
        });
        self.stack.add_controller(click);

        // Wheel: turns the page in paged mode; Ctrl+wheel zooms in webtoon mode
        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::VERTICAL);
        scroll.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(self);
        scroll.connect_scroll(move |ctl, _, dy| {
            let Some(this) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            let ctrl = ctl
                .current_event_state()
                .contains(gdk::ModifierType::CONTROL_MASK);
            if this.prefs.get().mode == Mode::Webtoon {
                if ctrl {
                    this.zoom(if dy < 0.0 { ZOOM_STEP } else { -ZOOM_STEP });
                    return glib::Propagation::Stop;
                }
                return glib::Propagation::Proceed;
            }
            // Page larger than the screen: the wheel scrolls to the edge before turning.
            if this.can_scroll_paged(dy) {
                this.reset_scroll.set(false);
                return glib::Propagation::Proceed;
            }
            let now = glib::monotonic_time();
            if dy.abs() > 0.3 && now - this.wheel_at.get() > WHEEL_COOLDOWN_US {
                this.wheel_at.set(now);
                if dy > 0.0 { this.next() } else { this.prev() }
            }
            glib::Propagation::Stop
        });
        self.stack.add_controller(scroll);

        // Webtoon: load/unload as it scrolls
        let vadj = self.scroller.vadjustment();
        let weak = Rc::downgrade(self);
        vadj.connect_value_changed(move |adj| {
            let Some(this) = weak.upgrade() else { return };
            // Not the reader's doing: moved from here, before a layout under way, or by GTK,
            // to stay within a strip that shrank (told before `changed`).
            let layout = this.placing.get()
                || this.pending_anchor.get().is_some()
                || (adj.upper(), adj.page_size()) != this.extent.get();
            this.update_webtoon(!layout);
        });
        let weak = Rc::downgrade(self);
        vadj.connect_changed(move |_| {
            if let Some(this) = weak.upgrade() {
                this.settle_webtoon();
            }
        });
    }

    // ---- Chapters -----------------------------------------------------------

    fn chapter_count(&self) -> usize {
        match &self.content {
            Content::Server { chapters, .. } => chapters.borrow().len(),
            Content::File { .. } => 1,
        }
    }

    fn go_chapter(self: &Rc<Self>, delta: isize, start: Start) {
        let target = self.index.get() as isize + delta;
        if target < 0 || target as usize >= self.chapter_count() {
            let msg = match (&self.content, delta < 0) {
                (Content::Server { .. }, true) => t("This is the first chapter"),
                (Content::Server { .. }, false) => t("There is no next chapter"),
                (Content::File { .. }, true) => t("This is the first page"),
                (Content::File { .. }, false) => t("End of file"),
            };
            self.toast(msg);
            return;
        }
        self.flush_progress();
        self.index.set(target as usize);
        self.load(start);
        if let Content::Server { chapters, .. } = &self.content {
            let name = chapters.borrow()[target as usize].name.clone();
            self.toast(&name);
        }
    }

    /// Loads the current chapter (or the file) and builds the view.
    fn load(self: &Rc<Self>, start: Start) {
        let index = self.index.get();
        let generation = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let count = self.chapter_count();
        self.prev_chapter.set_sensitive(index > 0);
        self.next_chapter.set_sensitive(index + 1 < count);
        self.prev_chapter.set_visible(count > 1);
        self.next_chapter.set_visible(count > 1);

        self.pages.borrow_mut().clear();
        self.textures.borrow_mut().clear();
        self.requested.borrow_mut().clear();
        for slot in self.slots.borrow_mut().drain(..) {
            self.strip.remove(&slot.picture);
        }
        self.status.set_title(match self.content {
            Content::Server { .. } => t("Loading chapter…"),
            Content::File { .. } => t("Opening file…"),
        });
        self.status.set_description(None);
        self.status.set_child(Some(&cards::spinner(36)));
        self.stack.set_visible_child_name("status");

        let this = self.clone();
        match &self.content {
            Content::Server { api, chapters, .. } => {
                let chapter = chapters.borrow()[index].clone();
                self.marked_read.set(chapter.is_read);
                self.chapter_label.set_label(&chapter.name);
                self.session.set(Session::default());
                let api = api.clone();
                glib::spawn_future_local(async move {
                    let fetch = api.clone();
                    let (id, listed) = (chapter.id, (chapter.last_page_read, chapter.is_read));
                    // The list may predate the position saved last (the chapter reopened at
                    // once): the position comes after the queue sent what it had.
                    let result = gio::spawn_blocking(move || {
                        crate::progress::wait(SETTLE_WAIT);
                        fetch_chapter(&fetch, id, listed)
                    })
                    .await
                    .unwrap_or_else(|_| Err(t("internal error").into()));
                    if this.generation.load(Ordering::Relaxed) != generation {
                        return;
                    }
                    match result {
                        Ok(Fetched {
                            pages,
                            position: (page, read),
                            marks,
                        }) if !pages.is_empty() => {
                            if let Content::Server { chapters, .. } = &this.content {
                                let mut chapters = chapters.borrow_mut();
                                chapters[index].last_page_read = page;
                                chapters[index].is_read = read;
                            }
                            this.marked_read.set(read);
                            let (session, current) =
                                Session::open(start, (page, read), pages.len(), marks);
                            this.session.set(session);
                            let pages = pages
                                .into_iter()
                                .map(|p| PageRef::Server(api.clone(), p))
                                .collect();
                            this.show_pages(pages, current);
                        }
                        Ok(_) => this.show_error(t("The chapter has no pages."), start),
                        Err(e) => this.show_error(&e, start),
                    }
                });
            }
            Content::File { path, book } => {
                self.marked_read.set(false);
                if let Some(book) = book.borrow().clone() {
                    self.show_book(&book, start);
                    return;
                }
                let path = path.clone();
                let cancelled: book::Cancelled = {
                    let current = self.generation.clone();
                    Arc::new(move || current.load(Ordering::Relaxed) != generation)
                };
                glib::spawn_future_local(async move {
                    let result = gio::spawn_blocking(move || book::open(&path, &cancelled))
                        .await
                        .unwrap_or_else(|_| Err(t("internal error").into()));
                    if this.generation.load(Ordering::Relaxed) != generation {
                        return;
                    }
                    match result {
                        Ok(book) if !book.pages.is_empty() => {
                            let book = Rc::new(book);
                            if let Content::File { book: slot, .. } = &this.content {
                                *slot.borrow_mut() = Some(book.clone());
                            }
                            this.show_book(&book, start);
                        }
                        Ok(_) => this.show_error(t("No images found."), start),
                        Err(e) => this.show_error(&e, start),
                    }
                });
            }
        }
    }

    fn show_book(self: &Rc<Self>, book: &Book, start: Start) {
        let n = book.pages.len();
        self.chapter_label
            .set_label(&tr!("{title} · {n} pages", title = book.title, n));
        let current = match start {
            Start::Resume => config::file_progress(&book.key)
                .unwrap_or(book.start)
                .min(n - 1),
            Start::Last => n - 1,
        };
        self.show_pages(book.pages.clone(), current);
    }

    fn show_pages(self: &Rc<Self>, pages: Vec<PageRef>, current: usize) {
        let n = pages.len();
        self.current.set(current);
        *self.pages.borrow_mut() = pages;
        self.slider_lock.set(true);
        self.slider.set_range(0.0, (n - 1).max(1) as f64);
        self.slider_lock.set(false);
        self.build_view();
    }

    /// Says that the chapter or file did not open. Trying again opens it as it was asked
    /// for (`start`): going back from the next chapter must not become reading this one.
    fn show_error(self: &Rc<Self>, msg: &str, start: Start) {
        self.status.set_title(match self.content {
            Content::Server { .. } => t("Could not open the chapter"),
            Content::File { .. } => t("Could not open the file"),
        });
        self.status
            .set_description(Some(&glib::markup_escape_text(msg)));
        let retry = gtk::Button::builder()
            .label(t("Try again"))
            .halign(gtk::Align::Center)
            .css_classes(["pill", "suggested-action"])
            .build();
        let weak = Rc::downgrade(self);
        retry.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.load(start);
            }
        });
        self.status.set_child(Some(&retry));
        self.stack.set_visible_child_name("status");
        self.show_hud();
    }

    // ---- Modes --------------------------------------------------------------

    fn set_mode(self: &Rc<Self>, mode: Mode) {
        let mut prefs = self.prefs.get();
        if prefs.mode == mode {
            return;
        }
        prefs.mode = mode;
        self.save_prefs(prefs);
        self.update_direction_button();
        if !self.pages.borrow().is_empty() {
            self.build_view();
        }
    }

    fn cycle_mode(&self) {
        self.mode_select
            .set_selected((self.mode_select.selected() + 1) % 3);
    }

    fn cycle_fit(&self) {
        if self.prefs.get().mode != Mode::Webtoon {
            self.fit_select
                .set_selected((self.fit_select.selected() + 1) % FITS.len() as u32);
        }
    }

    fn set_fit(self: &Rc<Self>, fit: Fit) {
        if self.fit.replace(fit) == fit {
            return;
        }
        config::set_fit(fit);
        self.reset_scroll.set(true);
        self.apply_fit();
        self.scroll_to_page_start();
    }

    fn update_direction_button(&self) {
        let prefs = self.prefs.get();
        self.direction_button
            .set_visible(prefs.mode != Mode::Webtoon);
        self.fit_select.set_visible(prefs.mode != Mode::Webtoon);
        let (label, tip) = match prefs.direction {
            Direction::Rtl => (t("Right → Left"), t("Read from right to left (manga)")),
            Direction::Ltr => (t("Left → Right"), t("Read from left to right")),
        };
        self.direction_button.set_label(label);
        self.direction_button.set_tooltip_text(Some(tip));
        self.slider
            .set_inverted(prefs.mode != Mode::Webtoon && prefs.direction == Direction::Rtl);
    }

    fn build_view(self: &Rc<Self>) {
        if self.prefs.get().mode == Mode::Webtoon {
            self.textures.borrow_mut().clear();
            self.requested.borrow_mut().clear();
            self.build_strip();
            self.stack.set_visible_child_name("webtoon");
        } else {
            for slot in self.slots.borrow_mut().drain(..) {
                self.strip.remove(&slot.picture);
            }
            self.stack.set_visible_child_name("paged");
            self.show_paged();
        }
        self.widget.grab_focus();
    }

    // ---- Paged --------------------------------------------------------------

    fn shape(&self, page: usize) -> Shape {
        match self.textures.borrow().get(&page) {
            Some(t) if t.width() > t.height() => Shape::Wide,
            Some(_) => Shape::Narrow,
            None => Shape::Unknown,
        }
    }

    fn show_paged(self: &Rc<Self>) {
        let prefs = self.prefs.get();
        let n = self.pages.borrow().len();
        if prefs.mode == Mode::Webtoon || n == 0 {
            return;
        }
        let cur = self.current.get().min(n - 1);
        let double = prefs.mode == Mode::Double && pairs_with_next(cur, n, |p| self.shape(p));
        self.shown.set(if double { 2 } else { 1 });

        let (first, second) = match prefs.direction {
            Direction::Ltr => (0, 1),
            Direction::Rtl => (1, 0),
        };
        if double {
            // Side by side, touching at the center like an open book: the left half
            // aligns to the right and the right half to the left. The alignment follows
            // the position on screen, not the reading order.
            self.frames[0].set_xalign(1.0);
            self.frames[1].set_xalign(0.0);
            self.set_paged_picture(first, Some(cur));
            self.set_paged_picture(second, Some(cur + 1));
        } else {
            self.frames[0].set_xalign(0.5);
            self.set_paged_picture(0, Some(cur));
            self.set_paged_picture(1, None);
        }
        self.update_page_spinner();

        self.apply_fit();
        for i in cur.saturating_sub(2)..(cur + 6).min(n) {
            self.request_page(i);
        }
        let keep = cur.saturating_sub(4)..cur + 8;
        self.textures.borrow_mut().retain(|i, _| keep.contains(i));
        self.requested.borrow_mut().retain(|i| keep.contains(i));
        self.on_page_changed();
    }

    /// Sizes the visible pages according to the fit. In "fit page" GTK fits them
    /// by itself (no scrolling); in the others the size is computed here and
    /// scrolling takes care of whatever exceeds the screen.
    fn apply_fit(&self) {
        let fit = self.fit.get();
        let policy = if fit == Fit::Page {
            gtk::PolicyType::Never
        } else {
            gtk::PolicyType::Automatic
        };
        self.paged_scroller.set_policy(policy, policy);
        self.spread.set_homogeneous(fit == Fit::Page);
        let shown: Vec<usize> = (0..2).filter(|&i| self.frames[i].is_visible()).collect();
        if fit == Fit::Page {
            for picture in &self.pictures {
                picture.set_size_request(-1, -1);
            }
            return;
        }
        let (width, height) = (
            self.paged_scroller.width() as f64,
            self.paged_scroller.height() as f64,
        );
        if width < 2.0 || height < 2.0 || shown.is_empty() {
            return; // no size yet; the scrollbars' page-size calls again
        }
        let ratios: Vec<f64> = shown
            .iter()
            .map(|&i| self.frames[i].ratio() as f64)
            .collect();
        let scale = self.widget.scale_factor().max(1) as f64;
        for (k, &i) in shown.iter().enumerate() {
            let (w, h) = match fit {
                // Pages side by side with the same height, adding up to the screen width.
                Fit::Width => {
                    let h = width / ratios.iter().sum::<f64>();
                    (h * ratios[k], h)
                }
                Fit::Height => (height * ratios[k], height),
                Fit::Original => match self.pictures[i].paintable() {
                    Some(p) if p.intrinsic_width() > 0 => (
                        p.intrinsic_width() as f64 / scale,
                        p.intrinsic_height() as f64 / scale,
                    ),
                    _ => (height * ratios[k], height),
                },
                Fit::Page => unreachable!(),
            };
            self.pictures[i].set_size_request(w.round() as i32, h.round() as i32);
        }
    }

    /// Recomputes the fit outside the current allocation (changing sizes during it
    /// would make GTK complain).
    fn schedule_fit(self: &Rc<Self>) {
        if self.fit.get() == Fit::Page || self.fit_idle.replace(true) {
            return;
        }
        let weak = Rc::downgrade(self);
        glib::idle_add_local_once(move || {
            if let Some(this) = weak.upgrade() {
                this.fit_idle.set(false);
                this.apply_fit();
            }
        });
    }

    /// Start of the page: the top, and the side where reading starts.
    fn scroll_to_page_start(&self) {
        let (hadj, vadj) = (
            self.paged_scroller.hadjustment(),
            self.paged_scroller.vadjustment(),
        );
        vadj.set_value(0.0);
        hadj.set_value(match self.prefs.get().direction {
            Direction::Rtl => hadj.upper() - hadj.page_size(),
            Direction::Ltr => 0.0,
        });
    }

    fn can_scroll_paged(&self, dy: f64) -> bool {
        if self.fit.get() == Fit::Page || self.prefs.get().mode == Mode::Webtoon {
            return false;
        }
        let vadj = self.paged_scroller.vadjustment();
        if dy > 0.0 {
            vadj.value() < vadj.upper() - vadj.page_size() - 1.0
        } else {
            vadj.value() > 1.0
        }
    }

    /// Scrolls the current page; `false` if it was already at the edge (time to turn).
    fn scroll_paged(&self, dy: f64) -> bool {
        if !self.can_scroll_paged(dy) {
            return false;
        }
        self.reset_scroll.set(false);
        let vadj = self.paged_scroller.vadjustment();
        vadj.set_value(vadj.value() + dy);
        true
    }

    fn set_paged_picture(&self, slot: usize, page: Option<usize>) {
        let frame = &self.frames[slot];
        let picture = &self.pictures[slot];
        let Some(page) = page else {
            frame.set_visible(false);
            return;
        };
        frame.set_visible(true);
        let tex = self.textures.borrow().get(&page).cloned();
        if let Some(tex) = &tex {
            frame.set_ratio(tex.width() as f32 / tex.height().max(1) as f32);
        }
        picture.set_paintable(tex.as_ref());
    }

    /// Tells that a page did not load, and why when known. The reader stays usable.
    fn page_failed(&self, page: usize, reason: Option<String>) {
        match reason {
            Some(reason) => self.toast(&tr!(
                "Failed to load page {n}: {reason}",
                n = page + 1,
                reason
            )),
            None => self.toast(&tr!("Failed to load page {n}", n = page + 1)),
        }
    }

    fn request_page(self: &Rc<Self>, page: usize) {
        if self.textures.borrow().contains_key(&page) || !self.requested.borrow_mut().insert(page) {
            return;
        }
        let Some(source) = self.pages.borrow().get(page).cloned() else {
            return;
        };
        self.update_page_spinner();
        let generation = self.generation.load(Ordering::Relaxed);
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = images::page(&source, &this.generation, generation).await;
            if this.generation.load(Ordering::Relaxed) != generation {
                return;
            }
            if !this.requested.borrow_mut().remove(&page) {
                return; // left the cache window while loading
            }
            this.update_page_spinner();
            match result {
                Ok((full, _)) => {
                    this.textures.borrow_mut().insert(page, full);
                    let cur = this.current.get();
                    if this.prefs.get().mode != Mode::Webtoon && (cur..=cur + 1).contains(&page) {
                        this.show_paged();
                    }
                }
                Err(reason) => this.page_failed(page, reason),
            }
        });
    }

    // ---- Webtoon ------------------------------------------------------------

    fn build_strip(self: &Rc<Self>) {
        for slot in self.slots.borrow_mut().drain(..) {
            self.strip.remove(&slot.picture);
        }
        // With no pages yet: the scroll of the strip before says nothing of this one.
        self.scroller.vadjustment().set_value(0.0);
        let mut slots = self.slots.borrow_mut();
        let n = self.pages.borrow().len();
        for _ in 0..n {
            let picture = gtk::Picture::builder()
                .paintable(&placeholder())
                .content_fit(gtk::ContentFit::Fill)
                .can_shrink(true)
                .build();
            self.strip.append(&picture);
            slots.push(Slot {
                picture,
                state: SlotState::Empty,
                mini: None,
            });
        }
        drop(slots);
        self.pending_shift.set(0.0);
        self.keep_page();
        self.on_page_changed();
    }

    /// Brings the current page to the top once the strip has a new layout.
    fn keep_page(self: &Rc<Self>) {
        self.pending_anchor.set(Some(self.current.get()));
        self.await_layout();
    }

    /// The strip is about to have a new layout: until then, where its pages are says
    /// nothing of what the reader sees. It may come out with the same height, of which GTK
    /// tells nothing, so it counts as done two frames later (the first one starts before
    /// its layout).
    fn await_layout(self: &Rc<Self>) {
        self.layouts.set(self.layouts.get() + 1);
        let (weak, laid_out) = (Rc::downgrade(self), Cell::new(false));
        self.strip.add_tick_callback(move |_, _| {
            if !laid_out.replace(true) {
                return glib::ControlFlow::Continue;
            }
            if let Some(this) = weak.upgrade() {
                this.layouts.set(this.layouts.get() - 1);
                if this.layouts.get() == 0 {
                    this.settle_webtoon();
                }
            }
            glib::ControlFlow::Break
        });
    }

    /// The strip has a new layout: the scroll follows it, so that the page being read
    /// stays where it was.
    fn settle_webtoon(self: &Rc<Self>) {
        let vadj = self.scroller.vadjustment();
        self.extent.set((vadj.upper(), vadj.page_size()));
        self.placing.set(true);
        let shift = self.pending_shift.replace(0.0);
        if let Some(anchor) = self.pending_anchor.take() {
            self.scroll_to_slot(anchor);
        } else if shift != 0.0 {
            vadj.set_value(vadj.value() + shift);
        }
        self.placing.set(false);
        self.update_webtoon(false);
    }

    /// The strip and its scroll are where they stay: no layout, anchor or shift is due.
    fn webtoon_settled(&self) -> bool {
        let vadj = self.scroller.vadjustment();
        self.layouts.get() == 0
            && !self.placing.get()
            && self.pending_anchor.get().is_none()
            && self.pending_shift.get() == 0.0
            && (vadj.upper(), vadj.page_size()) == self.extent.get()
    }

    /// The last page is on the screen, with its image: as the current page, or because the
    /// strip ends there. Never while the strip settles: a shorter one passes by its end
    /// before the scroll is back at the page being read.
    fn webtoon_end_seen(&self) -> bool {
        let slots = self.slots.borrow();
        let Some(last) = slots.last().filter(|slot| slot.mini.is_some()) else {
            return false;
        };
        let vadj = self.scroller.vadjustment();
        let bottom = vadj.value() + vadj.page_size();
        self.webtoon_settled()
            && (bottom >= vadj.upper() - 2.0
                || self.current.get() + 1 == slots.len()
                    && last
                        .picture
                        .compute_bounds(&self.strip)
                        .is_some_and(|b| (b.y() as f64) < bottom))
    }

    fn scroll_to_slot(&self, index: usize) {
        // The borrow must end before scrolling: set_value triggers update_webtoon
        // right away, and it borrows the slots again.
        let y = {
            let slots = self.slots.borrow();
            slots
                .get(index)
                .and_then(|s| s.picture.compute_bounds(&self.strip))
                .map(|b| b.y() as f64)
        };
        if let Some(y) = y {
            self.scroller.vadjustment().set_value(y);
        }
    }

    /// Loads and unloads pages around what is on the screen. The current page changes only
    /// when the reader `scrolled`: a new layout may put another one at the top, or all of
    /// them on the screen, and saving that as a move would write over the position the
    /// chapter had, or over a manual mark. Seeing the end finishes the chapter either way.
    fn update_webtoon(self: &Rc<Self>, scrolled: bool) {
        if self.prefs.get().mode != Mode::Webtoon || self.slots.borrow().is_empty() {
            return;
        }
        let vadj = self.scroller.vadjustment();
        let (v, ph) = (vadj.value(), vadj.page_size().max(1.0));
        let (load_lo, load_hi) = (v - ph * 0.5, v + ph * 2.5);
        let (keep_lo, keep_hi) = (v - ph * 4.0, v + ph * 6.0);

        let mut current = 0;
        let mut wanted = Vec::new();
        {
            let mut slots = self.slots.borrow_mut();
            for (i, slot) in slots.iter_mut().enumerate() {
                let Some(b) = slot.picture.compute_bounds(&self.strip) else {
                    continue;
                };
                let (top, bottom) = (b.y() as f64, (b.y() + b.height()) as f64);
                if top <= v + ph * 0.3 {
                    current = i;
                }
                if bottom >= load_lo && top <= load_hi {
                    match slot.state {
                        SlotState::Empty | SlotState::Mini => wanted.push(i),
                        _ => {}
                    }
                } else if (bottom < keep_lo || top > keep_hi) && slot.state == SlotState::Full {
                    slot.state = SlotState::Mini;
                    slot.picture.set_paintable(slot.mini.as_ref());
                }
            }
        }
        // At the end of the scroll, the last page counts as the current one.
        if v + ph >= vadj.upper() - 2.0 {
            current = self.slots.borrow().len() - 1;
        }
        if !scrolled {
            current = self.current.get();
        }
        let moved = self.current.replace(current) != current;
        if moved || (!self.marked_read.get() && self.webtoon_end_seen()) {
            self.on_page_changed();
        }
        wanted.sort_by_key(|&i| i.abs_diff(current));
        for i in wanted {
            self.request_slot(i);
        }
        self.update_page_spinner();
    }

    fn request_slot(self: &Rc<Self>, index: usize) {
        {
            let mut slots = self.slots.borrow_mut();
            let Some(slot) = slots.get_mut(index) else {
                return;
            };
            // Page seen before: the thumbnail reappears right away while the full one loads.
            slot.state = SlotState::Loading;
        }
        let Some(source) = self.pages.borrow().get(index).cloned() else {
            return;
        };
        let generation = self.generation.load(Ordering::Relaxed);
        let this = self.clone();
        glib::spawn_future_local(async move {
            let result = images::page(&source, &this.generation, generation).await;
            if this.generation.load(Ordering::Relaxed) != generation
                || this.prefs.get().mode != Mode::Webtoon
            {
                return;
            }
            let (full, mini) = match result {
                Ok(pages) => pages,
                Err(reason) => {
                    if let Some(slot) = this.slots.borrow_mut().get_mut(index) {
                        slot.state = SlotState::Empty;
                    }
                    this.update_page_spinner();
                    this.page_failed(index, reason);
                    return;
                }
            };
            let vadj = this.scroller.vadjustment();
            let mut slots = this.slots.borrow_mut();
            let Some(slot) = slots.get_mut(index) else {
                return;
            };
            // Page above the visible area changing height: compensates the scroll after
            // the next layout so that the content does not "jump".
            if let Some(b) = slot.picture.compute_bounds(&this.strip)
                && ((b.y() + b.height()) as f64) < vadj.value() + 1.0
                && b.width() > 0.0
            {
                let new_height =
                    b.width() as f64 * full.height() as f64 / full.width().max(1) as f64;
                this.pending_shift
                    .set(this.pending_shift.get() + new_height - b.height() as f64);
            }
            slot.picture.set_paintable(Some(&full));
            slot.mini = Some(mini);
            slot.state = SlotState::Full;
            drop(slots);
            this.update_page_spinner();
            // The last page reached before its image arrived finishes the chapter once the
            // image has its place on the screen.
            this.await_layout();
        });
    }

    /// Shows the indicator over the reading area while the current page (or the
    /// current pair, in double page) has not arrived yet.
    fn update_page_spinner(&self) {
        let cur = self.current.get();
        let loading = match self.stack.visible_child_name().as_deref() {
            Some("paged") => {
                let (textures, requested) = (self.textures.borrow(), self.requested.borrow());
                (cur..cur + self.shown.get())
                    .any(|p| !textures.contains_key(&p) && requested.contains(&p))
            }
            // A page seen before reappears as its thumbnail: no indicator.
            Some("webtoon") => self
                .slots
                .borrow()
                .get(cur)
                .is_some_and(|s| s.state == SlotState::Loading && s.mini.is_none()),
            _ => false,
        };
        self.page_spinner.set_visible(loading);
    }

    fn zoom(self: &Rc<Self>, delta: i32) {
        if self.prefs.get().mode != Mode::Webtoon {
            return;
        }
        let width = (self.clamp.maximum_size() + delta)
            .clamp(config::WEBTOON_WIDTH_MIN, config::WEBTOON_WIDTH_MAX);
        self.clamp.set_maximum_size(width);
        self.clamp.set_tightening_threshold(width);
        config::set_webtoon_width(width);
        self.keep_page();
        self.toast(&tr!("Width: {width} px", width));
    }

    // ---- Navigation ---------------------------------------------------------

    fn next(self: &Rc<Self>) {
        let n = self.pages.borrow().len();
        if n == 0 {
            return;
        }
        if self.prefs.get().mode == Mode::Webtoon {
            let vadj = self.scroller.vadjustment();
            if vadj.value() + vadj.page_size() >= vadj.upper() - 2.0 {
                self.go_chapter(1, Start::Resume);
            } else {
                vadj.set_value(vadj.value() + vadj.page_size() * 0.85);
            }
            return;
        }
        let double = self.prefs.get().mode == Mode::Double;
        if let Some(page) = next_page(self.current.get(), n, double, |p| self.shape(p)) {
            self.current.set(page);
            self.reset_scroll.set(true);
            self.show_paged();
            self.scroll_to_page_start();
        } else {
            self.go_chapter(1, Start::Resume);
        }
    }

    fn prev(self: &Rc<Self>) {
        if self.pages.borrow().is_empty() {
            return;
        }
        if self.prefs.get().mode == Mode::Webtoon {
            let vadj = self.scroller.vadjustment();
            if vadj.value() <= 0.5 {
                self.go_chapter(-1, Start::Last);
            } else {
                vadj.set_value(vadj.value() - vadj.page_size() * 0.85);
            }
            return;
        }
        let (n, double) = (
            self.pages.borrow().len(),
            self.prefs.get().mode == Mode::Double,
        );
        let Some(page) = previous_page(self.current.get(), n, double, |p| self.shape(p)) else {
            self.go_chapter(-1, Start::Last);
            return;
        };
        self.current.set(page);
        self.reset_scroll.set(true);
        self.show_paged();
        self.scroll_to_page_start();
    }

    /// Left side (← key or click): goes forward in RTL manga, back in LTR.
    fn left(self: &Rc<Self>) {
        match self.prefs.get().direction {
            Direction::Rtl if self.prefs.get().mode != Mode::Webtoon => self.next(),
            _ => self.prev(),
        }
    }

    fn right(self: &Rc<Self>) {
        match self.prefs.get().direction {
            Direction::Rtl if self.prefs.get().mode != Mode::Webtoon => self.prev(),
            _ => self.next(),
        }
    }

    fn go_to(self: &Rc<Self>, page: usize) {
        let n = self.pages.borrow().len();
        if n == 0 {
            return;
        }
        let page = page.min(n - 1);
        if page == self.current.get() {
            return;
        }
        if self.prefs.get().mode == Mode::Webtoon {
            // `current` is left to the scroll: `update_webtoon` tells a page reached by
            // its change, which saves it. The slider may ask for a page the scroll cannot
            // bring to the top: it goes back to the one shown.
            self.scroll_to_slot(page);
            self.sync_slider();
        } else {
            self.current.set(page);
            self.reset_scroll.set(true);
            self.show_paged();
            self.scroll_to_page_start();
        }
    }

    fn scroll_by(&self, dy: f64) {
        let vadj = self.scroller.vadjustment();
        vadj.set_value(vadj.value() + dy);
    }

    fn on_key(self: &Rc<Self>, key: gdk::Key, state: gdk::ModifierType) -> glib::Propagation {
        use gdk::Key;
        let ctrl = state.contains(gdk::ModifierType::CONTROL_MASK);
        let webtoon = self.prefs.get().mode == Mode::Webtoon;
        match key {
            Key::Escape => {
                if self.is_fullscreen() {
                    self.toggle_fullscreen();
                } else {
                    self.close();
                }
            }
            Key::q if ctrl => return glib::Propagation::Proceed,
            Key::plus | Key::equal | Key::KP_Add if ctrl => self.zoom(ZOOM_STEP),
            Key::minus | Key::KP_Subtract if ctrl => self.zoom(-ZOOM_STEP),
            Key::Left | Key::h | Key::a => self.left(),
            Key::Right | Key::l | Key::d => self.right(),
            Key::Down | Key::j | Key::s if webtoon => self.scroll_by(SCROLL_STEP),
            Key::Up | Key::k | Key::w if webtoon => self.scroll_by(-SCROLL_STEP),
            // Page larger than the screen: scrolls before turning.
            Key::Down | Key::j | Key::s if !self.scroll_paged(SCROLL_STEP) => self.next(),
            Key::Up | Key::k | Key::w if !self.scroll_paged(-SCROLL_STEP) => self.prev(),
            Key::space | Key::Page_Down
                if !self.scroll_paged(self.paged_scroller.height() as f64 * 0.85) =>
            {
                self.next()
            }
            Key::Page_Up | Key::BackSpace
                if !self.scroll_paged(-(self.paged_scroller.height() as f64) * 0.85) =>
            {
                self.prev()
            }
            Key::Down | Key::j | Key::s | Key::space | Key::Page_Down => {}
            Key::Up | Key::k | Key::w | Key::Page_Up | Key::BackSpace => {}
            Key::Home => self.go_to(0),
            Key::End => self.go_to(usize::MAX),
            Key::bracketright | Key::n => self.go_chapter(1, Start::Resume),
            Key::bracketleft | Key::p => self.go_chapter(-1, Start::Resume),
            Key::m => self.cycle_mode(),
            Key::z => self.cycle_fit(),
            Key::f | Key::F11 => self.toggle_fullscreen(),
            Key::Tab => self.toggle_hud(),
            _ => return glib::Propagation::Proceed,
        }
        glib::Propagation::Stop
    }

    // ---- Progress -----------------------------------------------------------

    fn on_page_changed(self: &Rc<Self>) {
        let n = self.pages.borrow().len();
        if n == 0 {
            return;
        }
        let cur = self.current.get();
        let webtoon = self.prefs.get().mode == Mode::Webtoon;
        let paired = !webtoon && self.shown.get() == 2;
        let last_shown = if paired { cur + 1 } else { cur };
        // A page counts as seen only once its image is on the screen: one that is still
        // loading, or failed, does not finish the chapter. A pair is certain only once
        // both pages loaded: the second may turn out wide and stand alone.
        let end_seen = if webtoon {
            self.webtoon_end_seen()
        } else {
            let loaded = |p: usize| self.textures.borrow().contains_key(&p);
            last_shown + 1 >= n && loaded(n - 1) && (!paired || loaded(cur))
        };
        self.page_label.set_label(&if last_shown > cur {
            format!("{}–{} / {n}", cur + 1, last_shown + 1)
        } else {
            format!("{} / {n}", cur + 1)
        });
        self.sync_slider();
        if end_seen {
            self.marked_read.set(true);
        }
        self.schedule_save();
    }

    /// The slider shows the current page, without that counting as a request to go there.
    fn sync_slider(&self) {
        self.slider_lock.set(true);
        self.slider.set_value(self.current.get() as f64);
        self.slider_lock.set(false);
    }

    fn schedule_save(self: &Rc<Self>) {
        if let Some(id) = self.save_timer.take() {
            id.remove();
        }
        let weak = Rc::downgrade(self);
        let id = glib::timeout_add_local_once(SAVE_DELAY, move || {
            if let Some(this) = weak.upgrade() {
                this.save_timer.take();
                this.save_progress();
            }
        });
        *self.save_timer.borrow_mut() = Some(id);
    }

    fn flush_progress(&self) {
        if let Some(id) = self.save_timer.take() {
            id.remove();
            self.save_progress();
        }
    }

    fn save_progress(&self) {
        if self.pages.borrow().is_empty() {
            return;
        }
        let (page, read) = (self.current.get(), self.marked_read.get());
        match &self.content {
            Content::Server {
                api,
                manga,
                chapters,
            } => {
                let mut session = self.session.get();
                let to_send = session.shown(page, read);
                self.session.set(session);
                if to_send.is_none() {
                    return;
                }
                let id = {
                    let mut chapters = chapters.borrow_mut();
                    let c = &mut chapters[self.index.get()];
                    c.last_page_read = page as i32;
                    c.is_read = read;
                    c.id
                };
                let marks = session.depends_on_marks();
                crate::progress::save(api.clone(), manga.id, id, page as i32, read, marks);
            }
            Content::File { book, .. } => {
                if let Some(book) = book.borrow().as_ref() {
                    config::set_file_progress(&book.key, page);
                }
            }
        }
    }

    // ---- HUD and window -----------------------------------------------------

    fn toast(&self, msg: &str) {
        let toast = adw::Toast::new(msg);
        toast.set_timeout(2);
        self.toasts.add_toast(toast);
    }

    fn show_hud(self: &Rc<Self>) {
        self.hud_top.set_reveal_child(true);
        self.hud_bottom.set_reveal_child(true);
        self.widget.set_cursor(None);
        self.schedule_hud_hide();
    }

    fn hide_hud(&self) {
        // Do not hide with the pointer over the HUD or with something open in it.
        let (_, y) = self.pointer.get();
        let h = self.widget.height() as f64;
        let over_hud = y >= 0.0
            && (y < self.hud_top.height() as f64 || y > h - self.hud_bottom.height() as f64);
        let menu_open = [&self.mode_select, &self.fit_select]
            .iter()
            .any(|d| d.has_focus() || d.first_child().is_some_and(|c| c.has_focus()));
        if over_hud || menu_open || self.stack.visible_child_name().as_deref() == Some("status") {
            return;
        }
        self.hud_top.set_reveal_child(false);
        self.hud_bottom.set_reveal_child(false);
        self.widget.set_cursor_from_name(Some("none"));
    }

    fn toggle_hud(self: &Rc<Self>) {
        if self.hud_top.reveals_child() {
            if let Some(id) = self.hud_timer.take() {
                id.remove();
            }
            self.pointer.set((-1.0, -1.0));
            self.hide_hud();
        } else {
            self.show_hud();
        }
    }

    fn schedule_hud_hide(self: &Rc<Self>) {
        if let Some(id) = self.hud_timer.take() {
            id.remove();
        }
        let weak = Rc::downgrade(self);
        let id = glib::timeout_add_local_once(HUD_TIMEOUT, move || {
            if let Some(this) = weak.upgrade() {
                this.hud_timer.take();
                this.hide_hud();
            }
        });
        *self.hud_timer.borrow_mut() = Some(id);
    }

    fn window(&self) -> Option<gtk::Window> {
        self.widget.root().and_downcast()
    }

    fn is_fullscreen(&self) -> bool {
        self.window().is_some_and(|w| w.is_fullscreen())
    }

    fn toggle_fullscreen(&self) {
        if let Some(w) = self.window() {
            w.set_fullscreened(!w.is_fullscreen());
        }
    }

    /// Saves the progress and releases resources, without notifying the window (the
    /// reader is being replaced by another one).
    pub fn close_silently(&self) {
        self.flush_progress();
        self.generation.fetch_add(1, Ordering::Relaxed);
        if let Content::File { book, path } = &self.content {
            book.take();
            // The PDF helper may still hold this document; its memory is not needed now.
            crate::pdf::release(path);
        }
        for id in [self.hud_timer.take(), self.save_timer.take()]
            .into_iter()
            .flatten()
        {
            id.remove();
        }
    }

    pub fn close(&self) {
        self.close_silently();
        if let Some(w) = self.window() {
            w.set_fullscreened(false);
        }
        self.widget.set_cursor(None);
        if let Some(cb) = self.on_close.borrow().as_ref() {
            cb();
        }
    }
}

/// What is known of a page's proportions: only its image, once it arrived, tells.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Shape {
    /// Still loading, or failed: it may turn out wide.
    Unknown,
    Narrow,
    Wide,
}

/// Whether `page` shares the screen with the next one in double page mode. The cover,
/// the last page without a partner and wide pages (already a spread) stand alone, and
/// so does a page next to one whose proportions are not known yet: if that one turned
/// out wide, the pair would have hidden it. The pair forms when the image arrives.
fn pairs_with_next(page: usize, n: usize, shape: impl Fn(usize) -> Shape) -> bool {
    page > 0 && page + 1 < n && shape(page) == Shape::Narrow && shape(page + 1) == Shape::Narrow
}

/// The page after the screen showing `current`; `None` past the last one.
fn next_page(
    current: usize,
    n: usize,
    double: bool,
    shape: impl Fn(usize) -> Shape,
) -> Option<usize> {
    let shown = if double && pairs_with_next(current, n, shape) {
        2
    } else {
        1
    };
    Some(current + shown).filter(|&page| page < n)
}

/// Where the screen before `current` starts: two pages back only if they form a pair,
/// so a wide page, the cover or a page not loaded yet before them is not skipped.
/// `None` before the first page.
fn previous_page(
    current: usize,
    n: usize,
    double: bool,
    shape: impl Fn(usize) -> Shape,
) -> Option<usize> {
    let step = if double && current >= 2 && pairs_with_next(current - 2, n, shape) {
        2
    } else {
        1
    };
    current.checked_sub(step)
}

/// A server chapter as it opens.
struct Fetched {
    pages: Vec<String>,
    /// Where it opens (see [`opening_position`]).
    position: ReadingPosition,
    /// Its manual marks saved before `position` was read (see [`crate::progress::marks`]).
    marks: u64,
}

/// A server chapter's pages and where it opens: its position the server does not have,
/// sent again ([`crate::progress::resend`]), read after the pages so that a manual mark
/// saved meanwhile replaces it. The marks are counted first: one saved while the server
/// answers makes that answer out of date. Call it once the queue sent what it had. Blocks.
fn fetch_chapter(api: &Api, chapter: i32, listed: (i32, bool)) -> Result<Fetched, String> {
    let marks = crate::progress::marks(chapter);
    let (pages, server) = api.pages(chapter)?;
    let pending = crate::progress::resend(api.clone(), chapter);
    Ok(Fetched {
        pages,
        position: opening_position(pending, server, listed),
        marks,
    })
}

/// Where a server chapter opens: the position the server has, or was just sent.
/// `pending` is the position this app saved and the server does not have yet, sent
/// again: newer than anything loaded, it wins. Then the server's answer; then the
/// chapter as listed, for a server that does not answer with it.
fn opening_position(
    pending: Option<(i32, bool)>,
    server: Option<(i32, bool)>,
    listed: (i32, bool),
) -> (i32, bool) {
    pending.or(server).unwrap_or(listed)
}

/// Where a chapter opened.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Opened {
    /// The chapter's position then (see [`opening_position`]).
    position: (i32, bool),
    /// The page shown first (see [`first_page`]).
    page: usize,
    /// Opened at its last page, going back from the next chapter.
    from_end: bool,
}

/// What the reader sent of the server chapter it shows: opening writes nothing, the
/// reader's doing is saved (see [`needs_saving`]).
#[derive(Clone, Copy, Default, Debug)]
struct Session {
    opened: Option<Opened>,
    /// The reader left the page it opened at.
    moved: bool,
    /// The position the server has or was sent last.
    sent: Option<(i32, bool)>,
    /// The chapter's manual marks when it opened (see [`Fetched::marks`]).
    marks: u64,
}

impl Session {
    /// A chapter of `n` pages opened at `position`, which the server has or was just sent
    /// (see [`opening_position`]), with `marks` manual marks then; returns the page shown
    /// first.
    fn open(start: Start, position: (i32, bool), n: usize, marks: u64) -> (Self, usize) {
        let page = first_page(start, position, n);
        let opened = Opened {
            position,
            page,
            from_end: matches!(start, Start::Last),
        };
        let session = Self {
            opened: Some(opened),
            moved: false,
            sent: Some(position),
            marks,
        };
        (session, page)
    }

    /// The marks a position sent now depends on: a chapter finished without moving is
    /// decided by the position it opened at, which a manual mark saved since replaces.
    /// Moving is the reader's doing, whatever was marked.
    fn depends_on_marks(&self) -> Option<u64> {
        (!self.moved).then_some(self.marks)
    }

    /// The reader shows `page`, the chapter `read` or not: the position to send, if any.
    fn shown(&mut self, page: usize, read: bool) -> Option<(i32, bool)> {
        let opened = self.opened?;
        if page != opened.page {
            self.moved = true;
        }
        let now = (page as i32, read);
        if !needs_saving(now, opened, self.moved, self.sent) {
            return None;
        }
        self.sent = Some(now);
        Some(now)
    }
}

/// The page a chapter of `n` pages opens at, from its `position` (page, read). The same
/// from the chapter list and when moving between chapters: where the reading stopped in
/// a chapter started and not finished; the first page in one not started, or read (to
/// read it again); the last one when going back from the next chapter.
fn first_page(start: Start, position: (i32, bool), n: usize) -> usize {
    let (page, read) = position;
    match start {
        Start::Resume if !read => (page.max(0) as usize).min(n - 1),
        Start::Resume => 0,
        Start::Last => n - 1,
    }
}

/// Whether the position `now` must be sent: never one the server has or was just sent.
/// Opening a chapter sends nothing, so showing its first page (to read it again, or the
/// last one going back) never writes over the position it had. Two things are the
/// reader's doing: moving off the page it opened at (every new position is sent then,
/// also an earlier page, going back by hand), and finishing a chapter not read, its last
/// image shown, without moving (a chapter of one page, or resumed at its last page);
/// not when it opened at that page going back from the next chapter.
fn needs_saving(now: (i32, bool), opened: Opened, moved: bool, sent: Option<(i32, bool)>) -> bool {
    if sent == Some(now) {
        return false;
    }
    let finished = now.1 && !opened.position.1 && !opened.from_end;
    moved || finished
}

#[cfg(test)]
mod tests {
    use super::{
        Api, Fetched, Session, Shape, Start, fetch_chapter, next_page, opening_position,
        pairs_with_next, previous_page,
    };

    use crate::progress::{self, fake};
    use std::sync::mpsc;
    use std::time::Duration;

    const WAIT: Duration = Duration::from_secs(10);

    /// A server chapter, read as the reader does it: it opens (`Reader::load`), runs
    /// `between` once the queue was waited for and before the chapter is fetched, then
    /// shows each (page, read) in `shown`, sending what `save_progress` sends, and closes
    /// (the queue is waited for). The page it opens at is shown first, before `shown`.
    /// Returns the chapter's position as the server then answers it.
    fn read_chapter(
        api: &Api,
        (manga, chapter): (i32, i32),
        start: Start,
        between: impl FnOnce(),
        shown: &[(usize, bool)],
    ) -> (i32, bool) {
        progress::wait(WAIT);
        between();
        let opened = fetch_chapter(api, chapter, (0, false)).unwrap();
        show(api, (manga, chapter), start, &opened, shown);
        progress::outcome(&progress::flush(Some(manga)), WAIT);
        api.pages(chapter).unwrap().1.unwrap()
    }

    /// The reader showing a chapter already fetched: what it shows and what it saves.
    fn show(
        api: &Api,
        (manga, chapter): (i32, i32),
        start: Start,
        opened: &Fetched,
        shown: &[(usize, bool)],
    ) {
        let position = opened.position;
        let (mut session, first) = Session::open(start, position, opened.pages.len(), opened.marks);
        // Showing the pages shows the first one, with the read state it opened with.
        let first = (first, position.1);
        for &(page, read) in std::iter::once(&first).chain(shown) {
            if let Some((page, read)) = session.shown(page, read) {
                let marks = session.depends_on_marks();
                progress::save(api.clone(), manga, chapter, page, read, marks);
            }
        }
    }

    /// A server where `chapter` has `pages` pages and was left at `at`.
    fn chapter_at(
        chapter: i32,
        pages: i64,
        at: (i64, bool),
    ) -> (
        crate::api::Api,
        std::sync::Arc<std::sync::Mutex<fake::State>>,
    ) {
        let server = fake::server();
        {
            let mut s = server.1.lock().unwrap();
            s.pages.insert(chapter as i64, pages);
            s.chapters.insert(chapter as i64, at);
        }
        server
    }

    fn requests(
        server: &(
            crate::api::Api,
            std::sync::Arc<std::sync::Mutex<fake::State>>,
        ),
    ) -> Vec<String> {
        server.1.lock().unwrap().log.clone()
    }

    // End to end: the reader's decisions, the queue, the ledger, the API and a
    // server answering as the pinned one. Chapters and manga numbered apart: the queue
    // and its ledger are shared by every test.

    /// Problem A: a chapter of one page, finished without turning a page.
    #[test]
    fn a_chapter_of_one_page_is_finished() {
        let server = chapter_at(1001, 1, (0, false));
        let at = read_chapter(&server.0, (1000, 1001), Start::Resume, || {}, &[(0, true)]);
        assert_eq!(at, (0, true));
    }

    /// Problem A: resumed at its last page, which then loads.
    #[test]
    fn a_chapter_resumed_at_its_last_page_is_finished() {
        let server = chapter_at(1011, 20, (19, false));
        let at = read_chapter(
            &server.0,
            (1010, 1011),
            Start::Resume,
            || {},
            &[(19, false), (19, true)],
        );
        assert_eq!(at, (19, true));
    }

    /// Problem A: two pages side by side when it opens, the second one the last.
    #[test]
    fn a_chapter_opened_on_its_last_pair_is_finished() {
        let server = chapter_at(1021, 20, (18, false));
        let at = read_chapter(&server.0, (1020, 1021), Start::Resume, || {}, &[(18, true)]);
        assert_eq!(at, (18, true));
    }

    /// Going back from the next chapter shows the last page: nothing is written.
    #[test]
    fn going_back_from_the_next_chapter_keeps_its_position() {
        let server = chapter_at(1031, 20, (5, false));
        let at = read_chapter(&server.0, (1030, 1031), Start::Last, || {}, &[(19, true)]);
        assert_eq!(at, (5, false));
        assert!(requests(&server).is_empty());
    }

    #[test]
    fn opening_writes_nothing() {
        for (chapter, at, shown) in [
            (1041, (0, false), (0, false)),   // not started
            (1042, (12, false), (12, false)), // half read
            (1043, (30, true), (0, true)),    // read: opens at the first page
        ] {
            let server = chapter_at(chapter, 40, at);
            let got = read_chapter(&server.0, (1040, chapter), Start::Resume, || {}, &[shown]);
            assert_eq!(got, (at.0 as i32, at.1), "chapter {chapter}");
            assert!(requests(&server).is_empty(), "chapter {chapter}");
        }
    }

    #[test]
    fn what_the_reader_does_reaches_the_server() {
        // Reading a read chapter again.
        let server = chapter_at(1051, 40, (30, true));
        let at = read_chapter(
            &server.0,
            (1050, 1051),
            Start::Resume,
            || {},
            &[(0, true), (1, true)],
        );
        assert_eq!(at, (1, true));
        // Back by hand.
        let server = chapter_at(1052, 40, (10, false));
        let at = read_chapter(
            &server.0,
            (1050, 1052),
            Start::Resume,
            || {},
            &[(10, false), (9, false)],
        );
        assert_eq!(at, (9, false));
    }

    /// Problem B: page 39 of a read chapter could not be saved; once the server answers
    /// again, opening the chapter (at its first page, to read it again) sends page 39.
    #[test]
    fn a_position_not_saved_is_sent_again_as_it_was() {
        let server = chapter_at(1061, 40, (10, false));
        server.1.lock().unwrap().failing.insert(1061);
        progress::save(server.0.clone(), 1060, 1061, 39, true, None);
        assert_eq!(
            progress::outcome(&progress::flush(Some(1060)), WAIT),
            progress::Outcome::Failed
        );
        server.1.lock().unwrap().failing.clear();
        let at = read_chapter(&server.0, (1060, 1061), Start::Resume, || {}, &[(0, true)]);
        assert_eq!(at, (39, true));
        assert_eq!(
            progress::outcome(&progress::flush(Some(1060)), WAIT),
            progress::Outcome::Saved
        );
        // And the trackers are asked again.
        progress::track(server.0.clone(), 1060);
        progress::outcome(&progress::flush(Some(1060)), WAIT);
        assert_eq!(
            requests(&server).last().map(String::as_str),
            Some("track 1060")
        );
    }

    /// Problem C: page 10 could not be saved; the chapter is marked read by hand while
    /// it opens. The mark stays.
    #[test]
    fn a_manual_mark_made_while_opening_stays() {
        let server = chapter_at(1071, 40, (0, false));
        server.1.lock().unwrap().failing.insert(1071);
        progress::save(server.0.clone(), 1070, 1071, 10, false, None);
        progress::outcome(&progress::flush(Some(1070)), WAIT);
        server.1.lock().unwrap().failing.clear();
        let api = server.0.clone();
        let mark = || progress::set_read(api, vec![1071], true).unwrap();
        let at = read_chapter(&server.0, (1070, 1071), Start::Resume, mark, &[]);
        assert_eq!(at, (0, true));
        // Moving after the mark is the reader's doing: it is saved.
        let at = read_chapter(
            &server.0,
            (1070, 1071),
            Start::Resume,
            || {},
            &[(0, true), (1, true)],
        );
        assert_eq!(at, (1, true));
    }

    /// Holds the next request about `chapter` with `query`: told when it arrived, and goes
    /// on when the sender returned sends or is dropped.
    fn hold(
        state: &std::sync::Mutex<fake::State>,
        query: &'static str,
        chapter: i32,
    ) -> (mpsc::Receiver<()>, mpsc::Sender<()>) {
        let (arrived, held) = mpsc::channel();
        let (release, go) = mpsc::channel();
        state.lock().unwrap().hold = Some(fake::Hold {
            query,
            chapter: chapter as i64,
            arrived,
            release: go,
        });
        (held, release)
    }

    /// The last page, its image not loaded, could not be saved; a manual mark is
    /// being sent when the chapter opens there (the wait timed out). The image arrives
    /// before or after the server confirms the mark: finishing without moving does not
    /// write over it; turning a page afterwards does.
    #[test]
    fn finishing_an_outdated_opening_does_not_undo_a_mark() {
        for (chapter, confirmed_first) in [(1081, true), (1082, false)] {
            let server = chapter_at(chapter, 20, (0, false));
            let ids = (1080, chapter);
            server.1.lock().unwrap().failing.insert(chapter as i64);
            progress::save(server.0.clone(), 1080, chapter, 19, false, None);
            progress::outcome(&progress::flush(Some(1080)), WAIT);
            server.1.lock().unwrap().failing.clear();
            let (held, release) = hold(&server.1, "updateChapters(", chapter);
            let api = server.0.clone();
            let mark = std::thread::spawn(move || progress::set_read(api, vec![chapter], true));
            held.recv_timeout(WAIT).unwrap();
            let opened = fetch_chapter(&server.0, chapter, (0, false)).unwrap();
            assert_eq!(opened.position, (19, false), "opens at the position kept");
            if confirmed_first {
                release.send(()).unwrap();
                mark.join().unwrap().unwrap();
                show(&server.0, ids, Start::Resume, &opened, &[(19, true)]);
            } else {
                show(&server.0, ids, Start::Resume, &opened, &[(19, true)]);
                release.send(()).unwrap();
                mark.join().unwrap().unwrap();
            }
            assert_eq!(
                progress::outcome(&progress::flush(Some(1080)), WAIT),
                progress::Outcome::Saved
            );
            let at = server.0.pages(chapter).unwrap().1;
            assert_eq!(at, Some((0, true)), "confirmed first: {confirmed_first}");
            show(&server.0, ids, Start::Resume, &opened, &[(18, true)]);
            progress::outcome(&progress::flush(Some(1080)), WAIT);
            assert_eq!(server.0.pages(chapter).unwrap().1, Some((18, true)));
        }
    }

    /// The mark is confirmed while the server's answer with the chapter as it was
    /// before is on its way.
    #[test]
    fn a_mark_saved_while_the_chapter_is_fetched_stays() {
        let server = chapter_at(1091, 20, (19, false));
        let (held, release) = hold(&server.1, "fetchChapterPages", 1091);
        let api = server.0.clone();
        let opening = std::thread::spawn(move || fetch_chapter(&api, 1091, (0, false)));
        held.recv_timeout(WAIT).unwrap();
        progress::set_read(server.0.clone(), vec![1091], true).unwrap();
        release.send(()).unwrap();
        let opened = opening.join().unwrap().unwrap();
        assert_eq!(opened.position, (19, false), "the answer from before");
        show(
            &server.0,
            (1090, 1091),
            Start::Resume,
            &opened,
            &[(19, true)],
        );
        progress::outcome(&progress::flush(Some(1090)), WAIT);
        assert_eq!(server.0.pages(1091).unwrap().1, Some((0, true)));
    }

    /// A mark the server refused does not keep the chapter from being finished.
    #[test]
    fn a_mark_that_failed_does_not_stop_finishing() {
        let server = chapter_at(1101, 1, (0, false));
        let opened = fetch_chapter(&server.0, 1101, (0, false)).unwrap();
        server.1.lock().unwrap().failing.insert(1101);
        assert!(progress::set_read(server.0.clone(), vec![1101], false).is_err());
        server.1.lock().unwrap().failing.clear();
        show(
            &server.0,
            (1100, 1101),
            Start::Resume,
            &opened,
            &[(0, true)],
        );
        progress::outcome(&progress::flush(Some(1100)), WAIT);
        assert_eq!(server.0.pages(1101).unwrap().1, Some((0, true)));
    }

    #[test]
    fn double_page_pairs() {
        let wide = |p| if p == 3 { Shape::Wide } else { Shape::Narrow };
        let pairs: Vec<bool> = (0..6).map(|p| pairs_with_next(p, 6, wide)).collect();
        // Cover alone, 1+2 together, 2 cannot pair with wide 3, 3 is wide, 4+5, 5 is last.
        assert_eq!(pairs, [false, true, false, false, true, false]);
    }

    /// Server at page 10, page 30 read and still being saved, the
    /// chapter reopened from a list loaded before.
    #[test]
    fn a_reopened_chapter_starts_at_the_newest_position() {
        let listed = (10, false);
        // The position was saved while the chapter opened: the server says 30.
        assert_eq!(
            opening_position(None, Some((30, false)), listed),
            (30, false)
        );
        // Not saved (failed, or the server is slow): page 30 is still the newest.
        assert_eq!(
            opening_position(Some((30, false)), Some((10, false)), listed),
            (30, false)
        );
        // A server that does not answer with the chapter: the list, as before.
        assert_eq!(opening_position(None, None, listed), listed);
        // A chapter marked as read by hand on the server: its state, not the list's.
        assert_eq!(opening_position(None, Some((0, true)), listed), (0, true));
    }

    /// The decisions of a session, page by page: (page shown, read) → sent.
    fn session(
        start: Start,
        position: (i32, bool),
        n: usize,
        shown: &[(usize, bool)],
    ) -> (usize, Vec<(i32, bool)>) {
        let (mut session, first) = Session::open(start, position, n, 0);
        let first_shown = (first, position.1);
        let sent = std::iter::once(&first_shown)
            .chain(shown)
            .filter_map(|&(page, read)| session.shown(page, read))
            .collect();
        (first, sent)
    }

    /// Where a chapter opens, from the list or moving between chapters (the
    /// same `Start::Resume` for both), and what is sent; see also the tests end to end.
    #[test]
    fn what_a_session_sends() {
        // Not started; half read (moving to the next chapter used to open it at page 0
        // and save page 0 over page 12); read, opened to read it again: nothing.
        assert_eq!(session(Start::Resume, (0, false), 20, &[]), (0, vec![]));
        assert_eq!(session(Start::Resume, (12, false), 20, &[]), (12, vec![]));
        assert_eq!(session(Start::Resume, (30, true), 40, &[]), (0, vec![]));
        // A position past the pages the server now gives: the last page, nothing sent
        // until its image is shown, and then the chapter is finished.
        assert_eq!(session(Start::Resume, (50, false), 20, &[]), (19, vec![]));
        assert_eq!(
            session(Start::Resume, (50, false), 20, &[(19, true)]),
            (19, vec![(19, true)])
        );
        // Problem A: finished without moving, once.
        assert_eq!(
            session(Start::Resume, (0, false), 1, &[(0, true), (0, true)]),
            (0, vec![(0, true)])
        );
        // Going back from the next chapter: its last page, shown and read, is not saved;
        // moving from there is.
        assert_eq!(
            session(Start::Last, (5, false), 20, &[(19, true)]),
            (19, vec![])
        );
        assert_eq!(
            session(Start::Last, (5, false), 20, &[(19, true), (18, true)]),
            (19, vec![(18, true)])
        );
        // Reading a read chapter again, and back by hand, also to the page it opened at.
        assert_eq!(
            session(Start::Resume, (30, true), 40, &[(1, true)]),
            (0, vec![(1, true)])
        );
        assert_eq!(
            session(Start::Resume, (10, false), 20, &[(11, false), (10, false)]),
            (10, vec![(11, false), (10, false)])
        );
    }

    /// The progress scenarios on a real Suwayomi-Server (the pinned version), with a
    /// local manga: `TRACO_TEST_SERVER=<url> TRACO_TEST_CHAPTERS=<manga>,<chapter of 1
    /// page>,<chapter of 20 pages> cargo test -- --ignored on_a_real_server`. The server
    /// failing is a save sent where nothing answers.
    #[test]
    #[ignore = "needs a running Suwayomi-Server"]
    fn progress_on_a_real_server() {
        let api = Api::new(&std::env::var("TRACO_TEST_SERVER").unwrap());
        let ids: Vec<i32> = std::env::var("TRACO_TEST_CHAPTERS")
            .unwrap()
            .split(',')
            .map(|id| id.parse().unwrap())
            .collect();
        let (manga, one, many) = (ids[0], ids[1], ids[2]);
        let nowhere = Api::new("http://127.0.0.1:1");
        let at = |chapter: i32, (page, read): (i32, bool)| {
            api.set_read(&[chapter], false).unwrap();
            api.set_progress(chapter, page, read).unwrap();
        };
        let read = |chapter, start, between: &dyn Fn(), shown: &[(usize, bool)]| {
            read_chapter(&api, (manga, chapter), start, between, shown)
        };
        // Problem A.
        at(one, (0, false));
        assert_eq!(
            read(one, Start::Resume, &|| {}, &[(0, true)]),
            (0, true),
            "one page"
        );
        at(many, (19, false));
        assert_eq!(
            read(many, Start::Resume, &|| {}, &[(19, true)]),
            (19, true),
            "last page"
        );
        at(many, (18, false));
        assert_eq!(
            read(many, Start::Resume, &|| {}, &[(18, true)]),
            (18, true),
            "last pair"
        );
        // Opening writes nothing.
        at(many, (5, false));
        assert_eq!(
            read(many, Start::Last, &|| {}, &[(19, true)]),
            (5, false),
            "from the end"
        );
        at(many, (12, false));
        assert_eq!(
            read(many, Start::Resume, &|| {}, &[]),
            (12, false),
            "half read"
        );
        at(many, (15, true));
        assert_eq!(read(many, Start::Resume, &|| {}, &[]), (15, true), "read");
        // The reader's doing.
        assert_eq!(
            read(many, Start::Resume, &|| {}, &[(1, true)]),
            (1, true),
            "again"
        );
        at(many, (10, false));
        assert_eq!(
            read(many, Start::Resume, &|| {}, &[(9, false)]),
            (9, false),
            "back"
        );
        // Problem B: page 15 of a read chapter not saved, sent again as it was.
        at(many, (3, false));
        progress::save(nowhere.clone(), manga, many, 15, true, None);
        progress::outcome(&progress::flush(Some(manga)), WAIT);
        assert_eq!(
            read(many, Start::Resume, &|| {}, &[]),
            (15, true),
            "sent again"
        );
        // Problem C: page 10 not saved; marked read by hand while the chapter opens.
        at(many, (0, false));
        progress::save(nowhere, manga, many, 10, false, None);
        progress::outcome(&progress::flush(Some(manga)), WAIT);
        let mark = || progress::set_read(api.clone(), vec![many], true).unwrap();
        assert_eq!(
            read(many, Start::Resume, &mark, &[]),
            (0, true),
            "the mark stays"
        );
        assert_eq!(
            progress::outcome(&progress::flush(Some(manga)), WAIT),
            progress::Outcome::Saved
        );
    }

    /// Cover, narrow page, wide page still loading, narrow page.
    #[test]
    fn a_page_still_loading_is_not_skipped() {
        let loading = |p| {
            if p == 2 {
                Shape::Unknown
            } else {
                Shape::Narrow
            }
        };
        assert!(!pairs_with_next(1, 4, loading));
        assert_eq!(
            next_page(1, 4, true, loading),
            Some(2),
            "not 3: page 2 may be wide"
        );
        assert_eq!(previous_page(3, 4, true, loading), Some(2));
        // Once it arrived and is wide, it stands alone too.
        let wide = |p| if p == 2 { Shape::Wide } else { Shape::Narrow };
        assert_eq!(next_page(1, 4, true, wide), Some(2));
        assert_eq!(next_page(2, 4, true, wide), Some(3));
        // A page that failed is never known: the reader still moves, one page at a time.
        assert_eq!(next_page(2, 4, true, loading), Some(3));
        assert_eq!(
            next_page(3, 4, true, loading),
            None,
            "the last page: next chapter"
        );
        assert_eq!(
            previous_page(0, 4, true, loading),
            None,
            "the cover: previous chapter"
        );
    }

    /// Turning pages as fast as possible shows every page, forward and back, whatever
    /// is known of each one (each of 3 states, chapters of 1 to 7 pages): no page is
    /// skipped. Reading direction does not matter: left and right only swap which of
    /// these two moves they make.
    #[test]
    fn every_page_is_shown_whatever_is_known() {
        let shapes = [Shape::Unknown, Shape::Narrow, Shape::Wide];
        for n in 1..=7usize {
            for combination in 0..3usize.pow(n as u32) {
                let shape = |p: usize| shapes[combination / 3usize.pow(p as u32) % 3];
                for double in [false, true] {
                    let screen = |page: usize| {
                        if double && pairs_with_next(page, n, shape) {
                            vec![page, page + 1]
                        } else {
                            vec![page]
                        }
                    };
                    let mut seen = vec![false; n];
                    let mut page = Some(0);
                    while let Some(current) = page {
                        screen(current).into_iter().for_each(|p| seen[p] = true);
                        page = next_page(current, n, double, shape);
                    }
                    assert!(
                        seen.iter().all(|&s| s),
                        "forward, {n} pages, {combination}, double {double}"
                    );
                    let mut seen = vec![false; n];
                    let mut page = Some(n - 1);
                    while let Some(current) = page {
                        screen(current).into_iter().for_each(|p| seen[p] = true);
                        page = previous_page(current, n, double, shape);
                    }
                    assert!(
                        seen.iter().all(|&s| s),
                        "back, {n} pages, {combination}, double {double}"
                    );
                }
            }
        }
    }
}
