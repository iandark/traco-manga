//! Category dialogs: manage (create, rename, reorder, delete) and choose a
//! manga's categories.

use std::cell::RefCell;
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::{Api, Category};
use crate::i18n::{t, tr};

/// Runs `f` on a thread and delivers the result on the UI thread; errors become a toast.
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

/// The content arrives later (loaded in the background), so the height is fixed:
/// the dialog does not grow on its own when the list is filled.
fn dialog_shell(
    title: &str,
    height: i32,
    content: &impl IsA<gtk::Widget>,
) -> (adw::Dialog, adw::ToastOverlay) {
    let toasts = adw::ToastOverlay::new();
    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .child(content)
        .build();
    toasts.set_child(Some(&scroller));
    let view = adw::ToolbarView::new();
    view.add_top_bar(&adw::HeaderBar::new());
    view.set_content(Some(&toasts));
    let dialog = adw::Dialog::builder()
        .title(title)
        .content_width(460)
        .content_height(height)
        .child(&view)
        .build();
    crate::dialogs::close_on_escape(&dialog);
    (dialog, toasts)
}

fn column() -> gtk::Box {
    gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(12)
        .margin_top(12)
        .margin_bottom(18)
        .margin_start(18)
        .margin_end(18)
        .build()
}

struct Manager {
    api: Api,
    list: gtk::ListBox,
    toasts: adw::ToastOverlay,
    on_changed: Box<dyn Fn()>,
}

impl Manager {
    fn refresh(self: &Rc<Self>) {
        let (api, this) = (self.api.clone(), self.clone());
        run(
            &self.toasts,
            move || api.categories(),
            move |cats| this.fill(cats),
        );
    }

    /// Performs a change and, if it succeeds, notifies the opener and reloads the list.
    fn act(self: &Rc<Self>, f: impl FnOnce(&Api) -> Result<(), String> + Send + 'static) {
        let (api, this) = (self.api.clone(), self.clone());
        run(
            &self.toasts,
            move || f(&api),
            move |_| {
                (this.on_changed)();
                this.refresh();
            },
        );
    }

    fn fill(self: &Rc<Self>, cats: Vec<Category>) {
        self.list.remove_all();
        self.list.set_visible(!cats.is_empty());
        let n = cats.len();
        for (i, cat) in cats.into_iter().enumerate() {
            let row = adw::EntryRow::builder()
                .title(t("Name"))
                .text(&cat.name)
                .show_apply_button(true)
                .build();
            let button = |icon: &str, tip: &str| {
                gtk::Button::builder()
                    .icon_name(icon)
                    .tooltip_text(tip)
                    .valign(gtk::Align::Center)
                    .css_classes(["flat", "circular"])
                    .build()
            };
            let up = button("go-up-symbolic", t("Move up"));
            let down = button("go-down-symbolic", t("Move down"));
            let delete = button("user-trash-symbolic", t("Delete category"));
            up.set_sensitive(i > 0);
            down.set_sensitive(i + 1 < n);
            row.add_suffix(&up);
            row.add_suffix(&down);
            row.add_suffix(&delete);

            // Server positions start at 1.
            let (id, position) = (cat.id, i as i32 + 1);
            let weak = Rc::downgrade(self);
            up.connect_clicked(move |_| {
                if let Some(this) = weak.upgrade() {
                    this.act(move |api| api.move_category(id, position - 1));
                }
            });
            let weak = Rc::downgrade(self);
            down.connect_clicked(move |_| {
                if let Some(this) = weak.upgrade() {
                    this.act(move |api| api.move_category(id, position + 1));
                }
            });
            let weak = Rc::downgrade(self);
            delete.connect_clicked(move |_| {
                if let Some(this) = weak.upgrade() {
                    this.act(move |api| api.delete_category(id));
                }
            });
            let weak = Rc::downgrade(self);
            row.connect_apply(move |row| {
                let name = row.text().trim().to_owned();
                if let (false, Some(this)) = (name.is_empty(), weak.upgrade()) {
                    this.act(move |api| api.rename_category(id, &name));
                }
            });
            self.list.append(&row);
        }
    }
}

/// Manage categories. `on_changed` runs after each change.
pub fn manage(api: &Api, parent: &impl IsA<gtk::Widget>, on_changed: impl Fn() + 'static) {
    let list = gtk::ListBox::builder()
        .selection_mode(gtk::SelectionMode::None)
        .css_classes(["boxed-list"])
        .build();
    let entry = adw::EntryRow::builder()
        .title(t("New category"))
        .show_apply_button(true)
        .build();
    let add_list = gtk::ListBox::builder()
        .selection_mode(gtk::SelectionMode::None)
        .css_classes(["boxed-list"])
        .build();
    add_list.append(&entry);
    let hint = gtk::Label::builder()
        .label(t("Manga without a category appear under “Uncategorized”. Deleting a category does not remove its manga from the library."))
        .wrap(true)
        .xalign(0.0)
        .css_classes(["dim-label", "caption"])
        .build();
    let content = column();
    content.append(&list);
    content.append(&add_list);
    content.append(&hint);
    let (dialog, toasts) = dialog_shell(t("Categories"), 460, &content);

    let manager = Rc::new(Manager {
        api: api.clone(),
        list,
        toasts,
        on_changed: Box::new(on_changed),
    });
    manager.refresh();
    let keep = manager.clone();
    entry.connect_apply(move |entry| {
        let name = entry.text().trim().to_owned();
        if !name.is_empty() {
            entry.set_text("");
            keep.act(move |api| api.create_category(&name));
        }
    });
    // The dialog owns the manager until it closes.
    let keep = RefCell::new(Some(manager));
    dialog.connect_closed(move |_| {
        keep.take();
    });
    dialog.present(Some(parent));
}

/// Choose a manga's categories.
pub fn assign(
    api: &Api,
    parent: &impl IsA<gtk::Widget>,
    manga_id: i32,
    on_changed: impl Fn() + 'static,
) {
    let list = gtk::ListBox::builder()
        .selection_mode(gtk::SelectionMode::None)
        .css_classes(["boxed-list"])
        .build();
    let empty = gtk::Label::builder()
        .label(t("No categories yet."))
        .css_classes(["dim-label"])
        .visible(false)
        .build();
    let manage_button = gtk::Button::builder()
        .label(t("Manage categories…"))
        .halign(gtk::Align::Start)
        .css_classes(["flat"])
        .build();
    let save = gtk::Button::builder()
        .label(t("Save"))
        .css_classes(["suggested-action", "pill"])
        .halign(gtk::Align::Center)
        .build();
    let content = column();
    content.append(&list);
    content.append(&empty);
    content.append(&manage_button);
    content.append(&save);
    let (dialog, toasts) = dialog_shell(t("Manga categories"), 420, &content);

    // (category, was checked, checkbox)
    let checks: Rc<RefCell<Vec<(i32, bool, gtk::CheckButton)>>> = Rc::default();
    let load: Rc<dyn Fn()> = {
        let (api, list, empty, toasts, checks) = (
            api.clone(),
            list.clone(),
            empty.clone(),
            toasts.clone(),
            checks.clone(),
        );
        Rc::new(move || {
            let api = api.clone();
            let (list, empty, checks) = (list.clone(), empty.clone(), checks.clone());
            run(
                &toasts,
                move || Ok((api.categories()?, api.manga_categories(manga_id)?)),
                move |(cats, current)| {
                    list.remove_all();
                    checks.borrow_mut().clear();
                    empty.set_visible(cats.is_empty());
                    list.set_visible(!cats.is_empty());
                    for cat in cats {
                        let on = current.contains(&cat.id);
                        let check = gtk::CheckButton::builder()
                            .active(on)
                            .valign(gtk::Align::Center)
                            .build();
                        let row = adw::ActionRow::builder()
                            .title(&cat.name)
                            .activatable_widget(&check)
                            .build();
                        row.add_prefix(&check);
                        list.append(&row);
                        checks.borrow_mut().push((cat.id, on, check));
                    }
                },
            );
        })
    };
    load();

    let on_changed: Rc<dyn Fn()> = Rc::new(on_changed);
    {
        let (api, load, on_changed) = (api.clone(), load.clone(), on_changed.clone());
        manage_button.connect_clicked(move |b| {
            let (load, on_changed) = (load.clone(), on_changed.clone());
            manage(&api, b, move || {
                load();
                on_changed();
            });
        });
    }
    let (api, dialog2) = (api.clone(), dialog.clone());
    save.connect_clicked(move |_| {
        let (mut add, mut remove) = (Vec::new(), Vec::new());
        for (id, was, check) in checks.borrow().iter() {
            match (*was, check.is_active()) {
                (false, true) => add.push(*id),
                (true, false) => remove.push(*id),
                _ => {}
            }
        }
        if add.is_empty() && remove.is_empty() {
            dialog2.close();
            return;
        }
        let api = api.clone();
        let (dialog, on_changed) = (dialog2.clone(), on_changed.clone());
        run(
            &toasts,
            move || api.set_manga_categories(manga_id, &add, &remove),
            move |_| {
                on_changed();
                dialog.close();
            },
        );
    });
    dialog.present(Some(parent));
}

/// Whether categories already exist (used when adding a manga to the library).
pub fn any(api: &Api) -> bool {
    api.categories().map(|c| !c.is_empty()).unwrap_or(false)
}
