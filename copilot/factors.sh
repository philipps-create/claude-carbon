#!/usr/bin/env bash
# copilot/factors.sh — read a non-Claude model's published TokenClimate CO2 factors.
#
# The public model pages expose structured Dataset JSON-LD (output factor, version,
# update date) and a structured FAQ answer (input factor and confidence). There is no
# documented API. The page cache is separate from carbon.db, lasts 24 hours, and is
# shared by the hooks, backfill, reports and status line. The status line reads cache
# only; hooks/backfill may refresh it. A stale successful factor remains usable when
# the site is temporarily unavailable. Unknown models never fall back to price scaling.

COP_TOKENCLIMATE_BASE_URL="${COP_TOKENCLIMATE_BASE_URL:-https://tokenclimate.com/en/models}"
COP_TOKENCLIMATE_TTL_SECONDS="${COP_TOKENCLIMATE_TTL_SECONDS:-86400}"
COP_TOKENCLIMATE_CACHE_DIR="${COP_TOKENCLIMATE_CACHE_DIR:-${COP_DATA_DIR}/tokenclimate}"
COP_TOKENCLIMATE_SOURCE="https://tokenclimate.com/en/models?ref=github"

# cop_model_slug <Copilot model id>: deterministic page-slug mapping, or an explicit
# alias from copilot-factors.json. Versioned provider ids in YYYY-MM-DD form resolve to
# their catalogue family page, as TokenClimate's registry does for dated snapshots.
cop_model_slug() {
  local model="$1" mapped
  model="$(printf '%s' "$model" | tr '[:upper:]' '[:lower:]' | sed -E \
    's/\[[^]]*\]$//; s/-[0-9]{4}-[0-9]{2}-[0-9]{2}$//; s/[._]/-/g; s/-+/-/g')"
  mapped="$(jq -r --arg m "$model" '.model_aliases[$m] // empty' "$COP_COPILOT_FACTORS" 2>/dev/null)"
  printf '%s\n' "${mapped:-$model}"
}

# cop_tokenclimate_parse_page <html file> <slug> <url>: extract factors from the page's
# public structured data. It requires the exact pair of CO2 factors; no guessed or partial
# result is valid.
cop_tokenclimate_parse_page() {
  local page="$1" slug="$2" url="$3" blocks
  # The registry pages are server-rendered. JSON-LD is stable structured data embedded
  # in the HTML, unlike the page's presentation markup.
  blocks="$(grep -o '<script type="application/ld+json">[^<]*</script>' "$page" 2>/dev/null \
    | sed -e 's#^<script type="application/ld+json">##' -e 's#</script>$##' \
    | jq -s -c '.' 2>/dev/null)" || blocks=""
  [ -n "$blocks" ] || return 1

  jq -c --arg slug "$slug" --arg url "$url" '
    [ .[] | select(.["@type"] == "Dataset") ][0] as $d
    | [ .[] | select(.["@type"] == "FAQPage") ][0] as $faq
    | ([ $d.variableMeasured[]?
         | select(.name == "CO₂e per million generated tokens")
         | .value | select(type == "number") ][0]) as $out
    | ([ $faq.mainEntity[]?
         | select((.name // "") | startswith("How much CO₂e for 1 million tokens"))
         | .acceptedAnswer.text ][0] // "") as $answer
    | ($answer | gsub("\u00a0"; " ")
       | try capture("(?<out>[0-9]+([.][0-9]+)?) g per million generated tokens and (?<in>[0-9]+([.][0-9]+)?) g per million input tokens") catch null) as $parsed
    | ([ $faq.mainEntity[]?
         | select((.name // "") | test("What is the confidence level"; "i"))
         | .acceptedAnswer.text ][0] // "") as $confidence
    | if $d == null or $out == null or $parsed == null then empty else
        {status:"ok", slug:$slug, input:($parsed.in|tonumber), output:$out,
         confidence: (if ($confidence|test("high confidence";"i")) then "high"
                      elif ($confidence|test("medium confidence";"i")) then "medium"
                      elif ($confidence|test("low confidence";"i")) then "low"
                      else "unspecified" end),
         version:($d.version // "unknown"), updated:($d.dateModified // "unknown"),
         source_url:$url}
      end
  ' <<<"$blocks" 2>/dev/null
}

# cop_tokenclimate_page <slug>: fetch a model page and parse its public structured data.
cop_tokenclimate_page() {
  local slug="$1" url tmp http result
  url="${COP_TOKENCLIMATE_BASE_URL%/}/${slug}"
  mkdir -p "$COP_TOKENCLIMATE_CACHE_DIR" || return 1
  tmp="$(mktemp "${COP_TOKENCLIMATE_CACHE_DIR}/page.XXXXXX")" || return 1
  http="$(curl -sS -L --connect-timeout 3 --max-time 8 -o "$tmp" -w '%{http_code}' "$url" 2>/dev/null)" || http="000"
  if [ "$http" = "404" ]; then
    jq -cn --arg slug "$slug" --arg url "$url" '{status:"missing", slug:$slug, source_url:$url}'
    rm -f "$tmp"
    return 0
  fi
  case "$http" in 200) ;; *) rm -f "$tmp"; return 1 ;; esac
  result="$(cop_tokenclimate_parse_page "$tmp" "$slug" "$url")" || result=""
  rm -f "$tmp"
  [ -n "$result" ] && printf '%s\n' "$result"
}

# cop_tokenclimate_factor <model id>: prints factor JSON; a missing/unavailable result
# has status != "ok". Fresh entries are returned immediately; stale entries are the
# fallback if the live page cannot be fetched or parsed.
cop_tokenclimate_factor() {
  local model="$1" slug cache now fetched age live
  slug="$(cop_model_slug "$model")"
  case "$slug" in ''|*[!a-z0-9-]*) printf '{"status":"missing","reason":"invalid-model-id"}\n'; return 0 ;; esac
  mkdir -p "$COP_TOKENCLIMATE_CACHE_DIR" 2>/dev/null || true
  cache="${COP_TOKENCLIMATE_CACHE_DIR}/${slug}.json"
  now="$(date +%s)"
  if [ -f "$cache" ] && jq -e '(.status == "ok" or .status == "missing") and (.fetched_at|type == "number")' "$cache" >/dev/null 2>&1; then
    fetched="$(jq -r '.fetched_at' "$cache")"
    age=$((now - fetched))
    if [ "$age" -ge 0 ] && [ "$age" -lt "$COP_TOKENCLIMATE_TTL_SECONDS" ]; then
      cat "$cache"
      return 0
    fi
  fi

  if [ "${COP_TOKENCLIMATE_NO_FETCH:-0}" != "1" ]; then
    live="$(cop_tokenclimate_page "$slug")" || live=""
    if [ -n "$live" ]; then
      live="$(jq -c --argjson now "$now" '. + {fetched_at:$now}' <<<"$live" 2>/dev/null)" || live=""
      if [ -n "$live" ]; then
        local tmp
        tmp="${cache}.tmp.$$"
        if printf '%s\n' "$live" >"$tmp" && mv -f "$tmp" "$cache"; then
          printf '%s\n' "$live"
          return 0
        fi
        rm -f "$tmp"
      fi
    fi
  fi

  if [ -f "$cache" ] && jq -e '.status == "ok" or .status == "missing"' "$cache" >/dev/null 2>&1; then
    cat "$cache"
  else
    jq -cn --arg slug "$slug" --arg url "${COP_TOKENCLIMATE_BASE_URL%/}/${slug}" \
      '{status:"unavailable",slug:$slug,source_url:$url}'
  fi
}
