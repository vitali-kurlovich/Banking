#!/bin/sh
# Copies the API documentation to a folder as a static site that works from any address, such as GitHub Pages.
# Usage: Scripts/build-docs.sh <output folder>
set -eu

output=${1:?"Usage: $0 <output folder>"}
app=$(cd "$(dirname "$0")/../Sources/App" && pwd)

mkdir -p "$output"
cp "$app"/Resources/Docs/* "$app/openapi.yaml" "$output"

# The server uses paths from its root, but the site may be in a subfolder.
sed -e 's|"/docs/|"|g' -e 's|"/openapi.yaml"|"openapi.yaml"|g' "$app/Resources/Docs/index.html" > "$output/index.html"
# There is no API at the site's address, so remove the buttons that send requests.
sed -e 's|^  url: "/openapi.yaml",$|  url: "openapi.yaml",\
  supportedSubmitMethods: [],|' "$app/Resources/Docs/init.js" > "$output/init.js"

if grep -n '"/' "$output/index.html" "$output/init.js" || ! grep -q supportedSubmitMethods "$output/init.js"; then
    echo "The documentation page has changed. Update $0 to match." >&2
    exit 1
fi
