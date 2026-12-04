use mnamer::media::{MediaKind, Metadata};
use reqwest::{Client, StatusCode};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{collections::HashMap, env, path::Path, time::Duration};

#[derive(Clone, Copy, Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Preset {
    Movies,
    Episodes,
}
impl Preset {
    fn kind(self) -> MediaKind {
        if self == Self::Movies {
            MediaKind::Movie
        } else {
            MediaKind::Episode
        }
    }
    fn endpoint(self) -> &'static str {
        if self == Self::Movies { "movie" } else { "tv" }
    }
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "lowercase")]
enum Action {
    Preview,
    Search {
        query: String,
    },
    Select {
        id: u64,
        season: Option<u16>,
        episode: Option<u16>,
    },
}
#[derive(Deserialize)]
struct Request {
    preset: Preset,
    sources: Vec<String>,
    #[serde(default)]
    format: String,
    #[serde(flatten)]
    action: Action,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct Match {
    id: u64,
    title: String,
    year: Option<u16>,
    poster_path: Option<String>,
    imdb_id: Option<String>,
    overview: Option<String>,
}
impl Match {
    fn from_record(record: &Value, external_id: Option<&str>) -> Option<Self> {
        fn string(record: &Value, key: &str) -> Option<String> {
            record
                .get(key)?
                .as_str()
                .filter(|text| !text.is_empty())
                .map(str::to_owned)
        }
        let title = string(record, "title").or_else(|| string(record, "name"))?;
        let year = string(record, "release_date")
            .or_else(|| string(record, "first_air_date"))
            .and_then(|date| date.split('-').next()?.parse().ok());
        let imdb_id = string(record, "imdb_id")
            .or_else(|| string(&record["external_ids"], "imdb_id"))
            .or_else(|| external_id.map(str::to_owned));
        Some(Self {
            id: record["id"].as_u64().filter(|id| *id != 0)?,
            title,
            year,
            imdb_id,
            overview: string(record, "overview"),
            poster_path: string(record, "poster_path"),
        })
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Row {
    source: String,
    matches: Vec<Match>,
    selected_id: Option<u64>,
    path: Option<String>,
    message: Option<String>,
}
#[derive(Serialize, Default)]
struct Reply {
    rows: Vec<Row>,
    error: Option<String>,
}

#[derive(Debug)]
enum LookupFailure {
    Row(String),
    Batch(String),
}

impl From<String> for LookupFailure {
    fn from(message: String) -> Self {
        Self::Row(message)
    }
}

impl Reply {
    fn record_failure(&mut self, row: &mut Row, error: LookupFailure) {
        match error {
            LookupFailure::Row(message) => row.message = Some(message),
            LookupFailure::Batch(message) => self.error = Some(message),
        }
    }
}

#[derive(Default)]
struct SearchResults {
    matches: Vec<Match>,
    complete: bool,
}

struct Tmdb {
    client: Client,
    credential: String,
    base: String,
    cache: HashMap<(String, String), Value>,
}
impl Tmdb {
    fn new(credential: String, base: impl Into<String>) -> Result<Self, String> {
        let client = Client::builder()
            .timeout(Duration::from_secs(12))
            .build()
            .map_err(|_| "Could not configure TMDB requests.".to_owned())?;
        Ok(Self {
            client,
            credential,
            base: base.into(),
            cache: HashMap::new(),
        })
    }

    async fn get(
        &mut self,
        path: &str,
        parameters: &[(&str, &str)],
    ) -> Result<Value, LookupFailure> {
        let key = (path.to_owned(), format!("{parameters:?}"));
        if let Some(value) = self.cache.get(&key) {
            return Ok(value.clone());
        }
        let mut request = self
            .client
            .get(format!("{}/{path}", self.base))
            .query(&[("language", "en-US")])
            .query(parameters);
        request = if self.credential.len() == 32
            && self.credential.bytes().all(|c| c.is_ascii_hexdigit())
        {
            request.query(&[("api_key", &self.credential)])
        } else {
            request.bearer_auth(&self.credential)
        };
        let response = request.send().await.map_err(|error| {
            LookupFailure::Batch(
                if error.is_timeout() {
                    "TMDB timed out."
                } else {
                    "Could not reach TMDB."
                }
                .into(),
            )
        })?;
        let status = response.status();
        if !status.is_success() {
            return Err(match status {
                StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => {
                    LookupFailure::Batch("TMDB rejected the API credential.".into())
                }
                StatusCode::NOT_FOUND => {
                    LookupFailure::Row("TMDB could not find that title or episode.".into())
                }
                StatusCode::TOO_MANY_REQUESTS => LookupFailure::Batch(
                    "TMDB is rate limiting searches. Try again shortly.".into(),
                ),
                _ => LookupFailure::Row(format!("TMDB returned HTTP {status}.")),
            });
        }
        let value: Value = response.json().await.map_err(|error| {
            if error.is_timeout() {
                LookupFailure::Batch("TMDB timed out.".into())
            } else {
                LookupFailure::Row("TMDB returned an unreadable response.".into())
            }
        })?;
        self.cache.insert(key, value.clone());
        Ok(value)
    }

    async fn search(
        &mut self,
        preset: Preset,
        text: &str,
        year: Option<u16>,
    ) -> Result<SearchResults, LookupFailure> {
        let text = text.trim();
        if text.is_empty() {
            return Ok(SearchResults::default());
        }
        let imdb = imdb_id(text);
        let kind = preset.endpoint();
        let response = if let Some(id) = imdb {
            self.get(&format!("find/{id}"), &[("external_source", "imdb_id")])
                .await?
        } else {
            let year = year.map(|year| year.to_string());
            let mut parameters = vec![("query", text), ("include_adult", "false")];
            if let Some(year) = year.as_deref() {
                let year_field = match preset {
                    Preset::Movies => "primary_release_year",
                    Preset::Episodes => "first_air_date_year",
                };
                parameters.push((year_field, year));
            }
            self.get(&format!("search/{kind}"), &parameters).await?
        };
        let field = if imdb.is_some() {
            if preset == Preset::Movies {
                "movie_results"
            } else {
                "tv_results"
            }
        } else {
            "results"
        };
        Ok(SearchResults {
            matches: response[field]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|record| Match::from_record(record, imdb))
                .collect(),
            complete: imdb.is_some() || response["total_pages"].as_u64() == Some(1),
        })
    }

    async fn details(&mut self, preset: Preset, id: u64) -> Result<Match, LookupFailure> {
        let record = self
            .get(
                &format!("{}/{id}", preset.endpoint()),
                &[("append_to_response", "external_ids")],
            )
            .await?;
        Match::from_record(&record, None)
            .filter(|m| m.id == id)
            .ok_or_else(|| LookupFailure::Row("TMDB returned an unexpected title.".into()))
    }

    async fn plan(
        &mut self,
        preset: Preset,
        matched: &Match,
        metadata: &Metadata,
        source: &str,
        numbers: Option<(u16, u16)>,
        format: &str,
    ) -> Result<String, LookupFailure> {
        let id = matched.id;
        let title = clean_component(&matched.title);
        let ext = Path::new(source)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("");
        let mut suffix = String::new();
        if metadata.is_subtitle() {
            if let Some(language) = &metadata.language_sub {
                suffix.push_str(&format!(".{language}"));
            }
            if let Some(track) = metadata.subtitle_track {
                suffix.push_str(&format!(".{track}"));
            }
            for disposition in &metadata.subtitle_dispositions {
                suffix.push('.');
                suffix.push_str(disposition.suffix());
            }
        }
        if !ext.is_empty() {
            suffix.push('.');
            suffix.push_str(ext);
        }
        let mut fields = vec![
            ("title", title),
            (
                "year",
                matched
                    .year
                    .map(|year| year.to_string())
                    .unwrap_or_default(),
            ),
            ("tmdb", format!("{{tmdb-{id}}}")),
        ];
        if preset == Preset::Movies {
            return Ok(render(format, &fields, &suffix)?);
        }
        let (season, first) = numbers
            .or_else(|| metadata.season.zip(metadata.episode))
            .ok_or_else(|| "Enter the season and episode number to use this match.".to_owned())?;
        let numbers = if numbers.is_none() && !metadata.episodes.is_empty() {
            episode_numbers(source, season, &metadata.episodes)?
        } else {
            vec![first]
        };
        let season_record = self.get(&format!("tv/{id}/season/{season}"), &[]).await?;
        let episodes = season_record["episodes"]
            .as_array()
            .ok_or_else(|| "TMDB returned an unreadable season.".to_owned())?;
        let mut code = format!("S{season:02}E{:02}", numbers[0]);
        if numbers.len() > 1 {
            code.push_str(&format!("-E{:02}", numbers[numbers.len() - 1]));
        }
        let mut names = vec![];
        for number in &numbers {
            let record = episodes
                .iter()
                .find(|episode| episode["episode_number"].as_u64() == Some(u64::from(*number)))
                .ok_or_else(|| format!("This series has no S{season:02}E{number:02} on TMDB."))?;
            if let Some(name) = record["name"].as_str().filter(|name| !name.is_empty()) {
                names.push(clean_component(name));
            }
        }
        fields.push(("season", format!("{season:02}")));
        fields.push(("code", code));
        fields.push(("episode title", names.join(" & ")));
        match render(format, &fields, &suffix) {
            // Long multi-episode titles drop the episode names before giving up.
            Err(error) if error.contains("too long") => {
                fields.last_mut().expect("episode title field").1.clear();
                Ok(render(format, &fields, &suffix)?)
            }
            path => Ok(path?),
        }
    }
}

fn episode_numbers(source: &str, season: u16, parsed: &[u16]) -> Result<Vec<u16>, String> {
    let mut numbers = parsed.to_vec();
    numbers.sort_unstable();
    numbers.dedup();
    if numbers.windows(2).all(|pair| pair[1] - pair[0] == 1) {
        return Ok(numbers);
    }

    let stem = Path::new(source)
        .file_stem()
        .and_then(|stem| stem.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    let first = numbers[0];
    let last = numbers[numbers.len() - 1];
    // mnamer represents a hyphenated range by its endpoints.
    if numbers.len() == 2
        && stem.match_indices('s').any(|(index, _)| {
            if index > 0 && stem.as_bytes()[index - 1].is_ascii_alphanumeric() {
                return false;
            }
            let Some((season_text, rest)) = stem[index + 1..].split_once('e') else {
                return false;
            };
            let Some((start, end)) = rest.split_once("-e") else {
                return false;
            };
            let digits = end.bytes().take_while(u8::is_ascii_digit).count();
            season_text.parse() == Ok(season)
                && start.parse() == Ok(first)
                && end[..digits].parse() == Ok(last)
                && !end
                    .as_bytes()
                    .get(digits)
                    .is_some_and(u8::is_ascii_alphanumeric)
        })
    {
        Ok((first..=last).collect())
    } else {
        Err("These episode numbers are not a continuous range. Review this file.".into())
    }
}

#[derive(PartialEq, Debug)]
enum TaggedId {
    Tmdb(u64),
    Imdb(String),
}

fn id_in_name(path: &Path) -> Result<Option<TaggedId>, String> {
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
        return Ok(None);
    };
    let text = name.to_ascii_lowercase();
    let mut found = None;
    for piece in text.split('{').skip(1) {
        let Some((tag, _)) = piece.split_once('}') else {
            continue;
        };
        let id = if let Some(digits) = tag.strip_prefix("tmdb-") {
            let id = digits
                .parse::<u64>()
                .ok()
                .filter(|id| *id > 0 && digits.bytes().all(|digit| digit.is_ascii_digit()))
                .ok_or("Invalid TMDB ID in the source path.")?;
            TaggedId::Tmdb(id)
        } else if let Some(id) = tag.strip_prefix("imdb-") {
            if !id.starts_with("tt") || imdb_id(id).is_none() {
                return Err("Invalid IMDb ID in the source path.".into());
            }
            TaggedId::Imdb(id.to_owned())
        } else {
            continue;
        };
        if found.as_ref().is_some_and(|existing| *existing != id) {
            return Err("Conflicting media IDs in the source name.".into());
        }
        found = Some(id);
    }
    Ok(found)
}

fn season_folder(path: &Path) -> bool {
    path.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| {
            let name = name.to_ascii_lowercase();
            name == "specials"
                || name
                    .strip_prefix("season ")
                    .is_some_and(|number| number.parse::<u16>().is_ok())
        })
}

fn tagged_id(path: &Path, preset: Preset) -> Result<Option<TaggedId>, String> {
    if let Some(id) = id_in_name(path)? {
        return Ok(Some(id));
    }
    let Some(mut folder) = path.parent() else {
        return Ok(None);
    };
    if season_folder(folder) {
        if preset == Preset::Movies {
            return Ok(None);
        }
        let Some(show) = folder.parent() else {
            return Ok(None);
        };
        folder = show;
    }
    id_in_name(folder)
}

fn imdb_id(text: &str) -> Option<&str> {
    let candidate = text
        .strip_prefix("https://www.imdb.com/title/")
        .or_else(|| text.strip_prefix("https://imdb.com/title/"))
        .map(|url| url.split(['/', '?', '#']).next().unwrap_or(""))
        .unwrap_or(text);
    let digits = candidate.strip_prefix("tt")?;
    (digits.len() >= 7 && digits.bytes().all(|c| c.is_ascii_digit())).then_some(candidate)
}

fn clean_component(text: &str) -> String {
    let cleaned: String = text
        .chars()
        .map(|c| {
            if c.is_control() || matches!(c, '/' | '\\' | ':' | '<' | '>' | '"' | '|' | '?' | '*') {
                ' '
            } else {
                c
            }
        })
        .collect();
    let cleaned = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    let cleaned = cleaned.trim_matches([' ', '.']);
    if cleaned.is_empty() {
        "Untitled".to_owned()
    } else {
        cleaned.to_owned()
    }
}

/// Fills `{token}` placeholders, tidies each path component, and appends the extension suffix.
fn render(format: &str, fields: &[(&str, String)], suffix: &str) -> Result<String, String> {
    fn literal(text: &str) -> Result<&str, String> {
        if text.chars().any(|c| {
            c.is_control() || matches!(c, '}' | '\\' | ':' | '<' | '>' | '"' | '|' | '?' | '*')
        }) {
            return Err(
                "The naming format can't contain a stray }, control characters, or \\ : < > \" | ? *"
                    .into(),
            );
        }
        Ok(text)
    }
    let mut filled = String::new();
    let mut rest = format.trim();
    while let Some(start) = rest.find('{') {
        filled.push_str(literal(&rest[..start])?);
        let after = &rest[start + 1..];
        let end = after
            .find('}')
            .ok_or("The naming format has a { without a matching }.")?;
        let token = after[..end].trim();
        let value = fields
            .iter()
            .find(|(name, _)| *name == token)
            .ok_or_else(|| format!("The naming format has an unknown token {{{token}}}."))?;
        filled.push_str(&value.1);
        rest = &after[end + 1..];
    }
    filled.push_str(literal(rest)?);
    let mut components = vec![];
    for component in filled.split('/') {
        // Empty values leave "()" or a trailing " - " behind, as in "Title ()" or "Show - S01E01 - ".
        let text = component.replace("()", "").replace("[]", "");
        let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let text = text
            .trim_start_matches([' ', '.'])
            .trim_end_matches([' ', '.', '-']);
        if text.is_empty() {
            return Err("The naming format produces an empty folder or file name.".into());
        }
        components.push(text.to_owned());
    }
    let path = components.join("/") + suffix;
    if path.split('/').any(|component| component.len() > 255) {
        return Err("The naming format produces a name that is too long.".into());
    }
    Ok(path)
}

fn canonical(text: &str) -> String {
    text.chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

fn parsed_title(preset: Preset, metadata: &Metadata) -> &str {
    match preset {
        Preset::Movies => metadata.name.as_deref(),
        Preset::Episodes => metadata.series.as_deref(),
    }
    .unwrap_or("")
}

fn tag_matches_file(preset: Preset, metadata: &Metadata, path: &Path, matched: &Match) -> bool {
    if preset == Preset::Movies
        && (metadata.season.zip(metadata.episode).is_some()
            || path.parent().is_some_and(season_folder))
    {
        return false;
    }
    let title = canonical(
        parsed_title(preset, metadata)
            .split('{')
            .next()
            .unwrap_or(""),
    );
    (title.is_empty() || title == canonical(&matched.title))
        && metadata.year.is_none_or(|year| matched.year == Some(year))
}

fn suggested(query: &str, year: Option<u16>, results: &SearchResults) -> Option<u64> {
    if !results.complete {
        return None;
    }
    let matches = &results.matches;
    if imdb_id(query).is_some() {
        return (matches.len() == 1).then(|| matches[0].id);
    }
    let normalized = canonical(query);
    let mut exact = matches.iter().filter(|item| {
        canonical(&item.title) == normalized && year.is_none_or(|year| item.year == Some(year))
    });
    let chosen = exact.next()?;
    exact.next().is_none().then_some(chosen.id)
}

async fn resolve(api: &mut Tmdb, request: Request) -> Reply {
    let mut reply = Reply::default();
    if !matches!(request.action, Action::Search { .. }) {
        // Check the format once with sample values before spending TMDB requests on every file.
        let mut sample = vec![
            ("title", "Title".to_owned()),
            ("year", "2000".to_owned()),
            ("tmdb", "{tmdb-1}".to_owned()),
        ];
        if request.preset == Preset::Episodes {
            sample.push(("season", "01".to_owned()));
            sample.push(("code", "S01E01".to_owned()));
            sample.push(("episode title", "Episode".to_owned()));
        }
        if let Err(error) = render(&request.format, &sample, "") {
            reply.error = Some(error);
            return reply;
        }
    }
    for source in request.sources {
        let mut row = Row {
            source,
            matches: vec![],
            selected_id: None,
            path: None,
            message: None,
        };
        if let Action::Search { query } = &request.action {
            match api.search(request.preset, query, None).await {
                Ok(results) => row.matches = results.matches,
                Err(error) => reply.record_failure(&mut row, error),
            }
            if reply.error.is_some() {
                break;
            }
            reply.rows.push(row);
            continue;
        }
        let metadata = Metadata::inspect(Path::new(&row.source), Some(request.preset.kind()));
        let tag = if matches!(request.action, Action::Preview) {
            tagged_id(Path::new(&row.source), request.preset)
        } else {
            Ok(None)
        };
        let has_tag = matches!(tag, Ok(Some(_)));
        let selection = if let Action::Select {
            id,
            season,
            episode,
        } = &request.action
        {
            Some((*id, season.zip(*episode)))
        } else {
            match tag {
                Err(error) => {
                    row.message = Some(error);
                    None
                }
                Ok(Some(TaggedId::Tmdb(id))) => Some((id, None)),
                Ok(tag) => {
                    let (query, year) = if let Some(TaggedId::Imdb(ref id)) = tag {
                        (id.as_str(), None)
                    } else {
                        (parsed_title(request.preset, &metadata), metadata.year)
                    };
                    let mut found = api.search(request.preset, query, year).await;
                    if year.is_some() && matches!(&found, Ok(results) if results.matches.is_empty())
                    {
                        // Festival and regional release years can differ from TMDB's, so offer
                        // yearless candidates for review without auto-selecting one.
                        found = api
                            .search(request.preset, query, None)
                            .await
                            .map(|results| SearchResults {
                                complete: false,
                                ..results
                            });
                    }
                    match found {
                        Ok(results) => {
                            let id = suggested(query, year, &results);
                            if id.is_none() && tag.is_some() {
                                row.message = Some("Review the matches for this IMDb ID.".into());
                            }
                            row.matches = results.matches;
                            id.map(|id| (id, None))
                        }
                        Err(error) => {
                            reply.record_failure(&mut row, error);
                            None
                        }
                    }
                }
            }
        };
        if let Some((id, numbers)) = selection {
            match api.details(request.preset, id).await {
                Ok(detail) => {
                    let path = if has_tag
                        && !tag_matches_file(
                            request.preset,
                            &metadata,
                            Path::new(&row.source),
                            &detail,
                        ) {
                        Err(LookupFailure::Row("The media ID disagrees with the filename or preset. Review this match.".into()))
                    } else {
                        api.plan(
                            request.preset,
                            &detail,
                            &metadata,
                            &row.source,
                            numbers,
                            &request.format,
                        )
                        .await
                    };
                    if let Some(index) = row.matches.iter().position(|candidate| candidate.id == id)
                    {
                        row.matches[index] = detail;
                    } else {
                        row.matches.push(detail);
                    }
                    match path {
                        Ok(path) => {
                            row.selected_id = Some(id);
                            row.path = Some(path);
                        }
                        Err(error) => reply.record_failure(&mut row, error),
                    }
                }
                Err(error) => reply.record_failure(&mut row, error),
            }
        }
        if reply.error.is_some() {
            break;
        }
        reply.rows.push(row);
    }
    reply
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let request = serde_json::from_reader::<_, Request>(std::io::stdin().lock()).ok();
    let credential = env::var("NAMEBOT_TMDB_TOKEN")
        .ok()
        .filter(|value| !value.trim().is_empty());
    let reply = match (request, credential) {
        (None, _) => Reply {
            error: Some("Invalid matcher request.".into()),
            ..Reply::default()
        },
        (_, None) => Reply {
            error: Some("Add a TMDB API key in Namebot Settings.".into()),
            ..Reply::default()
        },
        (Some(request), Some(credential)) => {
            match Tmdb::new(credential, "https://api.themoviedb.org/3") {
                Ok(mut api) => resolve(&mut api, request).await,
                Err(error) => Reply {
                    error: Some(error),
                    ..Reply::default()
                },
            }
        }
    };
    serde_json::to_writer(std::io::stdout().lock(), &reply)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const MOVIES: &str = "Movies/{title} ({year}) {tmdb}";
    const EPISODES: &str =
        "TV Shows/{title} {tmdb}/Season {season}/{title} - {code} - {episode title}";

    #[test]
    fn renders_naming_formats() {
        let movie = [
            ("title", "Avatar".to_owned()),
            ("year", "2009".to_owned()),
            ("tmdb", "{tmdb-19995}".to_owned()),
        ];
        assert_eq!(
            render(MOVIES, &movie, ".mkv").unwrap(),
            "Movies/Avatar (2009) {tmdb-19995}.mkv"
        );
        assert_eq!(
            render(
                "Movies/{title} ({year}) {tmdb}/{title} ({year})",
                &movie,
                ".en.forced.srt"
            )
            .unwrap(),
            "Movies/Avatar (2009) {tmdb-19995}/Avatar (2009).en.forced.srt"
        );
        let no_year = [
            ("title", "Avatar".to_owned()),
            ("year", String::new()),
            ("tmdb", "{tmdb-19995}".to_owned()),
        ];
        assert_eq!(
            render(MOVIES, &no_year, ".mkv").unwrap(),
            "Movies/Avatar {tmdb-19995}.mkv"
        );
        let mut episode = vec![
            ("title", "Scrubs".to_owned()),
            ("year", "2026".to_owned()),
            ("tmdb", "{tmdb-295778}".to_owned()),
            ("season", "01".to_owned()),
            ("code", "S01E01".to_owned()),
            ("episode title", "My Return".to_owned()),
        ];
        assert_eq!(
            render(EPISODES, &episode, ".mkv").unwrap(),
            "TV Shows/Scrubs {tmdb-295778}/Season 01/Scrubs - S01E01 - My Return.mkv"
        );
        episode[5].1.clear();
        assert_eq!(
            render(EPISODES, &episode, ".mkv").unwrap(),
            "TV Shows/Scrubs {tmdb-295778}/Season 01/Scrubs - S01E01.mkv"
        );
        assert!(
            render("Movies/{season}", &movie, ".mkv")
                .unwrap_err()
                .contains("unknown token {season}")
        );
        for broken in [
            "",
            "Movies/{title",
            "Movies//{title}",
            "Movies/../{title}",
            "Movies/{title}: {year}",
            "Movies/Foo}Bar/{title}",
            "Movies\\{title}",
        ] {
            assert!(render(broken, &movie, ".mkv").is_err(), "{broken}");
        }
        let long = [("title", "A".repeat(300))];
        assert!(
            render("{title}", &long, ".mkv")
                .unwrap_err()
                .contains("too long")
        );
    }

    fn candidate(id: u64, title: &str, year: u16) -> Match {
        Match {
            id,
            title: title.into(),
            year: Some(year),
            poster_path: Some("/poster.jpg".into()),
            imdb_id: None,
            overview: None,
        }
    }

    #[test]
    fn remakes_require_review_without_a_year() {
        let mut results = SearchResults {
            matches: vec![
                candidate(1, "Quantum Leap", 1989),
                candidate(2, "Quantum Leap", 2022),
            ],
            complete: true,
        };
        assert_eq!(suggested("Quantum Leap", None, &results), None);
        assert_eq!(suggested("Quantum Leap", Some(2022), &results), Some(2));
        results.matches.pop();
        results.complete = false;
        assert_eq!(suggested("Quantum Leap", None, &results), None);
        assert_eq!(
            imdb_id("https://www.imdb.com/title/tt17043230/?ref_=test"),
            Some("tt17043230")
        );
        assert_eq!(imdb_id("tt/not-an-id"), None);
    }

    #[test]
    fn uses_mnamer_parser() {
        let episode = Metadata::inspect(
            Path::new("Quantum.Leap.S01E02.1080p.mkv"),
            Some(MediaKind::Episode),
        );
        assert_eq!(episode.series.as_deref(), Some("Quantum Leap"));
        assert_eq!(episode.season.zip(episode.episode), Some((1, 2)));
        assert_eq!(clean_component("../Episode: Name"), "Episode Name");
    }

    #[test]
    fn only_inherits_tags_from_expected_media_folders() {
        let episode = Path::new("/TV Shows/Firefly {tmdb-1437}/Season 01/Firefly.S01E01.mkv");
        assert_eq!(tagged_id(episode, Preset::Movies).unwrap(), None);
        assert_eq!(
            tagged_id(episode, Preset::Episodes).unwrap(),
            Some(TaggedId::Tmdb(1437))
        );
        let unrelated_ancestor = Path::new("/Avatar {tmdb-19995}/Unsorted/More/Inception.mkv");
        assert_eq!(tagged_id(unrelated_ancestor, Preset::Movies).unwrap(), None);
        assert_eq!(
            tagged_id(unrelated_ancestor, Preset::Episodes).unwrap(),
            None
        );
    }

    #[tokio::test]
    async fn resolves_remake_candidates_then_uses_the_chosen_series_and_episode() {
        use serde_json::json;
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind fixture");
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            for stream in listener.incoming().take(15) {
                let mut stream = stream.unwrap();
                let reader = BufReader::new(&mut stream);
                let first = reader.lines().next().unwrap().unwrap();
                let route = first.split_whitespace().nth(1).unwrap();
                let old = json!({"id": 1, "name": "Quantum Leap", "first_air_date": "1989-03-26", "poster_path": "/old.jpg"});
                let new = json!({"id": 2, "name": "Quantum Leap", "first_air_date": "2022-09-19", "poster_path": "/new.jpg",
                                "external_ids": {"imdb_id": "tt17043230"}});
                let avatar = json!({"id": 19995, "title": "Avatar", "release_date": "2009-12-18",
                                    "imdb_id": "tt0499549", "poster_path": "/avatar.jpg"});
                let (status, body) = if route.starts_with("/tv/2/season/2?") {
                    ("429 Too Many Requests", json!({}))
                } else if route.starts_with("/search/movie?") && route.contains("query=Denied") {
                    ("401 Unauthorized", json!({}))
                } else if route.starts_with("/search/movie?") && route.contains("query=Missing") {
                    ("404 Not Found", json!({}))
                } else {
                    let body = if route.starts_with("/search/tv?")
                        && route.contains("first_air_date_year=2022")
                    {
                        json!({"results": [new], "total_pages": 1})
                    } else if route.starts_with("/search/tv?")
                        && route.contains("query=Quantum+Leap")
                    {
                        json!({"results": [old, new], "total_pages": 1})
                    } else if route.starts_with("/search/tv?") && route.contains("query=Ghosts") {
                        json!({"results": [{"id": 99, "name": "Ghosts", "first_air_date": "2019-04-15"}], "total_pages": 2})
                    } else if route.starts_with("/search/movie?") && route.contains("query=Late") {
                        if route.contains("primary_release_year=2023") {
                            json!({"results": [], "total_pages": 1})
                        } else {
                            json!({"results": [{"id": 7, "title": "Late", "release_date": "2022-09-01"}], "total_pages": 1})
                        }
                    } else if route.starts_with("/search/movie?") {
                        assert!(
                            route.contains("primary_release_year=2009")
                                || route.contains("query=Picker"),
                            "{route}"
                        );
                        json!({"results": [avatar], "total_pages": 1})
                    } else if route.starts_with("/movie/19995?") {
                        avatar
                    } else if route.starts_with("/find/tt17043230?") {
                        json!({"tv_results": [new]})
                    } else if route.starts_with("/tv/1?") {
                        old
                    } else if route.starts_with("/tv/2?") {
                        new
                    } else if route.starts_with("/tv/2/season/1?") {
                        json!({"episodes": [
                            {"episode_number": 1, "name": "Pilot"},
                            {"episode_number": 2, "name": "Atlantis"},
                            {"episode_number": 3, "name": "Someone Up There Likes Ben"},
                        ]})
                    } else {
                        panic!("Unexpected route: {route}");
                    };
                    ("200 OK", body)
                };
                let body = body.to_string();
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                )
                .unwrap();
            }
        });
        let file = "/fictional/Quantum.Leap.S01E02.1080p.mkv".to_owned();
        let mut api = Tmdb::new("fixture-token".into(), base).unwrap();
        let preview = resolve(
            &mut api,
            Request {
                preset: Preset::Episodes,
                format: EPISODES.into(),
                sources: vec![
                    file.clone(),
                    "/fictional/Ghosts.S01E02.mkv".into(),
                    "/fictional/Quantum.Leap.2022.S01E02.mkv".into(),
                ],
                action: Action::Preview,
            },
        )
        .await;
        assert_eq!(preview.rows[0].matches.len(), 2);
        assert!(preview.rows[0].path.is_none());
        assert_eq!(preview.rows[1].matches.len(), 1);
        assert!(preview.rows[1].path.is_none());
        assert_eq!(preview.rows[2].selected_id, Some(2));
        assert_eq!(
            preview.rows[0].matches[1].poster_path.as_deref(),
            Some("/new.jpg")
        );
        let selected = resolve(
            &mut api,
            Request {
                preset: Preset::Episodes,
                format: EPISODES.into(),
                sources: vec![file],
                action: Action::Select {
                    id: 2,
                    season: None,
                    episode: None,
                },
            },
        )
        .await;
        assert_eq!(selected.rows[0].selected_id, Some(2));
        assert_eq!(
            selected.rows[0].matches[0].imdb_id.as_deref(),
            Some("tt17043230")
        );
        assert_eq!(
            selected.rows[0].path.as_deref(),
            Some("TV Shows/Quantum Leap {tmdb-2}/Season 01/Quantum Leap - S01E02 - Atlantis.mkv")
        );
        let ranges = resolve(
            &mut api,
            Request {
                preset: Preset::Episodes,
                format: EPISODES.into(),
                sources: vec![
                    "/fictional/Quantum Leap {tmdb-2}/Season 01/Quantum.Leap.S01E01-E03.mkv".into(),
                    "/fictional/Quantum.Leap.S01E01E02E03 {imdb-tt17043230}.mkv".into(),
                    "/fictional/Quantum.Leap.S01E01E03 {tmdb-2}.mkv".into(),
                    "/fictional/Quantum Leap {tmdb-1}/Season 01/Quantum.Leap.2022.S01E01.mkv"
                        .into(),
                ],
                action: Action::Preview,
            },
        )
        .await;
        let expected_range = Some(
            "TV Shows/Quantum Leap {tmdb-2}/Season 01/Quantum Leap - S01E01-E03 - Pilot & Atlantis & Someone Up There Likes Ben.mkv",
        );
        assert_eq!(ranges.rows[0].path.as_deref(), expected_range);
        assert_eq!(ranges.rows[1].path.as_deref(), expected_range);
        assert!(ranges.rows[2].path.is_none());
        assert!(
            ranges.rows[2]
                .message
                .as_deref()
                .unwrap()
                .contains("continuous range")
        );
        assert_eq!(ranges.rows[3].matches[0].id, 1);
        assert!(ranges.rows[3].selected_id.is_none() && ranges.rows[3].path.is_none());
        assert!(
            ranges.rows[3]
                .message
                .as_deref()
                .unwrap()
                .contains("disagrees")
        );
        let movie = resolve(
            &mut api,
            Request {
                preset: Preset::Movies,
                format: MOVIES.into(),
                sources: vec![
                    "/fictional/Avatar.2009.1080p.mkv".into(),
                    "/fictional/Avatar (2009) {tmdb-19995}/Avatar.2009.en.forced.srt".into(),
                    "/fictional/Avatar (2009) {tmdb-19995}/Avatar.2009.en.sdh.srt".into(),
                    "/fictional/Avatar (2009) {tmdb-19995}/Avatar.2009.en.2.forced.srt".into(),
                    "/fictional/Avatar (2009) {tmdb-19995} {tmdb-2}.mkv".into(),
                    "/fictional/Movies/Avatar (2009) {tmdb-19995}/Inception.2010.mkv".into(),
                ],
                action: Action::Preview,
            },
        )
        .await;
        assert_eq!(movie.rows[0].selected_id, Some(19995));
        assert_eq!(
            movie.rows[0].path.as_deref(),
            Some("Movies/Avatar (2009) {tmdb-19995}.mkv")
        );
        assert!(
            movie.rows[1]
                .path
                .as_deref()
                .unwrap()
                .ends_with(".en.forced.srt")
        );
        assert!(
            movie.rows[2]
                .path
                .as_deref()
                .unwrap()
                .ends_with(".en.sdh.srt")
        );
        assert!(
            movie.rows[3]
                .path
                .as_deref()
                .unwrap()
                .ends_with(".en.2.forced.srt")
        );
        assert!(movie.rows[4].path.is_none());
        assert!(
            movie.rows[4]
                .message
                .as_deref()
                .unwrap()
                .contains("Conflicting media IDs")
        );
        assert_eq!(movie.rows[5].matches[0].id, 19995);
        assert!(movie.rows[5].selected_id.is_none() && movie.rows[5].path.is_none());

        let search = resolve(
            &mut api,
            Request {
                preset: Preset::Movies,
                format: MOVIES.into(),
                sources: vec!["/fictional/unrelated.mkv".into()],
                action: Action::Search {
                    query: "Picker".into(),
                },
            },
        )
        .await;
        assert_eq!(search.rows[0].source, "/fictional/unrelated.mkv");
        assert_eq!(search.rows[0].matches[0].id, 19995);

        let auth_failure = resolve(
            &mut api,
            Request {
                preset: Preset::Movies,
                format: MOVIES.into(),
                sources: vec![
                    "/fictional/Denied.mkv".into(),
                    "/fictional/Unexpected.mkv".into(),
                ],
                action: Action::Preview,
            },
        )
        .await;
        assert!(auth_failure.rows.is_empty());
        assert_eq!(
            auth_failure.error.as_deref(),
            Some("TMDB rejected the API credential.")
        );

        let rate_limited = resolve(
            &mut api,
            Request {
                preset: Preset::Episodes,
                format: EPISODES.into(),
                sources: vec![
                    "/fictional/Quantum.Leap.2022.S01E02.mkv".into(),
                    "/fictional/Quantum.Leap.2022.S02E02.mkv".into(),
                    "/fictional/Unexpected.S01E02.mkv".into(),
                ],
                action: Action::Preview,
            },
        )
        .await;
        assert_eq!(rate_limited.rows.len(), 1);
        assert!(rate_limited.rows[0].path.is_some());
        assert!(
            rate_limited
                .error
                .as_deref()
                .unwrap()
                .contains("rate limiting")
        );

        let not_found = resolve(
            &mut api,
            Request {
                preset: Preset::Movies,
                format: MOVIES.into(),
                sources: vec![
                    "/fictional/Missing.mkv".into(),
                    "/fictional/Avatar.2009.mkv".into(),
                ],
                action: Action::Preview,
            },
        )
        .await;
        assert!(not_found.error.is_none());
        assert!(not_found.rows[0].message.is_some());
        assert!(not_found.rows[1].path.is_some());

        let other_year = resolve(
            &mut api,
            Request {
                preset: Preset::Movies,
                format: MOVIES.into(),
                sources: vec!["/fictional/Late.2023.mkv".into()],
                action: Action::Preview,
            },
        )
        .await;
        assert_eq!(other_year.rows[0].matches[0].id, 7);
        assert!(other_year.rows[0].selected_id.is_none() && other_year.rows[0].path.is_none());

        // A bad format fails the batch before any TMDB request (the fixture serves a fixed count).
        let bad_format = resolve(
            &mut api,
            Request {
                preset: Preset::Movies,
                format: "Movies/{titl}".into(),
                sources: vec!["/fictional/Avatar.2009.mkv".into()],
                action: Action::Preview,
            },
        )
        .await;
        assert!(bad_format.rows.is_empty());
        assert!(bad_format.error.unwrap().contains("unknown token {titl}"));
        server.join().unwrap();
    }
}
