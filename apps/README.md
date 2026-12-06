# ORION apps

Every app approved in the ORION App Store lives here, one folder each, with
the files exactly as they go on the microSD card:

```
apps/<name>/
  <name>.lua        the app
  data/<name>/...   its icon, modules and other files
  store.json        title, version, author, licence, as in the store
  LICENSE           the licence the author picked when publishing
```

The folder has the same layout as `/apps/` on the card: copy its
`<name>.lua` and its `data/` folder into `/apps/`, or open it in the emulator
of the SDK:

```
./orion-emu ./card apps/<name>.lua
```

**This folder is written by a bot.** A GitHub Action
(`.github/workflows/apps.yml`) copies the store's approved apps here every
hour. Changes made directly in `apps/` are overwritten at the next copy.

**To improve an app**, fork this repository and change its folder. Then:

- open a pull request, so its author sees it and can publish a new version
  from the Companion; or
- publish your version from the Companion under a new name, crediting the
  original author as its licence asks.

Only apps whose author chose a licence are copied. An app published before
licences existed shows up here once its author picks one in the Companion.
The `index.json` file lists every app, for tools.
