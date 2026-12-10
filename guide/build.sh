#!/usr/bin/env bash
# Builds guide/index.html: the guide page with the current ssh-secure-setup.sh embedded.
set -euo pipefail
cd "$(dirname "$0")"
python3 - <<'PY'
t = open('template.html').read()
s = open('../ssh-secure-setup.sh').read()
assert '</script' not in s, 'script must not contain </script'
page = t.replace('%%SCRIPT%%', '\n' + s)
open('index.html', 'w').write(page)
open('../index.html', 'w').write(page)   # site root for GitHub Pages
print('built guide/index.html and index.html')
PY
