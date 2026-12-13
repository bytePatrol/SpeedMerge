# SpeedMerge release workflow

Use `./build.sh` for an ad hoc signed local build and `swift test` for tests.

## Distribution build

Run a distribution build only at the owner's explicit request. Read the owner's
Apple signing and notarization policy, kept outside this public repository. Ask
the owner for it if it is unavailable.

1. Update `CFBundleShortVersionString` and `CFBundleVersion` in
   `Resources/Info.plist`, commit the changes, and confirm the checkout is clean.
   Record the source commit.
2. On the approved signing Mac, set `CODESIGN_IDENTITY` to the approved Developer
   ID Application identity, `APPLE_TEAM_ID` to its team ID, and
   `NOTARY_KEYCHAIN_PROFILE` to the approved Keychain profile (`APPLE_NOTARY`).
   Run `./scripts/release-macos.sh` with no arguments.
3. The script checks signing and notary access, runs `swift test`, stages the app
   using `./build.sh --stage` with an absolute staging directory, and checks
   both architectures, the deployment target, and bundled code and dependencies.
4. The script signs the app with Developer ID using `--options runtime --timestamp`
   and verifies the signature, Hardened Runtime, timestamp, and absence of
   entitlements. It submits an app ZIP to Apple, requires
   `Accepted` with a clean notary log, and staples the app. It then creates a
   read-only DMG, signs it with Developer ID and a secure timestamp, and repeats
   notarization and stapling for the DMG. The final ZIP contains the stapled app.
5. Require signature verification, Gatekeeper (`spctl`), `xcrun stapler validate`,
   and `hdiutil verify` to pass. The script mounts the DMG read-only and runs a CLI
   merge from the mounted app and the extracted ZIP. It assesses quarantined
   copies locally. Follow the owner's policy for clean-machine testing and
   report any limitations.
6. Keep the final DMG, ZIP, and `SHA256SUMS.txt` in the ignored
   `dist/release-<version>.*` directory. Save sanitized notary results, logs,
   and verification evidence outside the checkout. Leave the packages intact
   after hashing.

Stop on any failed gate. If Keychain prompts for access, stop and ask the owner
to approve locally.

## Publishing

Publish only with separate, explicit owner authorization and after all release
gates pass. Run from the directory containing the final packages. Use the exact
reviewed PR head that produced them.

```sh
gh release create vX.Y.Z SpeedMerge-X.Y.Z.dmg SpeedMerge-X.Y.Z.zip \
  --target "$reviewed_head" --latest --notes-file "$release_notes"
```

Include both SHA-256s in the release notes. Download both published assets and
verify their hashes against `SHA256SUMS.txt`.

With explicit merge authorization, use `gh pr merge <number> --merge
--match-head-commit "$reviewed_head"` once review and applicable CI pass. Fetch
`main` and confirm `git merge-base --is-ancestor vX.Y.Z origin/main` succeeds.
When authorized to update the previous release, prepend a superseded notice
linking to the signed replacement. Preserve its original notes, assets, and tag,
and verify the new release remains Latest.
