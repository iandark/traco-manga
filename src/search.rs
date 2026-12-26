//! Global search: the same query in all sources of the chosen languages.
//!
//! Sources are queried in parallel (with a limit). Sources with results go to
//! the top as they respond; those without results or with errors go to a
//! summary at the end, with the reason for each error.
//!
//! Once the search is over, a side panel (on the right) shows the chapter
//! total, shows or hides 18+ manga and sorts the results of each source.
//! Chapters, dates and genres do not come with the search: a single query per
//! manga brings all of it, made only when some option needs it, and from then
//! on the options just filter and sort what has already arrived.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet, VecDeque};
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, BrowseKind, ChapterStats, MangaInfo, Source, SourceManga};
use crate::cards;
use crate::config;
use crate::i18n::{mark, t, tr};

const PARALLEL: usize = 5;
/// Simultaneous per-manga queries: each one may go to the source's site.
const INFO_PARALLEL: usize = 3;

#[derive(Clone, Copy, PartialEq)]
enum Sort {
    /// Order returned by the source.
    Relevance,
    Chapters,
    Year,
    Updated,
}

const SORTS: [(Sort, &str); 4] = [
    (Sort::Relevance, mark("Relevance")),
    (Sort::Chapters, mark("Number of chapters")),
    (Sort::Year, mark("Release year")),
    (Sort::Updated, mark("Last updated")),
];

/// Results of one source.
struct Group {
    source: Source,
    widget: gtk::Box,
    /// Where the source's icon goes: loaded only once the group is shown (an 18+ source
    /// hidden by the filter gets no request for it).
    icon: gtk::Box,
    count: gtk::Label,
    store: gio::ListStore,
    /// In the source's order (the "relevance").
    mangas: Vec<SourceManga>,
}

pub struct GlobalSearchPage {
    pub page: adw::NavigationPage,
    api: Api,
    query: String,
    queue: RefCell<VecDeque<Source>>,
    /// Sources being searched now: never more than PARALLEL.
    source_workers: Cell<usize>,
    total: Cell<usize>,
    /// 18+ sources, not queried while 18+ content is hidden; queued if it is shown.
    held_adult: RefCell<Vec<Source>>,
    done: Cell<usize>,
    alive: Cell<bool>,
    results: gtk::Box,
    progress: gtk::Label,
    progress_box: gtk::Box,
    empty_sources: RefCell<Vec<String>>,
    /// (source, error reason)
    failed_sources: RefCell<Vec<(String, String)>>,
    summary: gtk::Label,
    groups: RefCell<Vec<Group>>,

    // Options panel
    panel_button: gtk::ToggleButton,
    show_chapters: adw::SwitchRow,
    show_nsfw: adw::SwitchRow,
    sort_row: adw::ComboRow,
    info_row: adw::ActionRow,
    /// `None` inside the map: the query failed (the manga is left without the information).
    info: RefCell<HashMap<i32, Option<MangaInfo>>>,
    info_queue: RefCell<VecDeque<i32>>,
    /// Being queried now: with `info` and `info_queue`, every manga is queried once.
    info_running: RefCell<HashSet<i32>>,
    info_total: Cell<usize>,
    info_workers: Cell<usize>,

    on_open: RefCell<Option<Box<dyn Fn(SourceManga)>>>,
    on_source: RefCell<Option<Box<dyn Fn(Source, String)>>>,
}

impl GlobalSearchPage {
    pub fn new(api: Api, query: &str, sources: Vec<Source>) -> Rc<Self> {
        let (held_adult, sources): (Vec<Source>, Vec<Source>) = sources
            .into_iter()
            .partition(|s| s.is_nsfw && !config::show_nsfw());
        let total = sources.len();
        let panel_button = gtk::ToggleButton::builder()
            .icon_name("sidebar-show-right-symbolic")
            .tooltip_text(t("Result options (available when the search finishes)"))
            .sensitive(false)
            .build();
        let header = adw::HeaderBar::builder()
            .title_widget(&adw::WindowTitle::new(
                &format!("“{query}”"),
                t("Global search"),
            ))
            .build();
        header.pack_end(&panel_button);

        let progress = gtk::Label::builder().css_classes(["dim-label"]).build();
        let progress_box = gtk::Box::builder()
            .spacing(10)
            .halign(gtk::Align::Center)
            .margin_top(12)
            .build();
        progress_box.append(&cards::spinner(16));
        progress_box.append(&progress);
        let results = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(8)
            .build();
        let summary = gtk::Label::builder()
            .wrap(true)
            .xalign(0.0)
            .css_classes(["dim-label", "caption"])
            .margin_start(20)
            .margin_end(20)
            .margin_top(12)
            .margin_bottom(24)
            .visible(false)
            .build();
        let column = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .build();
        column.append(&results);
        column.append(&progress_box);
        column.append(&summary);
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(&column)
            .vexpand(true)
            .build();

        // Side panel
        let show_chapters = adw::SwitchRow::builder()
            .title(t("Show chapter count"))
            .subtitle(t("Looks up the chapters of each result"))
            .build();
        let show_nsfw = adw::SwitchRow::builder()
            .title(t("Show 18+ content"))
            .subtitle(t("Manga with adult genres (Adult, Hentai, Smut…)"))
            .active(config::show_nsfw())
            .build();
        let display = adw::PreferencesGroup::builder().title(t("Display")).build();
        display.add(&show_chapters);
        display.add(&show_nsfw);
        let sort_row = adw::ComboRow::builder()
            .title(t("Sort by"))
            .model(&gtk::StringList::new(&SORTS.map(|(_, l)| t(l))))
            .build();
        let info_row = adw::ActionRow::builder()
            .title(t("Looking up the results…"))
            .visible(false)
            .build();
        info_row.add_suffix(&cards::spinner(16));
        let ordering = adw::PreferencesGroup::builder()
            .title(t("Sorting"))
            .description(t("Within each source. Manga that did not respond within 20 s go last, and stay hidden while 18+ content is hidden."))
            .build();
        ordering.add(&sort_row);
        ordering.add(&info_row);
        let panel_page = adw::PreferencesPage::new();
        panel_page.add(&display);
        panel_page.add(&ordering);

        let split = adw::OverlaySplitView::builder()
            .sidebar_position(gtk::PackType::End)
            .sidebar(&panel_page)
            .content(&scroller)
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
            .title(tr!("Search: {query}", query))
            .child(&view)
            .build();

        let this = Rc::new(Self {
            page,
            api,
            query: query.to_owned(),
            queue: RefCell::new(sources.into()),
            source_workers: Cell::new(0),
            total: Cell::new(total),
            held_adult: RefCell::new(held_adult),
            done: Cell::new(0),
            alive: Cell::new(true),
            results,
            progress,
            progress_box,
            empty_sources: RefCell::default(),
            failed_sources: RefCell::default(),
            summary,
            groups: RefCell::default(),
            panel_button,
            show_chapters,
            show_nsfw,
            sort_row,
            info_row,
            info: RefCell::default(),
            info_queue: RefCell::default(),
            info_running: RefCell::default(),
            info_total: Cell::new(0),
            info_workers: Cell::new(0),
            on_open: RefCell::default(),
            on_source: RefCell::default(),
        });

        // On leaving the page, stops firing new queries.
        let weak = Rc::downgrade(&this);
        this.page.connect_hidden(move |_| {
            if let Some(this) = weak.upgrade() {
                this.alive.set(false);
            }
        });
        let weak = Rc::downgrade(&this);
        this.page.connect_shown(move |_| {
            if let Some(this) = weak.upgrade() {
                let resume = !this.alive.get();
                this.alive.set(true);
                if resume {
                    this.spawn_workers();
                    this.ensure_info();
                }
            }
        });

        for row in [&this.show_chapters, &this.show_nsfw] {
            let weak = Rc::downgrade(&this);
            row.connect_active_notify(move |_| {
                if let Some(this) = weak.upgrade() {
                    this.apply_adult_filter();
                    this.ensure_info();
                }
            });
        }
        let weak = Rc::downgrade(&this);
        this.sort_row.connect_selected_notify(move |_| {
            if let Some(this) = weak.upgrade() {
                this.ensure_info();
            }
        });

        this.update_progress();
        this.spawn_workers();
        this
    }

    pub fn connect_open(&self, f: impl Fn(SourceManga) + 'static) {
        *self.on_open.borrow_mut() = Some(Box::new(f));
    }

    /// Open the source with the search already made (button in each group's header).
    pub fn connect_source(&self, f: impl Fn(Source, String) + 'static) {
        *self.on_source.borrow_mut() = Some(Box::new(f));
    }

    // ---- Searching the sources ----------------------------------------------

    /// Starts searchers for the queued sources, up to PARALLEL with those still running
    /// (when the page comes back, some may be).
    fn spawn_workers(self: &Rc<Self>) {
        while self.source_workers.get() < PARALLEL && !self.queue.borrow().is_empty() {
            self.source_workers.set(self.source_workers.get() + 1);
            let this = self.clone();
            glib::spawn_future_local(async move {
                this.search_queued().await;
                this.source_workers.set(this.source_workers.get() - 1);
            });
        }
    }

    async fn search_queued(self: &Rc<Self>) {
        loop {
            if !self.alive.get() {
                return;
            }
            let Some(source) = self.queue.borrow_mut().pop_front() else {
                return;
            };
            // 18+ hidden after this source was queued: held back again, not queried.
            if source.is_nsfw && !self.show_nsfw.is_active() {
                self.held_adult.borrow_mut().push(source);
                self.total.set(self.total.get() - 1);
                self.update_progress();
                continue;
            }
            let (api, id, kind) = (
                self.api.clone(),
                source.id.clone(),
                BrowseKind::Search(self.query.clone()),
            );
            let result = gio::spawn_blocking(move || api.browse(&id, &kind, 1))
                .await
                .unwrap_or_else(|_| Err(t("internal error").into()));
            self.done.set(self.done.get() + 1);
            match result {
                Ok((mangas, _)) if !mangas.is_empty() => self.add_group(source, mangas),
                Ok(_) => self.empty_sources.borrow_mut().push(source.display_name),
                Err(e) => self
                    .failed_sources
                    .borrow_mut()
                    .push((source.display_name, e)),
            }
            self.update_progress();
        }
    }

    /// Once 18+ content is shown, also searches the 18+ sources held back; once it is
    /// hidden again, holds back those not searched yet. A search already running ends,
    /// and its results stay under the 18+ filter.
    fn apply_adult_filter(self: &Rc<Self>) {
        if self.show_nsfw.is_active() {
            let held = std::mem::take(&mut *self.held_adult.borrow_mut());
            self.total.set(self.total.get() + held.len());
            self.queue.borrow_mut().extend(held);
        } else {
            let (adult, rest): (VecDeque<Source>, VecDeque<Source>) =
                self.queue.take().into_iter().partition(|s| s.is_nsfw);
            self.total.set(self.total.get() - adult.len());
            self.held_adult.borrow_mut().extend(adult);
            *self.queue.borrow_mut() = rest;
        }
        self.update_progress();
        self.spawn_workers();
    }

    fn update_progress(&self) {
        let (done, total) = (self.done.get(), self.total.get());
        self.progress.set_label(&tr!(
            "Searching {n} of {total} sources…",
            n = total - done,
            total
        ));
        self.progress_box.set_visible(done < total);
        // The panel only makes sense with all results on screen.
        if done == total {
            self.panel_button.set_sensitive(true);
            self.panel_button
                .set_tooltip_text(Some(t("Result options")));
        }

        let mut lines = Vec::new();
        let empty = self.empty_sources.borrow();
        if !empty.is_empty() {
            lines.push(tr!("No results: {names}", names = empty.join(", ")));
        }
        // Errors grouped by reason: a multilingual extension that is down becomes
        // a single line, with all its languages.
        let failed = self.failed_sources.borrow();
        let mut by_reason: Vec<(&str, Vec<&str>)> = Vec::new();
        for (name, reason) in failed.iter() {
            match by_reason.iter_mut().find(|(r, _)| r == reason) {
                Some((_, names)) => names.push(name),
                None => by_reason.push((reason, vec![name])),
            }
        }
        if !by_reason.is_empty() {
            lines.push(t("With errors:").to_owned());
            for (reason, names) in &by_reason {
                lines.push(format!("•  {}: {reason}", names.join(", ")));
            }
        }
        let any_result = self.groups.borrow().iter().any(|g| g.widget.is_visible());
        let checking =
            !self.info_queue.borrow().is_empty() || !self.info_running.borrow().is_empty();
        if done == total && !any_result && !checking {
            lines.insert(0, t("No source found any results.").to_owned());
        }
        self.summary.set_label(&lines.join("\n"));
        self.summary.set_visible(!lines.is_empty());
    }

    fn add_group(self: &Rc<Self>, source: Source, mangas: Vec<SourceManga>) {
        let name = source.display_name.clone();
        let mangas: Vec<SourceManga> = mangas
            .into_iter()
            .map(|mut m| {
                m.source = name.clone();
                m
            })
            .collect();
        let store = gio::ListStore::new::<glib::BoxedAnyObject>();

        let title = gtk::Label::builder()
            .label(&source.display_name)
            .xalign(0.0)
            .css_classes(["heading"])
            .build();
        let count = gtk::Label::builder()
            .xalign(0.0)
            .css_classes(["dim-label", "caption"])
            .build();
        let titles = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .build();
        titles.append(&title);
        titles.append(&count);
        let more = gtk::Button::builder()
            .icon_name("go-next-symbolic")
            .tooltip_text(t("See all from this source"))
            .css_classes(["flat", "circular"])
            .build();
        let head = gtk::Box::builder()
            .spacing(10)
            .margin_start(20)
            .margin_end(14)
            .margin_top(10)
            .build();
        let icon = gtk::Box::builder()
            .width_request(28)
            .height_request(28)
            .valign(gtk::Align::Center)
            .build();
        head.append(&icon);
        head.append(&titles);
        head.append(&more);

        let api = self.api.clone();
        let weak = Rc::downgrade(self);
        let row = cards::row::<SourceManga>(
            &store,
            move || Some(api.clone()),
            move |manga| {
                if let Some(this) = weak.upgrade()
                    && let Some(cb) = this.on_open.borrow().as_ref()
                {
                    cb(manga);
                }
            },
        );
        let row_scroll = gtk::ScrolledWindow::builder()
            .vscrollbar_policy(gtk::PolicyType::Never)
            .child(&row)
            .min_content_height(cards::CARD_HEIGHT + 24)
            .build();

        let weak = Rc::downgrade(self);
        let more_source = source.clone();
        more.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade()
                && let Some(cb) = this.on_source.borrow().as_ref()
            {
                cb(more_source.clone(), this.query.clone());
            }
        });

        let widget = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(4)
            .build();
        widget.append(&head);
        widget.append(&row_scroll);
        self.results.append(&widget);
        let group = Group {
            source,
            widget,
            icon,
            count,
            store,
            mangas,
        };
        self.fill_group(&group);
        self.groups.borrow_mut().push(group);
        // A group that arrives with the 18+ filter off goes into the query right away.
        self.ensure_info();
    }

    // ---- Options panel ------------------------------------------------------

    fn sort(&self) -> Sort {
        SORTS
            .get(self.sort_row.selected() as usize)
            .map_or(Sort::Relevance, |(s, _)| *s)
    }

    /// Does any option need each manga's data (chapters or genres)?
    fn needs_info(&self) -> bool {
        self.show_chapters.is_active()
            || self.sort() != Sort::Relevance
            || !self.show_nsfw.is_active()
    }

    /// Queries the manga that still have no data (if any option needs it) and
    /// reapplies filter, captions and order with what is already known.
    fn ensure_info(self: &Rc<Self>) {
        // With 18+ hidden, the manga only an 18+ source found are not queried: the ones
        // queued leave the queue, and come back once 18+ is shown again.
        let allowed = self.queryable();
        let before = self.info_queue.borrow().len();
        self.info_queue
            .borrow_mut()
            .retain(|id| allowed.contains(id));
        self.info_total.set(
            self.info_total
                .get()
                .saturating_sub(before - self.info_queue.borrow().len()),
        );
        let missing: Vec<i32> = if self.needs_info() {
            let (info, running) = (self.info.borrow(), self.info_running.borrow());
            let queued: HashSet<i32> = self.info_queue.borrow().iter().copied().collect();
            allowed
                .into_iter()
                .filter(|id| {
                    !info.contains_key(id) && !queued.contains(id) && !running.contains(id)
                })
                .collect()
        } else {
            Vec::new()
        };
        self.info_total.set(self.info_total.get() + missing.len());
        self.info_queue.borrow_mut().extend(missing);
        // Also resumes a queue left when the page was hidden.
        self.spawn_info_workers();
        self.update_info_progress();
        self.apply_view();
    }

    /// The manga whose data may be queried now (see [`queryable`]).
    fn queryable(&self) -> HashSet<i32> {
        let groups: Vec<(bool, Vec<i32>)> = self
            .groups
            .borrow()
            .iter()
            .map(|g| (g.source.is_nsfw, g.mangas.iter().map(|m| m.id).collect()))
            .collect();
        queryable(self.show_nsfw.is_active(), &groups)
    }

    fn spawn_info_workers(self: &Rc<Self>) {
        while self.info_workers.get() < INFO_PARALLEL && !self.info_queue.borrow().is_empty() {
            self.info_workers.set(self.info_workers.get() + 1);
            let this = self.clone();
            glib::spawn_future_local(async move {
                loop {
                    if !this.alive.get() {
                        break;
                    }
                    let Some(id) = this.info_queue.borrow_mut().pop_front() else {
                        break;
                    };
                    // The 18+ setting may have changed since it was queued.
                    if !this.queryable().contains(&id) {
                        this.info_total.set(this.info_total.get().saturating_sub(1));
                        this.update_info_progress();
                        continue;
                    }
                    this.info_running.borrow_mut().insert(id);
                    let api = this.api.clone();
                    let info = gio::spawn_blocking(move || api.manga_info(id))
                        .await
                        .ok()
                        .and_then(Result::ok);
                    this.info_running.borrow_mut().remove(&id);
                    this.info.borrow_mut().insert(id, info);
                    this.update_info_progress();
                }
                this.info_workers.set(this.info_workers.get() - 1);
                this.update_info_progress();
                if this.info_workers.get() == 0 {
                    // Everything queried: captions, filter and order at once, without the row
                    // jumping on every response.
                    this.apply_view();
                }
            });
        }
    }

    fn update_info_progress(&self) {
        let pending = self.info_queue.borrow().len() + self.info_workers.get();
        let total = self.info_total.get();
        self.info_row.set_visible(pending > 0);
        if pending > 0 {
            self.info_row.set_subtitle(&tr!(
                "{a} of {b}",
                a = total.saturating_sub(pending),
                b = total
            ));
        } else {
            self.info_total.set(0);
        }
    }

    fn apply_view(&self) {
        for group in self.groups.borrow().iter() {
            self.fill_group(group);
        }
        self.update_progress();
    }

    /// Fills the group with the current 18+ filter, captions and order.
    fn fill_group(&self, group: &Group) {
        let info = self.info.borrow();
        let info_of = |id: i32| info.get(&id).copied().flatten();
        let show_chapters = self.show_chapters.is_active();
        let show_nsfw = self.show_nsfw.is_active();
        let mut items: Vec<SourceManga> = group
            .mangas
            .iter()
            // With 18+ hidden, a manga appears only once its data says it is not adult:
            // while the query runs, or if it failed, it stays hidden.
            .filter(|m| show_nsfw || info_of(m.id).is_some_and(|i| !i.adult))
            .cloned()
            .map(|mut m| {
                m.caption = info_of(m.id)
                    .filter(|_| show_chapters)
                    .map(|i| match i.stats.count {
                        1 => t("1 chapter").to_owned(),
                        n => tr!("{n} chapters", n),
                    });
                m
            })
            .collect();
        let sort = self.sort();
        if sort != Sort::Relevance {
            sort_items(&mut items, sort, |id| info_of(id).map(|i| i.stats));
        }
        let shown = items.len();
        let adult = |m: &&SourceManga| info_of(m.id).is_some_and(|i| i.adult);
        let hidden = if show_nsfw {
            0
        } else {
            group.mangas.iter().filter(adult).count()
        };
        let pending = group
            .mangas
            .iter()
            .filter(|m| !info.contains_key(&m.id))
            .count();
        let mut count = format!(
            "{} · {}",
            config::language_name(&group.source.lang),
            if shown == 1 {
                tr!("{n} result", n = shown)
            } else {
                tr!("{n} results", n = shown)
            }
        );
        if hidden > 0 {
            count.push_str(&format!(
                " ({})",
                if hidden == 1 {
                    t("1 18+ hidden").to_owned()
                } else {
                    tr!("{n} 18+ hidden", n = hidden)
                }
            ));
        }
        if pending > 0 && !show_nsfw {
            count.push_str(&format!(
                " · {}",
                tr!("{n} awaiting the 18+ check", n = pending)
            ));
        }
        // Queried without an answer: hidden by the 18+ filter and at the end of the order.
        let unanswered = group
            .mangas
            .iter()
            .filter(|m| matches!(info.get(&m.id), Some(None)))
            .count();
        if unanswered > 0 && self.needs_info() {
            count.push_str(&format!(
                " · {}",
                tr!("{n} with no response from the source", n = unanswered)
            ));
        }
        group.count.set_label(&count);
        group.widget.set_visible(shown > 0);
        if shown > 0 && group.icon.first_child().is_none() {
            let icon = cards::icon(&self.api, group.source.icon_url.as_deref(), 28);
            group.icon.append(&icon);
        }
        group
            .store
            .splice(0, group.store.n_items(), &cards::boxed(items));
    }
}

/// Sorts from highest to lowest (most chapters, most recent); manga without the
/// information go to the end. Stable: ties keep the source's order.
fn sort_items(items: &mut [SourceManga], sort: Sort, stats: impl Fn(i32) -> Option<ChapterStats>) {
    let key = |m: &SourceManga| -> Option<i64> {
        let s = stats(m.id)?;
        match sort {
            Sort::Relevance => None,
            Sort::Chapters => Some(s.count as i64),
            Sort::Year => s.first_upload.map(year_of),
            Sort::Updated => s.last_upload,
        }
    };
    items.sort_by_key(|m| std::cmp::Reverse(key(m).unwrap_or(i64::MIN)));
}

/// Year (UTC) of a date in milliseconds since the epoch.
fn year_of(ms: i64) -> i64 {
    glib::DateTime::from_unix_utc(ms / 1000).map_or(0, |d| d.year() as i64)
}

/// The manga whose data may be queried, from each group's source (whether it is 18+) and
/// manga: with 18+ content hidden, only those a source that is not 18+ found (the same
/// manga may come from both). Querying one runs its source on the server.
fn queryable(show_nsfw: bool, groups: &[(bool, Vec<i32>)]) -> HashSet<i32> {
    groups
        .iter()
        .filter(|(adult, _)| show_nsfw || !adult)
        .flat_map(|(_, ids)| ids.iter().copied())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn manga(id: i32) -> SourceManga {
        SourceManga {
            id,
            title: id.to_string(),
            thumbnail_url: None,
            source: String::new(),
            caption: None,
        }
    }

    #[test]
    fn sorts_by_chapters_with_unknown_last() {
        // Real counts from a search for "Spider" on HQ Now; 99 has no data.
        let counts = [(35, 711), (334, 5), (297, 33), (37, 136)];
        let mut items: Vec<SourceManga> = [99, 35, 334, 297, 37].into_iter().map(manga).collect();
        sort_items(&mut items, Sort::Chapters, |id| {
            counts
                .iter()
                .find(|(i, _)| *i == id)
                .map(|(_, n)| ChapterStats {
                    count: *n,
                    ..Default::default()
                })
        });
        assert_eq!(
            items.iter().map(|m| m.id).collect::<Vec<_>>(),
            [35, 37, 297, 334, 99]
        );
    }

    #[test]
    fn year_from_first_upload() {
        // 2015-03-01T00:00:00Z
        assert_eq!(year_of(1_425_168_000_000), 2015);
        let stats = |id: i32| {
            Some(ChapterStats {
                count: 1,
                first_upload: Some(if id == 1 {
                    1_425_168_000_000
                } else {
                    1_700_000_000_000
                }),
                last_upload: None,
            })
        };
        let mut items: Vec<SourceManga> = [1, 2].into_iter().map(manga).collect();
        sort_items(&mut items, Sort::Year, stats);
        assert_eq!(items[0].id, 2, "newest first");
    }

    /// With 18+ hidden, nothing found only by an 18+ source is queried, also when
    /// its results arrive after the setting changed; shown again, it is.
    #[test]
    fn hidden_adult_sources_get_no_queries() {
        // Manga 3 came from both sources.
        let common = (false, vec![1, 2, 3]);
        let adult = (true, vec![3, 4, 5]);
        let groups = [common.clone(), adult.clone()];
        assert_eq!(queryable(true, &groups), HashSet::from([1, 2, 3, 4, 5]));
        assert_eq!(queryable(false, &groups), HashSet::from([1, 2, 3]));
        // The 18+ source answers late, after 18+ was hidden: nothing new to query.
        assert_eq!(
            queryable(false, std::slice::from_ref(&common)),
            queryable(false, &[common.clone(), adult.clone()])
        );
        // Shown, hidden and shown again: the setting of the moment decides.
        for (show, expected) in [(true, 5), (false, 3), (true, 5)] {
            assert_eq!(queryable(show, &groups).len(), expected);
        }
        assert!(queryable(false, &[adult]).is_empty());
    }
}
