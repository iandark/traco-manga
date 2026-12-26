//! Cover card used in the library, the sources and the global search.
//!
//! List items are `glib::BoxedAnyObject` with any type that implements
//! [`CardItem`]. The "in library" badge looks up a global set of IDs maintained
//! by the library; when it changes, the live cards are updated directly (the
//! GridView does not rebind items that have not changed).

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::Api;
use crate::i18n::{t, tr};
use crate::images;

pub const CARD_WIDTH: i32 = 168;
pub const CARD_HEIGHT: i32 = 252;

pub trait CardItem: Clone + 'static {
    fn id(&self) -> i32;
    fn title(&self) -> &str;
    fn subtitle(&self) -> &str;
    fn cover_path(&self) -> String;
    fn unread(&self) -> i32 {
        0
    }
    fn downloaded(&self) -> i32 {
        0
    }
    /// Extra line below the title (e.g. chapter total).
    fn caption(&self) -> Option<&str> {
        None
    }
    /// Show the "in library" badge (makes no sense inside the library itself).
    fn library_badge(&self) -> bool {
        false
    }
}

thread_local! {
    static LIBRARY_IDS: RefCell<HashSet<i32>> = RefCell::default();
    static CARDS: RefCell<Vec<Weak<Card>>> = RefCell::default();
    static ON_LIBRARY_ADDED: RefCell<Option<Box<dyn Fn()>>> = RefCell::default();
}

/// Notified when a manga enters the library through a card's button.
pub fn connect_library_added(f: impl Fn() + 'static) {
    ON_LIBRARY_ADDED.with_borrow_mut(|cb| *cb = Some(Box::new(f)));
}

pub fn in_library(id: i32) -> bool {
    LIBRARY_IDS.with_borrow(|ids| ids.contains(&id))
}

/// Updates the set of library manga and the badge on the live cards.
pub fn set_library_ids(ids: impl IntoIterator<Item = i32>) {
    LIBRARY_IDS.with_borrow_mut(|set| *set = ids.into_iter().collect());
    refresh_badges();
}

fn refresh_badges() {
    CARDS.with_borrow_mut(|cards| {
        cards.retain(|weak| match weak.upgrade() {
            Some(card) => {
                card.update_library_badge();
                true
            }
            None => false,
        });
    });
}

pub fn item<T: CardItem>(obj: &glib::Object) -> T {
    obj.downcast_ref::<glib::BoxedAnyObject>()
        .unwrap()
        .borrow::<T>()
        .clone()
}

pub fn boxed<T: CardItem>(items: impl IntoIterator<Item = T>) -> Vec<glib::BoxedAnyObject> {
    items.into_iter().map(glib::BoxedAnyObject::new).collect()
}

/// Grid of cards. `on_open` receives the activated item (click or Enter).
pub fn grid<T: CardItem>(
    model: &impl IsA<gio::ListModel>,
    api: impl Fn() -> Option<Api> + 'static,
    on_open: impl Fn(T) + 'static,
) -> gtk::GridView {
    let grid = gtk::GridView::builder()
        .model(&gtk::NoSelection::new(Some(model.clone())))
        .factory(&factory::<T>(api))
        .min_columns(2)
        .max_columns(16)
        .single_click_activate(true)
        .css_classes(["library-grid"])
        .build();
    grid.connect_activate(move |grid, pos| {
        if let Some(obj) = grid.model().and_then(|m| m.item(pos)) {
            on_open(item::<T>(&obj));
        }
    });
    grid
}

/// Horizontal row of cards (global search).
pub fn row<T: CardItem>(
    model: &impl IsA<gio::ListModel>,
    api: impl Fn() -> Option<Api> + 'static,
    on_open: impl Fn(T) + 'static,
) -> gtk::ListView {
    let list = gtk::ListView::builder()
        .model(&gtk::NoSelection::new(Some(model.clone())))
        .factory(&factory::<T>(api))
        .orientation(gtk::Orientation::Horizontal)
        .single_click_activate(true)
        .css_classes(["card-row"])
        .build();
    list.connect_activate(move |list, pos| {
        if let Some(obj) = list.model().and_then(|m| m.item(pos)) {
            on_open(item::<T>(&obj));
        }
    });
    list
}

struct Card {
    root: glib::WeakRef<gtk::Overlay>,
    picture: gtk::Picture,
    /// Visible while the cover loads.
    spinner: gtk::Widget,
    /// Add to the library straight from the card (search results only).
    add: gtk::Button,
    /// Visible when the cover could not be loaded.
    missing: gtk::Image,
    title: gtk::Label,
    caption: gtk::Label,
    unread: gtk::Label,
    downloaded: gtk::Label,
    library: gtk::Image,
    generation: Arc<AtomicU64>,
    /// Manga currently bound, if it shows the library badge.
    badge_for: Cell<Option<i32>>,
    title_for: RefCell<String>,
}

impl Card {
    /// `None`: loading; `Some(true)`: cover ready; `Some(false)`: failed.
    fn set_cover_state(&self, loaded: Option<bool>) {
        self.spinner.set_visible(loaded.is_none());
        self.missing.set_visible(loaded == Some(false));
    }

    fn update_library_badge(&self) {
        let in_lib = self.badge_for.get().is_some_and(in_library);
        self.library.set_visible(in_lib);
        self.add
            .set_visible(self.badge_for.get().is_some() && !in_lib);
        if let Some(root) = self.root.upgrade() {
            if in_lib {
                root.add_css_class("dimmed-card");
            } else {
                root.remove_css_class("dimmed-card");
            }
        }
    }
}

/// Adds the card's manga to the library and reports it in a toast.
fn add_to_library(card: &Rc<Card>, api: Api) {
    let Some(id) = card.badge_for.get() else {
        return;
    };
    let title = card.title_for.borrow().clone();
    card.add.set_sensitive(false);
    let card = card.clone();
    glib::spawn_future_local(async move {
        let result = gio::spawn_blocking(move || api.set_in_library(id, true)).await;
        card.add.set_sensitive(true);
        let toasts = card
            .add
            .ancestor(adw::ToastOverlay::static_type())
            .and_downcast::<adw::ToastOverlay>();
        let msg = match result {
            Ok(Ok(())) => {
                LIBRARY_IDS.with_borrow_mut(|set| set.insert(id));
                refresh_badges();
                ON_LIBRARY_ADDED.with_borrow(|cb| {
                    if let Some(cb) = cb {
                        cb();
                    }
                });
                tr!("“{title}” added to the library", title)
            }
            Ok(Err(e)) => tr!("Error adding to the library: {e}", e),
            Err(_) => return,
        };
        if let Some(toasts) = toasts {
            toasts.add_toast(adw::Toast::new(&msg));
        }
    });
}

fn factory<T: CardItem>(api: impl Fn() -> Option<Api> + 'static) -> gtk::SignalListItemFactory {
    let api: Rc<dyn Fn() -> Option<Api>> = Rc::new(api);
    let factory = gtk::SignalListItemFactory::new();
    let setup_api = api.clone();
    factory.connect_setup(move |_, item| {
        let item = item.downcast_ref::<gtk::ListItem>().unwrap();
        let picture = gtk::Picture::builder()
            .content_fit(gtk::ContentFit::Cover)
            .can_shrink(true)
            .css_classes(["cover"])
            .build();
        let title = gtk::Label::builder()
            .wrap(true)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .lines(2)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .xalign(0.0)
            .hexpand(true)
            .css_classes(["card-title"])
            .build();
        let caption = gtk::Label::builder()
            .xalign(0.0)
            .visible(false)
            .css_classes(["card-caption"])
            .build();
        let title_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .valign(gtk::Align::End)
            .css_classes(["card-title-box"])
            .build();
        title_box.append(&title);
        title_box.append(&caption);
        let spinner = image_spinner(32);
        let missing = missing_icon(32);
        missing.set_visible(false);

        let unread = gtk::Label::builder().css_classes(["badge"]).build();
        let downloaded = gtk::Label::builder()
            .css_classes(["badge", "downloaded"])
            .build();
        let library = gtk::Image::builder()
            .icon_name("starred-symbolic")
            .tooltip_text(t("In library"))
            .css_classes(["badge", "in-library"])
            .build();
        let badges = gtk::Box::builder()
            .spacing(4)
            .halign(gtk::Align::Start)
            .valign(gtk::Align::Start)
            .css_classes(["badges"])
            .build();
        badges.append(&library);
        badges.append(&unread);
        badges.append(&downloaded);
        let add = gtk::Button::builder()
            .icon_name("non-starred-symbolic")
            .tooltip_text(t("Add to library"))
            .halign(gtk::Align::End)
            .valign(gtk::Align::Start)
            .margin_top(6)
            .margin_end(6)
            .visible(false)
            .css_classes(["circular", "osd", "card-add"])
            .build();
        // With the pointer over it, the star fills in (and the CSS turns it gold):
        // it shows what the click will do.
        let hover = gtk::EventControllerMotion::new();
        let star = add.clone();
        hover.connect_enter(move |_, _, _| star.set_icon_name("starred-symbolic"));
        let star = add.clone();
        hover.connect_leave(move |_| star.set_icon_name("non-starred-symbolic"));
        add.add_controller(hover);

        // The card size comes from the main child (empty and fixed); the cover is a
        // layer clipped on top, so the image size does not distort the grid.
        let frame = gtk::Box::builder()
            .width_request(CARD_WIDTH)
            .height_request(CARD_HEIGHT)
            .build();
        let overlay = gtk::Overlay::builder()
            .child(&frame)
            .halign(gtk::Align::Center)
            .overflow(gtk::Overflow::Hidden)
            .css_classes(["card"])
            .build();
        overlay.add_overlay(&picture);
        overlay.set_clip_overlay(&picture, true);
        overlay.add_overlay(&spinner);
        overlay.add_overlay(&missing);
        overlay.add_overlay(&title_box);
        overlay.add_overlay(&badges);
        overlay.add_overlay(&add);
        item.set_child(Some(&overlay));

        let card = Rc::new(Card {
            root: overlay.downgrade(),
            picture,
            spinner,
            add: add.clone(),
            missing,
            title,
            caption,
            unread,
            downloaded,
            library,
            generation: Arc::default(),
            badge_for: Cell::new(None),
            title_for: RefCell::default(),
        });
        // The grid item claims the click to activate the card and would cancel the
        // button's; this gesture claims it first, on press. `clicked` still works for
        // the keyboard (Enter/Space with the button focused).
        let click = gtk::GestureClick::new();
        click.connect_pressed(|gesture, _, _, _| {
            gesture.set_state(gtk::EventSequenceState::Claimed);
        });
        let (weak, api) = (Rc::downgrade(&card), setup_api.clone());
        click.connect_released(move |_, _, _, _| {
            if let (Some(card), Some(api)) = (weak.upgrade(), api()) {
                add_to_library(&card, api);
            }
        });
        add.add_controller(click);
        let (weak, api) = (Rc::downgrade(&card), setup_api.clone());
        add.connect_clicked(move |_| {
            if let (Some(card), Some(api)) = (weak.upgrade(), api()) {
                add_to_library(&card, api);
            }
        });
        CARDS.with_borrow_mut(|cards| cards.push(Rc::downgrade(&card)));
        // SAFETY: always read as `Rc<Card>` in connect_bind.
        unsafe { overlay.set_data("card", card) };
    });

    factory.connect_bind(move |_, item| {
        let item = item.downcast_ref::<gtk::ListItem>().unwrap();
        let (Some(child), Some(obj)) = (item.child(), item.item()) else {
            return;
        };
        // SAFETY: stored as `Rc<Card>` in connect_setup.
        let card = unsafe { child.data::<Rc<Card>>("card").unwrap().as_ref().clone() };
        let manga = self::item::<T>(&obj);

        card.title.set_label(manga.title());
        card.caption.set_label(manga.caption().unwrap_or_default());
        card.caption.set_visible(manga.caption().is_some());
        child.set_tooltip_text(Some(&format!("{}\n{}", manga.title(), manga.subtitle())));
        card.unread.set_label(&manga.unread().to_string());
        card.unread.set_visible(manga.unread() > 0);
        card.downloaded.set_label(&manga.downloaded().to_string());
        card.downloaded.set_visible(manga.downloaded() > 0);
        card.badge_for
            .set(manga.library_badge().then(|| manga.id()));
        *card.title_for.borrow_mut() = manga.title().to_owned();
        card.update_library_badge();

        let generation = card.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let path = manga.cover_path();
        let scale = child.scale_factor().max(1) as u32;
        let (w, h) = (CARD_WIDTH as u32 * scale, CARD_HEIGHT as u32 * scale);
        if let Some(tex) = images::cached_cover(&path, w, h) {
            card.picture.set_paintable(Some(&tex));
            card.set_cover_state(Some(true));
            return;
        }
        card.picture.set_paintable(gtk::gdk::Paintable::NONE);
        card.set_cover_state(None);
        let Some(api) = api() else { return };
        glib::spawn_future_local(async move {
            let tex = images::cover(&api, &path, w, h, &card.generation, generation).await;
            // Card recycled for another manga while loading: the state belongs to the new one.
            if card.generation.load(Ordering::Relaxed) != generation {
                return;
            }
            if let Some(tex) = &tex {
                card.picture.set_paintable(Some(tex));
            }
            card.set_cover_state(Some(tex.is_some()));
        });
    });
    factory
}

/// Loading indicator centered over an image.
pub fn image_spinner(size: i32) -> gtk::Widget {
    let spinner = spinner(size);
    spinner.add_css_class("cover-spinner");
    spinner
}

/// Loading indicator: libadwaita's, or GTK's where libadwaita is older than 1.6
/// (Ubuntu 24.04 and Linux Mint 22). Looked up by name because linking to
/// `AdwSpinner` would keep the app from starting there.
pub fn spinner(size: i32) -> gtk::Widget {
    let class = gtk::Builder::new().type_from_name("AdwSpinner");
    let spinner = if class == glib::Type::INVALID {
        gtk::Spinner::builder()
            .spinning(true)
            .build()
            .upcast::<gtk::Widget>()
    } else {
        glib::Object::with_type(class)
            .downcast()
            .expect("AdwSpinner is a widget")
    };
    spinner.set_size_request(size, size);
    spinner.set_halign(gtk::Align::Center);
    spinner.set_valign(gtk::Align::Center);
    spinner
}

/// Numbers the loads of a screen: only the answer to the latest one is used, so that a
/// slow answer to an earlier load cannot replace newer data.
#[derive(Default)]
pub struct Loads(std::cell::Cell<u64>);

impl Loads {
    /// Starts a load; its number goes to [`Loads::is_latest`] with the answer.
    pub fn start(&self) -> u64 {
        let load = self.0.get() + 1;
        self.0.set(load);
        load
    }

    pub fn is_latest(&self, load: u64) -> bool {
        self.0.get() == load
    }
}

/// Takes the place of a first load that failed, which would otherwise leave the
/// spinner turning forever: shows the error and a button to try again.
pub struct LoadError {
    page: adw::StatusPage,
    retry: gtk::Button,
}

impl LoadError {
    /// Adds itself to `stack` as the "error" page.
    pub fn new(stack: &gtk::Stack) -> Self {
        let retry = gtk::Button::builder()
            .label(t("Try again"))
            .halign(gtk::Align::Center)
            .css_classes(["pill"])
            .build();
        let page = adw::StatusPage::builder()
            .icon_name("dialog-error-symbolic")
            .title(t("Could not load"))
            .child(&retry)
            .build();
        stack.add_named(&page, Some("error"));
        Self { page, retry }
    }

    pub fn connect_retry(&self, f: impl Fn() + 'static) {
        self.retry.connect_clicked(move |_| f());
    }

    /// Shows `error` if `stack` is still loading or showing an earlier error, and
    /// returns true; with content already on screen, leaves it and returns false.
    pub fn show(&self, stack: &gtk::Stack, error: &str) -> bool {
        if !matches!(
            stack.visible_child_name().as_deref(),
            Some("loading" | "error")
        ) {
            return false;
        }
        self.page
            .set_description(Some(&glib::markup_escape_text(error)));
        stack.set_visible_child_name("error");
        true
    }
}

/// Small icon (source or extension) loaded in the background, with a loading
/// indicator in its place while it downloads.
pub fn icon(api: &Api, path: Option<&str>, size: i32) -> gtk::Widget {
    let image = gtk::Image::builder()
        .icon_name("application-x-addon-symbolic")
        .pixel_size(size)
        .css_classes(["source-icon"])
        .build();
    let Some(path) = path.filter(|p| !p.is_empty()).map(str::to_owned) else {
        return image.upcast();
    };
    let px = (size * 2) as u32;
    if let Some(tex) = images::cached_cover(&path, px, px) {
        image.set_paintable(Some(&tex));
        return image.upcast();
    }
    let stack = gtk::Stack::builder().valign(gtk::Align::Center).build();
    stack.add_named(&image_spinner(size * 3 / 4), Some("loading"));
    stack.add_named(&image, Some("image"));
    stack.set_visible_child_name("loading");
    let (api, weak) = (api.clone(), stack.downgrade());
    glib::spawn_future_local(async move {
        let generation = Arc::new(AtomicU64::new(0));
        let tex = images::cover(&api, &path, px, px, &generation, 0).await;
        let Some(stack) = weak.upgrade() else { return };
        // Without the icon, the generic one stays.
        if let Some(tex) = tex {
            image.set_paintable(Some(&tex));
        }
        stack.set_visible_child_name("image");
    });
    stack.upcast()
}

/// Small fixed-size cover for list rows (updates, history, downloads).
pub fn thumb(api: &Api, path: &str, width: i32, height: i32) -> gtk::Widget {
    let picture = gtk::Picture::builder()
        .content_fit(gtk::ContentFit::Cover)
        .can_shrink(true)
        .build();
    let frame = gtk::Box::builder()
        .width_request(width)
        .height_request(height)
        .build();
    let overlay = gtk::Overlay::builder()
        .child(&frame)
        .valign(gtk::Align::Center)
        .overflow(gtk::Overflow::Hidden)
        .css_classes(["thumb"])
        .build();
    overlay.add_overlay(&picture);
    overlay.set_clip_overlay(&picture, true);

    let scale = overlay.scale_factor().max(1) as u32;
    let (w, h) = (width as u32 * scale, height as u32 * scale);
    if let Some(tex) = images::cached_cover(path, w, h) {
        picture.set_paintable(Some(&tex));
    } else {
        let spinner = image_spinner(width.min(height).min(32) * 2 / 3);
        overlay.add_overlay(&spinner);
        let (api, path, weak) = (api.clone(), path.to_owned(), overlay.downgrade());
        glib::spawn_future_local(async move {
            let generation = Arc::new(AtomicU64::new(0));
            let tex = images::cover(&api, &path, w, h, &generation, 0).await;
            let Some(overlay) = weak.upgrade() else {
                return;
            };
            overlay.remove_overlay(&spinner);
            match tex {
                Some(tex) => picture.set_paintable(Some(&tex)),
                None => overlay.add_overlay(&missing_icon(width.min(height).min(32) / 2)),
            }
        });
    }
    overlay.upcast()
}

/// Icon in place of a cover that could not be loaded.
pub fn missing_icon(size: i32) -> gtk::Image {
    gtk::Image::builder()
        .icon_name("image-missing-symbolic")
        .pixel_size(size)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .tooltip_text(t("Cover unavailable"))
        .css_classes(["dim-label"])
        .build()
}

#[cfg(test)]
mod loads_tests {
    #[test]
    fn only_the_latest_load_counts() {
        let loads = super::Loads::default();
        let (first, second) = (loads.start(), loads.start());
        assert!(
            !loads.is_latest(first),
            "an answer arriving after a newer load starts"
        );
        assert!(loads.is_latest(second));
    }
}
