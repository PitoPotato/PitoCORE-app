# Taking part

Bugs, ideas, translations and code are welcome. By sending a change you agree that it is shared under the
[license](LICENSE) of the project.

## A bug

Open an [issue](https://github.com/PitoPotato/PitoCORE-app/issues) with the versions of app and core, the system on both
ends, what you did and what happened. `pitocore doctor` helps for problems on a machine. Leave out names of your machines,
tailnet addresses, tokens and pairing codes. Report security problems privately with
[Report a vulnerability](https://github.com/PitoPotato/PitoCORE-app/security/advisories/new).

## A translation

The texts are in `app/assets/i18n`, one file for each language. The English text is on the left, yours on the right.

- Keep `{names}` in braces as they are.
- A text about a number has one line for each plural form of the language: `one`, `few`, `many`, `other`.
- Keep texts on buttons short, and names such as Docker, Tailscale and PitoCORE unchanged.

`flutter test test/i18n_test.dart` checks the files. For a new language, please open an issue first.

## Code

- One change in each pull request, with a test when behaviour changes. For something large, open an issue first.
- App: `flutter analyze` and `flutter test` in `app/`. Write every text in English inside `tr` or `trn`.
- Core: `python -m unittest` for the files in `core/tests`. Update `docs/core-api.md` with every change of the API.
- No new dependency without talking about it first. Never commit a real token, key, address or name of a machine.
