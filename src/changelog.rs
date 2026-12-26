//! Version changelog, shown when clicking the Traçô version in Settings.
//! The text comes from the repository's CHANGELOG.md, embedded at compile time.

use adw::prelude::*;
use gtk::glib;

use crate::i18n::{t, tr};

const CHANGELOG: &str = include_str!("../CHANGELOG.md");
const VERSION: &str = env!("CARGO_PKG_VERSION");
const REPOSITORY: &str = env!("CARGO_PKG_REPOSITORY");
const UNRELEASED: &str = "Unreleased";

/// Body of the `## [name]` section, up to the next version section.
fn section(name: &str) -> Option<&'static str> {
    section_of(CHANGELOG, name)
}

fn section_of<'a>(changelog: &'a str, name: &str) -> Option<&'a str> {
    let start = changelog.find(&format!("## [{name}]"))?;
    let body = &changelog[start..];
    let body = &body[body.find('\n').map_or(body.len(), |i| i + 1)..];
    let end = body.find("\n## [").unwrap_or(body.len());
    Some(body[..end].trim()).filter(|s| !s.is_empty())
}

/// Text of an item: escapes the markup and shows `code` in a monospaced font.
fn inline_markup(text: &str) -> String {
    glib::markup_escape_text(text)
        .split('`')
        .enumerate()
        .map(|(i, part)| {
            if i % 2 == 1 {
                format!("<tt>{part}</tt>")
            } else {
                part.to_owned()
            }
        })
        .collect()
}

fn text_label(markup: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(markup)
        .use_markup(true)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .xalign(0.0)
        .hexpand(true)
        .build()
}

/// One changelog version: title, subtitles (`###`) and bulleted items (`-`),
/// whose wrapped lines align with the text and not with the bullet.
fn render_section(title: &str, md: &str) -> gtk::Box {
    let section = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(8)
        .build();
    section.append(
        &gtk::Label::builder()
            .label(title)
            .xalign(0.0)
            .css_classes(["title-4"])
            .build(),
    );
    for line in md.lines().map(str::trim).filter(|l| !l.is_empty()) {
        if let Some(kind) = line.strip_prefix("### ") {
            section.append(
                &gtk::Label::builder()
                    .label(kind.to_uppercase())
                    .xalign(0.0)
                    .margin_top(8)
                    .css_classes(["changelog-kind"])
                    .build(),
            );
        } else if let Some(item) = line.strip_prefix("- ") {
            let row = gtk::Box::builder().spacing(10).build();
            row.append(
                &gtk::Label::builder()
                    .label("•")
                    .valign(gtk::Align::Start)
                    .css_classes(["changelog-bullet"])
                    .build(),
            );
            row.append(&text_label(&inline_markup(item)));
            section.append(&row);
        } else {
            section.append(&text_label(&inline_markup(line)));
        }
    }
    section
}

fn notes() -> gtk::Box {
    let notes = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(24)
        .build();
    // Development build: the changes not yet in a version come first.
    if let Some(unreleased) = section(UNRELEASED) {
        notes.append(&render_section(t("In development"), unreleased));
    }
    if let Some(current) = section(VERSION) {
        notes.append(&render_section(
            &tr!("Version {version}", version = VERSION),
            current,
        ));
    }
    if notes.first_child().is_none() {
        notes.append(&text_label(t("No notes for this version.")));
    }
    notes
}

pub fn show(parent: &impl IsA<gtk::Widget>) {
    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .propagate_natural_height(true)
        .max_content_height(420)
        .width_request(440)
        .child(&notes())
        .css_classes(["changelog"])
        .build();
    let link = REPOSITORY.trim_start_matches("https://");
    let dialog = adw::AlertDialog::builder()
        .heading(format!("Traçô {VERSION}"))
        .body(format!("<a href=\"{REPOSITORY}\">{link}</a>"))
        .body_use_markup(true)
        .extra_child(&scroller)
        .close_response("close")
        .default_response("close")
        .build();
    // Since libadwaita 1.6.
    if dialog.find_property("prefer-wide-layout").is_some() {
        dialog.set_property("prefer-wide-layout", true);
    }
    dialog.add_responses(&[("close", t("Close")), ("github", t("Open on GitHub"))]);
    dialog.set_response_appearance("github", adw::ResponseAppearance::Suggested);
    dialog.connect_response(Some("github"), |dialog, _| {
        let window = dialog.root().and_downcast::<gtk::Window>();
        gtk::UriLauncher::new(REPOSITORY).launch(
            window.as_ref(),
            gtk::gio::Cancellable::NONE,
            |_| {},
        );
    });
    dialog.present(Some(parent));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn current_version_has_notes() {
        assert!(
            section(VERSION).is_some() || section(UNRELEASED).is_some(),
            "CHANGELOG.md has no notes for {VERSION}"
        );
    }

    /// Software centers show the version and date from the metainfo file.
    #[test]
    fn metainfo_lists_current_version() {
        let metainfo = include_str!("../data/io.github.iandark.Traco.metainfo.xml");
        assert!(
            metainfo.contains(&format!("<release version=\"{VERSION}\"")),
            "the metainfo file has no release {VERSION}"
        );
    }

    #[test]
    fn sections_do_not_overlap() {
        let changelog = "# Changelog\n\n## [1.1.0]\n\n- Second\n\n## [1.0.0] - 2026-01-01\n\n- First\n";
        assert_eq!(section_of(changelog, "1.1.0"), Some("- Second"));
        assert_eq!(section_of(changelog, "1.0.0"), Some("- First"));
        assert_eq!(section_of(changelog, "0.9.0"), None);
    }
}
