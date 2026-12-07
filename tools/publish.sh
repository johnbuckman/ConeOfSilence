#!/usr/bin/env bash
# One-time publish of Cone of Silence. Run from anywhere on a Mac where `gh` is
# logged in as johnbuckman. Each step is skipped if it's already done, so it's
# safe to re-run after a failure.
#
#   1. Create github.com/johnbuckman/ConeOfSilence (public, GPL-3.0 from LICENSE)
#   2. Turn on GitHub Pages (built from docs/ by deploy-pages.yml)
#   3. Push main and tag v$VERSION; CI builds and releases ConeOfSilence.ipa
#   4. Add the app to SideStep's catalog (sidestep-apps.json + icon on the "apps" release)
#   5. Add a card to https://johnbuckman.github.io/
set -euo pipefail

OWNER=johnbuckman
REPO=ConeOfSilence
VERSION=0.1.0
TAG="v$VERSION"
BUNDLE=com.johnbuckman.coneofsilence
SITE="https://$OWNER.github.io/$REPO/"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$ROOT"

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

LOGIN="$(gh api user --jq .login)"
if [ "$LOGIN" != "$OWNER" ]; then
  echo "gh is logged in as '$LOGIN'. Run: gh auth login   (as $OWNER)" >&2
  exit 1
fi

# --- 1. Repository ---------------------------------------------------------
say "1. Repository $OWNER/$REPO"
if gh repo view "$OWNER/$REPO" >/dev/null 2>&1; then
  echo "exists"
else
  gh repo create "$OWNER/$REPO" --public \
    --description "Always-on walkie-talkie for iPhone and AirPods, phone to phone over peer-to-peer Wi-Fi" \
    --homepage "$SITE"
  gh repo edit "$OWNER/$REPO" --add-topic ios --add-topic airpods --add-topic walkie-talkie \
    --add-topic intercom --add-topic swiftui --add-topic sideload >/dev/null || true
fi
git remote get-url origin >/dev/null 2>&1 || git remote add origin "https://github.com/$OWNER/$REPO.git"

# --- 2. Pages --------------------------------------------------------------
say "2. GitHub Pages"
if gh api "repos/$OWNER/$REPO/pages" >/dev/null 2>&1; then
  echo "already on"
else
  gh api -X POST "repos/$OWNER/$REPO/pages" -f build_type=workflow >/dev/null
  echo "on (deployed by deploy-pages.yml)"
fi

# --- 3. Push and release ---------------------------------------------------
say "3. Push main and $TAG"
git push -u origin main
git rev-parse "$TAG" >/dev/null 2>&1 || git tag -a "$TAG" -m "Cone of Silence $VERSION"
git push origin "$TAG"

if ! gh release view "$TAG" -R "$OWNER/$REPO" >/dev/null 2>&1; then
  echo "Waiting for the CI build of $TAG..."
  RUN=""
  for _ in $(seq 1 30); do
    RUN="$(gh run list -R "$OWNER/$REPO" --workflow build.yml --json databaseId,headBranch \
            --jq ".[] | select(.headBranch==\"$TAG\") | .databaseId" | head -1)"
    [ -n "$RUN" ] && break
    sleep 5
  done
  [ -n "$RUN" ] || { echo "No CI run found for $TAG" >&2; exit 1; }
  if ! gh run watch "$RUN" -R "$OWNER/$REPO" --exit-status; then
    echo "The build failed. See: gh run view $RUN -R $OWNER/$REPO --log-failed" >&2
    exit 1
  fi
fi
IPA_URL="https://github.com/$OWNER/$REPO/releases/download/$TAG/ConeOfSilence.ipa"
IPA_SIZE="$(gh release view "$TAG" -R "$OWNER/$REPO" --json assets \
            --jq '.assets[] | select(.name=="ConeOfSilence.ipa") | .size')"
echo "Released $IPA_URL ($IPA_SIZE bytes)"

# --- 4. SideStep catalog ---------------------------------------------------
say "4. SideStep catalog"
gh repo clone "$OWNER/SideStep" "$WORK/SideStep" -- --depth 1 -q
cp tools/coneofsilence-icon.png "$WORK/coneofsilence-icon.png"
(
  cd "$WORK/SideStep"
  python3 - "$BUNDLE" "$VERSION" "$IPA_URL" "$IPA_SIZE" <<'PY'
import json, sys, datetime
bundle, version, url, size = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
path = "sidestep-apps.json"
d = json.load(open(path))
if any(a.get("bundleIdentifier") == bundle for a in d["apps"]):
    print("already listed"); sys.exit(0)
entry = {
  "name": "Cone of Silence",
  "bundleIdentifier": bundle,
  "developerName": "John Buckman",
  "localizedDescription": "An always-on walkie-talkie for your AirPods. Open it on two (or more) iPhones, pick the same channel, and just talk: your voice goes straight from phone to phone over peer-to-peer Wi-Fi, with no router, no cellular signal, no internet and no button to hold. A voice gate sends only while you speak, it keeps running with the phone locked, and it is tuned for low delay. Requires iOS 17.",
  "iconURL": "https://github.com/johnbuckman/SideStep/releases/download/apps/coneofsilence-icon.png",
  "versions": [{
    "version": version,
    "date": datetime.date.today().isoformat(),
    "downloadURL": url,
    "size": size,
  }],
}
d["apps"].append(entry)
with open(path, "w") as f:
    json.dump(d, f, indent=2, ensure_ascii=False)
    f.write("\n")
print("added")
PY
  if git diff --quiet -- sidestep-apps.json; then
    echo "no catalog change"
  else
    gh release upload apps "$WORK/coneofsilence-icon.png" -R "$OWNER/SideStep" --clobber
    git add sidestep-apps.json
    git commit -q -m "catalog: add Cone of Silence"
    git pull -q --rebase origin main
    git push -q origin HEAD:main
    gh release upload apps sidestep-apps.json -R "$OWNER/SideStep" --clobber
    echo "catalog updated and republished"
  fi
)

# --- 5. Homepage card ------------------------------------------------------
say "5. Card on https://$OWNER.github.io/"
gh repo clone "$OWNER/$OWNER.github.io" "$WORK/site" -- --depth 1 -q
(
  cd "$WORK/site"
  python3 - <<'PY'
import sys
p = "index.html"
s = open(p).read()
if "ConeOfSilence" in s:
    print("card already there"); sys.exit(0)
card = '''    <a class="proj" href="https://johnbuckman.github.io/ConeOfSilence/">
      <div class="pic"><img class="phone" src="https://johnbuckman.github.io/ConeOfSilence/assets/live-280.jpg" alt="" loading="lazy"></div>
      <div class="body">
        <div class="head"><img src="https://johnbuckman.github.io/ConeOfSilence/assets/appicon.png" alt=""><div><h3>Cone of Silence</h3><div class="plat">iPhone</div></div></div>
        <p>An always-on walkie-talkie for AirPods. Two iPhones talk directly over peer-to-peer Wi-Fi: no router, no signal, no button to hold.</p>
        <span class="go">Learn more →</span>
      </div>
    </a>
'''
# Put the card right after Stay on Track's card.
anchor = '<a class="proj" href="stayontrack.html">'
i = s.index(anchor)
j = s.index("</a>\n", i) + len("</a>\n")
s = s[:j] + card + s[j:]
# Footer app list.
li = '      <li><a href="stayontrack.html">Stay on Track</a></li>\n'
s = s.replace(li, li + '      <li><a href="https://johnbuckman.github.io/ConeOfSilence/">Cone of Silence</a></li>\n', 1)
# Meta description list of apps.
s = s.replace("Stay on Track, Decently Fluent", "Stay on Track, Cone of Silence, Decently Fluent", 1)
open(p, "w").write(s)
print("card added")
PY
  if git diff --quiet; then
    echo "no site change"
  else
    git add index.html
    git commit -q -m "Add Cone of Silence"
    git push -q origin HEAD
    echo "pushed"
  fi
)

say "Done"
echo "App page:   $SITE   (first Pages deploy takes a minute or two)"
echo "Release:    https://github.com/$OWNER/$REPO/releases/tag/$TAG"
echo "Homepage:   https://$OWNER.github.io/"
