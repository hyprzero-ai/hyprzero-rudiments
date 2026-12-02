# Submit a Rudiment

## From the Starter

1. Give your Rudiment its own publisher, package ID, name and version in its manifest.
2. Edit `store/listing.json` beside the manifest. Add any images to that same `store/` folder. Commit and push your work to your public GitHub repository.
3. In **your repository**, open **Actions → Submit to Rudiments Store → Run workflow**. Select the branch or tag to submit. The default manifest is `rudiment.template.json` at the repository root. For a package in a subdirectory or a manifest-only extension, enter its path, for example `effects/echo/rudiment.json`.
4. Open the finished run and click **Open Store submission** in its summary. GitHub opens a file containing your repository, the exact commit and the manifest path. Choose a new branch and open a pull request. GitHub offers a fork if you are an external contributor.

The run also prints the filename and JSON in case you want to create the file yourself. A new version gets a new submission. Keep the publisher and package ID when updating your Rudiment.

## Store card

The manifest supplies the title, publisher, package ID and version. Use `store/listing.json` for a short description and optional images. A card with only a `summary` is valid.

```json
{
  "summary": "Echoes that follow the project tempo.",
  "cover": { "path": "cover.webp", "alt": "The Echo delay panel" },
  "screenshots": [
    { "path": "screenshots/01-timing.png", "alt": "The timing controls set to dotted eighths" }
  ]
}
```

Image paths are relative to `store/`. Use PNG, JPEG or WebP. The cover represents the Rudiment in the catalog. Screenshots appear in the order you list them. Include only files you have committed. The images stay in your repository alongside that version.

## From an existing repository

The Starter workflow is optional. Add the same `store/listing.json` beside your manifest. Create one file in this Store at `submissions/<publisher>/<package>/<version>.json`, using the identity and version from your manifest. The example below illustrates the format.

```json
{
  "repository": "octo-audio/echo",
  "commit": "0123456789abcdef0123456789abcdef01234567",
  "manifest": "rudiment.template.json"
}
```

Use the full commit SHA (`git rev-parse HEAD` in your source checkout). Both `rudiment.template.json` and `rudiment.json` work. A public repository can contain several Rudiments, each with its own manifest and adjacent `store/`.

**[Open a new Store file](https://github.com/hyprzero-ai/hyprzero-rudiments/new/main)** and propose it in a pull request. You can also generate a prefilled link from a checkout of the Store with your repository, SHA and manifest path.

```sh
python3 scripts/store.py prepare OWNER/REPO COMMIT path/to/rudiment.json
```

## Review

CI checks the submission filename against the pinned manifest and reads the card and its referenced images. A submission to an existing version cannot replace its source. Maintainers verify the publisher on the first submission and check source ownership on updates. Approval of the listing and distribution of installable builds are separate steps.
