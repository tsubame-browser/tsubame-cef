# Tsubame CEF

Build a macOS arm64 CEF SDK from pinned source in GitHub Actions. This repository can be public independently of the browser application. It contains no application code, signing credentials or browser profiles.

## Run a build

1. Publish this repository as `tsubame-cef` with `main` as its default branch. Enable GitHub Actions. Keep access to workflow changes and dispatch limited to trusted maintainers.
2. In **Actions → Build macOS arm64 CEF → Run workflow**, select `main`, then choose `baseline` or `size`. Keep **Publish** off for a first trial. The workflow only starts the compiler on a public repository. Normal pushes and pull requests run the small recipe tests.
3. Download `sdk-baseline` or `sdk-size` from that run within seven days. The artifact contains the SDK tarball, its SHA-256 and the generated GN settings. The build job summary records the expected digest. Archives and logs of a public build are public even with **Publish** off.
4. Enabling **Publish** at dispatch also creates a GitHub prerelease after success. Only the final Linux job has repository contents write permission. Its summary lists the tag `sdk-<variant>-<run id>-<attempt>` and digest for the browser QA workflow. The published SDK is experimental and is not a signed browser release.

Both variants build CEF 158.0.7 with Chromium 158.0.8127.108, fetch Chromium PGO profiles and use the default codec selection. Only `optimize_for_size` changes. The `size` variant is an experiment. Measure memory, latency and compatibility before drawing conclusions. Check for newer Chromium fixes before distribution.

## Runner requirements

The [hosted Apple Silicon runner](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) uses `xcode-27` with Xcode 27.0. Its advertised capacity falls short of [CEF's recommended build machine](https://github.com/chromiumembedded/cef/blob/master/docs/automated_build_setup.md#macos-configuration). **Never run the preparation script on your Mac.** It reclaims disk space from preinstalled SDKs and simulators exclusively on disposable GitHub-hosted macOS runners. Image changes, available memory, disk, network and artifact limits can still stop a build.

The build uses at most eight six-hour jobs. After five hours including setup, Ninja stops and the job streams the checkout and partial output into compressed chunks. The next job verifies the checksums and source pins before resuming. Checkpoints stay for one day. Re-run a failed job before the prior checkpoint expires. A new workflow run starts from scratch. If all eight jobs are exhausted, the build fails explicitly. SDK releases are never created from a partial build.

Review [Actions billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions) and organizational policies before use. No external credentials or private repository access are required.

## Development

Use Python 3.13, Bash, tar, split and zstd. The following commands do not download Chromium or change installed developer tools.

```sh
VARIANT=size scripts/cef-build.sh config
python3 -m unittest discover -s tests
bash tests/checkpoint.sh
```

When upgrading, update `CEF_VERSION`, the CEF, Chromium and depot_tools revisions, the automation script checksum, and any SDK or runner requirements. Coordinate the browser's Rust bindings and API checks with the new SDK.

## Attribution

The checkpoint strategy, build driver and workflow are adapted from [anomalyco/cef-builds at 86a7f32](https://github.com/anomalyco/cef-builds/tree/86a7f32b97a3736078fc7fdd181fb4718cea9f74). The [MIT license](LICENSE) covers these scripts. CEF and Chromium retain their own licenses. This build omits the upstream project's additional proprietary codec configuration, cross-run object reuse and automatic publishing.
