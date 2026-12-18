# Distribution plan

**Status: mostly a plan.** Written on 17 December 2026, when the latest release was v0.1.0. Step 3 is done: it was added to the release workflow on 18 December 2026, and v0.1.1 was the first release with an attestation. Nothing else on this page is done.

Installing GameHush today means downloading a zip and getting past a macOS warning in System Settings. This page says what it takes to remove the warning and to offer a one-command install, and in which order.

## Where it stands

- `scripts/build-app.sh` signs the app ad hoc. There is no Developer ID and the app is not notarized, so macOS blocks it the first time it is opened. Steps 3 and 4 of the README's install section exist only because of that.
- Pushing a tag runs `.github/workflows/release.yml`, which attaches the zip and a `.sha256` file to the release. Since v0.1.1, it also makes a build provenance attestation for the zip (step 3). v0.1.0 has none.
- The checksum sits next to the zip. It catches a broken download, but not a zip that someone swapped. The attestation catches that, for anyone who checks it with the GitHub CLI.
- No package manager knows about GameHush.

## The plan in short

| Step | What it gives | What it needs |
|---|---|---|
| 1. Developer ID signing and notarization | No macOS warning | Apple Developer Program, $99 a year |
| 2. Own Homebrew tap | A one-command install, and updates with `brew upgrade` | Step 1 |
| 3. Build attestation | Proof that the zip was built by this repo's CI from the tagged commit | Nothing. In the release workflow since 18 December 2026 |
| 4. Official Homebrew cask | A shorter install command | Step 1, 30 days and enough stars |

## Decision first

Step 1 needs a paid Apple developer account, and the maintainer has to decide whether to get one:

- It costs $99 a year.
- The account holder's legal name becomes part of the app's signature and is visible to anyone who inspects the app.

There is no free way to remove the warning. Without step 1, steps 2 and 4 are not worth doing: Homebrew marks every cask download as quarantined, and its option to skip that was removed. A tap would then lead to the same blocked app. See [Without an Apple account](#without-an-apple-account) for what is left.

## Step 1: Developer ID signing and notarization

### One-time setup, by hand

1. Enroll in the [Apple Developer Program](https://developer.apple.com/programs/) as an individual.
2. Create a **Developer ID Application** certificate and export it with its private key as a `.p12` file with a password.
3. Create an App Store Connect API key for the notary service. Keep the key ID, the issuer ID and the `.p8` file, which can be downloaded only once. Which role the key needs has not been checked. An Apple ID with an app-specific password and the team ID works too.
4. In the GitHub repository, create an environment named `release` with the maintainer as required reviewer, and add the secrets to it:

| Secret (proposed name) | Contents |
|---|---|
| `DEVELOPER_ID_P12_BASE64` | The `.p12` file, base64-encoded |
| `DEVELOPER_ID_P12_PASSWORD` | Its password |
| `NOTARY_KEY_P8_BASE64` | The `.p8` file, base64-encoded |
| `NOTARY_KEY_ID` | The key ID |
| `NOTARY_ISSUER_ID` | The issuer ID |

### Changes to `scripts/build-app.sh`

- Take the signing identity from an environment variable, for example `GAMEHUSH_SIGN_IDENTITY`. Without it, sign ad hoc as today, so that contributors and "Build it yourself" keep working.
- With an identity, sign the helper first and then the bundle, as today, but with the hardened runtime and a timestamp. Notarization requires both:

  ```sh
  codesign --force --options runtime --timestamp --sign "$GAMEHUSH_SIGN_IDENTITY" \
      --identifier "$bundle_id.guard" "$app/Contents/MacOS/gamehush-guard"
  codesign --force --options runtime --timestamp --sign "$GAMEHUSH_SIGN_IDENTITY" "$app"
  ```

- No entitlements should be needed. The private hotkey calls come from Apple's own SkyLight framework, which the hardened runtime lets an app load, and the helper and the user's scripts are separate processes. This is expected, not tested.
- The zip that ships has to be made after stapling (below), so building, signing and packing need to become separate stages of the script, or separate scripts.

### Notarize and staple

`notarytool` and `stapler` come with the Command Line Tools. Full Xcode is not needed.

```sh
# Submit a zip of the signed app and wait for the verdict.
xcrun notarytool submit "dist/GameHush-$version.zip" \
    --key AuthKey.p8 --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" --wait

# Attach the ticket to the app. A zip cannot be stapled.
xcrun stapler staple dist/GameHush.app

# Zip again: the stapled app is the one that ships. Then make the checksum.
ditto -c -k --norsrc --keepParent dist/GameHush.app "dist/GameHush-$version.zip"
```

Checks to add after that:

```sh
codesign --verify --strict --deep --verbose=2 dist/GameHush.app
xcrun stapler validate dist/GameHush.app
spctl --assess --type execute --verbose=2 dist/GameHush.app   # expect "source=Notarized Developer ID"
```

If the notary service rejects the app, `xcrun notarytool log <submission ID>` with the same key options prints the reasons.

**Not known yet:** whether the notary service accepts GameHush. The app looks up two private SkyLight functions at run time. Notarization is an automated malware scan, not App Store review, so this should pass, but only the first submission will tell.

### Changes to `.github/workflows/release.yml`

- Today the `package` job builds code from the repository and therefore gets no write access and no secrets. Keep that. Add a `sign` job between `package` and `attest` that runs on macOS in the `release` environment, takes the built app, and signs, notarizes, staples, zips and checksums it. `attest` and `publish` then have to take the zip from `sign`, so that the attestation is for the zip that ships.
- `actions/upload-artifact` does not keep file permissions. Pack the app into a tar file before handing it from one job to the next, or the executables lose their executable bit.
- In the `sign` job, import the certificate into a temporary keychain and remove it in a step that always runs:

  ```sh
  security create-keychain -p "$KEYCHAIN_PASSWORD" build.keychain
  security set-keychain-settings -lut 3600 build.keychain
  security unlock-keychain -p "$KEYCHAIN_PASSWORD" build.keychain
  security import certificate.p12 -P "$DEVELOPER_ID_P12_PASSWORD" -t cert -f pkcs12 \
      -k build.keychain -T /usr/bin/codesign
  security set-key-partition-list -S apple-tool:,apple: -k "$KEYCHAIN_PASSWORD" build.keychain
  security list-keychains -d user -s build.keychain
  ```

- Pin new actions by commit, as the existing ones are.
- Remove the paragraph about notarization from the release notes the workflow writes.

### Before the first signed release

The hardened runtime changes how the app runs, so the [safety rule](ARCHITECTURE.md#safety-rule) has to be shown to hold again with a Developer ID build:

- [ ] `scripts/test.sh` passes.
- [ ] With a real full-screen game: the shortcut goes off, and comes back when leaving the game, when quitting GameHush, and after GameHush is force-killed (the helper restores it).
- [ ] The zip downloaded from the release opens on a Mac with one "downloaded from the internet" question and no trip to System Settings.
- [ ] Launch at login still works after updating from v0.1.0. The signature changes from ad hoc to Developer ID, and whether the login item survives that is not known. If it does not, the release notes should say to turn it off and on again.

### README changes that follow

- **Install**: drop steps 3 and 4 and the paragraph about Apple's guide.
- **Update**: drop the sentence about repeating step 4.
- **Build it yourself**: say that a self-built app is signed ad hoc and is still blocked on other Macs.
- The header comment of `scripts/build-app.sh`.

## Step 2: Own Homebrew tap

1. Create a public repository `MelihErduran/homebrew-tap` with one file, `Casks/gamehush.rb`.
2. People then install with:

   ```sh
   brew install --cask meliherduran/tap/gamehush
   ```

   Since Homebrew 6, taps other than Homebrew's own need explicit trust. Installing by the full name, as above, trusts this one cask, so it stays one command.

A draft of the cask. It has not been through `brew style` or `brew audit --cask --new` yet:

```ruby
cask "gamehush" do
  version "0.2.0"
  sha256 "<sha256 of GameHush-0.2.0.zip>"

  url "https://github.com/MelihErduran/GameHush/releases/download/v#{version}/GameHush-#{version}.zip"
  name "GameHush"
  desc "Turns off the Spotlight shortcut while Game Mode is on"
  homepage "https://github.com/MelihErduran/GameHush"

  depends_on macos: :tahoe
  depends_on arch: :arm64

  app "GameHush.app"

  uninstall quit: "io.github.meliherduran.GameHush"

  zap trash: [
    "~/Library/Application Support/GameHush",
    "~/Library/Preferences/io.github.meliherduran.GameHush.plist",
  ]
end
```

Notes:

- `uninstall quit:` also runs on `brew upgrade`. It sends the normal quit event, the same as Command-Q, so GameHush puts everything back before it is replaced. Check this once during a game.
- `zap` deletes the hooks folder. `brew uninstall --zap --cask gamehush` then replaces step 4 of the README's uninstall section, which needs the same warning about copying scripts first.
- Whether uninstalling removes the Launch at login item has not been checked.
- Each release needs the cask's `version` and `sha256` updated. Do it by hand at first. Later the release workflow can do it, with a token that can write only to the tap repository.
- Updates through `brew upgrade` mean GameHush itself still needs no network access.

README changes: put the `brew` command first in Install, keep the zip as the second way, and add `brew upgrade --cask gamehush` to Update.

## Step 3: Build attestation

Independent of the other steps and free for a public repository. Added to the release workflow on 18 December 2026 and first used for v0.1.1.

- A new job, `attest`, runs between `package` and `publish`. It downloads the `release` artifact, checks the checksum the same way `publish` does, and runs `actions/attest` v4.2.2 on the zip only, not on the `.sha256` file. With no SBOM or predicate inputs, that action makes a SLSA build provenance attestation.
- The plan first named `actions/attest-build-provenance`. Since v4 that action only wraps `actions/attest`, and its README says new work should use `actions/attest`.
- The job has only `id-token: write` and `attestations: write`. The action's README also lists `artifact-metadata: write`, but that is for storage records, which the action makes only with `push-to-registry: true` and only for repositories owned by an organization.
- It is a job of its own so that the job that can sign does not build: it checks out nothing and runs no code from the repository. `publish` waits for it, so a release is never published without an attestation. If `attest` fails, re-running the failed jobs should be enough, without a new tag. That is expected, not tested.
- The workflow does not verify the attestation itself. If such a check failed on a detail of the token's permissions, it would block a release that could only be fixed with a new tag.
- Anyone can check a download with the GitHub CLI. It has to be signed in with `gh auth login`; signed out, it refuses.

  ```sh
  gh attestation verify GameHush-<version>.zip --repo MelihErduran/GameHush \
      --signer-workflow MelihErduran/GameHush/.github/workflows/release.yml
  ```

  With only `--repo`, it accepts an attestation made by any workflow in this repository. `--signer-workflow` narrows that to `release.yml`. Tried on 18 December 2026 with an attested release file of another project (GitHub CLI 2.106.0): with the right workflow it passed, with a wrong one it was refused.
- The README's install section has the command, after the checksum instructions.

Tested with v0.1.1 on 18 December 2026:

- [x] The command above passed on the zip downloaded from the release. It named `.github/workflows/release.yml@refs/tags/v0.1.1`, and the attestation records commit d6ecfcb, which the tag points to.
- [x] The same zip with one byte added was refused: GitHub has no attestation for its digest.
- [x] The README no longer says the check is untested.

## Step 4: Official Homebrew cask

This shortens the command to `brew install --cask gamehush`. Homebrew's rules, read from the documentation that ships with Homebrew 7.0.21:

- The app must pass Gatekeeper, so step 1 comes first.
- The repository must be at least 30 days old.
- It needs 75 stars, 30 forks or 30 watchers. If the repository's owner submits the cask, it needs 225 stars, 90 forks or 90 watchers instead.

On 17 December 2026 the repository was a few days old and had 1 star. Until this is in reach, the own tap does the job.

## Without an Apple account

If the answer to the decision above is no:

- Step 3 does not depend on the decision, and it is done.
- The install steps with a downloaded zip, Launch at login, and restarting the Mac during a game were tested on 18 December 2026, and the README says so. Logging out during a game is still not tested.
- A Homebrew *formula* that builds GameHush from source would not be quarantined. It is an untested idea with drawbacks: the user needs Swift 6.2, and the app would live inside Homebrew's folders instead of Applications.

## Not planned

- **Mac App Store**: it requires the App Sandbox and forbids private system calls. GameHush needs one to switch the shortcut.
- **npm**: it distributes JavaScript packages, not Mac apps.
- **An updater inside the app**: it would need network access, which GameHush promises not to use. Homebrew covers updates.
- **A disk image instead of the zip**: nicer to look at, but once the app is notarized the zip works just as well.

## Sources

Checked on 17 December 2026:

- Homebrew 7.0.21's own documentation: [Acceptable Casks](https://docs.brew.sh/Acceptable-Casks), [Package Acceptance Policy](https://docs.brew.sh/Package-Acceptance-Policy), [Tap Trust](https://docs.brew.sh/Tap-Trust) and the [Cask Cookbook](https://docs.brew.sh/Cask-Cookbook).
- Apple: [Notarizing macOS software before distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) and [Developer ID](https://developer.apple.com/developer-id/). The signing and notarization commands above are written from these and have not been run for GameHush.

Checked on 18 December 2026, for step 3:

- [`actions/attest`](https://github.com/actions/attest) v4.2.2: its README, its `action.yml`, which says `subject-path` takes a glob, and its source, which expands the glob with `@actions/glob`.
- The help text of `gh attestation verify` in GitHub CLI 2.106.0, and its output for a release file of another project, with and without `--signer-workflow`.
