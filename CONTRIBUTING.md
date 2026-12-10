# Submit a version

Keep the Rudiment source in a public GitHub repository. Submissions use GitHub Actions OIDC, so no manual form or personal token is needed.

1. Set the publisher, package name, exact version and display name in your source manifest. Set `store.min_hypr` to the minimum desktop release, `store.targets` to the platforms you support, and `store.contributors` to the numeric GitHub IDs of people who can publish. Get your ID with `gh api user --jq .id`.
2. Write your summary in `store/listing.json` beside the manifest. Optionally add a cover and screenshots with a relative path and alt text. Use PNG, JPEG or WebP. Commit the source, the card, images and the `Cargo.lock` used to build the package.
3. In **your repository**, click **Submit to Rudiments Store** in the README (or open **Actions → Submit to Rudiments Store → Run workflow**), or push a `v*` tag if enabled in your workflow. The workflow requests a signed GitHub OIDC token, opens a submission pull request in this repository via the **HyprZero Rudiments** app, prints the PR link in the run log and summary, and waits for the Store checks to finish.

The first accepted submission reserves the pair `publisher/package-name`. Both `package.publisher` (`[a-z][a-z0-9-]*`, no dots) and `package.name` (`hyprzero-rudiment-<slug>`, lowercase letters, digits, `-` or `_`, no dots) are dot-free slugs. For a new package, `package.publisher` must match your GitHub repository owner in lowercase (reserved namespaces such as `hyprzero` are listed in `publishers.json`). Its author must be in the submitted contributor list and must have started the source workflow at that commit with write access. A later release can come from another repository, including a renamed repository or a different GitHub organization. Central checks the author against the **previous accepted list**. Any listed contributor can add or remove contributors in the next accepted release. A published version keeps its original files. Use a new version to change them.

## Source manifest

```json
{
  "store": {
    "min_hypr": "0.2.0-beta.5",
    "contributors": [12345, 67890],
    "targets": ["aarch64-apple-darwin", "x86_64-pc-windows-msvc"]
  }
}
```

Place this field alongside `package`, `version` and the Rudiment declarations in `rudiment.template.json`. Keep the manifest's `sdk` version: the catalog lists it, and HyprZero offers a version only to an app with the same SDK major. Native packages need Cargo source and its lockfile. Data-only submissions can also use `rudiment.json` with an empty artifacts object. For a package in a subdirectory, enter its repository-relative manifest path.

## Checks and release

Central downloads the official Hypr release CLI directly from the signed release feed (`https://dl.hyprzero.app/updates/beta.json`), verifies its SHA-256 digest, platform code signature (`codesign` on macOS, Authenticode on Windows) and `hypr --version`, and checks `store.min_hypr` against that release version.

On each submission pull request, Central:

1. Verifies the PR metadata, source repository visibility, contributor list and workflow run proof.
2. Runs Google OSV-Scanner on the submitted native project's `Cargo.lock`.
3. Tests and builds each declared platform with `hypr rudiment build --locked`.
4. Scans the archives, their unpacked contents and optional Store images with ClamAV.
5. Loads each verified package headlessly with `hypr rudiment check --json` on its target platform.
6. Uploads the exact scanned files to a GitHub Release, updates `registry/` and `index.json` on the PR branch, and merges the PR.

If a check fails, the PR stays open with a red check status and a comment explaining the reason, and the author's workflow fails with the same reason. Submitting a new run for the same version automatically closes the previous open PR for that version.

Central keeps the checked cover and screenshots with the platform downloads in the release. The Store card still loads if the author renames or moves the source repository.

## Set up Central

Before inviting authors, publish the Starter with its **Submit to Rudiments Store** workflow (`permissions: { id-token: write }`) and enable **Template repository** in the Starter’s GitHub settings.

Configure branch protection (ruleset) on `main` to allow the **HyprZero Rudiments** app and automated checks to merge verified submission PRs, and enable auto-merge in repository settings. Issues stay open for questions and discussion.

Maintainers can hide, restore or block a package from **Actions → Package status** (`delisted`, `listed`, `blocked`) with an optional reason and release deletion. Package IDs stay reserved in `registry/` after delisting or blocking.

For local checks run `ruby -Itests tests/test_store.rb`.
