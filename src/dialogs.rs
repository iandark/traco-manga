//! Behavior shared by the app's dialogs.

use adw::prelude::*;
use gtk::{gdk, glib};

/// Esc closes the dialog even with the focus on a field that would consume the key (a
/// `SearchEntry` uses Esc to end the search and it would not reach the dialog).
/// A menu open inside the dialog still closes first: its Esc comes from the
/// popover's surface, not the dialog's.
pub fn close_on_escape(dialog: &adw::Dialog) {
    let keys = gtk::EventControllerKey::new();
    keys.set_propagation_phase(gtk::PropagationPhase::Capture);
    let weak = dialog.downgrade();
    keys.connect_key_pressed(move |ctl, key, _, state| {
        if key != gdk::Key::Escape || !state.is_empty() {
            return glib::Propagation::Proceed;
        }
        let Some(dialog) = weak.upgrade() else {
            return glib::Propagation::Proceed;
        };
        let from_popover = ctl
            .current_event()
            .and_then(|e| e.surface())
            .zip(dialog.native().and_then(|n| n.surface()))
            .is_some_and(|(event, own)| event != own);
        if from_popover {
            return glib::Propagation::Proceed;
        }
        dialog.close();
        glib::Propagation::Stop
    });
    dialog.add_controller(keys);
}
