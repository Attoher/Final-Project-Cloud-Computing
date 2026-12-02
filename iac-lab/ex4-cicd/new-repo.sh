#!/usr/bin/env bash
# new-repo.sh DIR - a new Git repository with example 3 (Ansible) and the workflow of example 4,
# ready to push to GitHub:
#   DIR/.github/workflows/infra.yml   the pipeline
#   DIR/ci/                           setup-env.sh, summary.sh (used by the pipeline)
#   DIR/declarative/, DIR/files/      example 3, the Ansible way
set -euo pipefail

dest=${1:?usage: new-repo.sh DIR}
here=$(cd "$(dirname "$0")" && pwd)
ex3=$here/../ex3-db-web
[ ! -e "$dest" ] || { echo "$dest exists already"; exit 1; }

mkdir -p "$dest/.github/workflows" "$dest/ci"
cp "$here/infra.yml" "$dest/.github/workflows/infra.yml"
cp "$here/setup-env.sh" "$here/summary.sh" "$dest/ci/"
chmod +x "$dest/ci/"*.sh
cp -r "$ex3/declarative" "$ex3/files" "$dest/"
printf '.secrets/\n.vdc_known_hosts\n*.retry\n' >"$dest/.gitignore"
cat >"$dest/README.md" <<'EOF'
# MySQL + phpMyAdmin + website on vdc-cluster

The desired state is in `declarative/vars.yml`; `.github/workflows/infra.yml` applies it:
a pull request shows the plan, a merge to `main` applies it and runs the smoke test, a nightly
run reports drift, and "Run workflow" applies or destroys by hand.
EOF

cd "$dest"
git init -q -b main
git add .
git commit -q -m "example 3 with the CI/CD pipeline of example 4"
echo "repository in $dest; next: create an empty repository on GitHub, then"
echo "  cd $dest && git remote add origin <URL> && git push -u origin main"
