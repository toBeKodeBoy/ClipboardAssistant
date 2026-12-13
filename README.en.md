[中文](README.md) | **English**

# Clipboard Assistant

A menu-bar app for **macOS 14 and later**. It keeps clipboard history on this Mac so you can search, preview, and paste items back into the frontmost app.

The app has no Dock icon. After launch, open it from the menu bar at the top of the screen. This version supports local history, grouped text snippets, and history import and export. It does not provide history tags, custom capture rules, sync, OCR, accounts, or automatic updates.

## Features

- Records text, rich text, images, and file references, checking the clipboard about every 400ms.
- Search by content, title, and source app name. Filter by text, images, files, or pinned items.
- Preview history, pin frequent items, delete records, and reveal files in Finder. Each item shows the source app icon, name, and a relative time. A removed app, or an item with no bundle id, uses a generic app symbol.
- Paste the original types, paste plain text, or copy to the clipboard only.
- Pause capture, exclude apps, and clean up by item count, age, and image size.
- Manage grouped text snippets, search by keyword, and fill in `{{name}}` variables. A complete text history item can be saved as a snippet.
- Export history as a JSON backup or a TXT file, and preview, deduplicate, and restore history from JSON.
- Configure launch at login, the global shortcut, appearance, paste behavior, and panel position.

## Run from source

You need macOS 14 or later and an Xcode that includes the macOS 14 SDK. Open `ClipboardAssistant.xcodeproj` in Xcode and run the `ClipboardAssistant` scheme.

Or, from the repository root:

```bash
xcodebuild -project ClipboardAssistant.xcodeproj -scheme ClipboardAssistant -destination 'platform=macOS' -derivedDataPath /tmp/ClipboardAssistantDD build
open /tmp/ClipboardAssistantDD/Build/Products/Debug/ClipboardAssistant.app
```

Local debugging uses an ad-hoc signature and does not enable the App Sandbox. Quit the running `ClipboardAssistant` process before replacing it with a new build. Signing and notarization for distribution are described in [Packaging/notarize.md](Packaging/notarize.md).

## First launch

1. Launch the app and find the clipboard icon in the menu bar.
2. For automatic paste, allow “Clipboard Assistant” in System Settings → Privacy & Security → Accessibility. Until it is allowed, the menu-bar icon shows a dot and a click opens the permission guide, which can open System Settings. History is still recorded, and copying still works. Right-click, or Control-click, still opens the menu.
3. Copy something in another app. It appears in history shortly afterward.
4. Press **⌘⇧V** to open the main panel, search or select an item, and press Return to paste it back into the previous app.

The menu-bar menu lists the 10 most recent items, plus Open Panel, Pause, and Settings.

### Paste and copy

- **Return**: paste the original types. If General settings use “Copy only”, this only copies.
- **⌘Return**: copy only, without automatic paste.
- **⇧Return**: paste plain text.
- **Context menu → Copy as Plain Text**: write plain text to the clipboard only.
- **Delete**: delete the current item. A pinned item asks for confirmation before it is deleted. A single deletion can be undone with ⌘Z until the panel closes.
- **⌘Delete**: clear all history. The confirmation states the count and includes pinned items. Cancel deletes nothing. The dialog does not appear when history is empty. While the search field is being edited, this shortcut still clears history.

If automatic paste fails, the panel shows “Couldn't paste automatically. Copied — paste it yourself.” Switch back to the target app and press ⌘V.

The global shortcut that opens the main panel defaults to ⌘⇧V and can be changed in Settings. ⌘C, ⌘V, ⌘X, and ⌘Q alone are rejected. This shortcut always opens the panel at the center of the screen under the pointer. Open Panel in the menu follows the Panel Position setting. Pause and resume can use a separate shortcut, which is not registered by default.

## Snippets

Switch to Snippets at the top of the main panel to create, edit, and delete plain-text snippets and organize them in groups. “Save as snippet” on a complete text history item creates an independent copy.

- A normal search matches inside the current group. `;keyword` matches a snippet keyword across groups. English matching ignores case, and the snippet is copied or pasted only after you confirm.
- Use `{{name}}` in the body to define a variable. Fill in the variables when using the snippet, then confirm the preview. Values entered for variables are not saved in the snippet library.
- Deleting a group moves its snippets to Ungrouped and does not delete their content.
- Clearing history and history retention do not affect snippets. History import and export do not include the snippet library.

## History import and export

The bottom of the history panel has Export History… and Import History…. Settings → Storage has Export All History… and Import History….

### Export a backup

1. Search or filter in the history panel, then click Export History…. The default export is the current result, and you can switch to all history. Settings defaults to all history.
2. Choose a format. **JSON** keeps history content, supported payloads, source, time, and pin state, and can be restored. **TXT** is for reading and can only be exported.
3. Choose where to save it. Export shows progress and can be cancelled. Items captured after the export starts are not added to that backup.

A backup contains history in plain text and local paths. Keep the file yourself. File history stores references and does not copy the original files. Oversized history remains preview-only, and a backup cannot restore original content that was never saved. A backup does not include snippets, settings, or diagnostics.

### Restore from JSON

1. Click Import History… and choose a JSON backup this app supports.
2. Check the preview counts: total, duplicates inside the file, duplicates already stored locally, new items, and items retention would remove. History is not changed before you confirm.
3. If retention would remove existing history, confirm that explicitly before importing. If history or retention settings change, confirm the preview again.
4. Read the result counts for items written, kept, skipped as duplicates, and removed. The transaction cannot be cancelled once it is being committed.

Importing again does not overwrite the content, source, time, or pin state of a local duplicate. Import does not write the system clipboard and does not open or read referenced files. A reference can break if the file moves or disappears. If format, payload, or resource checks fail, the whole batch is rejected. A write failure rolls back.

An archive may be at most **512 MiB**. Decoded payloads and previews together may be at most **256 MiB**, with at most **10,000 items** and **40 MP** per image. Preview payloads currently stay in memory and are written to a temporary area after confirmation. Performance of a large backup near these limits still needs to be checked on a real machine. Narrow the export if a backup is over the limit.

History tags and rule settings have been removed. Rules in an old database no longer run. Old tags are accepted only as metadata in old backups: they are not shown, they do not affect search or filters, and new items are not tagged.

## Privacy and local data

History is stored on this Mac:

```text
~/Library/Application Support/ClipboardAssistant/
```

The default privacy settings skip:

- Copies from Keychain Access, the system Passwords app, 1Password, 1Password 7, and Bitwarden.
- Content marked concealed, or marked with `org.nspasteboard.TransientType`.
- Clipboard changes during secure input, and for 1 second after secure input ends.
- Changes while recording is paused, and content this app writes back itself.

Settings → Privacy manages excluded apps, concealed markers, and secure-input options, and shows whether recording is on or paused. The menu bar can pause or resume recording. Pause duration can be until you resume, 15 minutes, or 1 hour. General settings can assign a separate global shortcut to pause.

Logs, and the diagnostics JSON exported from Settings → About, do not contain clipboard text. File history stores a file reference, not a backup of the file contents.

## Retention and content limits

The defaults are **500 items**, **30 days**, and **200MB** for images that are not pinned.

- Expired items are removed by creation time. When the item count or image size is over the limit, the least recently used unpinned items are removed first.
- Pinned items are exempt from the count, age, and image-size limits.
- Settings can change the count and the number of days, or leave the count unlimited and keep items forever. The image-size limit stays at 200MB.
- Text larger than 1MB, or an image larger than 10MB, keeps only a preview. That history item cannot be copied or pasted back in full.
- **⌘Delete** in the main panel and Clear All History in Settings delete every history item, **including pinned items**. They do not delete the snippet library.

## Development and tests

Run the tests from the repository root:

```bash
xcodebuild -project ClipboardAssistant.xcodeproj -scheme ClipboardAssistant -destination 'platform=macOS' -derivedDataPath /tmp/ClipboardAssistantDD test
```

Unit tests live in `Tests/` and do not start the menu-bar app. Changes to retention, hashing, privacy, or paste mode need matching assertions.

History import and export have a separate test run and line-coverage checks:

```bash
bash scripts/test-history-transfer.sh

# Replace the result path with an Xcode result bundle from a run that enabled code coverage
bash scripts/check-history-transfer-coverage.sh /path/to/Test.xcresult
bash scripts/check-database-recovery-coverage.sh /path/to/Test.xcresult
```

Add `-enableCodeCoverage YES` to the full test command when you need coverage. If you pass `-resultBundlePath`, use a result directory that does not already exist. The archive script checks five archive files. The corrupt-database recovery script checks only `DatabaseRecovery.swift`. Neither is coverage for the whole app or for branches. The latest recorded code check was 127 tests passing and 1185/1185 lines covered in the archive modules. Details and known limits are in the [validation notes](docs/rules-history-v1.1/validation.md).

A full pass on macOS 14 hardware, a full VoiceOver pass, and large-backup performance are not all accepted yet. Passing automated tests does not replace those checks.

### Layout

- `App/`: entry point, menu bar, and panel assembly.
- `Domain/`: item model, hashing, search, and retention.
- `Features/`: capture, history panel, import and export, snippets, paste, privacy, and settings.
- `Storage/`: SQLite database and payload files.
- `Platform/`: global hotkeys, Accessibility, login items, and the frontmost app.
- `Tests/`: logic and storage tests.
- `Packaging/`: distribution signing and notarization notes.

Interface copy goes through `L10n.text(zh:en:)`. Directories and symbols stay in English. The full editing rules are in [AGENTS.md](AGENTS.md).

## Related documents

- [Requirements](docs/requirements.md)
- [Technical design](docs/technical-design.md)
- [Feature checklist](docs/剪切板助手%20功能清单.md)
- [History import and export validation](docs/rules-history-v1.1/validation.md)
- [Snippets implementation notes](docs/snippets-v1.1/implementation.md)
- [Feature checklist v1.1](docs/剪切板助手%20功能清单%20v1.1.md)
- [Feature checklist v1.2](docs/剪切板助手%20功能清单%20v1.2.md)
- [Contributor guide](AGENTS.md)
- [Signing and notarization](Packaging/notarize.md)

When a requirements or design document disagrees with the implementation, the current code and `AGENTS.md` win.
