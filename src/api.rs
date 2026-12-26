//! Client for the Suwayomi-Server GraphQL API.

use std::time::{Duration, Instant};

use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use crate::i18n::{t, tr};

#[derive(Clone)]
pub struct Api {
    base: String,
    agent: ureq::Agent,
}

#[derive(Deserialize)]
struct Nodes<T> {
    nodes: Vec<T>,
}

#[derive(Deserialize)]
struct IdOnly {
    id: i32,
}

#[derive(Deserialize)]
struct SourceName {
    #[serde(rename = "displayName")]
    display_name: String,
}

#[derive(Deserialize, Clone, Debug)]
pub struct Category {
    pub id: i32,
    pub name: String,
    pub order: i32,
    pub default: bool,
}

#[derive(Clone, Debug)]
pub struct LibraryManga {
    pub id: i32,
    pub title: String,
    pub thumbnail: Option<String>,
    pub unread: i32,
    pub downloaded: i32,
    pub categories: Vec<i32>,
    pub source: String,
}

pub struct Library {
    pub categories: Vec<Category>,
    pub mangas: Vec<LibraryManga>,
}

#[derive(Clone, Debug)]
pub struct MangaDetails {
    pub id: i32,
    pub title: String,
    pub author: Option<String>,
    pub artist: Option<String>,
    pub description: Option<String>,
    pub genres: Vec<String>,
    pub status: String,
    pub url: Option<String>,
    pub in_library: bool,
    pub source: String,
    pub thumbnail: Option<String>,
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Chapter {
    pub id: i32,
    pub name: String,
    pub source_order: i32,
    upload_date: String,
    pub scanlator: Option<String>,
    pub is_read: bool,
    pub is_bookmarked: bool,
    pub is_downloaded: bool,
    pub last_page_read: i32,
}

impl Chapter {
    /// Publication date in milliseconds since the Unix epoch (0 if unknown).
    pub fn upload_ms(&self) -> i64 {
        self.upload_date.parse().unwrap_or(0)
    }
}

fn cover_path(id: i32, thumbnail: &Option<String>) -> String {
    thumbnail
        .clone()
        .unwrap_or_else(|| format!("/api/v1/manga/{id}/thumbnail"))
}

impl LibraryManga {
    pub fn cover_path(&self) -> String {
        cover_path(self.id, &self.thumbnail)
    }
}

impl MangaDetails {
    pub fn cover_path(&self) -> String {
        cover_path(self.id, &self.thumbnail)
    }
}

pub const LOCAL_SOURCE_ID: &str = "0";

/// Images slower than this come from a stuck source; better to give up and
/// free the worker than to hold up the queue.
const IMAGE_TIMEOUT: Duration = Duration::from_secs(25);

/// Overall deadline for querying one manga in the search results. A manga
/// stuck at its source must not hold up filtering and sorting of the others.
const INFO_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Source {
    pub id: String,
    pub lang: String,
    pub display_name: String,
    pub icon_url: Option<String>,
    pub is_nsfw: bool,
    pub supports_latest: bool,
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct SourceManga {
    pub id: i32,
    pub title: String,
    pub thumbnail_url: Option<String>,
    /// Source name, filled in by the client for the card tooltip.
    #[serde(skip)]
    pub source: String,
    /// Extra line on the card (e.g. "120 chapters"), filled in by the client.
    #[serde(skip)]
    pub caption: Option<String>,
}

/// What the global search queries for each result (see `Api::manga_info`).
#[derive(Clone, Copy, Debug, Default)]
pub struct MangaInfo {
    pub stats: ChapterStats,
    /// Adult content, judging by the genres.
    pub adult: bool,
}

/// Summary of a manga's chapters, to display and sort search results.
#[derive(Clone, Copy, Debug, Default)]
pub struct ChapterStats {
    pub count: usize,
    /// Publication dates (ms since the epoch) of the oldest and the newest
    /// chapter; `None` when the source does not provide dates.
    pub first_upload: Option<i64>,
    pub last_upload: Option<i64>,
}

impl SourceManga {
    pub fn cover_path(&self) -> String {
        cover_path(self.id, &self.thumbnail_url)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum BrowseKind {
    Popular,
    Latest,
    Search(String),
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Extension {
    pub pkg_name: String,
    pub name: String,
    pub lang: String,
    pub version_name: String,
    pub icon_url: Option<String>,
    pub is_installed: bool,
    pub has_update: bool,
    pub is_obsolete: bool,
    pub is_nsfw: bool,
}

#[derive(Clone, Copy, Debug)]
pub enum ExtensionAction {
    Install,
    Update,
    Uninstall,
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct ExtensionStore {
    pub index_url: String,
    pub name: Option<String>,
}

#[derive(Deserialize, Clone, Copy, Debug)]
#[serde(rename_all = "camelCase")]
pub struct UpdateJobs {
    pub is_running: bool,
    pub finished_jobs: i32,
    pub total_jobs: i32,
    /// Manga skipped by the server's update filters.
    pub skipped_mangas_count: i32,
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct ServerSettings {
    pub exclude_unread_chapters: bool,
    pub exclude_not_started: bool,
    pub exclude_completed: bool,
    /// Hours between automatic updates; 0 turns them off.
    pub global_update_interval: f64,
    pub update_mangas: bool,
    pub auto_download_new_chapters: bool,
    pub download_as_cbz: bool,
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct RestoreStatus {
    /// IDLE, SUCCESS, FAILURE or RESTORING_*.
    pub state: String,
    pub total_manga: i32,
    pub manga_progress: i32,
}

#[derive(Deserialize, Clone, Debug)]
pub struct TrackStatus {
    pub name: String,
    pub value: i32,
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Tracker {
    pub id: i32,
    pub name: String,
    pub icon: Option<String>,
    pub is_logged_in: bool,
    /// `None` for trackers that use a username and password (Kitsu, MangaUpdates).
    pub auth_url: Option<String>,
    pub scores: Vec<String>,
    pub statuses: Vec<TrackStatus>,
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct TrackRecord {
    pub id: i32,
    pub tracker_id: i32,
    pub title: String,
    pub status: i32,
    pub last_chapter_read: f64,
    pub total_chapters: i32,
    pub display_score: String,
    pub remote_url: Option<String>,
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct TrackSearch {
    pub remote_id: String,
    pub title: String,
    pub cover_url: Option<String>,
    pub publishing_type: Option<String>,
    pub start_date: Option<String>,
    pub total_chapters: i32,
}

/// Chapters fetched within this time after being added to the library are the initial batch.
const NEW_CHAPTER_MARGIN_S: i64 = 300;

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct MangaRef {
    pub id: i32,
    pub title: String,
    pub thumbnail_url: Option<String>,
    #[serde(default)]
    in_library_at: Option<String>,
}

impl MangaRef {
    pub fn cover_path(&self) -> String {
        cover_path(self.id, &self.thumbnail_url)
    }

    fn in_library_at(&self) -> i64 {
        self.in_library_at
            .as_deref()
            .and_then(|s| s.parse().ok())
            .unwrap_or(0)
    }
}

/// Chapter with the manga it belongs to (updates and history).
#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct MangaChapter {
    #[serde(flatten)]
    pub chapter: Chapter,
    fetched_at: String,
    last_read_at: String,
    pub manga: MangaRef,
}

impl MangaChapter {
    /// Seconds since the Unix epoch.
    pub fn fetched_at(&self) -> i64 {
        self.fetched_at.parse().unwrap_or(0)
    }

    /// Seconds since the Unix epoch.
    pub fn last_read_at(&self) -> i64 {
        self.last_read_at.parse().unwrap_or(0)
    }
}

#[derive(Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum DownloadState {
    Queued,
    Downloading,
    Finished,
    Error,
}

#[derive(Deserialize, Clone, Debug)]
pub struct ChapterRef {
    pub id: i32,
    pub name: String,
}

#[derive(Deserialize, Clone, Debug)]
pub struct Download {
    pub progress: f64,
    pub state: DownloadState,
    pub tries: i32,
    pub chapter: ChapterRef,
    pub manga: MangaRef,
}

#[derive(Deserialize, Clone, Debug)]
pub struct DownloadStatus {
    /// "STARTED" or "STOPPED".
    state: String,
    pub queue: Vec<Download>,
}

impl DownloadStatus {
    pub fn running(&self) -> bool {
        self.state == "STARTED"
    }
}

const CHAPTER_FIELDS: &str =
    "id name sourceOrder uploadDate scanlator isRead isBookmarked isDownloaded lastPageRead";

fn first_line(message: &str) -> String {
    message.lines().next().unwrap_or(message).to_owned()
}

/// Why a restore did not start, as far as the app knows.
#[derive(Debug, PartialEq, Eq)]
pub enum RestoreError {
    /// The server refused it: it did not start.
    Refused(String),
    /// Sent, and no valid answer came back: it may have started.
    Unconfirmed(String),
}

impl RestoreError {
    pub fn message(&self) -> &str {
        match self {
            RestoreError::Refused(e) | RestoreError::Unconfirmed(e) => e,
        }
    }
}

/// The `data` of a GraphQL response, or the error it reports. A response that is not
/// a GraphQL envelope, or that has no data, is an error, never an empty success.
fn data_of<T: DeserializeOwned>(resp: Value) -> Result<T, String> {
    let Value::Object(mut resp) = resp else {
        return Err(t("The server sent an invalid response").into());
    };
    match resp.get("errors") {
        None | Some(Value::Null) => {}
        Some(Value::Array(errors)) if errors.is_empty() => {}
        Some(errors) => {
            let message = errors
                .get(0)
                .and_then(|e| e.get("message"))
                .and_then(Value::as_str);
            return Err(describe_error(message.unwrap_or(t("unknown error"))));
        }
    }
    match resp.remove("data") {
        Some(Value::Null) | None => Err(t("The server sent an invalid response").into()),
        Some(data) => serde_json::from_value(data)
            .map_err(|e| tr!("The server sent an invalid response: {e}", e)),
    }
}

/// The result a mutation answers with, under its name in `data`. GraphQL lets it be
/// `null` (a mutation that failed sends it with an error, which `data_of` already turns
/// into one), and a server outside its schema may leave it out: neither confirms the
/// change, so neither counts as done.
fn payload_of(mut data: Value, name: &str) -> Result<Value, String> {
    match data.get_mut(name).map(Value::take) {
        Some(payload @ Value::Object(_)) => Ok(payload),
        _ => Err(tr!(
            "The server sent an invalid response: {e}",
            e = format!("no {name}")
        )),
    }
}

/// A field of a mutation's result, with the type the client relies on.
fn field_of<T: DeserializeOwned>(mut payload: Value, name: &str) -> Result<T, String> {
    match payload.get_mut(name).map(Value::take) {
        None | Some(Value::Null) => Err(tr!(
            "The server sent an invalid response: {e}",
            e = format!("no {name}")
        )),
        Some(value) => serde_json::from_value(value)
            .map_err(|e| tr!("The server sent an invalid response: {e}", e)),
    }
}

/// Page (from 0) and whether the chapter is read.
pub type ReadingPosition = (i32, bool);

/// A chapter as the server answers after changing it.
#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
struct SavedChapter {
    id: i32,
    is_read: bool,
    last_page_read: i32,
    page_count: i32,
}

fn not_saved(chapter_id: i32) -> String {
    tr!("The server did not save chapter {id}", id = chapter_id)
}

/// Whether the server's chapter is the one asked for, in the state asked for. Suwayomi
/// keeps the page within the chapter, as `max(0, min(page, pageCount))`, the rule of
/// Suwayomi-Server v2.4.2373 (`ChapterMutation.updateChapters`); a server that stores
/// the page as sent is just as right.
fn check_saved(saved: &SavedChapter, chapter_id: i32, page: i32, read: bool) -> Result<(), String> {
    let kept = page.min(saved.page_count).max(0);
    if saved.id == chapter_id
        && saved.is_read == read
        && (saved.last_page_read == page || saved.last_page_read == kept)
    {
        Ok(())
    } else {
        Err(not_saved(chapter_id))
    }
}

impl Api {
    pub fn new(base: &str) -> Self {
        let agent = ureq::Agent::config_builder()
            .timeout_connect(Some(Duration::from_secs(3)))
            .timeout_global(Some(Duration::from_secs(90)))
            // A server reached over HTTPS cannot redirect to plain HTTP.
            .https_only(
                base.trim_start()
                    .to_ascii_lowercase()
                    .starts_with("https://"),
            )
            .build()
            .into();
        Self {
            base: base.trim_end_matches('/').to_owned(),
            agent,
        }
    }

    fn gql<T: DeserializeOwned>(&self, query: &str, variables: Value) -> Result<T, String> {
        self.gql_until(query, variables, None)
    }

    /// `gql` that gives up at `deadline`, if there is one.
    fn gql_until<T: DeserializeOwned>(
        &self,
        query: &str,
        variables: Value,
        deadline: Option<Instant>,
    ) -> Result<T, String> {
        let mut request = self.agent.post(format!("{}/api/graphql", self.base));
        if let Some(deadline) = deadline {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(t("Timed out").into());
            }
            request = request.config().timeout_global(Some(left)).build();
        }
        let resp: Value = request
            .send_json(json!({ "query": query, "variables": variables }))
            .map_err(|e| e.to_string())?
            .body_mut()
            .read_json()
            .map_err(|e| e.to_string())?;
        data_of(resp)
    }

    /// Runs the mutation `name` and returns its result, which must be there.
    fn mutate(&self, name: &str, query: &str, variables: Value) -> Result<Value, String> {
        payload_of(self.gql(query, variables)?, name)
    }

    /// Whether a Suwayomi server answers: one that says its version.
    pub fn ping(&self) -> bool {
        self.gql::<Value>("{ aboutServer { version } }", json!({}))
            .is_ok_and(|data| data["aboutServer"]["version"].is_string())
    }

    pub fn library(&self) -> Result<Library, String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct RawManga {
            id: i32,
            title: String,
            thumbnail_url: Option<String>,
            unread_count: i32,
            download_count: i32,
            categories: Nodes<IdOnly>,
            source: Option<SourceName>,
        }
        #[derive(Deserialize)]
        struct Data {
            categories: Nodes<Category>,
            mangas: Nodes<RawManga>,
        }

        let data: Data = self.gql(
            "{
                categories { nodes { id name order default } }
                mangas(condition: { inLibrary: true }) {
                    nodes {
                        id title thumbnailUrl unreadCount downloadCount
                        categories { nodes { id } }
                        source { displayName }
                    }
                }
            }",
            json!({}),
        )?;

        let mut categories = data.categories.nodes;
        categories.sort_by_key(|c| c.order);
        let mut mangas: Vec<LibraryManga> = data
            .mangas
            .nodes
            .into_iter()
            .map(|m| LibraryManga {
                id: m.id,
                title: m.title,
                thumbnail: m.thumbnail_url,
                unread: m.unread_count,
                downloaded: m.download_count,
                categories: m.categories.nodes.into_iter().map(|c| c.id).collect(),
                source: m.source.map(|s| s.display_name).unwrap_or_default(),
            })
            .collect();
        mangas.sort_by_cached_key(|m| m.title.to_lowercase());
        Ok(Library { categories, mangas })
    }

    /// Triggers the library update on the server (fetches new chapters). Returns whether
    /// the server says, in its answer, that the update is running.
    pub fn update_library(&self) -> Result<bool, String> {
        let payload = self.mutate(
            "updateLibrary",
            "mutation { updateLibrary(input: {}) { updateStatus { jobsInfo { isRunning } } } }",
            json!({}),
        )?;
        // Without `isRunning` the update is not known to run: the screen then says it could
        // not confirm it, never that it finished.
        Ok(payload["updateStatus"]["jobsInfo"]["isRunning"]
            .as_bool()
            .unwrap_or(false))
    }

    /// Manga details and chapters in ascending order (oldest to newest).
    /// With `refresh`, fetches everything from the source before reading the database.
    pub fn manga(&self, id: i32, refresh: bool) -> Result<(MangaDetails, Vec<Chapter>), String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct RawManga {
            id: i32,
            title: String,
            author: Option<String>,
            artist: Option<String>,
            description: Option<String>,
            genre: Vec<String>,
            status: String,
            real_url: Option<String>,
            in_library: bool,
            thumbnail_url: Option<String>,
            source: Option<SourceName>,
        }
        #[derive(Deserialize)]
        struct Data {
            manga: RawManga,
            chapters: Nodes<Chapter>,
        }

        if refresh {
            self.mutate(
                "fetchMangaAndChapters",
                "mutation($id: Int!) {
                    fetchMangaAndChapters(input: { id: $id, fetchManga: true, fetchChapters: true }) {
                        clientMutationId
                    }
                }",
                json!({ "id": id }),
            )?;
        }
        let query = format!(
            "query($id: Int!) {{
                manga(id: $id) {{
                    id title author artist description genre status realUrl inLibrary thumbnailUrl
                    source {{ displayName }}
                }}
                chapters(condition: {{ mangaId: $id }}, orderBy: SOURCE_ORDER, orderByType: ASC) {{
                    nodes {{ {CHAPTER_FIELDS} }}
                }}
            }}"
        );
        let data: Data = self.gql(&query, json!({ "id": id }))?;
        let m = data.manga;
        let details = MangaDetails {
            id: m.id,
            title: m.title,
            author: m.author.filter(|s| !s.is_empty()),
            artist: m.artist.filter(|s| !s.is_empty()),
            description: m.description.filter(|s| !s.is_empty()),
            genres: m.genre,
            status: m.status,
            url: m.real_url,
            in_library: m.in_library,
            source: m.source.map(|s| s.display_name).unwrap_or_default(),
            thumbnail: m.thumbnail_url,
        };
        Ok((details, data.chapters.nodes))
    }

    /// Everything the search results need about a manga, in a single query:
    /// chapters (total and dates) and genres. Uses what the server already has;
    /// only goes to the source's site, in a single call, for what is missing.
    /// Gives up after `INFO_TIMEOUT`.
    pub fn manga_info(&self, manga_id: i32) -> Result<MangaInfo, String> {
        let deadline = Some(Instant::now() + INFO_TIMEOUT);
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Upload {
            upload_date: String,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct SourceFlags {
            is_nsfw: bool,
        }
        #[derive(Deserialize)]
        struct Manga {
            genre: Vec<String>,
            description: Option<String>,
            initialized: bool,
            source: Option<SourceFlags>,
        }
        #[derive(Deserialize)]
        struct Data {
            manga: Manga,
            chapters: Nodes<Upload>,
        }
        let query = "query($id: Int!) {
            manga(id: $id) { genre description initialized source { isNsfw } }
            chapters(condition: { mangaId: $id }) { nodes { uploadDate } }
        }";
        let mut data: Data = self.gql_until(query, json!({ "id": manga_id }), deadline)?;
        // Sources without genres sometimes return [""]: treat it as "no genres".
        let has_genres = data.manga.genre.iter().any(|g| !g.trim().is_empty());
        let fetch_manga = !data.manga.initialized && !has_genres;
        let fetch_chapters = data.chapters.nodes.is_empty();
        if fetch_manga || fetch_chapters {
            let fetched = self.gql_until::<Value>(
                "mutation($id: Int!, $m: Boolean!, $c: Boolean!) {
                    fetchMangaAndChapters(input: { id: $id, fetchManga: $m, fetchChapters: $c }) { clientMutationId }
                }",
                json!({ "id": manga_id, "m": fetch_manga, "c": fetch_chapters }),
                deadline,
            )?;
            payload_of(fetched, "fetchMangaAndChapters")?;
            data = self.gql_until(query, json!({ "id": manga_id }), deadline)?;
        }
        let uploads = &data.chapters.nodes;
        let dates: Vec<i64> = uploads
            .iter()
            .filter_map(|u| u.upload_date.parse().ok())
            .filter(|&d| d > 0)
            .collect();
        Ok(MangaInfo {
            stats: ChapterStats {
                count: uploads.len(),
                first_upload: dates.iter().copied().min(),
                last_upload: dates.iter().copied().max(),
            },
            adult: is_adult(
                &data.manga.genre,
                data.manga.description.as_deref().unwrap_or_default(),
                data.manga.source.is_some_and(|s| s.is_nsfw),
            ),
        })
    }

    pub fn set_in_library(&self, manga_id: i32, in_library: bool) -> Result<(), String> {
        self.mutate(
            "updateManga",
            "mutation($id: Int!, $v: Boolean!) {
                updateManga(input: { id: $id, patch: { inLibrary: $v } }) { clientMutationId }
            }",
            json!({ "id": manga_id, "v": in_library }),
        )
        .map(|_| ())
    }

    /// URLs (relative to the server) of the chapter's pages, fetched from the source if
    /// needed, and the chapter's reading position as the server has it now (`None` if
    /// the server does not say).
    pub fn pages(&self, chapter_id: i32) -> Result<(Vec<String>, Option<ReadingPosition>), String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Position {
            last_page_read: i32,
            is_read: bool,
        }
        #[derive(Deserialize)]
        struct Payload {
            pages: Vec<String>,
            #[serde(default)]
            chapter: Option<Position>,
        }
        #[derive(Deserialize)]
        struct Data {
            #[serde(rename = "fetchChapterPages")]
            fetch: Payload,
        }
        let data: Data = self.gql(
            "mutation($id: Int!) { fetchChapterPages(input: { chapterId: $id }) { pages chapter { lastPageRead isRead } } }",
            json!({ "id": chapter_id }),
        )?;
        Ok((
            data.fetch.pages,
            data.fetch.chapter.map(|c| (c.last_page_read, c.is_read)),
        ))
    }

    /// Saves the reading position. Done only once the server answers with the chapter as
    /// it now is, and that is what was asked: an answer without it confirms nothing.
    pub fn set_progress(&self, chapter_id: i32, last_page: i32, read: bool) -> Result<(), String> {
        let payload = self.mutate(
            "updateChapter",
            "mutation($id: Int!, $page: Int!, $read: Boolean!) {
                updateChapter(input: { id: $id, patch: { lastPageRead: $page, isRead: $read } }) {
                    chapter { id isRead lastPageRead pageCount }
                }
            }",
            json!({ "id": chapter_id, "page": last_page, "read": read }),
        )?;
        let saved: SavedChapter = field_of(payload, "chapter")?;
        check_saved(&saved, chapter_id, last_page, read)
    }

    /// Marks chapters as read or unread, from their first page. Done only once the server
    /// answers with every one of them in that state.
    pub fn set_read(&self, chapter_ids: &[i32], read: bool) -> Result<(), String> {
        let payload = self.mutate(
            "updateChapters",
            "mutation($ids: [Int!]!, $read: Boolean!) {
                updateChapters(input: { ids: $ids, patch: { isRead: $read, lastPageRead: 0 } }) {
                    chapters { id isRead lastPageRead pageCount }
                }
            }",
            json!({ "ids": chapter_ids, "read": read }),
        )?;
        let saved: Vec<SavedChapter> = field_of(payload, "chapters")?;
        for &id in chapter_ids {
            let chapter = saved
                .iter()
                .find(|c| c.id == id)
                .ok_or_else(|| not_saved(id))?;
            check_saved(chapter, id, 0, read)?;
        }
        Ok(())
    }

    pub fn sources(&self) -> Result<Vec<Source>, String> {
        #[derive(Deserialize)]
        struct Data {
            sources: Nodes<Source>,
        }
        let data: Data = self.gql(
            "{ sources { nodes { id lang displayName iconUrl isNsfw supportsLatest } } }",
            json!({}),
        )?;
        let mut sources = data.sources.nodes;
        for s in sources.iter_mut().filter(|s| s.id == LOCAL_SOURCE_ID) {
            s.display_name = t("Local source").to_owned();
        }
        sources.sort_by_cached_key(|s| (s.id != LOCAL_SOURCE_ID, s.display_name.to_lowercase()));
        Ok(sources)
    }

    /// One page of results from a source. Returns the manga and whether there is a next page.
    pub fn browse(
        &self,
        source_id: &str,
        kind: &BrowseKind,
        page: i32,
    ) -> Result<(Vec<SourceManga>, bool), String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Payload {
            mangas: Vec<SourceManga>,
            has_next_page: bool,
        }
        #[derive(Deserialize)]
        struct Data {
            #[serde(rename = "fetchSourceManga")]
            fetch: Payload,
        }
        let (kind_name, query) = match kind {
            BrowseKind::Popular => ("POPULAR", None),
            BrowseKind::Latest => ("LATEST", None),
            BrowseKind::Search(q) => ("SEARCH", Some(q.as_str())),
        };
        let data: Data = self.gql(
            "mutation($source: LongString!, $type: FetchSourceMangaType!, $page: Int!, $query: String) {
                fetchSourceManga(input: { source: $source, type: $type, page: $page, query: $query }) {
                    hasNextPage
                    mangas { id title thumbnailUrl inLibrary }
                }
            }",
            json!({ "source": source_id, "type": kind_name, "page": page, "query": query }),
        )?;
        Ok((data.fetch.mangas, data.fetch.has_next_page))
    }

    /// Extensions known to the server. With `refresh`, rereads the repository indexes.
    pub fn extensions(&self, refresh: bool) -> Result<Vec<Extension>, String> {
        const FIELDS: &str =
            "pkgName name lang versionName iconUrl isInstalled hasUpdate isObsolete isNsfw";
        let mut list = if refresh {
            #[derive(Deserialize)]
            struct Payload {
                extensions: Vec<Extension>,
            }
            #[derive(Deserialize)]
            struct Data {
                #[serde(rename = "fetchExtensions")]
                fetch: Payload,
            }
            let query = format!(
                "mutation {{ fetchExtensions(input: {{}}) {{ extensions {{ {FIELDS} }} }} }}"
            );
            self.gql::<Data>(&query, json!({}))?.fetch.extensions
        } else {
            #[derive(Deserialize)]
            struct Data {
                extensions: Nodes<Extension>,
            }
            let query = format!("{{ extensions {{ nodes {{ {FIELDS} }} }} }}");
            self.gql::<Data>(&query, json!({}))?.extensions.nodes
        };
        list.sort_by_cached_key(|e| e.name.to_lowercase());
        Ok(list)
    }

    pub fn extension_action(&self, pkg_name: &str, action: ExtensionAction) -> Result<(), String> {
        let patch = match action {
            ExtensionAction::Install => json!({ "install": true }),
            ExtensionAction::Update => json!({ "update": true }),
            ExtensionAction::Uninstall => json!({ "uninstall": true }),
        };
        self.mutate(
            "updateExtension",
            "mutation($id: String!, $patch: UpdateExtensionPatchInput!) {
                updateExtension(input: { id: $id, patch: $patch }) { clientMutationId }
            }",
            json!({ "id": pkg_name, "patch": patch }),
        )
        .map(|_| ())
    }

    pub fn stores(&self) -> Result<Vec<ExtensionStore>, String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Data {
            extension_stores: Nodes<ExtensionStore>,
        }
        Ok(self
            .gql::<Data>("{ extensionStores { nodes { indexUrl name } } }", json!({}))?
            .extension_stores
            .nodes)
    }

    pub fn add_store(&self, index_url: &str) -> Result<(), String> {
        self.mutate(
            "addExtensionStore",
            "mutation($url: String!) { addExtensionStore(input: { indexUrl: $url }) { clientMutationId } }",
            json!({ "url": index_url }),
        )
        .map(|_| ())
    }

    pub fn remove_store(&self, index_url: &str) -> Result<(), String> {
        self.mutate(
            "removeExtensionStore",
            "mutation($url: String!) { removeExtensionStore(input: { indexUrl: $url }) { clientMutationId } }",
            json!({ "url": index_url }),
        )
        .map(|_| ())
    }

    /// New library chapters, newest to oldest.
    ///
    /// A chapter counts as new if it was fetched after the manga entered the
    /// library; the initial batch (fetched along with the addition) is left out.
    pub fn updates(&self, limit: usize) -> Result<Vec<MangaChapter>, String> {
        const PAGE: usize = 300;
        const MAX_PAGES: usize = 5;
        let query = format!(
            "query($offset: Int!, $first: Int!) {{
                chapters(filter: {{ inLibrary: {{ equalTo: true }} }}, orderBy: FETCHED_AT, orderByType: DESC,
                         first: $first, offset: $offset) {{
                    nodes {{ {CHAPTER_FIELDS} fetchedAt lastReadAt manga {{ id title thumbnailUrl inLibraryAt }} }}
                }}
            }}"
        );
        let mut out = Vec::new();
        let mut first = std::collections::HashMap::new();
        for page in 0..MAX_PAGES {
            #[derive(Deserialize)]
            struct Data {
                chapters: Nodes<MangaChapter>,
            }
            let nodes = self
                .gql::<Data>(&query, json!({ "offset": page * PAGE, "first": PAGE }))?
                .chapters
                .nodes;
            let done = nodes.len() < PAGE;
            let mut found: Vec<MangaChapter> = nodes
                .into_iter()
                .filter(|c| c.fetched_at() > c.manga.in_library_at() + NEW_CHAPTER_MARGIN_S)
                .collect();
            // The first batch of each manga is also initial, even if it arrived after the
            // addition (the fetch at the time of adding failed or never ran). Filtered
            // page by page, so the limit counts only chapters that stay.
            let mut ids: Vec<i32> = found
                .iter()
                .map(|c| c.manga.id)
                .filter(|id| !first.contains_key(id))
                .collect();
            ids.sort_unstable();
            ids.dedup();
            let fetched = self.first_fetch(&ids)?;
            first.extend(ids.into_iter().map(|id| (id, fetched.get(&id).copied())));
            found.retain(|c| {
                first[&c.manga.id].is_none_or(|t| c.fetched_at() > t + NEW_CHAPTER_MARGIN_S)
            });
            out.extend(found);
            if done || out.len() >= limit {
                break;
            }
        }
        out.truncate(limit);
        Ok(out)
    }

    /// When each manga first had chapters fetched (seconds).
    fn first_fetch(
        &self,
        manga_ids: &[i32],
    ) -> Result<std::collections::HashMap<i32, i64>, String> {
        if manga_ids.is_empty() {
            return Ok(Default::default());
        }
        let fields: String = manga_ids
            .iter()
            .map(|id| {
                format!(
                    "m{id}: chapters(condition: {{ mangaId: {id} }}, orderBy: FETCHED_AT, orderByType: ASC, first: 1) \
                     {{ nodes {{ fetchedAt }} }} "
                )
            })
            .collect();
        let data: Value = self.gql(&format!("{{ {fields} }}"), json!({}))?;
        Ok(manga_ids
            .iter()
            .filter_map(|id| {
                let t = data[format!("m{id}")]["nodes"][0]["fetchedAt"]
                    .as_str()?
                    .parse()
                    .ok()?;
                Some((*id, t))
            })
            .collect())
    }

    /// Last opened chapters, one per manga, newest to oldest, leaving out what
    /// `visible` hides. Pages through the chapters until `limit` entries remain or
    /// they run out, so hidden entries do not take the place of visible ones.
    pub fn history(
        &self,
        limit: usize,
        visible: impl Fn(i32, i64) -> bool,
    ) -> Result<Vec<MangaChapter>, String> {
        const PAGE: usize = 500;
        const MAX_PAGES: usize = 20;
        #[derive(Deserialize)]
        struct Data {
            chapters: Nodes<MangaChapter>,
        }
        let query = format!(
            "query($first: Int!, $offset: Int!) {{
                chapters(filter: {{ lastReadAt: {{ greaterThan: \"0\" }} }}, orderBy: LAST_READ_AT, orderByType: DESC,
                         first: $first, offset: $offset) {{
                    nodes {{ {CHAPTER_FIELDS} fetchedAt lastReadAt manga {{ id title thumbnailUrl inLibraryAt }} }}
                }}
            }}"
        );
        let mut seen = std::collections::HashSet::new();
        let mut out = Vec::new();
        for page in 0..MAX_PAGES {
            let nodes = self
                .gql::<Data>(&query, json!({ "first": PAGE, "offset": page * PAGE }))?
                .chapters
                .nodes;
            let done = nodes.len() < PAGE;
            // The newest chapter of each manga decides its entry; the older ones collapse into it.
            out.extend(
                nodes
                    .into_iter()
                    .filter(|c| seen.insert(c.manga.id) && visible(c.manga.id, c.last_read_at())),
            );
            if done || out.len() >= limit {
                break;
            }
        }
        out.truncate(limit);
        Ok(out)
    }

    pub fn library_update_status(&self) -> Result<UpdateJobs, String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Status {
            jobs_info: UpdateJobs,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Data {
            library_update_status: Status,
        }
        Ok(self
            .gql::<Data>(
                "{ libraryUpdateStatus { jobsInfo { isRunning finishedJobs totalJobs skippedMangasCount } } }",
                json!({}),
            )?
            .library_update_status
            .jobs_info)
    }

    pub fn downloads(&self) -> Result<DownloadStatus, String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Data {
            download_status: DownloadStatus,
        }
        Ok(self
            .gql::<Data>(
                "{ downloadStatus { state queue { progress state tries
                    chapter { id name } manga { id title thumbnailUrl } } } }",
                json!({}),
            )?
            .download_status)
    }

    fn chapters_mutation(&self, name: &str, ids: &[i32]) -> Result<(), String> {
        // With an empty list the server waits for a queue change that never comes (30 s timeout).
        if ids.is_empty() {
            return Ok(());
        }
        self.mutate(
            name,
            &format!("mutation($ids: [Int!]!) {{ {name}(input: {{ ids: $ids }}) {{ clientMutationId }} }}"),
            json!({ "ids": ids }),
        )
        .map(|_| ())
    }

    pub fn enqueue_downloads(&self, chapter_ids: &[i32]) -> Result<(), String> {
        self.chapters_mutation("enqueueChapterDownloads", chapter_ids)
    }

    pub fn dequeue_downloads(&self, chapter_ids: &[i32]) -> Result<(), String> {
        self.chapters_mutation("dequeueChapterDownloads", chapter_ids)
    }

    pub fn delete_downloads(&self, chapter_ids: &[i32]) -> Result<(), String> {
        self.chapters_mutation("deleteDownloadedChapters", chapter_ids)
    }

    /// Starts (`true`) or pauses the queue's downloads.
    pub fn set_downloader(&self, running: bool) -> Result<(), String> {
        let name = if running {
            "startDownloader"
        } else {
            "stopDownloader"
        };
        self.mutate(
            name,
            &format!("mutation {{ {name}(input: {{}}) {{ clientMutationId }} }}"),
            json!({}),
        )
        .map(|_| ())
    }

    pub fn clear_downloads(&self) -> Result<(), String> {
        self.mutate(
            "clearDownloader",
            "mutation { clearDownloader(input: {}) { clientMutationId } }",
            json!({}),
        )
        .map(|_| ())
    }

    pub fn settings(&self) -> Result<(ServerSettings, String), String> {
        #[derive(Deserialize)]
        struct About {
            version: String,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Data {
            settings: ServerSettings,
            about_server: About,
        }
        let data: Data = self.gql(
            "{ settings { excludeUnreadChapters excludeNotStarted excludeCompleted globalUpdateInterval
                          updateMangas autoDownloadNewChapters downloadAsCbz }
               aboutServer { version } }",
            json!({}),
        )?;
        Ok((data.settings, data.about_server.version))
    }

    /// Changes a server setting (field name in camelCase).
    pub fn set_setting(&self, key: &str, value: Value) -> Result<(), String> {
        self.mutate(
            "setSettings",
            "mutation($s: PartialSettingsTypeInput!) { setSettings(input: { settings: $s }) { clientMutationId } }",
            json!({ "s": { key: value } }),
        )
        .map(|_| ())
    }

    // ---- Categories ---------------------------------------------------------

    pub fn categories(&self) -> Result<Vec<Category>, String> {
        #[derive(Deserialize)]
        struct Data {
            categories: Nodes<Category>,
        }
        let mut list = self
            .gql::<Data>(
                "{ categories { nodes { id name order default } } }",
                json!({}),
            )?
            .categories
            .nodes;
        list.retain(|c| !c.default);
        list.sort_by_key(|c| c.order);
        Ok(list)
    }

    pub fn create_category(&self, name: &str) -> Result<(), String> {
        self.mutate(
            "createCategory",
            "mutation($name: String!) { createCategory(input: { name: $name }) { clientMutationId } }",
            json!({ "name": name }),
        )
        .map(|_| ())
    }

    pub fn rename_category(&self, id: i32, name: &str) -> Result<(), String> {
        self.mutate(
            "updateCategory",
            "mutation($id: Int!, $name: String!) {
                updateCategory(input: { id: $id, patch: { name: $name } }) { clientMutationId }
            }",
            json!({ "id": id, "name": name }),
        )
        .map(|_| ())
    }

    pub fn delete_category(&self, id: i32) -> Result<(), String> {
        self.mutate(
            "deleteCategory",
            "mutation($id: Int!) { deleteCategory(input: { categoryId: $id }) { clientMutationId } }",
            json!({ "id": id }),
        )
        .map(|_| ())
    }

    /// Moves the category to `position` (1 = first).
    pub fn move_category(&self, id: i32, position: i32) -> Result<(), String> {
        self.mutate(
            "updateCategoryOrder",
            "mutation($id: Int!, $pos: Int!) {
                updateCategoryOrder(input: { id: $id, position: $pos }) { clientMutationId }
            }",
            json!({ "id": id, "pos": position }),
        )
        .map(|_| ())
    }

    /// IDs of the manga's (non-default) categories.
    pub fn manga_categories(&self, manga_id: i32) -> Result<Vec<i32>, String> {
        let data: Value = self.gql(
            "query($id: Int!) { manga(id: $id) { categories { nodes { id default } } } }",
            json!({ "id": manga_id }),
        )?;
        Ok(data["manga"]["categories"]["nodes"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|c| !c["default"].as_bool().unwrap_or(false))
            .filter_map(|c| c["id"].as_i64().map(|i| i as i32))
            .collect())
    }

    pub fn set_manga_categories(
        &self,
        manga_id: i32,
        add: &[i32],
        remove: &[i32],
    ) -> Result<(), String> {
        self.mutate(
            "updateMangaCategories",
            "mutation($id: Int!, $add: [Int!], $remove: [Int!]) {
                updateMangaCategories(input: { id: $id, patch: { addToCategories: $add, removeFromCategories: $remove } }) {
                    clientMutationId
                }
            }",
            json!({ "id": manga_id, "add": add, "remove": remove }),
        )
        .map(|_| ())
    }

    // ---- Backup -------------------------------------------------------------

    /// GraphQL mutation with a file (multipart upload spec), in the `$file` variable.
    fn gql_upload<T: DeserializeOwned>(
        &self,
        query: &str,
        file_name: &str,
        bytes: &[u8],
    ) -> Result<T, String> {
        // The server's message about a bad backup comes with a stack trace: its first line is enough.
        data_of(self.upload(query, file_name, bytes)?).map_err(|msg| first_line(&msg))
    }

    /// Sends a GraphQL request with a file; returns the server's answer as it came.
    fn upload(&self, query: &str, file_name: &str, bytes: &[u8]) -> Result<Value, String> {
        let boundary = format!(
            "traco-{:x}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        );
        let operations = json!({ "query": query, "variables": { "file": null } }).to_string();
        let mut body = Vec::with_capacity(bytes.len() + 1024);
        let mut part = |headers: String, content: &[u8]| {
            body.extend_from_slice(format!("--{boundary}\r\n{headers}\r\n\r\n").as_bytes());
            body.extend_from_slice(content);
            body.extend_from_slice(b"\r\n");
        };
        part(
            "Content-Disposition: form-data; name=\"operations\"".into(),
            operations.as_bytes(),
        );
        part(
            "Content-Disposition: form-data; name=\"map\"".into(),
            br#"{"0":["variables.file"]}"#,
        );
        let safe_name = file_name.replace(['"', '\r', '\n'], "_");
        part(
            format!(
                "Content-Disposition: form-data; name=\"0\"; filename=\"{safe_name}\"\r\nContent-Type: application/octet-stream"
            ),
            bytes,
        );
        body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());

        self.agent
            .post(format!("{}/api/graphql", self.base))
            .header(
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            )
            .send(&body[..])
            .map_err(|e| e.to_string())?
            .body_mut()
            .read_json()
            .map_err(|e| e.to_string())
    }

    /// Sources and trackers in the backup that are not installed/connected.
    pub fn validate_backup(
        &self,
        file_name: &str,
        bytes: &[u8],
    ) -> Result<(Vec<String>, Vec<String>), String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Data {
            validate_backup: Validation,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Validation {
            missing_sources: Vec<Named>,
            missing_trackers: Vec<Named>,
        }
        #[derive(Deserialize)]
        struct Named {
            name: String,
        }
        let data: Data = self.gql_upload(
            "query($file: Upload!) { validateBackup(input: { backup: $file }) {
                missingSources { name } missingTrackers { name } } }",
            file_name,
            bytes,
        )?;
        let names = |list: Vec<Named>| list.into_iter().map(|n| n.name).collect();
        Ok((
            names(data.validate_backup.missing_sources),
            names(data.validate_backup.missing_trackers),
        ))
    }

    /// Starts the restore; returns the ID to follow with [`Api::restore_status`].
    pub fn restore_backup(&self, file_name: &str, bytes: &[u8]) -> Result<String, RestoreError> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Data {
            restore_backup: Restore,
        }
        #[derive(Deserialize)]
        struct Restore {
            id: String,
        }
        let resp = self
            .upload(
                "mutation($file: Upload!) { restoreBackup(input: { backup: $file }) { id } }",
                file_name,
                bytes,
            )
            .map_err(RestoreError::Unconfirmed)?;
        // Errors as GraphQL defines them, each saying what went wrong, and no restore: the
        // server refused it. Anything else leaves unknown whether it started, also errors
        // next to a restore's id, whose state the errors put in doubt.
        let refused = resp
            .get("errors")
            .and_then(Value::as_array)
            .is_some_and(|errors| {
                let says = |e: &Value| e["message"].as_str().is_some_and(|m| !m.trim().is_empty());
                !errors.is_empty() && errors.iter().all(says)
            })
            && resp["data"]["restoreBackup"].is_null();
        match data_of::<Data>(resp) {
            Ok(data) => Ok(data.restore_backup.id),
            Err(e) if refused => Err(RestoreError::Refused(first_line(&e))),
            Err(e) => Err(RestoreError::Unconfirmed(e)),
        }
    }

    /// The restore's state; `None` if the server does not know it (it started again
    /// since: what ran in it stopped with it).
    /// `null` and a missing field are not the same: an answer without the field says
    /// nothing of the restore.
    pub fn restore_status(&self, id: &str) -> Result<Option<RestoreStatus>, String> {
        let mut data: Value = self.gql(
            "query($id: String!) { restoreStatus(id: $id) { state totalManga mangaProgress } }",
            json!({ "id": id }),
        )?;
        match data.get_mut("restoreStatus").map(Value::take) {
            Some(Value::Null) => Ok(None),
            Some(status) => serde_json::from_value(status)
                .map(Some)
                .map_err(|e| tr!("The server sent an invalid response: {e}", e)),
            None => Err(t("The server sent an invalid response").into()),
        }
    }

    /// Creates a backup on the server and returns the file contents.
    pub fn create_backup(&self) -> Result<Vec<u8>, String> {
        let data: Value = self.gql("mutation { createBackup(input: {}) { url } }", json!({}))?;
        let url = data["createBackup"]["url"]
            .as_str()
            .ok_or(t("response without a URL"))?;
        self.agent
            .get(format!("{}{}", self.base, url))
            .call()
            .map_err(|e| e.to_string())?
            .body_mut()
            .with_config()
            .limit(512 * 1024 * 1024)
            .read_to_vec()
            .map_err(|e| e.to_string())
    }

    // ---- Tracking -----------------------------------------------------------

    pub fn trackers(&self) -> Result<Vec<Tracker>, String> {
        #[derive(Deserialize)]
        struct Data {
            trackers: Nodes<Tracker>,
        }
        Ok(self
            .gql::<Data>(
                "{ trackers { nodes { id name icon isLoggedIn authUrl scores statuses { name value } } } }",
                json!({}),
            )?
            .trackers
            .nodes)
    }

    pub fn login_tracker_oauth(&self, tracker_id: i32, callback_url: &str) -> Result<(), String> {
        self.mutate(
            "loginTrackerOAuth",
            "mutation($id: Int!, $url: String!) {
                loginTrackerOAuth(input: { trackerId: $id, callbackUrl: $url }) { clientMutationId }
            }",
            json!({ "id": tracker_id, "url": callback_url }),
        )
        .map(|_| ())
    }

    pub fn login_tracker_credentials(
        &self,
        tracker_id: i32,
        user: &str,
        password: &str,
    ) -> Result<(), String> {
        self.mutate(
            "loginTrackerCredentials",
            "mutation($id: Int!, $u: String!, $p: String!) {
                loginTrackerCredentials(input: { trackerId: $id, username: $u, password: $p }) { clientMutationId }
            }",
            json!({ "id": tracker_id, "u": user, "p": password }),
        )
        .map(|_| ())
    }

    pub fn logout_tracker(&self, tracker_id: i32) -> Result<(), String> {
        self.mutate(
            "logoutTracker",
            "mutation($id: Int!) { logoutTracker(input: { trackerId: $id }) { clientMutationId } }",
            json!({ "id": tracker_id }),
        )
        .map(|_| ())
    }

    pub fn track_records(&self, manga_id: i32) -> Result<Vec<TrackRecord>, String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Data {
            track_records: Nodes<TrackRecord>,
        }
        Ok(self
            .gql::<Data>(
                "query($id: Int!) { trackRecords(condition: { mangaId: $id }) {
                    nodes { id trackerId title status lastChapterRead totalChapters displayScore remoteUrl } } }",
                json!({ "id": manga_id }),
            )?
            .track_records
            .nodes)
    }

    pub fn search_tracker(&self, tracker_id: i32, query: &str) -> Result<Vec<TrackSearch>, String> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Data {
            search_tracker: Payload,
        }
        #[derive(Deserialize)]
        struct Payload {
            #[serde(rename = "trackSearches")]
            results: Vec<TrackSearch>,
        }
        Ok(self
            .gql::<Data>(
                "query($id: Int!, $q: String!) { searchTracker(input: { trackerId: $id, query: $q }) {
                    trackSearches { remoteId title coverUrl publishingType startDate totalChapters } } }",
                json!({ "id": tracker_id, "q": query }),
            )?
            .search_tracker
            .results)
    }

    pub fn bind_track(
        &self,
        manga_id: i32,
        tracker_id: i32,
        remote_id: &str,
    ) -> Result<(), String> {
        self.mutate(
            "bindTrack",
            "mutation($m: Int!, $t: Int!, $r: LongString!) {
                bindTrack(input: { mangaId: $m, trackerId: $t, remoteId: $r }) { clientMutationId }
            }",
            json!({ "m": manga_id, "t": tracker_id, "r": remote_id }),
        )
        .map(|_| ())
    }

    pub fn unbind_track(&self, record_id: i32) -> Result<(), String> {
        self.mutate(
            "unbindTrack",
            "mutation($id: Int!) { unbindTrack(input: { recordId: $id }) { clientMutationId } }",
            json!({ "id": record_id }),
        )
        .map(|_| ())
    }

    /// Changes the status, score or last read chapter of a track record (`None` fields stay as they are).
    pub fn update_track(
        &self,
        record_id: i32,
        status: Option<i32>,
        score: Option<&str>,
        last_chapter: Option<f64>,
    ) -> Result<(), String> {
        self.mutate(
            "updateTrack",
            "mutation($id: Int!, $status: Int, $score: String, $ch: Float) {
                updateTrack(input: { recordId: $id, status: $status, scoreString: $score, lastChapterRead: $ch }) {
                    clientMutationId
                }
            }",
            json!({ "id": record_id, "status": status, "score": score, "ch": last_chapter }),
        )
        .map(|_| ())
    }

    /// Sends the manga's reading progress to the linked trackers.
    pub fn track_progress(&self, manga_id: i32) -> Result<(), String> {
        self.mutate(
            "trackProgress",
            "mutation($id: Int!) { trackProgress(input: { mangaId: $id }) { clientMutationId } }",
            json!({ "id": manga_id }),
        )
        .map(|_| ())
    }

    /// Downloads a binary resource from the server (covers, pages). `path` can be absolute or relative.
    pub fn get_bytes(&self, path: &str) -> Result<Vec<u8>, String> {
        let url = if path.starts_with("http") {
            path.to_owned()
        } else {
            format!("{}{}", self.base, path)
        };
        self.agent
            .get(url)
            .config()
            .timeout_global(Some(IMAGE_TIMEOUT))
            .build()
            .call()
            .map_err(|e| e.to_string())?
            .body_mut()
            .with_config()
            .limit(64 * 1024 * 1024)
            .read_to_vec()
            .map_err(|e| e.to_string())
    }
}

/// Whether a manga is 18+. Sources do not flag this on the manga (only the whole
/// source has `isNsfw`, and 18+ sources also have clean manga), so we use the signals:
/// - an adult genre;
/// - the e-hentai/MangaDex tag table in the description with the
///   `female`/`male`/`mixed` categories (those of sexual tags) or mentioning censorship;
/// - "Doujinshi" in a source flagged as 18+.
pub fn is_adult(genres: &[String], description: &str, source_nsfw: bool) -> bool {
    if is_adult_genre(genres) {
        return true;
    }
    let desc = description.to_lowercase();
    let tag_table = ["| female |", "| male |", "| mixed |"]
        .iter()
        .any(|t| desc.contains(t));
    let explicit = ["censorship", "uncensored", "hentai"]
        .iter()
        .any(|t| desc.contains(t));
    let doujinshi = genres
        .iter()
        .any(|g| g.trim().eq_ignore_ascii_case("doujinshi"));
    tag_table || explicit || (source_nsfw && doujinshi)
}

/// Genres that sources use for adult content (case-insensitive comparison).
/// "Ecchi" is left out: it is suggestive, not explicit content.
pub fn is_adult_genre(genres: &[String]) -> bool {
    const ADULT: &[&str] = &[
        "adult",
        "adulto",
        "adultos",
        "hentai",
        "smut",
        "mature",
        "maduro",
        "erotica",
        "erótico",
        "erotico",
        "+18",
        "18+",
        "porn",
        "pornô",
        "porno",
        "nsfw",
        "explicit",
        "explícito",
    ];
    genres
        .iter()
        .any(|g| ADULT.contains(&g.trim().to_lowercase().as_str()))
}

/// Readable reason for an error coming from the server. Source errors arrive as the
/// Kotlin exception with its stack trace, and the real reason is usually in an inner
/// cause ("Caused by: java.net.UnknownHostException"), not on the first line.
pub fn describe_error(msg: &str) -> String {
    let has = |needles: &[&str]| needles.iter().any(|n| msg.contains(n));
    if has(&[
        "Network is unreachable",
        "No address associated with hostname",
    ]) {
        return t("no internet connection").to_owned();
    }
    if has(&[
        "UnknownHostException",
        "Name or service not known",
        "Unable to resolve host",
    ]) {
        return t("site address not found (DNS): it may be down or have moved").to_owned();
    }
    if has(&["SocketTimeoutException", "timed out", "timeout"]) {
        return t("the site took too long to respond").to_owned();
    }
    if has(&[
        "ConnectException",
        "Connection refused",
        "Failed to connect",
        "No route to host",
    ]) {
        return t("could not connect to the site").to_owned();
    }
    if has(&[
        "SSLHandshakeException",
        "SSLPeerUnverifiedException",
        "CertPathValidatorException",
    ]) {
        return t("the site has a security certificate (SSL) error").to_owned();
    }
    if has(&["Cloudflare", "cloudflare"]) {
        return t("blocked by the site's Cloudflare protection").to_owned();
    }
    if let Some(code) = msg
        .split("HTTP error ")
        .nth(1)
        .and_then(|r| r.get(..3))
        .and_then(|c| c.parse::<u16>().ok())
    {
        return match code {
            403 => t("the site denied access (HTTP 403)").to_owned(),
            404 => t("page not found on the site (HTTP 404)").to_owned(),
            429 => t("too many requests; try again later (HTTP 429)").to_owned(),
            500..=599 => tr!("the site is having problems (HTTP {code})", code),
            _ => tr!("the site returned an error (HTTP {code})", code),
        };
    }
    // No known cause: the first line, without the GraphQL prefix or the
    // exception class ("java.io.IOException: ").
    let first = msg
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or(msg);
    let first = first.split_once(") : ").map_or(first, |(_, rest)| rest);
    let first = match first.split_once(": ") {
        Some((class, rest)) if class.contains('.') && !class.contains(' ') => rest,
        _ => first,
    };
    let mut text: String = first.chars().take(160).collect();
    if first.chars().count() > 160 {
        text.push('…');
    }
    text
}

#[cfg(test)]
mod tests {
    use super::{Api, RestoreError, data_of, describe_error, is_adult, is_adult_genre};
    use serde_json::{Value, json};
    use std::time::{Duration, Instant};

    /// GraphQL server on a local port that answers each request with the next body.
    fn fake_server(bodies: Vec<Value>) -> (Api, std::thread::JoinHandle<usize>) {
        use std::io::{BufRead, BufReader, Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let api = Api::new(&format!("http://{}", listener.local_addr().unwrap()));
        let server = std::thread::spawn(move || {
            let mut served = 0;
            for body in bodies {
                let (stream, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(stream);
                let mut length = 0;
                loop {
                    let mut line = String::new();
                    reader.read_line(&mut line).unwrap();
                    if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                        length = v.trim().parse().unwrap();
                    }
                    if line == "\r\n" {
                        break;
                    }
                }
                reader.read_exact(&mut vec![0; length]).unwrap();
                let body = body.to_string();
                let mut stream = reader.into_inner();
                write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
                served += 1;
            }
            served
        });
        (api, server)
    }

    fn chapters(list: &[(i32, i64)]) -> Value {
        let nodes: Vec<Value> = list
            .iter()
            .enumerate()
            .map(|(i, (manga, read_at))| json!({
                "id": i, "name": "c", "sourceOrder": i, "uploadDate": "0", "scanlator": null, "isRead": true,
                "isBookmarked": false, "isDownloaded": false, "lastPageRead": 0, "fetchedAt": "1",
                "lastReadAt": read_at.to_string(), "manga": { "id": manga, "title": "m", "thumbnailUrl": null, "inLibraryAt": "0" }
            }))
            .collect();
        json!({ "data": { "chapters": { "nodes": nodes } } })
    }

    #[test]
    fn hidden_history_does_not_take_the_place_of_visible_entries() {
        // A full first page of a hidden manga, then the visible ones.
        let first: Vec<(i32, i64)> = (0..500).map(|i| (1, 10_000 - i)).collect();
        let (api, server) = fake_server(vec![
            chapters(&first),
            chapters(&[(2, 50), (3, 40), (2, 30)]),
        ]);
        let out = api.history(10, |manga, _| manga != 1).unwrap();
        assert_eq!(out.iter().map(|c| c.manga.id).collect::<Vec<_>>(), [2, 3]);
        assert_eq!(server.join().unwrap(), 2);
    }

    #[test]
    fn invalid_envelopes_are_errors() {
        for resp in [
            json!([1]),
            json!("text"),
            json!(null),
            json!({}),
            json!({ "data": null }),
            json!({ "errors": [{ "message": "boom" }], "data": { "a": 1 } }),
            json!({ "errors": {}, "data": {} }),
            json!({ "errors": "boom" }),
        ] {
            assert!(data_of::<Value>(resp.clone()).is_err(), "{resp}");
        }
        assert!(data_of::<Vec<i32>>(json!({ "data": { "a": 1 } })).is_err());
        assert_eq!(
            data_of::<Value>(json!({ "data": { "a": 1 }, "errors": [] })).unwrap(),
            json!({ "a": 1 })
        );
    }

    /// A server that answers every request with `body`, as JSON.
    fn answering(body: &'static str) -> Api {
        answering_to(vec![("", body)])
    }

    /// Answers each request with the body of the first pair whose text the request has.
    fn answering_to(replies: Vec<(&'static str, &'static str)>) -> Api {
        use std::io::{BufRead, BufReader, Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let api = Api::new(&format!("http://{}", listener.local_addr().unwrap()));
        std::thread::spawn(move || {
            for conn in listener.incoming() {
                let Ok(mut conn) = conn else { return };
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
                let mut request = Vec::new();
                let _ = reader.take(length).read_to_end(&mut request);
                let request = String::from_utf8_lossy(&request);
                let body = replies
                    .iter()
                    .find(|(text, _)| request.contains(text))
                    .map_or("{}", |(_, body)| body);
                let _ = write!(
                    conn,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
        });
        api
    }

    #[test]
    fn incomplete_answers_are_errors_in_every_path() {
        for body in [
            "[1]",
            "\"text\"",
            "{}",
            r#"{"data":{}}"#,
            r#"{"data":[]}"#,
            r#"{"data":{"validateBackup":{"missingSources":[]}}}"#,
            r#"{"data":{"restoreBackup":{}}}"#,
            r#"{"data":{"aboutServer":{}}}"#,
        ] {
            let api = answering(body);
            assert!(api.validate_backup("b.tachibk", b"x").is_err(), "{body}");
            assert!(api.restore_backup("b.tachibk", b"x").is_err(), "{body}");
            assert!(!api.ping(), "{body}");
        }
        let api = answering(
            r#"{"data":{"validateBackup":{"missingSources":[{"name":"A"}],"missingTrackers":[]}}}"#,
        );
        assert_eq!(
            api.validate_backup("b.tachibk", b"x"),
            Ok((vec!["A".to_owned()], vec![]))
        );
        assert!(answering(r#"{"data":{"aboutServer":{"version":"v2"}}}"#).ping());
        assert_eq!(
            answering(r#"{"data":{"restoreBackup":{"id":"r1"}}}"#).restore_backup("b", b"x"),
            Ok("r1".to_owned())
        );
        let failed = answering(r#"{"errors":[{"message":"bad backup\nat Some.trace"}]}"#)
            .restore_backup("b", b"x");
        assert_eq!(failed, Err(RestoreError::Refused("bad backup".into())));
    }

    #[test]
    fn progress_counts_as_saved_only_when_the_server_confirms_it() {
        let saved = |body: &'static str| answering(body).set_progress(5, 3, false);
        for body in [
            r#"{"data":{}}"#,
            r#"{"data":[]}"#,
            r#"{"data":{"updateChapter":null}}"#,
            r#"{"data":{"updateChapter":[]}}"#,
            r#"{"data":{"updateChapter":{}}}"#,
            r#"{"data":{"updateChapter":{"clientMutationId":null}}}"#,
            r#"{"data":{"updateChapter":{"chapter":null}}}"#,
            r#"{"data":{"updateChapter":{"chapter":[]}}}"#,
            r#"{"data":{"updateChapter":{"chapter":{"id":5}}}}"#,
            // Another chapter, another state, another page.
            r#"{"data":{"updateChapter":{"chapter":{"id":6,"isRead":false,"lastPageRead":3,"pageCount":10}}}}"#,
            r#"{"data":{"updateChapter":{"chapter":{"id":5,"isRead":true,"lastPageRead":3,"pageCount":10}}}}"#,
            r#"{"data":{"updateChapter":{"chapter":{"id":5,"isRead":false,"lastPageRead":1,"pageCount":10}}}}"#,
            r#"{"data":{"updateChapter":{"chapter":{"id":"5","isRead":false,"lastPageRead":3,"pageCount":10}}}}"#,
        ] {
            assert!(saved(body).is_err(), "{body}");
        }
        assert_eq!(
            saved(
                r#"{"data":{"updateChapter":{"chapter":{"id":5,"isRead":false,"lastPageRead":3,"pageCount":10}}}}"#
            ),
            Ok(())
        );
        // Suwayomi keeps the page within the chapter: page 3 of a chapter it knows with 2.
        assert_eq!(
            saved(
                r#"{"data":{"updateChapter":{"chapter":{"id":5,"isRead":false,"lastPageRead":2,"pageCount":2}}}}"#
            ),
            Ok(())
        );
    }

    #[test]
    fn read_marks_count_only_for_every_chapter_confirmed() {
        let marked = |body: &'static str| answering(body).set_read(&[1, 2], true);
        for body in [
            r#"{"data":{}}"#,
            r#"{"data":{"updateChapters":null}}"#,
            r#"{"data":{"updateChapters":{}}}"#,
            r#"{"data":{"updateChapters":{"chapters":null}}}"#,
            r#"{"data":{"updateChapters":{"chapters":{}}}}"#,
            r#"{"data":{"updateChapters":{"chapters":[]}}}"#,
            r#"{"data":{"updateChapters":{"chapters":[{"id":1,"isRead":true,"lastPageRead":0,"pageCount":9}]}}}"#,
            r#"{"data":{"updateChapters":{"chapters":[{"id":1,"isRead":true,"lastPageRead":0,"pageCount":9},{"id":2,"isRead":false,"lastPageRead":0,"pageCount":9}]}}}"#,
        ] {
            assert!(marked(body).is_err(), "{body}");
        }
        assert_eq!(
            marked(
                r#"{"data":{"updateChapters":{"chapters":[{"id":2,"isRead":true,"lastPageRead":0,"pageCount":9},{"id":1,"isRead":true,"lastPageRead":0,"pageCount":0}]}}}"#
            ),
            Ok(())
        );
    }

    /// `manga_info` asks the server to fetch a manga it has not loaded yet; an
    /// answer without the result of that mutation confirms nothing.
    #[test]
    fn manga_info_needs_the_fetch_result() {
        const NOT_LOADED: &str = r#"{"data":{"manga":{"genre":[],"description":null,"initialized":false,"source":{"isNsfw":false}},"chapters":{"nodes":[]}}}"#;
        let info = |fetched: &'static str| {
            answering_to(vec![("fetchMangaAndChapters", fetched), ("", NOT_LOADED)]).manga_info(1)
        };
        for fetched in [
            r#"{"data":{}}"#,
            r#"{"data":{"fetchMangaAndChapters":null}}"#,
            r#"{"data":{"fetchMangaAndChapters":[]}}"#,
            r#"{"data":{"fetchMangaAndChapters":true}}"#,
        ] {
            assert!(info(fetched).is_err(), "{fetched}");
        }
        assert!(info(r#"{"data":{"fetchMangaAndChapters":{"clientMutationId":null}}}"#).is_ok());
    }

    /// A restore not known to the server is `null`; an answer without
    /// `restoreStatus` says nothing about it.
    #[test]
    fn a_restore_status_needs_the_field() {
        assert!(answering(r#"{"data":{}}"#).restore_status("1").is_err());
        assert!(matches!(
            answering(r#"{"data":{"restoreStatus":null}}"#).restore_status("1"),
            Ok(None)
        ));
        let running = answering(
            r#"{"data":{"restoreStatus":{"state":"RESTORING_MANGA","totalManga":4,"mangaProgress":1}}}"#,
        )
        .restore_status("1");
        assert_eq!(
            running.unwrap().map(|s| s.state),
            Some("RESTORING_MANGA".into())
        );
    }

    /// A restore the server refused did not start; one sent without a valid
    /// answer may have.
    #[test]
    fn a_restore_without_an_answer_may_have_started() {
        assert_eq!(
            answering(r#"{"data":{"restoreBackup":{"id":"7"}}}"#).restore_backup("b", b"x"),
            Ok("7".into())
        );
        for body in [
            r#"{"errors":[{"message":"bad backup"}]}"#,
            r#"{"data":null,"errors":[{"message":"bad backup"}]}"#,
            r#"{"data":{"restoreBackup":null},"errors":[{"message":"bad backup"}]}"#,
        ] {
            assert_eq!(
                answering(body).restore_backup("b", b"x"),
                Err(RestoreError::Refused("bad backup".into())),
                "{body}"
            );
        }
        for body in [
            r#"{"data":{}}"#,
            r#"{"data":{"restoreBackup":null}}"#,
            "not json",
            // Errors that say nothing are no refusal.
            r#"{"errors":[null]}"#,
            r#"{"errors":[{}]}"#,
            r#"{"errors":{"message":"x"}}"#,
            r#"{"errors":[{"message":"bad backup"},null]}"#,
            r#"{"errors":[{"message":7}]}"#,
            r#"{"errors":[{"message":null}]}"#,
            r#"{"errors":[{"message":" "}]}"#,
            // A restore and errors: it may have started.
            r#"{"data":{"restoreBackup":{"id":"7"}},"errors":[{"message":"x"}]}"#,
        ] {
            assert!(
                matches!(
                    answering(body).restore_backup("b", b"x"),
                    Err(RestoreError::Unconfirmed(_))
                ),
                "{body}"
            );
        }
        let gone = Api::new("http://127.0.0.1:1");
        assert!(matches!(
            gone.restore_backup("b", b"x"),
            Err(RestoreError::Unconfirmed(_))
        ));
    }

    #[test]
    fn other_mutations_need_their_result() {
        for body in [
            r#"{"data":{}}"#,
            r#"{"data":{"updateManga":null}}"#,
            r#"{"data":{"updateManga":true}}"#,
            r#"{"data":{"other":{}}}"#,
        ] {
            assert!(answering(body).set_in_library(1, true).is_err(), "{body}");
        }
        // `clientMutationId` is null unless the client sends one.
        assert_eq!(
            answering(r#"{"data":{"updateManga":{"clientMutationId":null}}}"#)
                .set_in_library(1, true),
            Ok(())
        );
        assert!(
            answering(r#"{"data":{"trackProgress":null}}"#)
                .track_progress(1)
                .is_err()
        );
        assert!(
            answering(r#"{"data":{"setSettings":null}}"#)
                .set_setting("x", serde_json::json!(1))
                .is_err()
        );
        assert!(
            answering(r#"{"data":{"loginTrackerCredentials":null}}"#)
                .login_tracker_credentials(1, "u", "p")
                .is_err()
        );
        assert!(
            answering(r#"{"data":{"startDownloader":null}}"#)
                .set_downloader(true)
                .is_err()
        );
        assert!(
            answering(r#"{"data":{"enqueueChapterDownloads":null}}"#)
                .enqueue_downloads(&[1])
                .is_err()
        );
    }

    #[test]
    fn a_library_update_is_running_only_when_the_server_says_so() {
        assert!(answering(r#"{"data":{}}"#).update_library().is_err());
        assert!(
            answering(r#"{"data":{"updateLibrary":null}}"#)
                .update_library()
                .is_err()
        );
        // Without `isRunning`: not known to run, which the screen reports as unconfirmed.
        assert_eq!(
            answering(r#"{"data":{"updateLibrary":{}}}"#).update_library(),
            Ok(false)
        );
        assert_eq!(
            answering(
                r#"{"data":{"updateLibrary":{"updateStatus":{"jobsInfo":{"isRunning":true}}}}}"#
            )
            .update_library(),
            Ok(true)
        );
    }

    #[test]
    fn gql_gives_up_at_deadline() {
        // Server that accepts the connection and never responds, like a stuck source.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let api = Api::new(&format!("http://{}", listener.local_addr().unwrap()));
        let _hold = std::thread::spawn(move || {
            let conn = listener.accept();
            std::thread::sleep(Duration::from_secs(5));
            drop(conn);
        });
        let start = Instant::now();
        let result = api.gql_until::<serde_json::Value>(
            "{ x }",
            serde_json::json!({}),
            Some(start + Duration::from_millis(300)),
        );
        assert!(result.is_err());
        assert!(
            start.elapsed() < Duration::from_secs(2),
            "waited {:?}",
            start.elapsed()
        );
    }

    #[test]
    fn dns_failure_from_cause() {
        let msg = "Exception while fetching data (/fetchSourceManga) : kagane.to\n\njava.io.IOException: kagane.to\n\tat keiyoushi.a.b.a(Unknown Source)\nCaused by: java.net.UnknownHostException: kagane.to";
        assert!(describe_error(msg).starts_with("site address not found"));
    }

    #[test]
    fn adult_from_kagane_description() {
        // Real data: Kagane (EN), "One Piece CG Shuu NamiRobi (Doujinshi) (CG)".
        let genres: Vec<String> = ["Manga", "Full Color", "Oneshot", "Doujinshi"]
            .map(String::from)
            .to_vec();
        let desc = "| Namespace | Tags |\n| :- | :- |\n| parody | one piece |\n| character | nami, nico robin |\n\
                    | female | big breasts, bikini, hairy |\n| mixed | group |\n| other | cg, full color, mosaic censorship |";
        assert!(is_adult(&genres, desc, true));
        // The table alone is enough, even outside an 18+ source.
        assert!(is_adult(&[], desc, false));
        // Doujinshi with no other signals only counts in an 18+ source.
        assert!(is_adult(&genres, "", true));
        assert!(!is_adult(&genres, "", false));
    }

    #[test]
    fn free_manga_in_nsfw_source() {
        // Real data: Mugiwaras Oficial (18+ source), "One Piece".
        let genres: Vec<String> = [
            "Ação", "Aventura", "Comédia", "Fantasia", "Drama", "Premiado", "Sci-Fi",
        ]
        .map(String::from)
        .to_vec();
        let desc = "Quando criança, Monkey D. Luffy foi inspirado a se tornar um pirata...";
        assert!(!is_adult(&genres, desc, true));
    }

    #[test]
    fn adult_genres() {
        let g = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(is_adult_genre(&g(&["Action", "Hentai"])));
        assert!(is_adult_genre(&g(&[" ADULT "])));
        assert!(!is_adult_genre(&g(&["Ecchi", "Romance"])));
        assert!(!is_adult_genre(&[]));
    }

    #[test]
    fn offline() {
        assert_eq!(
            describe_error("java.net.SocketException: Network is unreachable"),
            "no internet connection"
        );
    }

    #[test]
    fn http_codes() {
        assert_eq!(
            describe_error("java.lang.Exception: HTTP error 403"),
            "the site denied access (HTTP 403)"
        );
        assert_eq!(
            describe_error("java.lang.Exception: HTTP error 503"),
            "the site is having problems (HTTP 503)"
        );
    }

    #[test]
    fn unknown_error_is_cleaned() {
        assert_eq!(
            describe_error(
                "Exception while fetching data (/fetchSourceManga) : java.lang.IllegalStateException: Empty page\n\tat x"
            ),
            "Empty page"
        );
        assert_eq!(describe_error("Unsupported source"), "Unsupported source");
    }
}
