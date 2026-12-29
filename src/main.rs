mod api;
mod book;
mod browse;
mod cards;
mod categories;
mod changelog;
mod config;
mod details;
mod dialogs;
mod downloads;
mod fmt;
mod history;
mod i18n;
mod images;
mod library;
mod pdf;
mod progress;
mod reader;
mod search;
mod server;
mod settings;
mod source;
mod theme;
mod tracking;
mod updates;
mod window;

use adw::prelude::*;
use gtk::{gdk, gio, glib};

pub const APP_ID: &str = "dev.pages.traco_manga.Traco";

fn main() -> glib::ExitCode {
    // Decoded pages take tens of MB. With glibc's dynamic threshold, after the
    // first free they start coming from the heap and the memory never goes back to
    // the system; with a fixed threshold, each page is an mmap returned when freed.
    // SAFETY: called before any other thread exists.
    unsafe { libc::mallopt(libc::M_MMAP_THRESHOLD, 1 << 20) };
    if std::env::args_os()
        .nth(1)
        .is_some_and(|a| a == pdf::WORKER_ARG)
    {
        return worker_exit(pdf::worker_main());
    }
    // libadwaita does not support external GTK themes: with GTK_THEME set (common in
    // global Flatpak overrides), its stylesheet no longer applies and the interface
    // loses sizes and spacing. The app's themes are in
    // Settings → Appearance.
    // SAFETY: no other thread exists yet.
    unsafe { std::env::remove_var("GTK_THEME") };

    gio::resources_register_include!("traco.gresource").expect("embedded resources");
    glib::set_application_name("Traçô");

    let app = adw::Application::builder()
        .application_id(APP_ID)
        .flags(gio::ApplicationFlags::HANDLES_OPEN)
        .build();
    app.connect_startup(|_| {
        gtk::Window::set_default_icon_name(APP_ID);
        let css = gtk::CssProvider::new();
        css.load_from_string(&theme::supported_css(include_str!("style.css")));
        gtk::style_context_add_provider_for_display(
            &gdk::Display::default().expect("no display"),
            &css,
            gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
        );
        theme::init();
        book::clean_temp();
    });
    app.connect_activate(window::activate);
    app.connect_open(|app, files, _| window::open_files(app, files));
    app.run()
}

/// The helper's exit code, kept as it is: the app tells a helper that could not limit its
/// memory (`pdf::EXIT_NO_LIMIT`) from one that crashed by it.
fn worker_exit(code: u8) -> glib::ExitCode {
    glib::ExitCode::from(code)
}

#[cfg(test)]
mod tests {
    /// Main used to turn every code but 0 into 1.
    #[test]
    fn the_helper_exit_code_is_kept() {
        assert_eq!(i32::from(super::worker_exit(crate::pdf::EXIT_NO_LIMIT)), 3);
        assert_eq!(super::worker_exit(0), super::glib::ExitCode::SUCCESS);
        assert_eq!(super::worker_exit(1), super::glib::ExitCode::FAILURE);
    }
}
