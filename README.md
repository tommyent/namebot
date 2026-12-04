<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-on-dark.png">
    <img src="docs/assets/logo-on-light.png" alt="Namebot" width="300">
  </picture>
</h1>

Namebot matches movie and TV filenames against TMDB, then renames and moves the files to a media library folder using your naming format.

The Rust matcher uses [mnamer](https://github.com/jkwill87/mnamer) by [Jessy Williams](https://github.com/jkwill87) to parse media filenames.

macOS 14 or later, Apple silicon

Use **Namebot › Check for Updates…** to check for a new version.

![Namebot’s TV Episodes preset previewing new season folders and filenames for four Scrubs videos and an English subtitle](screenshot.png)

## Preview and move files

1. Save a TMDB API key or read access token in **Settings › Matching**. Namebot stores it in Keychain.
2. Pick **Movies** or **TV Episodes** and choose its destination folder the first time.
3. Drop media files or folders into the window, then click **Preview** to review the proposed destinations.
4. Resolve the flagged matches and conflicts, then click **Rename & Move** to move the ready files.

## Naming formats

Namebot asks for a destination folder the first time you use each preset. It remembers both folders and shows the current one above the list. **Change Folder…** picks a different one.

Settings › Naming has one format for Movies and one for TV Episodes. A format is a path inside that preset's folder, with `/` between folders. Namebot adds the file extension and any subtitle tags such as `.en.forced` itself.

| Token | Becomes | Presets |
|---|---|---|
| `{title}` | Movie or series title | Both |
| `{year}` | Release year, or first-air year for a series | Both |
| `{tmdb}` | TMDB ID tag, such as `{tmdb-12345}` | Both |
| `{season}` | Two-digit season number, such as `01` (`00` for specials) | TV |
| `{code}` | `S01E01`, or `S01E01-E03` for a multi-episode file | TV |
| `{episode title}` | Episode name; names in a range are joined with ` & ` | TV |

The `{tmdb}` tag follows the documented naming syntax for Plex movies and TV, Jellyfin metadata identifiers, Emby movies, and Kodi’s TMDB scrapers. Place the tag where your scanner expects it, or leave the token out of your format. [Plex movies](https://support.plex.tv/articles/naming-and-organizing-your-movie-media-files/) · [Plex TV](https://support.plex.tv/articles/naming-and-organizing-your-tv-show-files/) · [Jellyfin](https://jellyfin.org/docs/general/server/metadata/identifiers/) · [Emby movies](https://emby.media/support/articles/Movie-Naming.html#id-tags-in-folder--file-names) · [Kodi](https://kodi.wiki/view/Naming_video_files/Movies#Filename_identifiers)

When a value is missing, Namebot removes empty parentheses or brackets and a trailing ` - `. For an overlong TV path, it retries without the episode title. Leave a format field empty or click **Reset** to use the default. Preview again after changing a format.

Defaults:

```
Movies:      {title} ({year}) {tmdb}
             → Avatar (2009) {tmdb-19995}.mkv
TV Episodes: {title} {tmdb}/Season {season}/{title} - {code} - {episode title}
             → Scrubs {tmdb-295778}/Season 01/Scrubs - S01E01 - My Return.mkv
```

For a folder per movie, use `{title} ({year}) {tmdb}/{title} ({year})`.

## Working with the list

Open **Choose Match…** on an unmatched file to review the queue. **Use Match & Next** confirms the current file. For TV episodes, Namebot preselects the last confirmed show when it appears among the next file’s candidates. Press Return to confirm it. **Skip for Now** leaves the file unmatched. **Stop Review** closes the picker and keeps earlier choices.

Select rows with a click, ⌘-click, ⇧-click or ⌘A. While rows are selected, a bar under the list shows how many are selected and how many have conflicts, with the actions that apply to them: Keep Both, Replace…, Skip or Include, and Remove from List, plus Choose Match… or Change Match… when one row is selected. The File menu, the right-click menu and each row's own menu have the same actions. The File menu also has Preview (⇧⌘P) and Rename & Move. Delete removes the selected rows from the list.

## The same movie already in the library

For movies, Preview looks for another video or movie folder with the same `{tmdb-ID}` in the folder where the chosen naming format places movies. With the default format, this is the Movies preset’s destination. Review the conflict before moving the row.

- **Keep Both** moves the new file in beside the existing copy.
- **Replace…** moves the existing file or movie folder into a hidden `.Namebot Replaced …` backup folder beside it, then moves the new file in.

**File › Previous Copies…** lists backups with their size and date. Use **Scan Library…** to find older backups Namebot didn’t record. **Restore…** puts a backup back at its original path and saves any copy already there. **Remove Selected…** moves several backups to Trash together. If Trash is unavailable, you can separately confirm permanent deletion. After an interrupted restore, Namebot protects both versions until you restore one. Check files flagged as coming from an unfinished replacement with **Show in Finder**.

The same-title check applies to movie videos. Preview also checks for exact destination conflicts across the queue.

## Building and testing

Build the `Namebot` scheme in Xcode with Rust and Cargo installed. The build bundles the Rust matcher and generates its license notices from `Matcher/Cargo.lock`. You can read them in **Help › Acknowledgements**.

`sh Tests/run.sh` runs the offline matcher tests and both Swift suites. It builds the suites for macOS 14, the app's deployment target, so availability mistakes show up.
