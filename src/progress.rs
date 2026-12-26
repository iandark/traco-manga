//! Sends reading progress to the server from a single thread, in the order it was
//! saved. Parallel requests could finish out of order and leave an older page as
//! the last one written; here a newer update of a chapter replaces the queued one,
//! a manual change of the read state waits for the progress queued before it, and the
//! app can wait, for a bounded time, until everything was sent, and learn whether it was.
//!
//! Each position sent is kept in a ledger until the server confirms it. One that
//! failed stays there, marked, until a newer position of the same chapter is saved or
//! the chapter is marked by hand: asking whether everything was saved does not clear
//! it, so a later question gets the same answer. The reader opens a chapter at the
//! position kept there, not at one loaded from the server before it was saved, and
//! sends it again (see [`resend`]).
//!
//! A position is sent only while the ledger still holds it under its number: one
//! replaced by a newer position, or by a manual mark, is not sent any more. A chapter
//! finished without turning a page depends on the position it opened at: it is not sent
//! either once a manual mark was saved after that position was read (see [`marks`]).

use std::collections::HashMap;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::time::Duration;

use crate::api::Api;

enum Job {
    /// `seq` is the ledger's number for this position.
    Progress {
        api: Api,
        chapter: i32,
        page: i32,
        read: bool,
        seq: u64,
    },
    /// Marks chapters read or unread by hand, and answers with the result. Done, it
    /// replaces the positions of those chapters numbered before `before`.
    SetRead {
        api: Api,
        chapters: Vec<i32>,
        read: bool,
        before: u64,
        done: Sender<Result<(), String>>,
    },
    /// Sends the manga's progress to the linked trackers, once the server confirmed every
    /// position of that manga: it waits behind one still queued, and is skipped while one
    /// could not be saved, so that trackers never get a state the server does not have.
    Track { api: Api, manga: i32 },
    /// Answers once every job queued before it is done (see [`flush`]).
    Flush {
        manga: Option<i32>,
        done: Sender<Outcome>,
    },
}

/// How waiting for the queue ended.
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    /// The server confirmed every position.
    Saved,
    /// Some progress could not be saved, even after a retry.
    Failed,
    /// Nothing failed, but a position queued after the flush is not confirmed yet.
    Pending,
    /// The server did not finish in time; what is queued may still be sent.
    TimedOut,
}

/// A reading position sent to the server and not yet confirmed.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Position {
    manga: i32,
    page: i32,
    read: bool,
    seq: u64,
    /// The server refused it or did not answer, even after a retry.
    failed: bool,
    /// Sent only while the chapter has this many manual marks (see [`marks`]); `None`:
    /// whatever was marked, as it is what the reader did since.
    marks: Option<u64>,
}

/// The positions not confirmed yet, by chapter: the newest one of each.
#[derive(Default)]
struct Ledger {
    next: u64,
    positions: HashMap<i32, Position>,
    /// How many manual marks of each chapter the server confirmed.
    marks: HashMap<i32, u64>,
}

impl Ledger {
    /// Notes a position about to be queued; returns its number.
    fn queued(
        &mut self,
        manga: i32,
        chapter: i32,
        page: i32,
        read: bool,
        marks: Option<u64>,
    ) -> u64 {
        self.next += 1;
        self.positions.insert(
            chapter,
            Position {
                manga,
                page,
                read,
                seq: self.next,
                failed: false,
                marks,
            },
        );
        self.next
    }

    /// The position numbered `seq` was sent. A newer one of the same chapter, queued
    /// meanwhile, stays as it is: it decides.
    fn sent(&mut self, chapter: i32, seq: u64, saved: bool) {
        if let Some(position) = self.positions.get_mut(&chapter)
            && position.seq == seq
        {
            if saved {
                self.positions.remove(&chapter);
            } else {
                position.failed = true;
            }
        }
    }

    /// A manual change, queued when the ledger was at `before`, was saved: it replaces
    /// the older positions of those chapters.
    fn marked(&mut self, chapters: &[i32], before: u64) {
        for chapter in chapters {
            *self.marks.entry(*chapter).or_default() += 1;
            if self.positions.get(chapter).is_some_and(|p| p.seq <= before) {
                self.positions.remove(chapter);
            }
        }
    }

    /// Whether the server has every position of `manga` (with `None`, of any manga).
    fn state(&self, manga: Option<i32>) -> Outcome {
        let mut positions = self
            .positions
            .values()
            .filter(|p| manga.is_none_or(|m| p.manga == m))
            .peekable();
        if positions.peek().is_none() {
            Outcome::Saved
        } else if positions.any(|p| p.failed) {
            Outcome::Failed
        } else {
            Outcome::Pending
        }
    }

    fn marks(&self, chapter: i32) -> u64 {
        self.marks.get(&chapter).copied().unwrap_or(0)
    }

    /// Whether the position numbered `seq` is still the one to send for `chapter`. One that
    /// a manual mark saved meanwhile made out of date is dropped: the mark decides.
    fn holds(&mut self, chapter: i32, seq: u64) -> bool {
        let Some(position) = self.positions.get(&chapter).filter(|p| p.seq == seq) else {
            return false;
        };
        let current = position.marks.is_none_or(|m| m == self.marks(chapter));
        if !current {
            self.positions.remove(&chapter);
        }
        current
    }

    /// The position of `chapter` the server does not have, to send again, under its own
    /// number (a manual mark queued before keeps replacing it); it is no longer failed.
    fn resend(&mut self, chapter: i32) -> Option<Position> {
        let position = self.positions.get_mut(&chapter)?;
        position.failed = false;
        Some(*position)
    }
}

fn shared() -> &'static Mutex<Ledger> {
    static LEDGER: OnceLock<Mutex<Ledger>> = OnceLock::new();
    LEDGER.get_or_init(Mutex::default)
}

fn lock(ledger: &Mutex<Ledger>) -> MutexGuard<'_, Ledger> {
    ledger.lock().unwrap_or_else(|e| e.into_inner())
}

fn ledger() -> MutexGuard<'static, Ledger> {
    lock(shared())
}

fn queue() -> &'static Sender<Job> {
    static QUEUE: OnceLock<Sender<Job>> = OnceLock::new();
    QUEUE.get_or_init(|| {
        let (tx, rx) = mpsc::channel();
        let back = tx.clone();
        std::thread::spawn(move || work(&rx, &back, shared()));
        tx
    })
}

/// How many manual marks of `chapter` were saved so far. Taken before the position a
/// chapter opens at is read, it tells later whether that position is out of date.
pub fn marks(chapter: i32) -> u64 {
    ledger().marks(chapter)
}

/// Queues a position. With `marks` (see [`marks`]), it is dropped if a manual mark of the
/// chapter was saved since: decided when its turn comes, so that a mark still queued or
/// being sent counts if it succeeds, and does not if it fails.
pub fn save(api: Api, manga: i32, chapter: i32, page: i32, read: bool, marks: Option<u64>) {
    // Numbered and queued under the same lock: the queue keeps the ledger's order.
    let mut ledger = ledger();
    let seq = ledger.queued(manga, chapter, page, read, marks);
    let _ = queue().send(Job::Progress {
        api,
        chapter,
        page,
        read,
        seq,
    });
}

/// Sends again the position of `chapter` that the server does not have, as it was saved
/// (not the page the reader opens at), and returns it; `None` when the server has the
/// newest. Read and queued under the ledger's lock: a position replaced meanwhile, by a
/// newer one or by a manual mark, is neither returned nor sent.
pub fn resend(api: Api, chapter: i32) -> Option<(i32, bool)> {
    let mut ledger = ledger();
    let position = ledger.resend(chapter)?;
    let _ = queue().send(Job::Progress {
        api,
        chapter,
        page: position.page,
        read: position.read,
        seq: position.seq,
    });
    Some((position.page, position.read))
}

pub fn track(api: Api, manga: i32) {
    let _ = queue().send(Job::Track { api, manga });
}

/// Marks `chapters` read or unread after the progress queued so far, which would
/// otherwise overwrite it. Blocks until done: call it off the UI thread.
pub fn set_read(api: Api, chapters: Vec<i32>, read: bool) -> Result<(), String> {
    let (done, result) = mpsc::channel();
    {
        let ledger = ledger();
        let before = ledger.next;
        queue()
            .send(Job::SetRead {
                api,
                chapters,
                read,
                before,
                done,
            })
            .map_err(|e| e.to_string())?;
    }
    result.recv().map_err(|e| e.to_string())?
}

/// Queues a flush now; the answer comes on the returned receiver (see [`outcome`]), after
/// the jobs queued before this call, about the positions of `manga` (with `None`, of any
/// manga): `Saved` when the server confirmed all of them; `Failed` when one could not be
/// saved, even if a newer one of another chapter is still queued; `Pending` when none
/// failed but one queued after the flush is not confirmed yet. A newer position of a
/// chapter already queued is sent in place of the older one, so it may be among those
/// confirmed.
pub fn flush(manga: Option<i32>) -> Receiver<Outcome> {
    let (done, rx) = mpsc::channel();
    let _ = queue().send(Job::Flush { manga, done });
    rx
}

/// Waits up to `limit` for the answer of a [`flush`].
pub fn outcome(flushed: &Receiver<Outcome>, limit: Duration) -> Outcome {
    flushed.recv_timeout(limit).unwrap_or(Outcome::TimedOut)
}

/// Waits until the updates queued so far were sent, or `limit` passes; tells whether every
/// position of every manga is saved.
pub fn wait(limit: Duration) -> Outcome {
    outcome(&flush(None), limit)
}

/// Runs the queue; a job that must wait goes back to the end of it, through `back`.
fn work(rx: &Receiver<Job>, back: &Sender<Job>, ledger: &Mutex<Ledger>) {
    while let Ok(first) = rx.recv() {
        let batch = coalesce(std::iter::once(first).chain(rx.try_iter()).collect());
        for job in batch {
            if let Some(job) = run(job, ledger) {
                let _ = back.send(job);
            }
        }
    }
}

/// Keeps one progress update per chapter, the newest, where the first one was. Moving
/// it ahead of a later tracking or flush job only makes that job see newer progress:
/// the newest position of a chapter is the one the reader shows, and the reader never
/// queues one it did not show (see `Reader::save_progress`). It never moves ahead of a
/// manual change of the read state, which it would undo.
fn coalesce(jobs: Vec<Job>) -> Vec<Job> {
    let mut out: Vec<Job> = Vec::with_capacity(jobs.len());
    // Updates before a manual change stay before it.
    let mut barrier = 0;
    for job in jobs {
        if let Job::Progress { chapter, .. } = job {
            let queued = out[barrier..]
                .iter()
                .position(|j| matches!(j, Job::Progress { chapter: c, .. } if *c == chapter));
            if let Some(i) = queued {
                out[barrier + i] = job;
                continue;
            }
        }
        let manual = matches!(job, Job::SetRead { .. });
        out.push(job);
        if manual {
            barrier = out.len();
        }
    }
    out
}

/// Runs a job, or returns it when it must wait for the jobs queued after it. The ledger
/// is locked only to read or update it, never during a request: the UI thread does not
/// wait for the server.
fn run(job: Job, ledger: &Mutex<Ledger>) -> Option<Job> {
    match job {
        Job::Progress {
            api,
            chapter,
            page,
            read,
            seq,
        } => {
            // Replaced by a newer position (whose job comes later) or by a manual mark,
            // which this older one would undo.
            if !lock(ledger).holds(chapter, seq) {
                return None;
            }
            let saved = retry_once(&format!("chapter {chapter} progress"), || {
                api.set_progress(chapter, page, read)
            })
            .is_ok();
            lock(ledger).sent(chapter, seq, saved);
        }
        Job::SetRead {
            api,
            chapters,
            read,
            before,
            done,
        } => {
            let result = api.set_read(&chapters, read);
            if result.is_ok() {
                lock(ledger).marked(&chapters, before);
            }
            let _ = done.send(result);
        }
        Job::Track { api, manga } => {
            let state = lock(ledger).state(Some(manga));
            match state {
                Outcome::Saved => {
                    let _ = retry_once(&format!("tracking of manga {manga}"), || {
                        api.track_progress(manga)
                    });
                }
                // A position of this manga queued after it: tracked after that one.
                Outcome::Pending => return Some(Job::Track { api, manga }),
                Outcome::Failed | Outcome::TimedOut => eprintln!(
                    "traco: the progress of manga {manga} was not sent to the trackers: it could not be saved"
                ),
            }
        }
        Job::Flush { manga, done } => {
            let _ = done.send(lock(ledger).state(manga));
        }
    }
    None
}

fn retry_once(what: &str, mut call: impl FnMut() -> Result<(), String>) -> Result<(), String> {
    if call().is_ok() {
        return Ok(());
    }
    std::thread::sleep(Duration::from_millis(500));
    call().inspect_err(|e| eprintln!("traco: could not save the {what}: {e}"))
}

/// A Suwayomi stand-in for tests, answering as the pinned server does (see `api.rs`).
#[cfg(test)]
pub(crate) mod fake {
    use crate::api::Api;
    use std::collections::{HashMap, HashSet};
    use std::sync::{Arc, Mutex, mpsc};

    /// Pages of a chapter unless `State::pages` says otherwise.
    pub const PAGES: i64 = 100;

    /// Holds the next request about `chapter` whose query has `query` until the test lets
    /// it go: a change before it is made, `fetchChapterPages` with its answer ready (the
    /// chapter as it was when asked).
    pub struct Hold {
        pub query: &'static str,
        pub chapter: i64,
        /// Told when the request arrived and is being held.
        pub arrived: mpsc::Sender<()>,
        /// The request goes on once this receives, or its sender is dropped.
        pub release: mpsc::Receiver<()>,
    }

    #[derive(Default)]
    pub struct State {
        /// Chapter id → (lastPageRead, isRead), as saved. Missing: (0, false).
        pub chapters: HashMap<i64, (i64, bool)>,
        /// Chapter id → number of pages, when not `PAGES`.
        pub pages: HashMap<i64, i64>,
        /// Chapters whose changes the server refuses.
        pub failing: HashSet<i64>,
        /// One line per change or tracking request, in order.
        pub log: Vec<String>,
        pub hold: Option<Hold>,
    }

    impl State {
        pub fn chapter(&self, id: i64) -> (i64, bool) {
            self.chapters.get(&id).copied().unwrap_or((0, false))
        }

        fn page_count(&self, id: i64) -> i64 {
            self.pages.get(&id).copied().unwrap_or(PAGES)
        }

        fn saved(&self, id: i64) -> serde_json::Value {
            let (page, read) = self.chapter(id);
            serde_json::json!({ "id": id, "isRead": read, "lastPageRead": page, "pageCount": self.page_count(id) })
        }
    }

    pub fn server() -> (Api, Arc<Mutex<State>>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let api = Api::new(&format!("http://{}", listener.local_addr().unwrap()));
        let state = Arc::new(Mutex::new(State::default()));
        let shared = state.clone();
        std::thread::spawn(move || {
            for conn in listener.incoming() {
                let Ok(conn) = conn else { return };
                let state = shared.clone();
                std::thread::spawn(move || answer(conn, &state));
            }
        });
        (api, state)
    }

    fn answer(mut conn: std::net::TcpStream, state: &Mutex<State>) {
        use serde_json::json;
        use std::io::{BufRead, BufReader, Read, Write};
        let mut reader = BufReader::new(conn.try_clone().unwrap());
        let mut length = 0;
        loop {
            let mut line = String::new();
            if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                break;
            }
            if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                length = v.trim().parse().unwrap_or(0);
            }
        }
        let mut body = Vec::new();
        let _ = reader.take(length).read_to_end(&mut body);
        let request: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let (query, v) = (
            request["query"].as_str().unwrap_or_default(),
            &request["variables"],
        );
        let ids: Vec<i64> = [&v["id"]]
            .into_iter()
            .chain(v["ids"].as_array().into_iter().flatten())
            .filter_map(|id| id.as_i64())
            .collect();
        let saving = query.contains("updateChapter(");
        let opening = query.contains("fetchChapterPages");
        let hold = {
            let mut s = state.lock().unwrap();
            match &s.hold {
                Some(h) if query.contains(h.query) && ids.contains(&h.chapter) => s.hold.take(),
                _ => None,
            }
        };
        let wait = || {
            if let Some(hold) = &hold {
                let _ = hold.arrived.send(());
                let _ = hold.release.recv();
            }
        };
        if !opening {
            wait();
        }
        let mut s = state.lock().unwrap();
        let refused = !opening && ids.iter().any(|id| s.failing.contains(id));
        let (line, data) = if opening {
            let id = ids[0];
            let pages: Vec<String> = (0..s.page_count(id))
                .map(|p| format!("/page/{id}/{p}"))
                .collect();
            let (page, read) = s.chapter(id);
            (
                None,
                json!({ "fetchChapterPages": { "pages": pages, "chapter": { "lastPageRead": page, "isRead": read } } }),
            )
        } else if query.contains("updateChapters") {
            let read = v["read"].as_bool().unwrap();
            if !refused {
                for &id in &ids {
                    s.chapters.insert(id, (0, read));
                }
            }
            let chapters: Vec<_> = ids.iter().map(|&id| s.saved(id)).collect();
            (
                Some(format!("read {} {}", v["ids"], v["read"])),
                json!({ "updateChapters": { "chapters": chapters } }),
            )
        } else if saving {
            let id = ids[0];
            let page = v["page"].as_i64().unwrap();
            if !refused {
                // The server keeps the page within the chapter.
                let kept = page.min(s.page_count(id)).max(0);
                s.chapters.insert(id, (kept, v["read"].as_bool().unwrap()));
            }
            (
                Some(format!("progress {id}:{page}")),
                json!({ "updateChapter": { "chapter": s.saved(id) } }),
            )
        } else {
            (
                Some(format!("track {}", v["id"])),
                json!({ "trackProgress": { "clientMutationId": null } }),
            )
        };
        if let Some(line) = line {
            s.log.push(if refused {
                format!("{line} refused")
            } else {
                line
            });
        }
        drop(s);
        if opening {
            wait();
        }
        let reply = if refused {
            r#"{"errors":[{"message":"refused"}]}"#.to_owned()
        } else {
            json!({ "data": data }).to_string()
        };
        let _ = write!(
            conn,
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{reply}",
            reply.len()
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn describe(jobs: &[Job]) -> Vec<String> {
        jobs.iter()
            .map(|j| match j {
                Job::Progress { chapter, page, .. } => format!("p{chapter}:{page}"),
                Job::Track { manga, .. } => format!("t{manga}"),
                Job::SetRead { chapters, .. } => format!("r{chapters:?}"),
                Job::Flush { .. } => "flush".into(),
            })
            .collect()
    }

    /// The stand-in of `fake`, refusing the chapters in `failing`.
    fn server(failing: &'static [i32]) -> (Api, Arc<Mutex<fake::State>>) {
        let (api, state) = fake::server();
        state
            .lock()
            .unwrap()
            .failing
            .extend(failing.iter().map(|&c| c as i64));
        (api, state)
    }

    /// Queues a position in `ledger` as `save` does, and returns its job.
    fn progress(ledger: &Mutex<Ledger>, api: &Api, manga: i32, chapter: i32, page: i32) -> Job {
        let seq = lock(ledger).queued(manga, chapter, page, false, None);
        Job::Progress {
            api: api.clone(),
            chapter,
            page,
            read: false,
            seq,
        }
    }

    fn flushed(ledger: &Mutex<Ledger>, manga: Option<i32>) -> Outcome {
        let (done, answer) = mpsc::channel();
        run(Job::Flush { manga, done }, ledger);
        answer.recv().unwrap()
    }

    #[test]
    fn newest_progress_of_each_chapter_wins() {
        let ledger = Mutex::default();
        let api = Api::new("http://127.0.0.1:1");
        let (done, _answer) = mpsc::channel();
        let jobs = vec![
            progress(&ledger, &api, 1, 1, 3),
            progress(&ledger, &api, 1, 2, 1),
            Job::Track {
                api: api.clone(),
                manga: 9,
            },
            progress(&ledger, &api, 1, 1, 5),
            Job::Flush { manga: None, done },
            progress(&ledger, &api, 1, 1, 4),
        ];
        assert_eq!(describe(&coalesce(jobs)), ["p1:4", "p2:1", "t9", "flush"]);
    }

    #[test]
    fn a_manual_change_stays_after_earlier_progress() {
        let ledger = Mutex::default();
        let api = Api::new("http://127.0.0.1:1");
        let (done, _result) = mpsc::channel();
        let jobs = vec![
            progress(&ledger, &api, 1, 1, 3),
            Job::SetRead {
                api: api.clone(),
                chapters: vec![1],
                read: true,
                before: 1,
                done,
            },
            progress(&ledger, &api, 1, 2, 1),
            progress(&ledger, &api, 1, 1, 5),
            progress(&ledger, &api, 1, 1, 6),
        ];
        // The page read after the manual change is sent after it, and only the newest.
        assert_eq!(describe(&coalesce(jobs)), ["p1:3", "r[1]", "p2:1", "p1:6"]);
    }

    /// Closing the reader asks about its manga, then quitting asks
    /// about everything; the first answer must not clear the failure for the second.
    #[test]
    fn a_failure_is_reported_to_every_later_flush() {
        let ledger = Mutex::default();
        let (api, _log) = server(&[10]);
        run(progress(&ledger, &api, 1, 10, 30), &ledger);
        assert_eq!(
            flushed(&ledger, Some(1)),
            Outcome::Failed,
            "the reader's close learns of it"
        );
        assert_eq!(
            flushed(&ledger, None),
            Outcome::Failed,
            "and so does quitting, after it"
        );
        assert_eq!(
            flushed(&ledger, None),
            Outcome::Failed,
            "and any later flush"
        );
        assert_eq!(
            flushed(&ledger, Some(2)),
            Outcome::Saved,
            "another manga has nothing unsaved"
        );
        assert_eq!(
            lock(&ledger).positions.get(&10).map(|p| (p.page, p.failed)),
            Some((30, true)),
            "the position is kept"
        );
    }

    #[test]
    fn a_newer_save_of_the_chapter_clears_its_failure() {
        let ledger = Mutex::default();
        let (refusing, _) = server(&[10]);
        let (accepting, log) = server(&[]);
        run(progress(&ledger, &refusing, 1, 10, 30), &ledger);
        run(progress(&ledger, &accepting, 1, 10, 31), &ledger);
        assert_eq!(flushed(&ledger, None), Outcome::Saved);
        assert!(lock(&ledger).positions.is_empty());
        assert_eq!(log.lock().unwrap().log, ["progress 10:31"]);
    }

    #[test]
    fn a_failure_in_one_manga_does_not_stop_tracking_another() {
        let ledger = Mutex::default();
        let (api, log) = server(&[10]);
        run(progress(&ledger, &api, 1, 10, 30), &ledger);
        run(
            Job::Track {
                api: api.clone(),
                manga: 2,
            },
            &ledger,
        );
        run(
            Job::Track {
                api: api.clone(),
                manga: 1,
            },
            &ledger,
        );
        // Each refused request is tried twice; the trackers of manga 1 are not asked.
        assert_eq!(
            log.lock().unwrap().log,
            [
                "progress 10:30 refused",
                "progress 10:30 refused",
                "track 2"
            ]
        );
    }

    #[test]
    fn a_manual_mark_replaces_only_older_positions() {
        let ledger = Mutex::default();
        let (refusing, _) = server(&[10, 11]);
        let (accepting, _) = server(&[]);
        run(progress(&ledger, &refusing, 1, 10, 30), &ledger);
        let before = lock(&ledger).next;
        // Queued after the mark: it stays, the mark does not cover it.
        let later = progress(&ledger, &refusing, 1, 11, 4);
        let (done, result) = mpsc::channel();
        run(
            Job::SetRead {
                api: accepting.clone(),
                chapters: vec![10, 11],
                read: true,
                before,
                done,
            },
            &ledger,
        );
        assert_eq!(result.recv().unwrap(), Ok(()));
        assert!(
            !lock(&ledger).positions.contains_key(&10),
            "the failed page 30 is replaced by the mark"
        );
        assert!(lock(&ledger).positions.contains_key(&11));
        run(later, &ledger);
        assert_eq!(
            flushed(&ledger, Some(1)),
            Outcome::Failed,
            "page 4 of chapter 11 failed after the mark"
        );
    }

    #[test]
    fn an_older_answer_does_not_settle_a_newer_position() {
        let mut ledger = Ledger::default();
        let first = ledger.queued(1, 10, 30, false, None);
        let second = ledger.queued(1, 10, 31, false, None);
        ledger.sent(10, first, true);
        ledger.sent(10, first, false);
        assert_eq!(
            ledger.positions.get(&10),
            Some(&Position {
                manga: 1,
                page: 31,
                read: false,
                seq: second,
                failed: false,
                marks: None,
            })
        );
        ledger.sent(10, second, true);
        assert!(ledger.positions.is_empty());
    }

    /// A flush answers after everything queued before it, and when
    /// a newer position of a chapter takes the place of an older one, the answer is
    /// about the newer one, the one the server ends up with.
    #[test]
    fn a_flush_answers_for_the_newest_position() {
        let ledger = Mutex::default();
        let (api, log) = server(&[]);
        let (refusing, _) = server(&[10]);
        let (done, answer) = mpsc::channel();
        let jobs = coalesce(vec![
            progress(&ledger, &refusing, 1, 10, 3),
            Job::Flush { manga: None, done },
            progress(&ledger, &api, 1, 10, 5),
        ]);
        for job in jobs {
            run(job, &ledger);
        }
        assert_eq!(
            answer.recv().unwrap(),
            Outcome::Saved,
            "page 5 was saved, and page 3 never sent"
        );
        assert_eq!(log.lock().unwrap().log, ["progress 10:5"]);
        assert!(lock(&ledger).positions.is_empty());
    }

    /// Trackers get the progress after the server has it, never an
    /// older page than the server's.
    #[test]
    fn trackers_are_asked_after_the_newest_position() {
        let ledger = Mutex::default();
        let (api, log) = server(&[]);
        let jobs = coalesce(vec![
            progress(&ledger, &api, 1, 10, 3),
            Job::Track {
                api: api.clone(),
                manga: 1,
            },
            progress(&ledger, &api, 1, 10, 5),
        ]);
        for job in jobs {
            run(job, &ledger);
        }
        assert_eq!(log.lock().unwrap().log, ["progress 10:5", "track 1"]);
    }

    /// Page 10 failed; the chapter was marked read by hand, and the
    /// mark is still queued when the reader sends page 10 again (its wait timed out). The
    /// mark replaces it: page 10 is not sent after it.
    #[test]
    fn a_manual_mark_queued_before_a_resend_wins() {
        let ledger = Mutex::default();
        let (api, log) = server(&[]);
        let seq = lock(&ledger).queued(1, 10, 10, false, None);
        lock(&ledger).sent(10, seq, false);
        let (done, result) = mpsc::channel();
        let mark = Job::SetRead {
            api: api.clone(),
            chapters: vec![10],
            read: true,
            before: lock(&ledger).next,
            done,
        };
        let again = lock(&ledger).resend(10).unwrap();
        assert_eq!((again.page, again.read, again.seq), (10, false, seq));
        run(mark, &ledger);
        assert_eq!(result.recv().unwrap(), Ok(()));
        run(
            Job::Progress {
                api: api.clone(),
                chapter: 10,
                page: again.page,
                read: again.read,
                seq: again.seq,
            },
            &ledger,
        );
        assert_eq!(log.lock().unwrap().log, ["read [10] true"]);
        assert_eq!(log.lock().unwrap().chapter(10), (0, true));
        assert_eq!(flushed(&ledger, Some(1)), Outcome::Saved);
    }

    /// Two batches, the first one's request held while the second
    /// one is queued. Page 1 fails after page 2 was queued: the flush asked after page 1
    /// must not say "saved", and the trackers wait for what the server ends up with.
    #[test]
    fn a_position_still_queued_is_not_taken_as_saved() {
        let (api, state) = server(&[10]);
        let (arrived, held) = mpsc::channel();
        let (release, go) = mpsc::channel();
        state.lock().unwrap().hold = Some(fake::Hold {
            query: "updateChapter(",
            chapter: 10,
            arrived,
            release: go,
        });
        let ledger: &'static Mutex<Ledger> = Box::leak(Box::default());
        let (tx, rx) = mpsc::channel();
        let back = tx.clone();
        std::thread::spawn(move || work(&rx, &back, ledger));
        let (done, first_flush) = mpsc::channel();
        tx.send(progress(ledger, &api, 1, 10, 1)).unwrap();
        // The first batch is running, its request held.
        held.recv_timeout(Duration::from_secs(10)).unwrap();
        tx.send(Job::Flush {
            manga: Some(1),
            done,
        })
        .unwrap();
        tx.send(Job::Track {
            api: api.clone(),
            manga: 1,
        })
        .unwrap();
        tx.send(progress(ledger, &api, 1, 10, 2)).unwrap();
        release.send(()).unwrap();
        assert_eq!(
            outcome(&first_flush, Duration::from_secs(10)),
            Outcome::Pending,
            "page 1 failed and page 2 was not sent yet"
        );
        let (done, later) = mpsc::channel();
        tx.send(Job::Flush {
            manga: Some(1),
            done,
        })
        .unwrap();
        assert_eq!(outcome(&later, Duration::from_secs(10)), Outcome::Failed);
        assert_eq!(
            state.lock().unwrap().log,
            [
                "progress 10:1 refused",
                "progress 10:1 refused",
                "progress 10:2 refused",
                "progress 10:2 refused"
            ],
            "the trackers were not asked with the server still at the old position"
        );
        // The server answers again: the next position is saved, and the trackers asked.
        state.lock().unwrap().failing.clear();
        tx.send(progress(ledger, &api, 1, 10, 3)).unwrap();
        tx.send(Job::Track {
            api: api.clone(),
            manga: 1,
        })
        .unwrap();
        let (done, last) = mpsc::channel();
        tx.send(Job::Flush {
            manga: Some(1),
            done,
        })
        .unwrap();
        assert_eq!(outcome(&last, Duration::from_secs(10)), Outcome::Saved);
        let log = state.lock().unwrap().log.clone();
        assert_eq!(log[4..], ["progress 10:3", "track 1"]);
    }

    /// Page 1 fails with page 2 queued behind the trackers' job; page 2
    /// is saved, and that same job, put off, reaches the trackers after it.
    #[test]
    fn trackers_put_off_are_asked_once_the_next_position_is_saved() {
        let (refusing, state) = server(&[10]);
        let (accepting, log) = server(&[]);
        let (arrived, held) = mpsc::channel();
        let (release, go) = mpsc::channel();
        state.lock().unwrap().hold = Some(fake::Hold {
            query: "updateChapter(",
            chapter: 10,
            arrived,
            release: go,
        });
        let ledger: &'static Mutex<Ledger> = Box::leak(Box::default());
        let (tx, rx) = mpsc::channel();
        let back = tx.clone();
        std::thread::spawn(move || work(&rx, &back, ledger));
        tx.send(progress(ledger, &refusing, 1, 10, 1)).unwrap();
        held.recv_timeout(Duration::from_secs(10)).unwrap();
        tx.send(Job::Track {
            api: accepting.clone(),
            manga: 1,
        })
        .unwrap();
        tx.send(progress(ledger, &accepting, 1, 10, 2)).unwrap();
        release.send(()).unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while log.lock().unwrap().log.len() < 2 && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(log.lock().unwrap().log, ["progress 10:2", "track 1"]);
    }

    /// A position that depends on the marks known when its chapter opened is
    /// dropped once a mark was saved, and only then.
    #[test]
    fn a_position_out_of_date_by_a_mark_is_dropped() {
        let mut ledger = Ledger::default();
        let opened = ledger.marks(10);
        let seq = ledger.queued(1, 10, 19, true, Some(opened));
        assert!(ledger.holds(10, seq), "no mark saved");
        // The mark was queued before this position (`before` is older than it).
        ledger.marked(&[10], seq - 1);
        assert!(!ledger.holds(10, seq));
        assert_eq!(
            ledger.state(Some(1)),
            Outcome::Saved,
            "nothing left to save"
        );
        // What the reader does after the mark, and a chapter opened after it, are sent.
        let seq = ledger.queued(1, 10, 18, true, None);
        assert!(ledger.holds(10, seq));
        let opened = ledger.marks(10);
        let seq = ledger.queued(1, 10, 19, true, Some(opened));
        assert!(ledger.holds(10, seq));
    }

    /// The shared queue, as the app uses it. Chapters and manga numbered apart from
    /// other tests, which share the same ledger.
    #[test]
    fn a_position_not_saved_is_sent_again() {
        let (refusing, _) = server(&[901]);
        let (accepting, log) = server(&[]);
        assert_eq!(resend(accepting.clone(), 901), None, "nothing kept");
        save(refusing, 900, 901, 30, true, None);
        let flushed = || outcome(&flush(Some(900)), Duration::from_secs(10));
        assert_eq!(flushed(), Outcome::Failed);
        assert_eq!(flushed(), Outcome::Failed, "asked twice");
        assert_eq!(
            resend(accepting.clone(), 901),
            Some((30, true)),
            "the position as it was saved"
        );
        assert_eq!(flushed(), Outcome::Saved);
        assert_eq!(log.lock().unwrap().log, ["progress 901:30"]);
        assert_eq!(resend(accepting.clone(), 901), None, "saved: nothing kept");
        assert!(set_read(accepting, vec![901], true).is_ok());
        let (_tx, never) = mpsc::channel();
        assert_eq!(
            outcome(&never, Duration::from_millis(10)),
            Outcome::TimedOut
        );
    }
}
