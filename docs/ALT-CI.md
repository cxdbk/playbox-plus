# Alternative free macOS CI (Bitrise / Appcircle)

Purpose: parallel runners while GitHub Actions macOS queue is
saturated. No card, no paid plan: stop setup if either platform
asks for payment details.

Shared pipeline: `scripts/ci-build-unsigned.sh` mirrors the GitHub
workflow (libtorrent, XcodeGen, iPhone tests, iPad UI tests,
unsigned Release IPA). A green build means tests passed.

## Bitrise
1. Sign in with GitHub account `cxdbk`, add app from public repo
   `cxdbk/playbox-plus` (public/OSS project).
2. Use the repo `bitrise.yml`, workflow `primary`, latest Xcode
   macOS stack. No signing identities needed.
3. Start build on `main`. Artifact: `PlayBoxPlus-unsigned.ipa`
   under Apps & Artifacts.
4. Free-tier note: OSS builds get a longer per-build cap; if the
   build is cut at a short cap, report it instead of paying.

## Appcircle
1. Sign in with GitHub account `cxdbk`, create iOS build profile
   connected to public repo `cxdbk/playbox-plus`.
2. Signing: none/unsigned. The default Xcode steps cannot run
   before XcodeGen creates the project, so replace the workflow
   with: Git Clone -> Custom Script (Bash) -> Export Build
   Artifacts. Remove CocoaPods/Xcodebuild default steps.
3. Custom Script content:
   `cd "$AC_REPOSITORY_DIR" && bash scripts/ci-build-unsigned.sh`
   (script copies the IPA into `$AC_OUTPUT_DIR` when set; if the
   variable is absent in the step, also copy
   `build/PlayBoxPlus-unsigned.ipa` to the artifacts directory
   shown in the workflow editor.)
4. Start build on `main`, download the IPA artifact.
5. Free-tier note: per-build cap may be ~30 min, tighter than
   this pipeline's cold libtorrent build; a timeout there is a
   platform limit, not a code failure. Do not pay to extend.
