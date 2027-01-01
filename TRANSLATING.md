# Translating MGT Launcher

MGT Launcher is written in English. Translations live in one file, `resources/Localizable.xcstrings` (Apple's String
Catalog, JSON): every English text with its translations. macOS shows the Mac's language and falls back to English for
any text that has no translation yet, so a partial translation is fine.

## Adding or improving a language
- Edit `resources/Localizable.xcstrings` (Xcode opens it as a table; any JSON editor works), or use the project's
  translation page once it is set up.
- `%arg` and `%@` are filled in by the app (a game name, a number). Keep them, in the order your language needs.
- Texts with plural forms (1 game / 3 games) have one entry per form.

## Tone
- Plain, short words, like the English. Say "Graphics", not driver or API names.
- Don't translate: game names, store names (GOG, Epic Games, Amazon Games), graphics names (Mullion, MTLd3D, DXVK,
  KosmicKrisp, MoltenVK, WineMetalGL), Wine, file names and paths, keyboard shortcuts.

## Testing a language
- Build the app (see BUILDING.md), then start it in your language:
  `open "work/MGT Launcher.app" --args -AppleLanguages "(de)"` (your language code instead of `de`).
- Check that texts fit their buttons and windows; long words may need a shorter wording.

## For developers
- After changing UI text, run `scripts/update_strings.sh`: it adds new English texts to the catalog and keeps the
  translations. Commit the catalog with the change.
- Texts built in code (alerts, status lines) must use `String(localized:)` with the variable parts interpolated, so
  they reach the catalog.
