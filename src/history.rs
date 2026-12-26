//! History: last opened chapter of each manga, grouped by day.

use std::cell::RefCell;
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, MangaChapter};
use crate::cards;
use crate::config;
use crate::fmt;
use crate::i18n::{t, tr};
use crate::updates::{chapter_row, group_by_day, set_activate};

const LIMIT: usize = 150;

type ChapterCallback = Box<dyn Fn(i32, i32)>;
type MangaCallback = Box<dyn Fn(i32, String)>;

pub struct HistoryPage {
    pub page: adw::NavigationPage,
    api: RefCell<Option<Api>>,
    toasts: adw::ToastOverlay,
    groups: gtk::Box,
    stack: gtk::Stack,
    error: cards::LoadError,
    loads: cards::Loads,
    clear: gtk::Button,
    on_read: RefCell<Option<ChapterCallback>>,
    on_manga: RefCell<Option<MangaCallback>>,
}

impl HistoryPage {
    pub fn new(toasts: &adw::ToastOverlay) -> Rc<Self> {
        let clear = gtk::Button::builder()
            .icon_name("user-trash-symbolic")
            .tooltip_text(t("Clear history"))
            .sensitive(false)
            .build();
        let header = adw::HeaderBar::builder()
            .title_widget(
                &gtk::Label::builder()
                    .label(t("History"))
                    .css_classes(["page-title"])
                    .build(),
            )
            .build();
        header.pack_end(&clear);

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
            .icon_name("document-open-recent-symbolic")
            .title(t("No history"))
            .description(t("Chapters you open appear here."))
            .build();
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::Crossfade)
            .build();
        stack.add_named(&cards::spinner(36), Some("loading"));
        stack.add_named(&scroller, Some("list"));
        stack.add_named(&empty, Some("empty"));
        let error = cards::LoadError::new(&stack);

        let view = adw::ToolbarView::new();
        view.add_top_bar(&header);
        view.set_content(Some(&stack));
        let page = adw::NavigationPage::builder()
            .title(t("History"))
            .tag("history")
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
            clear,
            on_read: RefCell::default(),
            on_manga: RefCell::default(),
        });
        let weak = Rc::downgrade(&this);
        this.error.connect_retry(move || {
            if let Some(this) = weak.upgrade() {
                this.stack.set_visible_child_name("loading");
                this.reload();
            }
        });
        let weak = Rc::downgrade(&this);
        this.clear.connect_clicked(move |b| {
            if let Some(this) = weak.upgrade() {
                this.confirm_clear(b);
            }
        });
        this
    }

    pub fn connect_read(&self, f: impl Fn(i32, i32) + 'static) {
        *self.on_read.borrow_mut() = Some(Box::new(f));
    }

    pub fn connect_manga(&self, f: impl Fn(i32, String) + 'static) {
        *self.on_manga.borrow_mut() = Some(Box::new(f));
    }

    pub fn set_api(&self, api: Api) {
        *self.api.borrow_mut() = Some(api);
    }

    pub fn reload(self: &Rc<Self>) {
        let Some(api) = self.api.borrow().clone() else {
            return;
        };
        if self.groups.first_child().is_none() {
            self.stack.set_visible_child_name("loading");
        }
        let (this, load) = (self.clone(), self.loads.start());
        let visible = config::history_filter();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || api.history(LIMIT, visible)).await;
            if !this.loads.is_latest(load) {
                return;
            }
            match result {
                Ok(Ok(items)) => this.populate(items),
                Ok(Err(e)) => {
                    if !this.error.show(&this.stack, &e) {
                        this.toasts
                            .add_toast(adw::Toast::new(&tr!("Error listing the history: {e}", e)));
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
        let items: Vec<MangaChapter> = items
            .into_iter()
            .filter(|i| config::history_visible(i.manga.id, i.last_read_at()))
            .collect();
        self.stack
            .set_visible_child_name(if items.is_empty() { "empty" } else { "list" });
        self.clear.set_sensitive(!items.is_empty());
        group_by_day(&self.groups, &items, MangaChapter::last_read_at, |item| {
            let mut subtitle =
                format!("{} · {}", item.chapter.name, fmt::time(item.last_read_at()));
            if !item.chapter.is_read && item.chapter.last_page_read > 0 {
                subtitle.push_str(&format!(
                    " · {}",
                    tr!("page {n}", n = item.chapter.last_page_read + 1)
                ));
            }
            let remove = gtk::Button::builder()
                .icon_name("user-trash-symbolic")
                .tooltip_text(t("Remove from history"))
                .valign(gtk::Align::Center)
                .css_classes(["flat", "circular"])
                .build();
            let (weak, manga_id, read_at) =
                (Rc::downgrade(self), item.manga.id, item.last_read_at());
            remove.connect_clicked(move |_| {
                if let Some(this) = weak.upgrade() {
                    config::hide_history(manga_id, read_at);
                    this.reload();
                }
            });
            let (weak, title) = (Rc::downgrade(self), item.manga.title.clone());
            let row = chapter_row(&api, item, &subtitle, &[remove.upcast()], move || {
                if let Some(this) = weak.upgrade()
                    && let Some(cb) = this.on_manga.borrow().as_ref()
                {
                    cb(manga_id, title.clone());
                }
            });
            row.set_tooltip_text(Some(t("Continue reading")));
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

    fn confirm_clear(self: &Rc<Self>, parent: &gtk::Button) {
        let dialog = adw::AlertDialog::builder()
            .heading(t("Clear history?"))
            .body(t(
                "Your reading progress is kept; only the history list is cleared.",
            ))
            .build();
        dialog.add_responses(&[("cancel", t("Cancel")), ("clear", t("Clear"))]);
        dialog.set_response_appearance("clear", adw::ResponseAppearance::Destructive);
        dialog.set_default_response(Some("cancel"));
        let weak = Rc::downgrade(self);
        dialog.connect_response(None, move |_, response| {
            if response == "clear"
                && let Some(this) = weak.upgrade()
            {
                config::clear_history(fmt::now_secs());
                this.reload();
            }
        });
        dialog.present(Some(parent));
    }
}
