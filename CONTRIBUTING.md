# Submit a version

Keep the Rudiment source in a public GitHub repository. Sign in to GitHub to send the submission. GitHub supplies the workflow token automatically.

1. Set the publisher, package name, exact version and display name in your source manifest. Set `store.min_hypr` to the minimum desktop release, `store.targets` to the platforms you support, and `store.contributors` to the numeric GitHub IDs of people who can publish. Get your ID with `gh api user --jq .id`.
2. Write your summary in `store/listing.json` beside the manifest. Optionally add a cover and screenshots with a relative path and alt text. Use PNG, JPEG or WebP. Commit the source, the card, images and the Cargo.lock used to build the package.
3. In **your repository**, open **Actions → Submit to Rudiments Store → Run workflow**. Select your branch or tag and the path to the manifest. In the run summary, click **Submit to Rudiments Store** and send the filled-in GitHub form. The form records the exact commit. The issue shows the result and links to the checks.

The first accepted submission reserves the pair `publisher/package-name`. Its author must be in the submitted contributor list and must have started the source workflow at that commit with write access. A later release can come from another repository, including a renamed repository or a different GitHub organization. Central checks the author against the **previous accepted list**. Any listed contributor can add or remove contributors in the next accepted release. A published version keeps its original files. Use a new version to change them.

## Source manifest

```json
{
  "store": {
    "min_hypr": "0.2.0-beta.2",
    "contributors": [12345, 67890],
    "targets": ["aarch64-apple-darwin", "x86_64-pc-windows-msvc"]
  }
}
```

Place this field alongside `package`, `version` and the Rudiment declarations in `rudiment.template.json`. Native packages need Cargo source and its lockfile. Data-only submissions can also use `rudiment.json` with an empty artifacts object. For a package in a subdirectory, enter its repository-relative manifest path.

## Checks and release

Central runs Google OSV-Scanner on the submitted native project's Cargo.lock, tests and builds on every selected system, scans the archives, their unpacked contents and optional Store images using ClamAV from Dell’s malware-scanner image, then asks a fresh Hypr host on each platform to load its package. A clean runner verifies the scanned SHA-256 digests, merges the acceptance record and uploads the same files to a GitHub release. Only a public release with matching asset digests enters `index.json`. The index keeps the source, minimum Hypr version, contributors and platform downloads for every version.

Fix a blocking finding and submit a new commit. If the service was unavailable, reopen your issue to retry its exact request. Scanner service failures are also retried automatically.

Central keeps the checked cover and screenshots with the platform downloads in the release. The Store card still loads if the author renames or moves the source repository.

## Set up Central

Before inviting authors, publish the Starter with its **Submit to Rudiments Store** workflow and enable **Template repository** in the Starter’s GitHub settings.

Enable Issues and Actions, and enable **Allow GitHub Actions to create and approve pull requests**. The release bot must be able to merge its own data-only PRs to the default branch. Submissions begin through Issues, so a new contributor can submit without a maintainer approving a fork workflow. The submit action in author repositories uses no cross-repository token.

Before opening submissions for a new host version, run **Build Rudiments Store host tools** in the Hypr source repository. Publish its native binaries in Central under the release tag `host-tools-v<desktop-version>`. Keep the asset names from that workflow. Set `HOST_VERSION` in `scripts/catalog.rb` to the tested release. Central checks GitHub’s asset SHA-256 and the binary’s reported desktop version before use. This is a one-time setup per host release.

For local checks run `ruby -Itests tests/test_store.rb`.
