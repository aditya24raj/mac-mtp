#!/bin/bash
# Embed the photographs shown in "Browse without downloading".
#
#   ./embed-photos.sh one.jpg two.jpg
#
# The two files fill --photo-1 and --photo-2, left frame then right. Each is resized and
# re-encoded so the page stays small, then written in as a data URI --
# the published artifact cannot fetch anything external, and a
# self-contained page stays hostable anywhere.
#
# Every write is checked: if a slot or a frame is missing from the markup
# the script stops rather than silently doing nothing.
#
# No arguments clears every slot, and the drawn fallback scene returns.

set -euo pipefail
cd "$(dirname "$0")"

encode() {                       # <path> -> data URI on stdout
  local src="$1" tmp
  tmp="$(mktemp -t macmtp).jpg"
  # 560px on the long edge is ~2x the frame's size at retina density
  sips -s format jpeg -s formatOptions 68 -Z 560 "$src" --out "$tmp" >/dev/null
  printf 'url("data:image/jpeg;base64,%s")' "$(base64 -i "$tmp" | tr -d '\n')"
  rm -f "$tmp"
}

p1='none'; p2='none'
if [ $# -eq 0 ]; then
  echo "clearing every slot"
else
  [ $# -eq 2 ] || { echo "usage: $0 <left.jpg> <right.jpg>   (or no args to clear)" >&2; exit 1; }
  for f in "$@"; do
    [ -f "$f" ] || { echo "no such file: $f" >&2; exit 1; }
  done
  p1="$(encode "$1")"; p2="$(encode "$2")"
fi

python3 - "$p1" "$p2" <<'PY'
import re, sys

html = open('index.html').read()

for i, val in enumerate(sys.argv[1:3], start=1):
    html, n = re.subn(r'  --photo-%d: .*?;\n' % i,
                      '  --photo-%d: %s;\n' % (i, val.replace('\\', '\\\\')),
                      html, count=1, flags=re.S)
    if n != 1:
        raise SystemExit('could not find the --photo-%d slot in index.html' % i)

open('index.html', 'w').write(html)
print('index.html now %.1f KB' % (len(html) / 1024))
PY
