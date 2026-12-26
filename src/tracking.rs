//! Tracking (AniList, MyAnimeList, Kitsu…): login and per-manga track records.
//!
//! OAuth login: the server registers `suwayomi.org/tracker-oauth` as the callback
//! with the services; that page forwards the response to the `redirectUrl` given in
//! the `state` parameter. Traçô opens a temporary local port, sends the browser
//! there and hands the received URL to the server, which completes the login.

use std::cell::{Cell, RefCell};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, TrackRecord, TrackSearch, Tracker};
use crate::cards;
use crate::i18n::{Lang, lang, t, tr};

const LOGIN_TIMEOUT: Duration = Duration::from_secs(300);

/// Page shown in the browser at the end of the login. The server has not checked the
/// answer yet: Traçô says whether the login worked.
fn callback_page() -> String {
    format!(
        "<!doctype html><meta charset=utf-8><title>Traçô</title>\
<body style=\"font-family:sans-serif;background:#16181d;color:#e8eaf0;display:grid;place-items:center;height:100vh;margin:0\">\
<div style=\"text-align:center\"><h2>{}</h2><p>{}</p></div>",
        t("Answer received"),
        t("You can close this tab; Traçô shows whether the login worked.")
    )
}

/// Name, in the interface language, of the statuses the services send in English.
pub fn status_name(name: &str) -> String {
    if lang() == Lang::En {
        return name.to_owned();
    }
    match name {
        "Reading" => t("Reading"),
        "Completed" => t("Completed"),
        "On hold" | "On Hold" | "Paused" => t("Paused"),
        "Dropped" => t("Dropped"),
        "Plan to read" | "Plan to Read" | "Planning" | "Want to read" => t("Plan to read"),
        "Rereading" | "Repeating" => t("Rereading"),
        other => other,
    }
    .to_owned()
}

fn run<T: Send + 'static>(
    toasts: &adw::ToastOverlay,
    f: impl FnOnce() -> Result<T, String> + Send + 'static,
    done: impl FnOnce(T) + 'static,
) {
    let toasts = toasts.clone();
    glib::spawn_future_local(async move {
        match gio::spawn_blocking(f).await {
            Ok(Ok(v)) => done(v),
            Ok(Err(e)) => toasts.add_toast(adw::Toast::new(&tr!("Error: {e}", e))),
            Err(_) => {}
        }
    });
}

fn percent_encode(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

/// Random path of one login attempt: only the browser sent by this attempt knows it,
/// so another program, or the tab of an earlier attempt, cannot complete it.
fn callback_path() -> Result<String, String> {
    let mut bytes = [0u8; 16];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut bytes)
        .map_err(|_| t("internal error"))?;
    Ok(format!(
        "/callback/{}",
        bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
    ))
}

/// Whether a request path is the callback of this attempt, with or without parameters.
fn is_callback(path: &str, expected: &str) -> bool {
    path.strip_prefix(expected)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with(['?', '/', '#']))
}

/// Waits for the callback request on the local port and returns its full URL, or
/// `None` if the login was cancelled meanwhile.
fn wait_callback(
    listener: TcpListener,
    port: u16,
    expected: &str,
    cancelled: &AtomicBool,
) -> Result<Option<String>, String> {
    let deadline = std::time::Instant::now() + LOGIN_TIMEOUT;
    // accept() has no timeout of its own; a non-blocking one with a short wait solves it.
    listener.set_nonblocking(true).map_err(|e| e.to_string())?;
    loop {
        if cancelled.load(Ordering::Relaxed) {
            return Ok(None);
        }
        match listener.accept() {
            Ok((mut stream, _)) => {
                stream.set_nonblocking(false).ok();
                stream.set_read_timeout(Some(Duration::from_secs(10))).ok();
                // Only the request line matters; a longer one is not a callback.
                let mut line = String::new();
                BufReader::new(Read::take(&stream, 8192))
                    .read_line(&mut line)
                    .map_err(|e| e.to_string())?;
                let path = line.split_whitespace().nth(1).unwrap_or("/").to_owned();
                // Browsers also request /favicon.ico; only this attempt's callback counts.
                let is_callback = is_callback(&path, expected);
                let body = if is_callback {
                    callback_page()
                } else {
                    String::new()
                };
                let status = if is_callback {
                    "200 OK"
                } else {
                    "404 Not Found"
                };
                let _ = write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                if is_callback {
                    return Ok(Some(format!("http://127.0.0.1:{port}{path}")));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if std::time::Instant::now() > deadline {
                    return Err(t("the login was not completed in time").into());
                }
                std::thread::sleep(Duration::from_millis(200));
            }
            Err(e) => return Err(e.to_string()),
        }
    }
}

/// Logs in to the service (OAuth in the browser or username and password). `done` runs if it succeeds.
pub fn login(
    api: &Api,
    tracker: &Tracker,
    parent: &impl IsA<gtk::Widget>,
    toasts: &adw::ToastOverlay,
    done: impl Fn() + 'static,
) {
    match &tracker.auth_url {
        Some(auth_url) => login_oauth(api, tracker, auth_url, parent, toasts, done),
        None => login_credentials(api, tracker, parent, toasts, done),
    }
}

fn login_oauth(
    api: &Api,
    tracker: &Tracker,
    auth_url: &str,
    parent: &impl IsA<gtk::Widget>,
    toasts: &adw::ToastOverlay,
    done: impl Fn() + 'static,
) {
    let listener = match TcpListener::bind("127.0.0.1:0") {
        Ok(l) => l,
        Err(e) => {
            toasts.add_toast(adw::Toast::new(&tr!(
                "Could not open the local port: {e}",
                e
            )));
            return;
        }
    };
    let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
    let path = match callback_path() {
        Ok(path) => path,
        Err(e) => {
            toasts.add_toast(adw::Toast::new(&tr!("Error: {e}", e)));
            return;
        }
    };
    let state = serde_json::json!({ "redirectUrl": format!("http://127.0.0.1:{port}{path}"), "clientName": "Traçô" });
    let url = format!("{auth_url}&state={}", percent_encode(&state.to_string()));

    let dialog = adw::AlertDialog::builder()
        .heading(tr!("Log in to {name}", name = tracker.name))
        .body(t("Authorize access on the page that opened in your browser. This window closes by itself when you are done."))
        .build();
    dialog.add_response("cancel", t("Cancel"));
    dialog.present(Some(parent));

    // Shared with the waiting thread: cancelling stops the wait and keeps a late
    // callback from logging in.
    let cancelled = Arc::new(AtomicBool::new(false));
    let flag = cancelled.clone();
    dialog.connect_response(None, move |_, _| flag.store(true, Ordering::Relaxed));

    // Without a browser nobody can log in: the wait ends at once, with the reason.
    let window = parent.root().and_downcast::<gtk::Window>();
    let (flag, waiting, launch_toasts) = (cancelled.clone(), dialog.clone(), toasts.clone());
    gtk::UriLauncher::new(&url).launch(window.as_ref(), gio::Cancellable::NONE, move |result| {
        if let Err(e) = result {
            flag.store(true, Ordering::Relaxed);
            waiting.force_close();
            launch_toasts.add_toast(adw::Toast::new(&tr!("Could not open the browser: {e}", e)));
        }
    });

    let (api, id, name, toasts) = (
        api.clone(),
        tracker.id,
        tracker.name.clone(),
        toasts.clone(),
    );
    glib::spawn_future_local(async move {
        let result = gio::spawn_blocking(move || {
            let Some(callback) = wait_callback(listener, port, &path, &cancelled)? else {
                return Ok(false);
            };
            if cancelled.load(Ordering::Relaxed) {
                return Ok(false);
            }
            // Once sent, the login counts even if cancelled meanwhile: the service is
            // connected, and the list must say so.
            api.login_tracker_oauth(id, &callback).map(|()| true)
        })
        .await;
        // Every ending closes the waiting dialog.
        dialog.force_close();
        match result {
            Ok(Ok(true)) => {
                toasts.add_toast(adw::Toast::new(&tr!("Connected to {name}", name)));
                done();
            }
            Ok(Ok(false)) => {}
            Ok(Err(e)) => toasts.add_toast(adw::Toast::new(&tr!("Error: {e}", e))),
            Err(_) => toasts.add_toast(adw::Toast::new(t("internal error"))),
        }
    });
}

fn login_credentials(
    api: &Api,
    tracker: &Tracker,
    parent: &impl IsA<gtk::Widget>,
    toasts: &adw::ToastOverlay,
    done: impl Fn() + 'static,
) {
    let user = adw::EntryRow::builder()
        .title(t("Username or email"))
        .build();
    let password = adw::PasswordEntryRow::builder()
        .title(t("Password"))
        .build();
    let list = gtk::ListBox::builder()
        .selection_mode(gtk::SelectionMode::None)
        .css_classes(["boxed-list"])
        .build();
    list.append(&user);
    list.append(&password);
    let dialog = adw::AlertDialog::builder()
        .heading(tr!("Log in to {name}", name = tracker.name))
        .extra_child(&list)
        .build();
    dialog.add_responses(&[("cancel", t("Cancel")), ("login", t("Log in"))]);
    dialog.set_response_appearance("login", adw::ResponseAppearance::Suggested);
    dialog.set_default_response(Some("login"));
    let (api, id, name, toasts) = (
        api.clone(),
        tracker.id,
        tracker.name.clone(),
        toasts.clone(),
    );
    let done: Rc<dyn Fn()> = Rc::new(done);
    dialog.connect_response(Some("login"), move |_, _| {
        let (api, u, p) = (
            api.clone(),
            user.text().to_string(),
            password.text().to_string(),
        );
        let (name, done, t) = (name.clone(), done.clone(), toasts.clone());
        run(
            &toasts,
            move || api.login_tracker_credentials(id, &u, &p),
            move |_| {
                t.add_toast(adw::Toast::new(&tr!("Connected to {name}", name)));
                done();
            },
        );
    });
    dialog.present(Some(parent));
}

// ---- A manga's track records ------------------------------------------------

struct MangaTracking {
    api: Api,
    manga_id: i32,
    title: String,
    content: gtk::Box,
    toasts: adw::ToastOverlay,
}

/// Dialog with the connected services and the manga's track record in each one.
pub fn manga_dialog(api: &Api, parent: &impl IsA<gtk::Widget>, manga_id: i32, title: &str) {
    let content = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(18)
        .margin_top(12)
        .margin_bottom(18)
        .margin_start(18)
        .margin_end(18)
        .build();
    let toasts = adw::ToastOverlay::new();
    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .child(&content)
        .build();
    toasts.set_child(Some(&scroller));
    let view = adw::ToolbarView::new();
    view.add_top_bar(&adw::HeaderBar::new());
    view.set_content(Some(&toasts));
    let dialog = adw::Dialog::builder()
        .title(t("Tracking"))
        .content_width(520)
        .content_height(560)
        .child(&view)
        .build();
    crate::dialogs::close_on_escape(&dialog);

    let this = Rc::new(MangaTracking {
        api: api.clone(),
        manga_id,
        title: title.to_owned(),
        content,
        toasts,
    });
    this.reload();
    let keep = RefCell::new(Some(this));
    dialog.connect_closed(move |_| {
        keep.take();
    });
    dialog.present(Some(parent));
}

impl MangaTracking {
    fn reload(self: &Rc<Self>) {
        let (api, id, this) = (self.api.clone(), self.manga_id, self.clone());
        run(
            &self.toasts,
            move || Ok((api.trackers()?, api.track_records(id)?)),
            move |(trackers, records)| this.fill(trackers, records),
        );
    }

    fn act(self: &Rc<Self>, f: impl FnOnce(&Api) -> Result<(), String> + Send + 'static) {
        let (api, this) = (self.api.clone(), self.clone());
        run(&self.toasts, move || f(&api), move |_| this.reload());
    }

    fn fill(self: &Rc<Self>, trackers: Vec<Tracker>, records: Vec<TrackRecord>) {
        while let Some(child) = self.content.first_child() {
            self.content.remove(&child);
        }
        let logged: Vec<Tracker> = trackers.into_iter().filter(|t| t.is_logged_in).collect();
        if logged.is_empty() {
            self.content.append(
                &adw::StatusPage::builder()
                    .icon_name("network-server-symbolic")
                    .title(t("No service connected"))
                    .description(t(
                        "Connect AniList, MyAnimeList or another service in Settings → Tracking.",
                    ))
                    .css_classes(["compact"])
                    .build(),
            );
            return;
        }
        for tracker in logged {
            let group = adw::PreferencesGroup::builder()
                .title(&tracker.name)
                .build();
            match records.iter().find(|r| r.tracker_id == tracker.id) {
                Some(record) => self.fill_record(&group, &tracker, record),
                None => {
                    let row = adw::ActionRow::builder()
                        .title(t("Not linked"))
                        .subtitle(t("Find the title on the service to sync your progress"))
                        .activatable(true)
                        .build();
                    row.add_suffix(&gtk::Image::from_icon_name("system-search-symbolic"));
                    let (weak, tracker) = (Rc::downgrade(self), tracker.clone());
                    row.connect_activated(move |row| {
                        if let Some(this) = weak.upgrade() {
                            this.search(row, &tracker);
                        }
                    });
                    group.add(&row);
                }
            }
            self.content.append(&group);
        }
    }

    fn fill_record(
        self: &Rc<Self>,
        group: &adw::PreferencesGroup,
        tracker: &Tracker,
        record: &TrackRecord,
    ) {
        let id = record.id;
        let title = adw::ActionRow::builder().title(&record.title).build();
        if let Some(url) = record.remote_url.clone().filter(|u| !u.is_empty()) {
            let open = gtk::Button::builder()
                .icon_name("web-browser-symbolic")
                .tooltip_text(t("Open on the site"))
                .valign(gtk::Align::Center)
                .css_classes(["flat", "circular"])
                .build();
            open.connect_clicked(move |b| {
                let window = b.root().and_downcast::<gtk::Window>();
                gtk::UriLauncher::new(&url).launch(window.as_ref(), gio::Cancellable::NONE, |_| {});
            });
            title.add_suffix(&open);
        }
        let unbind = gtk::Button::builder()
            .icon_name("user-trash-symbolic")
            .tooltip_text(t("Unlink"))
            .valign(gtk::Align::Center)
            .css_classes(["flat", "circular"])
            .build();
        let weak = Rc::downgrade(self);
        unbind.connect_clicked(move |_| {
            if let Some(this) = weak.upgrade() {
                this.act(move |api| api.unbind_track(id));
            }
        });
        title.add_suffix(&unbind);
        group.add(&title);

        let names: Vec<String> = tracker
            .statuses
            .iter()
            .map(|s| status_name(&s.name))
            .collect();
        let status = adw::ComboRow::builder()
            .title(t("Status"))
            .model(&gtk::StringList::new(
                &names.iter().map(String::as_str).collect::<Vec<_>>(),
            ))
            .build();
        if let Some(i) = tracker
            .statuses
            .iter()
            .position(|s| s.value == record.status)
        {
            status.set_selected(i as u32);
        }
        let values: Vec<i32> = tracker.statuses.iter().map(|s| s.value).collect();
        let weak = Rc::downgrade(self);
        status.connect_selected_notify(move |row| {
            if let (Some(this), Some(&value)) =
                (weak.upgrade(), values.get(row.selected() as usize))
            {
                this.act(move |api| api.update_track(id, Some(value), None, None));
            }
        });
        group.add(&status);

        let max = if record.total_chapters > 0 {
            record.total_chapters as f64
        } else {
            100_000.0
        };
        let chapter = adw::SpinRow::builder()
            .title(t("Chapters read"))
            .subtitle(if record.total_chapters > 0 {
                tr!("of {n}", n = record.total_chapters)
            } else {
                String::new()
            })
            .adjustment(&gtk::Adjustment::new(
                record.last_chapter_read,
                0.0,
                max,
                1.0,
                10.0,
                0.0,
            ))
            .build();
        let weak = Rc::downgrade(self);
        // Saves only when the user stops adjusting, not on every click.
        let pending: Rc<RefCell<Option<glib::SourceId>>> = Rc::default();
        chapter.connect_value_notify(move |row| {
            if let Some(src) = pending.borrow_mut().take() {
                src.remove();
            }
            let (weak, value, slot) = (weak.clone(), row.value(), pending.clone());
            let src = glib::timeout_add_local_once(Duration::from_millis(700), move || {
                slot.borrow_mut().take();
                if let Some(this) = weak.upgrade() {
                    this.act(move |api| api.update_track(id, None, None, Some(value)));
                }
            });
            *pending.borrow_mut() = Some(src);
        });
        group.add(&chapter);

        let scores = tracker.scores.clone();
        let score = adw::ComboRow::builder()
            .title(t("Score"))
            .model(&gtk::StringList::new(
                &scores.iter().map(String::as_str).collect::<Vec<_>>(),
            ))
            .build();
        if let Some(i) = scores.iter().position(|s| *s == record.display_score) {
            score.set_selected(i as u32);
        }
        let weak = Rc::downgrade(self);
        score.connect_selected_notify(move |row| {
            if let (Some(this), Some(value)) =
                (weak.upgrade(), scores.get(row.selected() as usize).cloned())
            {
                this.act(move |api| api.update_track(id, None, Some(&value), None));
            }
        });
        group.add(&score);
    }

    fn search(self: &Rc<Self>, parent: &impl IsA<gtk::Widget>, tracker: &Tracker) {
        let entry = gtk::SearchEntry::builder()
            .text(&self.title)
            .hexpand(true)
            .build();
        let list = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .css_classes(["boxed-list"])
            .build();
        let spinner = cards::spinner(32);
        spinner.set_visible(false);
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(12)
            .margin_top(12)
            .margin_bottom(18)
            .margin_start(18)
            .margin_end(18)
            .build();
        content.append(&entry);
        content.append(&spinner);
        content.append(&list);
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .min_content_height(420)
            .child(&content)
            .build();
        let view = adw::ToolbarView::new();
        view.add_top_bar(&adw::HeaderBar::new());
        view.set_content(Some(&scroller));
        let dialog = adw::Dialog::builder()
            .title(tr!("Link on {name}", name = tracker.name))
            .content_width(560)
            .child(&view)
            .build();
        crate::dialogs::close_on_escape(&dialog);

        // Each search has its number: the answer of an earlier one, arriving late, is dropped.
        let searches = Rc::new(Cell::new(0u64));
        let do_search: Rc<dyn Fn()> = {
            let (this, entry, list, spinner, tracker_id, dialog) = (
                self.clone(),
                entry.clone(),
                list.clone(),
                spinner.clone(),
                tracker.id,
                dialog.clone(),
            );
            Rc::new(move || {
                let query = entry.text().trim().to_owned();
                if query.is_empty() {
                    return;
                }
                list.remove_all();
                spinner.set_visible(true);
                let search = searches.get() + 1;
                searches.set(search);
                let api = this.api.clone();
                let (this, list, spinner, dialog, searches) = (
                    this.clone(),
                    list.clone(),
                    spinner.clone(),
                    dialog.clone(),
                    searches.clone(),
                );
                glib::spawn_future_local(async move {
                    let result =
                        gio::spawn_blocking(move || api.search_tracker(tracker_id, &query)).await;
                    if searches.get() != search {
                        return;
                    }
                    spinner.set_visible(false);
                    let results: Vec<TrackSearch> = match result {
                        Ok(Ok(results)) => results,
                        Ok(Err(e)) => {
                            list.append(
                                &adw::ActionRow::builder()
                                    .title(glib::markup_escape_text(&tr!("Error: {e}", e)))
                                    .build(),
                            );
                            return;
                        }
                        Err(_) => {
                            list.append(
                                &adw::ActionRow::builder().title(t("internal error")).build(),
                            );
                            return;
                        }
                    };
                    if results.is_empty() {
                        list.append(&adw::ActionRow::builder().title(t("Nothing found")).build());
                    }
                    for r in results {
                        let mut subtitle = Vec::new();
                        if let Some(t) = r.publishing_type.as_ref().filter(|t| !t.is_empty()) {
                            subtitle.push(t.clone());
                        }
                        if let Some(d) = r.start_date.as_ref().filter(|d| !d.is_empty()) {
                            subtitle.push(d.clone());
                        }
                        if r.total_chapters > 0 {
                            subtitle.push(tr!("{n} chapters", n = r.total_chapters));
                        }
                        let row = adw::ActionRow::builder()
                            .title(glib::markup_escape_text(&r.title))
                            .subtitle(glib::markup_escape_text(&subtitle.join(" · ")))
                            .activatable(true)
                            .build();
                        if let Some(cover) = r.cover_url.as_deref().filter(|c| !c.is_empty()) {
                            row.add_prefix(&cards::thumb(&this.api, cover, 40, 60));
                        }
                        let (this, remote, dialog, manga_id) = (
                            this.clone(),
                            r.remote_id.clone(),
                            dialog.clone(),
                            this.manga_id,
                        );
                        row.connect_activated(move |_| {
                            let remote = remote.clone();
                            dialog.close();
                            this.act(move |api| api.bind_track(manga_id, tracker_id, &remote));
                        });
                        list.append(&row);
                    }
                });
            })
        };
        let s = do_search.clone();
        entry.connect_activate(move |_| s());
        do_search();
        dialog.present(Some(parent));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn callback_of_this_attempt_only() {
        let path = callback_path().unwrap();
        assert_ne!(path, callback_path().unwrap());
        assert!(is_callback(&path, &path));
        assert!(is_callback(&format!("{path}?code=1"), &path));
        assert!(!is_callback("/callback?code=1", &path));
        assert!(!is_callback(&format!("{path}0"), &path));
        assert!(!is_callback("/favicon.ico", &path));
    }

    #[test]
    fn cancelling_stops_the_wait() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let cancelled = AtomicBool::new(true);
        assert_eq!(
            wait_callback(listener, 0, "/callback/x", &cancelled),
            Ok(None)
        );
    }
}
