#!/usr/bin/env bash
# Convert release-note markdown (stdin) to Slack mrkdwn (stdout).
# Usage: release-notes-to-slack.sh <release-url>
# Slack rejects section text over 3000 characters, so output is cut at a
# line boundary and ends with a link to the full release. Slack drops links
# with relative URLs, so those keep only their label.
set -euo pipefail

release_url="${1:?release url required}"
max_len=2800
bold_open=$'\001'
bold_close=$'\002'

text=$(
  sed -E \
    -e '/^#{1,2} /d' \
    -e 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' \
    -e "s/\*\*([^*]+)\*\*/${bold_open}\1${bold_close}/g" \
    -e 's/^### (.*)$/*\1*/' \
    -e 's/^([[:space:]]*)[*-] /\1• /' \
    -e "s/${bold_open}/*/g; s/${bold_close}/*/g" \
    -e 's/\*\*/*/g' \
    -e 's/\[([^]]+)\]\((https?:\/\/[^)]+)\)/<\2|\1>/g' \
    -e 's/\[([^]]+)\]\([^)]+\)/\1/g' |
    cat -s |
    sed -e '/./,$!d' |
    sed -e :a -e '/^[[:space:]]*$/{$d;N;ba' -e '}'
)

if [ "${#text}" -gt "$max_len" ]; then
  text="${text:0:$max_len}"
  text="${text%$'\n'*}"
  text="${text}"$'\n\n'"_…truncated. See <${release_url}|the full release>._"
fi

printf '%s\n' "$text"
