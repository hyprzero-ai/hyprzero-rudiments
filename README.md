# HyprZero Rudiments Store

Rudiments are extensions for HyprZero. A Rudiment can add an effect, an instrument, a visual node, or a command for your project. This catalog connects each published version to its source and its platform downloads.

**[Browse the catalog](index.json)** · [Install a Rudiment](#install-a-rudiment) · [Publish your own](#publish-your-own)

![A rack of different modular controls with one lime module pulled forward.](.github/readme/store-cover.webp)

## Install a Rudiment

1. Open the [catalog](index.json), find the Rudiment you want, and check its minimum HyprZero version. If the `packages` object is empty, the first public release is still to come.
2. Follow the download link for your platform and extract the archive. Each download has a SHA-256 checksum in the catalog.
3. In HyprZero, open **Rudiments… → Install or update…**, select the folder containing `rudiment.json`, and enable the package.

## Publish your own

Keep the source and Store images in your own public GitHub repository. The [Rudiment Starter](https://github.com/hyprzero-ai/hyprzero-rudiment-starter) includes the manifest, Store card and submission workflow.

1. **Submit in one click.** Click **Submit to Rudiments Store** in your repository README (or open **Actions → Submit to Rudiments Store → Run workflow**). Your workflow automatically opens a submission pull request here and prints its link.
2. **Follow the checks.** The Store checks who can publish, scans Rust dependencies, builds and tests each declared platform using the official Hypr release CLI, scans the packages, and checks each one headlessly in Hypr. Your workflow waits for the result.
3. **Share the release.** When every check passes, the Store publishes the verified files to [GitHub Releases](https://github.com/hyprzero-ai/hyprzero-rudiments/releases), updates `index.json` and merges the PR.

The first accepted release reserves your `publisher/package-name` ID. Future versions can come from a renamed or different repository. Any contributor listed in the last accepted version can publish an update and change who can publish next. [Manifest and submission guide](CONTRIBUTING.md)
