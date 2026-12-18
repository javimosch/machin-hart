#!/usr/bin/env bash
# test.sh — end-to-end regression suite for hart. Boots a throwaway daemon on a
# temp DB and exercises the whole surface (publish/version/rollback, visibility +
# gated read, template+data, stats, fresh/stale, admin owners/list/mv, the CSP
# linter, MCP, the served endpoints, and the operator dashboard). Exits non-zero
# on any failure. Needs ./hart (run ./build.sh first) + curl + python3.
set -uo pipefail
cd "$(dirname "$0")"
[ -x ./hart ] || { echo "test: ./hart not found — run ./build.sh first" >&2; exit 1; }
HART_BIN="$(pwd)/hart"

PORT="${HART_TEST_PORT:-8760}"
TMP="$(mktemp -d)"
export HART_DB="$TMP/test.db"
export HART_URL="http://127.0.0.1:$PORT"
export HART_ADMIN_TOKEN="test-admin-$$"
export HART_PUBLIC=hart.test
export HART_DOMAIN_DENY="denied.test"
export HART_DOMAIN_PRIVATE_PATTERNS="secret.hart.test"
export HART_DOMAIN_SUBDOMAIN_OWNER_MATCH=1
export HART_DOMAIN_MAX_PER_OWNER=3
export HART_OWNER_KEY_alice=akey
export HART_OWNER_KEY_bob=bkey
export HART_MAX_SUBMITS_PER_MIN=100000   # the suite does many writes fast — don't rate-limit tests
ADMH="authorization: Bearer $HART_ADMIN_TOKEN"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2' want '$3')"; fi; }
has()  { case "$2" in *"$3"*) ok "$1";; *) bad "$1 (missing '$3')";; esac; }
jget() { python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get(sys.argv[1],""))' "$1"; }

# ephemeral Pro-license keypair (no committed secret) — lets the suite exercise licensed features
# (team visibility, #33). The daemon must know the pubkey at boot; the token is minted + activated later.
python3 - "$TMP" <<'PY'
import sys
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat, PrivateFormat, NoEncryption
sk = Ed25519PrivateKey.generate()
open(sys.argv[1] + "/lic_seed", "wb").write(sk.private_bytes(Encoding.Raw, PrivateFormat.Raw, NoEncryption()))
open(sys.argv[1] + "/lic_pub", "w").write(sk.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw).hex())
PY
export HART_LICENSE_PUBKEY="$(cat "$TMP/lic_pub")"

# boot the daemon
./hart serve "$PORT" >"$TMP/serve.log" 2>&1 &
SRV=$!
cleanup() { kill "$SRV" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
sleep 1
kill -0 "$SRV" 2>/dev/null || { echo "test: daemon failed to boot"; cat "$TMP/serve.log"; exit 1; }

echo "hart test suite (daemon pid $SRV, db $HART_DB)"
P="$TMP/p.html"; printf '<h1>{{t}}</h1><p>hello</p>' > "$P"

echo "== publish + versioning =="
R=$(./hart publish "$P" --owner acme --artifact page --title Q3)
eq "publish returns version 1" "$(echo "$R" | jget version)" "1"
eq "publish ok" "$(echo "$R" | jget ok)" "True"
P2="$TMP/p2.html"; printf '<h1>{{t}}</h1><p>hello v2</p>' > "$P2"
R2=$(./hart publish "$P2" --owner acme --artifact page)
eq "re-publish appends version 2" "$(echo "$R2" | jget version)" "2"
RD=$(./hart publish "$P2" --owner acme --artifact page)
eq "identical re-publish dedups (stays v2)" "$(echo "$RD" | jget version)" "2"
has "dedup response flags deduped" "$(echo "$RD" | jget deduped)" "True"
RF=$(./hart publish "$P2" --owner acme --artifact page --force)
eq "force bypasses dedup (mints v3)" "$(echo "$RF" | jget version)" "3"
printf '<h1>hot v1</h1>' > "$TMP/hot.html"
./hart publish "$TMP/hot.html" --owner acme --artifact hot >/dev/null
for i in 2 3 4 5 6 7 8 9 10 11 12; do sqlite3 "$HART_DB" "INSERT INTO versions(artifact_id,version,title,format,html,hash,created,meta,agent,run_id,parent_id,tags) VALUES('acme/hot',$i,'','html','<h1>hot</h1>','h$i',strftime('%s','now'),'{}','','','','[]')"; done
printf '<h1>hot v2</h1>' > "$TMP/hot.html"
has "heavy publisher gets hint (>10 v/day)" "$(./hart publish "$TMP/hot.html" --owner acme --artifact hot | jget hint)" "retain"
printf '<h1>form page</h1>' > "$TMP/fpage.html"
RF2=$(curl -s -X POST "$HART_URL/v1/publish" --data-urlencode owner=acme --data-urlencode artifact=formpage --data-urlencode "title=Form Page" --data-urlencode html@"$TMP/fpage.html")
eq "form envelope publish ok" "$(echo "$RF2" | jget ok)" "True"
eq "form envelope folds owner/artifact" "$(echo "$RF2" | jget id)" "acme/formpage"
eq "form body without html -> 422" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish" --data-urlencode owner=acme --data-urlencode artifact=nope)" "422"
eq "GET /a latest serves 200" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/acme/page")" "200"
eq "pinned /v1 still serves" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/acme/page/v1")" "200"
has "rollback re-points latest (ok)" "$(./hart rollback acme/page 1)" '"ok":true'

echo "== template + data =="
D=$(./hart data acme/page '{"t":"LIVE"}')
eq "data ok" "$(echo "$D" | jget ok)" "True"
has "page re-renders with data" "$(curl -s "$HART_URL/a/acme/page")" "window.HART_DATA"

echo "== data endpoint safety (#44) =="
printf '<h1>{{name}}</h1><i>{{{name}}}</i><p>ok</p>' > "$TMP/sf1.html"
./hart publish "$TMP/sf1.html" --owner acme --artifact safe >/dev/null
printf '<h1>{{name}}</h1><i>{{{name}}}</i><p>v2</p>' > "$TMP/sf2.html"
dpost() { curl -s -o "$TMP/dout" -w '%{http_code}' -X POST "$HART_URL/v1/data?owner=acme&artifact=safe" -H 'content-type: application/json' --data-binary "$1"; }
eq "valid data accepted (200)" "$(dpost '{"name":"Ada \"A\" Lovelace é 😀","n":{"x":[1,2]}}')" "200"
SAFE_BEFORE="$(curl -s "$HART_URL/a/acme/safe/data.json")"
eq "invalid JSON rejected (422)" "$(dpost 'not-json')" "422"
has "invalid JSON structured error" "$(cat "$TMP/dout")" '"error":"invalid_json"'
eq "truncated JSON rejected (422)" "$(dpost '{"a":')" "422"
eq "bare scalar rejected (422)" "$(dpost '"str"')" "422"
eq "invalid JSON stored nothing" "$(curl -s "$HART_URL/a/acme/safe/data.json")" "$SAFE_BEFORE"
eq "unicode/nested/quotes round-trip" "$(curl -s "$HART_URL/a/acme/safe/data.json" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["name"]+str(d["n"]["x"]))')" 'Ada "A" Lovelace é 😀[1, 2]'
eq "XSS data accepted as valid JSON (200)" "$(dpost '{"name":"<script>alert(1)</script>&<!--   x"}')" "200"
PG="$(curl -s "$HART_URL/a/acme/safe")"
has "{{name}} is HTML-escaped by default" "$PG" '<h1>&lt;script&gt;alert(1)&lt;/script&gt;&amp;&lt;!--&#32;'
has "{{{name}}} is the explicit raw opt-in" "$PG" '<i><script>alert(1)</script>'
has "HART_DATA escapes < as backslash-u003c" "$PG" 'window.HART_DATA={"name":"\u003cscript\u003ealert(1)\u003c/script\u003e\u0026\u003c!-- '
eq "HART_DATA script has no </script> breakout" "$(echo "$PG" | python3 -c 'import sys,re;h=sys.stdin.read();m=re.search(r"window\.HART_DATA=(.*?);</script>",h,re.S);print("</script" in m.group(1).lower())')" "False"
dpost '{"name":"Ada"}' >/dev/null
./hart publish "$TMP/sf2.html" --owner acme --artifact safe >/dev/null
eq "new version inherits current data" "$(curl -s "$HART_URL/a/acme/safe/v2" | grep -c '<h1>Ada</h1>')" "1"
dpost '{"name":"Grace"}' >/dev/null
has "latest renders new data" "$(curl -s "$HART_URL/a/acme/safe")" '<h1>Grace</h1>'
has "pinned v2 (latest) tracks data" "$(curl -s "$HART_URL/a/acme/safe/v2")" '<h1>Grace</h1>'
has "pinned v1 keeps its data (immutable)" "$(curl -s "$HART_URL/a/acme/safe/v1")" '<h1>Ada</h1>'
dpost '{"name":"Hopper"}' >/dev/null
has "pinned v1 unchanged after more data pushes" "$(curl -s "$HART_URL/a/acme/safe/v1")" '<h1>Ada</h1>'
dpost "$(printf '{"name":"a\xe2\x80\xa8b\xe2\x80\xa9c <"}')" >/dev/null
curl -s "$HART_URL/a/acme/safe" | python3 -c 'import sys,re;h=sys.stdin.buffer.read();sys.stdout.buffer.write(re.search(rb"window\.HART_DATA=(.*?);</script>",h,re.S).group(1))' > "$TMP/pg.raw"
eq "raw U+2028 not in HART_DATA output" "$(grep -c "$(printf '\xe2\x80\xa8')" "$TMP/pg.raw")" "0"
eq "raw U+2029 not in HART_DATA output" "$(grep -c "$(printf '\xe2\x80\xa9')" "$TMP/pg.raw")" "0"
has "U+2028 escaped as 6 chars" "$(cat "$TMP/pg.raw")" 'a\u2028b\u2029c'
dpost '{"name":"A"}' >/dev/null
printf '<h1>{{name}}</h1>' > "$TMP/rb1.html"; printf '<h1>{{name}}</h1><p>2</p>' > "$TMP/rb2.html"
./hart publish "$TMP/rb1.html" --owner acme --artifact rbk >/dev/null
curl -s -o /dev/null -X POST "$HART_URL/v1/data?owner=acme&artifact=rbk" --data-binary '{"name":"A"}'
./hart publish "$TMP/rb2.html" --owner acme --artifact rbk >/dev/null
./hart rollback acme/rbk 1 >/dev/null
curl -s -o /dev/null -X POST "$HART_URL/v1/data?owner=acme&artifact=rbk" --data-binary '{"name":"C"}'
has "after rollback, pinned v1 still has A" "$(curl -s "$HART_URL/a/acme/rbk/v1")" '<h1>A</h1>'
has "after rollback, latest serves v1 frozen data" "$(curl -s "$HART_URL/a/acme/rbk")" '<h1>A</h1>'
has "after rollback, newest v2 tracks data" "$(curl -s "$HART_URL/a/acme/rbk/v2")" '<h1>C</h1>'
eq "data.json stays live after rollback" "$(curl -s "$HART_URL/a/acme/rbk/data.json")" '{"name":"C"}'
dpost '{"name":"a b=c"}' >/dev/null
has "space and = escaped in {{key}}" "$(curl -s "$HART_URL/a/acme/safe")" '<h1>a&#32;b&#61;c</h1>'
eq "value containing {{x}} is not re-expanded" "$(dpost '{"name":"{{x}}","x":"BOOM"}' >/dev/null; curl -s "$HART_URL/a/acme/safe" | grep -c '<h1>BOOM')" "0"

echo "== CSP linter =="
BAD="$TMP/bad.html"; printf '<script src="https://evil.example/x.js"></script>' > "$BAD"
eq "external ref rejected (422)" "$(./hart publish "$BAD" --owner acme --artifact bad >/dev/null 2>&1; echo $?)" "80"
eq "--force overrides linter" "$(./hart publish "$BAD" --owner acme --artifact bad --force | jget version)" "1"

echo "== CSP presets (#16 slice 2) =="
FUN="$TMP/funnel.html"; printf '<script src="https://js.stripe.com/v3/"></script><link rel="stylesheet" href="https://fonts.googleapis.com/css2">' > "$FUN"
eq "landing: external refs NOT rejected" "$(./hart publish "$FUN" --owner acme --artifact funnel --csp-mode landing --visibility public | jget csp_mode)" "landing"
has "landing: served CSP allows Stripe JS" "$(curl -sD - -o /dev/null "$HART_URL/a/acme/funnel")" "js.stripe.com"
has "landing: served CSP is default-src 'self'" "$(curl -sD - -o /dev/null "$HART_URL/a/acme/funnel")" "default-src 'self'"
eq "landing: mode persists on re-publish (no flag)" "$(./hart publish "$FUN" --owner acme --artifact funnel | jget csp_mode)" "landing"
eq "strict switch-back re-blocks external refs" "$(./hart publish "$FUN" --owner acme --artifact funnel --csp-mode strict >/dev/null 2>&1; echo $?)" "80"
CUS="$TMP/custo.html"; printf '<h1>hi</h1>' > "$CUS"
./hart publish "$CUS" --owner acme --artifact custo --csp-mode custom --csp-policy "default-src 'self'; img-src https://cdn.example.com" --visibility public >/dev/null
has "custom: served CSP is the verbatim policy" "$(curl -sD - -o /dev/null "$HART_URL/a/acme/custo")" "img-src https://cdn.example.com"
has "strict artifact keeps default-src 'none'" "$(curl -sD - -o /dev/null "$HART_URL/a/acme/page")" "default-src 'none'"

echo "== discovery: a link is not a listing (#45) =="
D="$TMP/disc.html"; printf '<h1>discoveryxyzzy</h1>' > "$D"
./hart publish "$D" --owner disc --artifact hidden --owner-key dkey >/dev/null
./hart publish "$D" --owner disc --artifact shown --owner-key dkey --visibility public --force >/dev/null
./hart publish "$D" --owner disc --artifact locked --owner-key dkey --visibility private --read-key lk >/dev/null
DH="x-hart-owner-key: dkey"
for url in "v1/search?q=discoveryxyzzy" "v1/search?owner=disc" "v1/artifacts?owner=disc" "v1/skills/disc" "v1/stale?owner=disc&older_than=0"; do
  A=$(curl -s "$HART_URL/$url")
  case "$A" in *disc/hidden*|*'"hidden"'*|*disc/locked*|*'"locked"'*) bad "anonymous $url leaks a non-public artifact";; *) ok "anonymous $url hides non-public artifacts";; esac
done
for url in "v1/search?q=discoveryxyzzy" "v1/artifacts?owner=disc" "v1/skills/disc"; do
  has "owner key sees unlisted via $url" "$(curl -s -H "$DH" "$HART_URL/$url")" 'hidden'
  has "admin sees unlisted via $url" "$(curl -s -H "$ADMH" "$HART_URL/$url")" 'hidden'
done
has "anonymous search still finds public" "$(curl -s "$HART_URL/v1/search?q=discoveryxyzzy")" 'disc/shown'
has "wrong owner key sees no unlisted" "$(curl -s -H 'x-hart-owner-key: nope' "$HART_URL/v1/search?q=discoveryxyzzy")" '"count":1'
has "owner key downloads own private body" "$(curl -s -H "$DH" "$HART_URL/v1/artifacts/disc/locked/html")" 'discoveryxyzzy'
has "admin downloads private body" "$(curl -s -H "$ADMH" "$HART_URL/v1/artifacts/disc/locked/html")" 'discoveryxyzzy'
eq "anonymous cannot download private body" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/artifacts/disc/locked/html")" "401"

echo "== visibility + gated read =="
./hart publish "$P" --owner acme --artifact secret --visibility private --read-key pw >/dev/null
eq "private: no key -> 401 unlock" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/acme/secret")" "401"
eq "private: correct key -> 200" "$(curl -s -o /dev/null -w '%{http_code}' -H 'x-hart-read-key: pw' "$HART_URL/a/acme/secret")" "200"
./hart publish "$P" --owner acme --artifact pub --visibility public --title "Public hello" >/dev/null
# #42: private without a read key is refused, never published public/indexed
PK=$(curl -s -o "$TMP/pk.out" -w '%{http_code}' -X POST "$HART_URL/v1/publish?owner=acme&artifact=nokey&visibility=private" -H 'content-type: text/html' --data-binary '<html><body>nokeyprobe42</body></html>')
eq "private w/o key: publish refused 422" "$PK" "422"
has "private w/o key: structured error code" "$(cat "$TMP/pk.out")" "private_requires_read_key"
eq "private w/o key: nothing served" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/acme/nokey")" "404"
eq "private w/o key: not searchable" "$(curl -s "$HART_URL/v1/search?q=nokeyprobe42" | python3 -c 'import json,sys; print(json.load(sys.stdin)["count"])')" "0"
printf '<h1>v</h1>' > "$TMP/v42.html"; ./hart publish "$TMP/v42.html" --owner acme --artifact v42 >/dev/null
eq "visibility: private w/o key refused 422" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/visibility?id=acme/v42&visibility=private")" "422"
eq "visibility: read_key + clear_read_key refused 422" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/visibility?id=acme/v42&visibility=private&read_key=x&clear_read_key=1")" "422"
sqlite3 "$HART_DB" "INSERT INTO artifacts(id,owner,name,title,latest,visibility,read_key_hash,created,updated) VALUES('acme/legacy42','acme','legacy42','t',1,'private','',1,1); INSERT INTO versions(artifact_id,version,title,format,html,hash,created) VALUES('acme/legacy42',1,'t','html','<p>legacyprobe42</p>','h',1)"
eq "legacy keyless private: 401" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/acme/legacy42")" "401"
eq "legacy keyless private: not in search" "$(curl -s "$HART_URL/v1/search?q=legacyprobe42" | python3 -c 'import json,sys; print(json.load(sys.stdin)["count"])')" "0"
has "public artifact listed in explore" "$(./hart explore)" "acme/pub"

echo "== server-side read-key fetch (#16 slice 3) =="
eq "html fetch: no key -> 401" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/artifacts/acme/secret/html")" "401"
has "html fetch: read-key header -> ok" "$(curl -s -H 'x-hart-read-key: pw' "$HART_URL/v1/artifacts/acme/secret/html")" '"ok":true'
has "html fetch: ?read_key returns html field" "$(curl -s "$HART_URL/v1/artifacts/acme/secret/html?read_key=pw")" '"html":'
eq "html fetch: wrong key -> 401" "$(curl -s -o /dev/null -w '%{http_code}' -H 'x-hart-read-key: nope' "$HART_URL/v1/artifacts/acme/secret/html")" "401"
has "html fetch: public needs no key" "$(curl -s "$HART_URL/v1/artifacts/acme/pub/html")" '"ok":true'
has "CLI get --html --read-key" "$(./hart get acme/secret --html --read-key pw)" '"format":"html"'

echo "== custom domains (#16 slice 1) =="
FUN2="$TMP/funnel2.html"; printf '<h1>Funnel page</h1>' > "$FUN2"
./hart publish "$FUN2" --owner creator --artifact shop --csp-mode landing --visibility public >/dev/null
has "domain map ok" "$(./hart domain creator/shop shop.test)" '"domain":"shop.test"'
has "Host serves mapped artifact at /" "$(curl -s -H 'Host: shop.test' "$HART_URL/")" "Funnel page"
eq "custom domain: chromeless (no /_fleet chrome link)" "$(curl -s -H 'Host: shop.test' "$HART_URL/" | grep -c '/_fleet')" "0"
has "artifact chrome links to owner gallery" "$(curl -s "$HART_URL/a/creator/shop")" "/o/creator"
has "custom domain: landing CSP header" "$(curl -sD - -o /dev/null -H 'Host: shop.test' "$HART_URL/")" "default-src 'self'"
eq "unmapped Host at / -> landing 200" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: nope.test' "$HART_URL/")" "200"
eq "mapped Host: data.json not hijacked (200)" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: shop.test' "$HART_URL/a/creator/shop/data.json")" "200"
has "GET /v1/domain?domain=" "$(curl -s "$HART_URL/v1/domain?domain=shop.test")" '"id":"creator/shop"'
# A mapped domain is not hart. Before this, every one of these returned hart's OWN page with a
# 200 — /llms.txt in particular handed an agent hart's manual on someone else's product domain,
# which is a confidently wrong answer rather than a recoverable 404.
eq "mapped Host: /llms.txt does NOT serve hart's manual" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: shop.test' "$HART_URL/llms.txt")" "404"
eq "mapped Host: /guide 404s" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: shop.test' "$HART_URL/guide")" "404"
eq "mapped Host: /skill.md 404s" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: shop.test' "$HART_URL/skill.md")" "404"
eq "mapped Host: /install.sh 404s" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: shop.test' "$HART_URL/install.sh")" "404"
eq "mapped Host: /_status 404s" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: shop.test' "$HART_URL/_status")" "404"
has "mapped Host: the 404 points at hart's real home" "$(curl -s -H 'Host: shop.test' "$HART_URL/llms.txt")" "hart.test"
# ...while everything the PAGE itself needs still works.
eq "mapped Host: the artifact still serves at /" "$(curl -s -H 'Host: shop.test' "$HART_URL/" | grep -c 'Funnel page')" "1"
eq "mapped Host: /_health still answers (uptime probes point at the domain)" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: shop.test' "$HART_URL/_health")" "200"
# and hart's own host is untouched — this scopes an identity, it does not remove a feature.
eq "canonical host: /llms.txt still serves hart's manual" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: hart.test' "$HART_URL/llms.txt")" "200"
eq "UNmapped host: /llms.txt still serves (only MAPPED domains are scoped)" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: nope.test' "$HART_URL/llms.txt")" "200"
has "domain --emit-traefik prints Traefik block" "$(./hart domain creator/shop shop.test --emit-traefik --service-url http://hart:8799 2>/dev/null)" "Host(\`shop.test\`)"
has "domain-rm ok" "$(./hart domain-rm shop.test)" '"removed":"shop.test"'
eq "after rm: Host at / -> landing (not mapped)" "$(curl -s -H 'Host: shop.test' "$HART_URL/" | grep -c 'Funnel page')" "0"

echo "== self-service domain policy ==="
# publish fixtures
./hart publish "$FUN2" --owner alice --artifact page --csp-mode landing --visibility public >/dev/null
./hart publish "$FUN2" --owner bob --artifact page2 --csp-mode landing --visibility public >/dev/null
./hart publish "$FUN2" --owner carol --artifact cpage --csp-mode landing --visibility public >/dev/null
# deny list
eq "denied domain rejected" "$(./hart domain alice/page denied.test >/dev/null 2>&1; echo $?)" "80"
# subdomain owner-match (HART_PUBLIC=hart.test)
has "owner-match: matching owner ok" "$(./hart domain alice/page alice.hart.test)" '"domain":"alice.hart.test"'
eq "owner-match: wrong owner label rejected" "$(./hart domain alice/page bob.hart.test >/dev/null 2>&1; echo $?)" "80"
# max per owner (limit=3; alice already has alice.hart.test; sub-labels + external domains count)
has "max per owner: second mapping ok" "$(./hart domain alice/page foo.alice.hart.test)" '"domain":"foo.alice.hart.test"'
./hart domain alice/page example.com >/dev/null
eq "max per owner: fourth mapping rejected" "$(./hart domain alice/page bar.alice.hart.test >/dev/null 2>&1; echo $?)" "80"
# private pattern requires private artifact + read key
PRIVATE="$TMP/private.html"; printf '<h1>private</h1>' > "$PRIVATE"
./hart publish "$PRIVATE" --owner secret --artifact vault --visibility public >/dev/null
eq "private pattern: public artifact rejected" "$(./hart domain secret/vault secret.hart.test >/dev/null 2>&1; echo $?)" "80"
./hart publish "$PRIVATE" --owner secret --artifact vault --visibility private --read-key rkey >/dev/null
has "private pattern: private+read-key ok" "$(./hart domain secret/vault secret.hart.test --read-key rkey)" '"domain":"secret.hart.test"'
# overwrite requires both current and new owner keys (external domain, owner-match off)
./hart domain alice/page example.com >/dev/null
eq "overwrite without current owner key rejected" "$(env -u HART_OWNER_KEY_alice ./hart domain bob/page2 example.com >/dev/null 2>&1; echo $?)" "80"
has "overwrite with both owner keys ok" "$(./hart domain bob/page2 example.com)" '"domain":"example.com","id":"bob/page2"'
# rm artifact deletes its domain mappings
./hart rm bob/page2 >/dev/null
eq "after rm artifact: mapped Host -> landing" "$(curl -s -H 'Host: example.com' "$HART_URL/" | grep -c 'Funnel page')" "0"
# check endpoint
has "domain check: available" "$(curl -s -X POST "$HART_URL/v1/domain/check?domain=free.hart.test")" '"available":true'
has "domain check: taken" "$(curl -s -X POST "$HART_URL/v1/domain/check?domain=foo.alice.hart.test")" '"available":false'
# admin mv updates domains
./hart domain carol/cpage example.org >/dev/null
MV=$(curl -s -H "$ADMH" -X POST "$HART_URL/v1/admin/mv?from=carol/cpage&to=carol2/cpage")
eq "admin mv updates domain mapping" "$(echo "$MV" | jget ok)" "True"
has "admin mv: new host serves artifact" "$(curl -s -H 'Host: example.org' "$HART_URL/")" "Funnel page"
has "admin mv: domain owner updated" "$(curl -s "$HART_URL/v1/domain?domain=example.org")" '"owner":"carol2"'
# manual prune (example.com is orphan because alice/page deleted; example.org moved)
PRUNE=$(curl -s -H "$ADMH" -X POST "$HART_URL/v1/admin/domains/prune")
has "admin prune returns ok" "$PRUNE" '"ok":true'
has "admin prune removed orphan" "$PRUNE" '"removed":'

echo "== owner-claim keys =="
./hart publish "$P" --owner locked --artifact a --owner-key sekret >/dev/null
eq "claimed owner: wrong/no key -> 403" "$(printf '<h1>x</h1>' > "$TMP/x.html"; ./hart publish "$TMP/x.html" --owner locked --artifact b >/dev/null 2>&1; echo $?)" "80"
eq "claimed owner: right key -> ok" "$(./hart publish "$TMP/x.html" --owner locked --artifact b --owner-key sekret | jget ok)" "True"

echo "== owner-key command =="
./hart publish "$P" --owner openns --artifact a >/dev/null
eq "owner-key: admin keys open namespace" "$(./hart owner-key openns key2 | jget ok)" "True"
eq "owner-key: no key -> 403" "$(printf '<h1>x</h1>' > "$TMP/x.html"; ./hart publish "$TMP/x.html" --owner openns --artifact b >/dev/null 2>&1; echo $?)" "80"
eq "owner-key: right key -> ok" "$(./hart publish "$TMP/x.html" --owner openns --artifact b --owner-key key2 | jget ok)" "True"
eq "owner-key: rotate with old key" "$(env -u HART_ADMIN_TOKEN HART_OWNER_KEY=key2 ./hart owner-key openns key3 | jget ok)" "True"
eq "owner-key: old key fails after rotate" "$(./hart publish "$TMP/x.html" --owner openns --artifact c --owner-key key2 >/dev/null 2>&1; echo $?)" "80"
eq "owner-key: new key works after rotate" "$(./hart publish "$TMP/x.html" --owner openns --artifact c --owner-key key3 | jget ok)" "True"
# #35: rm (and other id commands) must honor the --owner-key FLAG, not only env/config
./hart publish "$P" --owner rmk --artifact doomed --owner-key rk1 >/dev/null 2>&1
eq "rm without owner-key -> denied (90)" "$(./hart rm rmk/doomed >/dev/null 2>&1; echo $?)" "90"
eq "rm honors --owner-key flag (#35)" "$(./hart rm rmk/doomed --owner-key rk1 | jget ok)" "True"

echo "== config files (.hart.env + ~/.hart/config) =="
mkdir -p "$TMP/cfg"
printf 'HART_URL=%s\nHART_OWNER_KEY=sekret\n' "$HART_URL" > "$TMP/cfg/.hart.env"
eq ".hart.env HART_URL fallback" "$(cd "$TMP/cfg" && env -u HART_URL "$HART_BIN" list --owner acme >/dev/null 2>&1; echo $?)" "0"
eq ".hart.env HART_OWNER_KEY fallback" "$(cd "$TMP/cfg" && env -u HART_URL -u HART_OWNER_KEY "$HART_BIN" publish "$TMP/x.html" --owner locked --artifact fromenv >/dev/null 2>&1; echo $?)" "0"
printf 'HART_URL=http://127.0.0.1:1\n' > "$TMP/cfg/.hart.env"
eq "env overrides .hart.env" "$(cd "$TMP/cfg" && HART_URL="$HART_URL" "$HART_BIN" list --owner acme >/dev/null 2>&1; echo $?)" "0"
mkdir -p "$TMP/home/.hart"
printf 'HART_URL=%s\n' "$HART_URL" > "$TMP/home/.hart/config"
eq "~/.hart/config fallback" "$(cd "$TMP" && env -u HART_URL HOME="$TMP/home" "$HART_BIN" list --owner acme >/dev/null 2>&1; echo $?)" "0"

echo "== per-owner / per-read keys in flat config =="
mkdir -p "$TMP/cfg2"
printf 'HART_URL=%s\nHART_OWNER_KEY_openns=%s\nHART_OWNER_KEY_locked=%s\n' "$HART_URL" "key3" "sekret" > "$TMP/cfg2/.hart.env"
eq "per-owner key from .hart.env" "$(cd "$TMP/cfg2" && env -u HART_URL -u HART_OWNER_KEY "$HART_BIN" publish "$TMP/x.html" --owner locked --artifact perowner1 >/dev/null 2>&1; echo $?)" "0"
eq "per-owner key beats generic HART_OWNER_KEY" "$(cd "$TMP/cfg2" && env -u HART_URL -u HART_OWNER_KEY_openns HART_OWNER_KEY=wrong "$HART_BIN" publish "$TMP/x.html" --owner openns --artifact perowner2 >/dev/null 2>&1; echo $?)" "0"
# per-read key: HART_READ_KEY_<owner>_<artifact> is loaded into auth headers; the gating itself
# is exercised by the visibility + private curl tests above, here we just verify no crash.
printf 'HART_URL=%s\nHART_READ_KEY_private_withkey=%s\n' "$HART_URL" "rkey" > "$TMP/cfg2/.hart.env"
./hart publish "$TMP/x.html" --owner private --artifact withkey --visibility private --read-key rkey >/dev/null 2>&1
eq "per-read key loaded from .hart.env" "$(cd "$TMP/cfg2" && env -u HART_URL -u HART_READ_KEY "$HART_BIN" get private/withkey >/dev/null 2>&1; echo $?)" "0"

echo "== stats (server-side views) =="
curl -s -o /dev/null "$HART_URL/a/acme/pub"
curl -s -o /dev/null -H 'Referer: https://news.ycombinator.com/x' "$HART_URL/a/acme/pub"
S=$(./hart stats acme/pub)
eq "views counted (2)" "$(echo "$S" | jget views)" "2"
has "referrer bucketed" "$S" "news.ycombinator.com"

echo "== fresh + stale =="
./hart publish "$P" --owner ops --artifact board --fresh 1s >/dev/null
sleep 2
has "stale (SLA mode) flags the board" "$(./hart stale --owner ops)" "ops/board"
eq "stale count via older-than" "$(./hart stale --owner ops --older-than 1s | jget count | grep -qE '^[1-9]' && echo yes || echo no)" "yes"
./hart fresh ops/board off >/dev/null
eq "fresh off clears SLA" "$(./hart stale --owner ops | jget count)" "0"

echo "== admin API =="
eq "admin owners: no token -> 403" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/admin/owners")" "403"
has "admin owners: with token -> data" "$(curl -s -H "$ADMH" "$HART_URL/v1/admin/owners")" '"owners"'
has "admin list carries views+stale" "$(curl -s -H "$ADMH" "$HART_URL/v1/admin/list")" '"stale"'
has "admin digest: new artifacts + totals" "$(curl -s -H "$ADMH" "$HART_URL/v1/admin/digest?days=7")" '"new_artifacts"'
echo "== feedback =="
has "feedback CLI dual-write (relay off -> stored locally)" "$(FEEDBACK_RELAY=off ./hart feedback 'a bug from the suite' --kind bug --context test.sh)" '"stored":true'
has "feedback CLI reports relayed=false when relay off" "$(FEEDBACK_RELAY=off ./hart feedback 'idea' --kind idea)" '"relayed":false'
eq  "feedback: empty message -> 400" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/feedback" -d '{"message":""}')" "400"
FBIG="$(python3 -c 'print("{\"message\":\"" + "x"*17000 + "\"}")')"
eq  "feedback: oversized body -> 413" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/feedback" -H 'content-type: application/json' --data-binary "$FBIG")" "413"
eq  "admin digest: no token -> 403" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/admin/digest")" "403"
MV=$(curl -s -H "$ADMH" -X POST "$HART_URL/v1/admin/mv?from=acme/pub&to=moved/pubmoved")
eq "admin mv ok" "$(echo "$MV" | jget ok)" "True"
eq "moved: old id 404" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/acme/pub")" "404"
eq "moved: new id 200" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/moved/pubmoved")" "200"
has "search: admin mv indexes the new id" "$(./hart search pubmoved --owner moved)" 'moved/pubmoved'
eq "search: admin mv drops the old name" "$(./hart search pub --owner moved | jget count)" "0"

echo "== MCP server =="
MCP=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hart_list","arguments":{"owner":"acme"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp initialize -> serverInfo" "$MCP" '"serverInfo"'
has "mcp tools/list -> hart_publish" "$MCP" 'hart_publish'
has "mcp tools/call hart_list works" "$MCP" 'acme/page'
MCP_BAD=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hart_get","arguments":{"id":"bad$/x"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp hart_get rejects invalid id" "$MCP_BAD" 'invalid id'
MCP_DATA_BAD=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hart_data","arguments":{"id":"bad$/x","data":"{}"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp hart_data rejects invalid id" "$MCP_DATA_BAD" 'invalid id'
MCP_PUB_BAD=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"hart_publish","arguments":{"html":"<h1>x</h1>","owner":"!!!","artifact":"x"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp hart_publish rejects invalid owner" "$MCP_PUB_BAD" 'invalid owner'
MCP_LIST_BAD=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"hart_list","arguments":{"owner":"!!!"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp hart_list rejects invalid owner" "$MCP_LIST_BAD" 'invalid owner'
MCP_STATS_BAD=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"hart_stats","arguments":{"id":"bad$/x"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp hart_stats rejects invalid id" "$MCP_STATS_BAD" 'invalid id'
MCP_STALE_BAD=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"hart_stale","arguments":{"owner":"!!!"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp hart_stale rejects invalid owner" "$MCP_STALE_BAD" 'invalid owner'
MCP_PUB_ART_BAD=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"hart_publish","arguments":{"html":"<h1>x</h1>","owner":"acme","artifact":"!!!"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp hart_publish rejects invalid artifact" "$MCP_PUB_ART_BAD" 'invalid artifact'

echo "== living loop (refresh) =="
# url source: point at the daemon's own /_health (valid JSON), min-interval clamps 5s -> 30s
RS=$(./hart refresh acme/page --url "$HART_URL/_health" --every 5s)
eq "refresh set ok" "$(echo "$RS" | jget ok)" "True"
eq "sub-30s interval clamps to 30" "$(echo "$RS" | jget every)" "30"
has "refresh --now runs and reports ok" "$(./hart refresh acme/page --now)" '"last_status":"ok"'
has "page now embeds the fetched data" "$(curl -s "$HART_URL/a/acme/page/v3")" '"service":"hart"'
has "refresh status shows configured" "$(./hart refresh acme/page)" '"configured":true'
# cmd source requires the admin token; without it -> 403
has "cmd source needs admin (403 without)" "$(HART_ADMIN_TOKEN= ./hart refresh acme/page --cmd 'echo x' --every 30s 2>&1)" "admin only"
has "cmd source ok with admin token" "$(./hart refresh acme/page --cmd 'printf "{\"n\":1}"' --every 30s)" '"kind":"cmd"'
has "cmd --now pushes JSON" "$(./hart refresh acme/page --now && curl -s "$HART_URL/a/acme/page/v3")" '"n":1'
# non-JSON output is rejected, existing data preserved
has "non-JSON source rejected" "$(./hart refresh acme/page --cmd 'echo nope' --every 30s >/dev/null; ./hart refresh acme/page --now)" "not JSON"
has "refresh --off disables" "$(./hart refresh acme/page --off)" '"enabled":false'
# rm must clean up the refresh row (no orphan self-refresh source)
./hart publish "$P" --owner acme --artifact rtmp >/dev/null
./hart refresh acme/rtmp --url "$HART_URL/_health" --every 30s >/dev/null
./hart rm acme/rtmp >/dev/null
./hart publish "$P" --owner acme --artifact rtmp >/dev/null
has "rm cleans up the refresh row" "$(./hart refresh acme/rtmp)" '"configured":false'

echo "== live repaint (browser, D2 slice 2) =="
LIVE="$TMP/live.html"; printf '<div id=x></div><script>window.addEventListener("hart:data",function(e){})</script>' > "$LIVE"
./hart publish "$LIVE" --owner acme --artifact live --live >/dev/null
./hart data acme/live '{"count":7}' >/dev/null
has "live page relaxes CSP to connect-src 'self'" "$(curl -s -D - -o /dev/null "$HART_URL/a/acme/live")" "connect-src 'self'"
has "live page injects the self-poller" "$(curl -s "$HART_URL/a/acme/live")" "/a/acme/live/data.json"
eq  "data.json serves current data" "$(curl -s "$HART_URL/a/acme/live/data.json")" '{"count":7}'
# a pristine (never-live) artifact stays fully locked down
./hart publish "$LIVE" --owner acme --artifact plainx >/dev/null
has "non-live page keeps default-src 'none'" "$(curl -s -D - -o /dev/null "$HART_URL/a/acme/plainx")" "default-src 'none'"
case "$(curl -s -D - -o /dev/null "$HART_URL/a/acme/plainx")" in *"connect-src"*) bad "non-live page has NO connect-src";; *) ok "non-live page has NO connect-src";; esac
has "hart live off returns to lockdown" "$(./hart live acme/live off; curl -s -D - -o /dev/null "$HART_URL/a/acme/live")" "default-src 'none'"
case "$(curl -s -D - -o /dev/null "$HART_URL/a/acme/live")" in *"connect-src"*) bad "live off removed connect-src";; *) ok "live off removed connect-src";; esac

echo "== pro license (M3 slice 0) =="
has "no license -> free tier" "$(./hart license status)" '"tier":"free"'
has "no license -> not licensed" "$(./hart license status)" '"licensed":false'
has "garbage key stored but invalid" "$(./hart license 'hart_pro.bogus.sig')" '"valid":false'
has "still free after invalid key" "$(./hart license status)" '"licensed":false'
# limits gating (slice 1): status exposes the effective quota; default free ceiling = 30MB (no regression)
has "status exposes limits + free ceiling" "$(./hart license status)" '"free_ceiling_mb"'
has "default effective quota is 30MB (unchanged for free)" "$(./hart license status)" '"owner_mb":30'
has "free tier is not unlimited" "$(./hart license status)" '"unlimited":false'
# audit log is a pro feature: gated when unlicensed
has "audit log gated to Pro (403)" "$(./hart audit 2>&1)" "hart Pro feature"
# teams gated to Pro
has "team add gated to Pro" "$(./hart team add acme x@y.co 2>&1)" "hart Pro feature"
has "team list gated to Pro" "$(./hart team list acme 2>&1)" "hart Pro feature"
# upgrade: agent-first buy — fails gracefully when hart-cloud is unreachable
eq "upgrade errors cleanly if hart-cloud down" "$(HART_CLOUD_URL=http://127.0.0.1:1 ./hart upgrade >/dev/null 2>&1; echo $?)" "100"
# teams SSO (join) gated to Pro; team invite gated to Pro
has "join gated to Pro" "$(./hart join acme 2>&1)" "hart Pro feature"
has "team invite gated to Pro" "$(./hart team invite acme x@y.co 2>&1)" "hart Pro feature"
# team visibility (#33) is a Pro feature: setting it is rejected while unlicensed
has "team visibility gated to Pro (publish)" "$(./hart publish "$P" --owner acme --artifact tv --visibility team 2>&1)" "Pro"

echo "== hardening (input validation + production defaults) =="
eq "invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?owner=!!!&artifact=x" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
eq "invalid artifact rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?owner=acme&artifact=!!!" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
has "publish invalid artifact body" "$(curl -s -X POST "$HART_URL/v1/publish?owner=acme&artifact=!!!" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "invalid artifact"
# #41: no silent normalization
for BAD in 'Bad_Slug!' 'Bad_Slug' 'BadSlug' 'bad_slug' 'bad--slug' '-bad' 'bad-'; do
  eq "artifact '$BAD' rejected, not normalized (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?owner=tito&artifact=$BAD" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
done
eq "uppercase owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?owner=Bad_Owner!&artifact=x" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
BODY41="$(curl -s -X POST "$HART_URL/v1/publish?owner=tito&artifact=Bad_Slug!" -H 'content-type: text/html' --data-binary '<h1>x</h1>')"
has "reject body names param" "$BODY41" '"param":"artifact"'
has "reject body names pattern" "$BODY41" '[a-z0-9]+(-[a-z0-9]+)*'
eq "nothing stored for rejected name" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/artifacts/tito/bad-slug")" "404"
eq "canonical name still accepted (200)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?owner=tito&artifact=bad-slug" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "200"
eq "traversal id rejected at publish (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?id=acme/evil/../page" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
eq "double-slash id rejected at publish (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?id=acme//page" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
eq "multi-segment id rejected at publish (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?id=a/b/c" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
eq "empty owner segment rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?id=/page" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
eq "GET /a double-slash id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/acme//page")" "400"
has "GET /a bad id returns JSON error" "$(curl -s "$HART_URL/a/acme//page")" "invalid id"
eq "GET /a traversal rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$HART_URL/a/acme/../page")" "400"
eq "GET /a/bad\$/data.json rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/bad\$/data.json")" "400"
eq "CLI invalid owner rejected locally (80)" "$(printf '<h1>x</h1>' > "$TMP/x2.html"; ./hart publish "$TMP/x2.html" --owner '!!!' --artifact x >/dev/null 2>&1; echo $?)" "80"
eq "CLI invalid artifact rejected locally (80)" "$(printf '<h1>x</h1>' > "$TMP/x3.html"; ./hart publish "$TMP/x3.html" --owner acme --artifact '!!!' >/dev/null 2>&1; echo $?)" "80"
eq "publish leading-hyphen owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?owner=-acme&artifact=page" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
eq "publish trailing-hyphen artifact rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish?owner=acme&artifact=page-" -H 'content-type: text/html' --data-binary '<h1>x</h1>')" "400"
eq "CLI leading-hyphen owner rejected locally (80)" "$(printf '<h1>x</h1>' > "$TMP/x4.html"; ./hart publish "$TMP/x4.html" --owner '-acme' --artifact page >/dev/null 2>&1; echo $?)" "80"
eq "CLI rm invalid id rejected locally (80)" "$(./hart rm 'acme/../page' >/dev/null 2>&1; echo $?)" "80"
eq "CLI admin mv invalid from rejected locally (80)" "$(./hart admin mv '!!!/x' moved/y >/dev/null 2>&1; echo $?)" "80"
eq "CLI admin mv invalid to rejected locally (80)" "$(./hart admin mv acme/page '!!!' >/dev/null 2>&1; echo $?)" "80"
eq "API visibility invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/visibility?id=bad\$&visibility=public")" "400"
eq "API DELETE invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "$HART_URL/v1/artifacts/bad\$")" "400"
eq "API rollback invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/artifacts/bad\$/rollback?to=1")" "400"
eq "API stats invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/artifacts/bad\$/stats")" "400"
eq "API fresh invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/fresh?id=bad\$&ttl=60")" "400"
eq "API refresh invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/refresh?id=bad\$")" "400"
eq "GET /v1/refresh double-slash id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/refresh?id=acme//page")" "400"
eq "GET /a/bad\$ rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/bad\$")" "400"
eq "CLI stale invalid owner rejected locally (80)" "$(./hart stale --owner '!!!' >/dev/null 2>&1; echo $?)" "80"
eq "CLI data invalid id rejected locally (80)" "$(./hart data 'bad$/x' '{}' >/dev/null 2>&1; echo $?)" "80"
eq "CLI visibility invalid id rejected locally (80)" "$(./hart visibility 'bad$/x' public >/dev/null 2>&1; echo $?)" "80"
eq "CLI fresh invalid id rejected locally (80)" "$(./hart fresh 'bad$/x' 1m >/dev/null 2>&1; echo $?)" "80"
eq "CLI live invalid id rejected locally (80)" "$(./hart live 'bad$/x' on >/dev/null 2>&1; echo $?)" "80"
eq "CLI list invalid owner rejected locally (80)" "$(./hart list --owner '!!!' >/dev/null 2>&1; echo $?)" "80"
eq "API data invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/data?id=bad\$" -H 'content-type: application/json' --data-binary '{}')" "400"
eq "API data invalid artifact rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/data?owner=acme&artifact=!!!" -H 'content-type: application/json' --data-binary '{}')" "400"
eq "API live invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/live?id=bad\$&on=1")" "400"
eq "API list invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/artifacts?owner=!!!")" "400"
eq "API stale invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -H "$ADMH" "$HART_URL/v1/stale?owner=!!!")" "400"
eq "API admin list invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -H "$ADMH" "$HART_URL/v1/admin/list?owner=!!!")" "400"
eq "GET /o invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/o/!!!")" "400"
eq "GET /v1/public invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/public?owner=!!!")" "400"
eq "POST /a/bad\$/unlock rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/a/bad\$/unlock" -d 'key=x')" "400"
eq "POST /v1/join/start invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/join/start?owner=!!!")" "400"
has "join/start invalid owner body" "$(curl -s -X POST "$HART_URL/v1/join/start?owner=!!!")" "invalid owner"
eq "POST /v1/team invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/team?owner=!!!&email=x@y.co")" "400"
eq "POST /v1/team/rm invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/team/rm?owner=!!!&email=x@y.co")" "400"
eq "GET /v1/audit invalid owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -H "$ADMH" "$HART_URL/v1/audit?owner=!!!")" "400"
eq "CLI get invalid id rejected locally (80)" "$(./hart get 'bad$/x' >/dev/null 2>&1; echo $?)" "80"
eq "CLI refresh invalid id rejected locally (80)" "$(./hart refresh 'bad$/x' --off >/dev/null 2>&1; echo $?)" "80"
eq "CLI versions invalid id rejected locally (80)" "$(./hart versions 'bad$/x' >/dev/null 2>&1; echo $?)" "80"
eq "CLI rollback invalid id rejected locally (80)" "$(./hart rollback 'bad$/x' 1 >/dev/null 2>&1; echo $?)" "80"
eq "CLI audit invalid owner rejected locally (80)" "$(./hart audit --owner '!!!' >/dev/null 2>&1; echo $?)" "80"
eq "CLI team list invalid owner rejected locally (80)" "$(./hart team list '!!!' >/dev/null 2>&1; echo $?)" "80"
eq "CLI join invalid owner rejected locally (80)" "$(./hart join '!!!' >/dev/null 2>&1; echo $?)" "80"
eq "CLI get rejects double-slash id locally (80)" "$(./hart get 'acme//page' >/dev/null 2>&1; echo $?)" "80"
MCP_DBL=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"hart_data","arguments":{"id":"acme//page","data":"{}"}}}' \
  | ./hart mcp 2>/dev/null)
has "mcp hart_data rejects double-slash id" "$MCP_DBL" 'invalid id'
ANON=$(./hart publish "$P" --title anon-test)
has "anonymous publish (hex id) still ok" "$ANON" '"ok":true'
case "$(echo "$ANON" | jget id)" in */*) bad "anonymous id must not contain /";; *) ok "anonymous id is hex (no slash)";; esac

echo "== memory layer =="
# provenance at publish
./hart publish "$P" --owner memo --artifact brief --title "Q3 brief" >/dev/null
R=$(./hart publish "$P" --owner memo --artifact child --title "Q3 plan" --agent claude-code --run run-abc --parent memo/brief --tags "q3,sales" --meta '{"status":"draft"}')
eq "memory: publish with provenance ok" "$(echo "$R" | jget ok)" "True"
R=$(./hart get memo/child)
has "memory: get carries agent" "$R" '"agent":"claude-code"'
has "memory: get carries run_id" "$R" '"run_id":"run-abc"'
has "memory: get carries parent_id" "$R" '"parent_id":"memo/brief"'
has "memory: get carries tags" "$R" '"q3"'
has "memory: get carries meta" "$R" '"status":"draft"'
# meta read/write
R=$(./hart meta memo/child '{"cost":12}')
has "memory: meta write ok" "$R" '"cost":12'
R=$(./hart meta memo/child)
has "memory: meta read" "$R" '"cost":12'
# search
R=$(./hart search q3)
has "memory: search finds by keyword" "$R" 'memo/child'
R=$(./hart search --tag sales --agent claude-code)
has "memory: search filters by tag+agent" "$R" 'memo/child'
R=$(./hart search --run run-abc)
has "memory: search filters by run" "$R" 'memo/child'
has "memory: search excludes private from results" "$(curl -s "$HART_URL/v1/search?q=secret")" '"count":0'

# ranked full-text search (FTS5): body text, exact short acronyms, stemming/prefixes,
# snippets/URLs, valid JSON for legacy rows, and freshness across index mutations.
SF="$TMP/searchfind.html"; printf '<h1>Hidden lexicalxyzzy features</h1><p>MA raw list capability ledger opération</p><script>var x="scriptonlyxyzzy";</script>' > "$SF"
./hart publish "$SF" --owner memo --artifact bodyfind --title "Neutral title" >/dev/null
printf '<h1>features only</h1>' > "$TMP/partial.html"
./hart publish "$TMP/partial.html" --owner memo --artifact partial --title "Partial" >/dev/null
printf '<h1>machin dashboard karma</h1>' > "$TMP/noise.html"
./hart publish "$TMP/noise.html" --owner memo --artifact noise --title "Noise" >/dev/null
R=$(./hart search lexicalxyzzy --owner memo)
has "search: body-only match" "$R" 'memo/bodyfind'
eq "search: result has canonical url + snippet" "$(echo "$R" | python3 -c 'import json,sys; a=json.load(sys.stdin)["artifacts"][0]; print("ok" if a["url"].endswith("/a/memo/bodyfind") and "lexicalxyzzy" in a["snippet"] else "bad")' 2>/dev/null)" "ok"
R=$(./hart search feats --owner memo)
has "search: feats finds features" "$R" 'memo/bodyfind'
eq "search: scripts/styles not indexed" "$(./hart search scriptonlyxyzzy --owner memo | jget count)" "0"
printf '<img src="data:image/png;base64,dataurixyzzy"><h1>visible only</h1>' > "$TMP/datauri.html"
./hart publish "$TMP/datauri.html" --owner memo --artifact datauri >/dev/null
eq "search: data URIs/attributes not indexed" "$(./hart search dataurixyzzy --owner memo | jget count)" "0"
R=$(./hart search ma --owner memo)
has "search: short acronym matches exact token" "$R" 'memo/bodyfind'
case "$R" in *memo/noise*) bad "search: ma does not substring-match machin";; *) ok "search: ma does not substring-match machin";; esac
R=$(./hart search 'ma feats' --owner memo)
eq "search: multi-token relevance ranks best hit first" "$(echo "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["artifacts"][0]["id"])' 2>/dev/null)" "memo/bodyfind"
eq "search: multi-token strict match excludes partial hits" "$(echo "$R" | jget count)" "1"
R=$(./hart search 'ma zzzterm' --owner memo)
has "search: any-term fallback recalls strict misses" "$R" 'memo/bodyfind'
has "search: fallback is labelled any" "$R" '"match_mode":"any"'
R=$(./hart search 'MA raw list of feats!' --owner memo)
eq "search: natural-language query ignores punctuation/stopwords" "$(echo "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["artifacts"][0]["id"])' 2>/dev/null)" "memo/bodyfind"
has "search: unicode terms preserved" "$(./hart search opération --owner memo)" 'memo/bodyfind'
sqlite3 "$HART_DB" "DELETE FROM artifact_search; UPDATE search_index_state SET built = 0, cursor = 0 WHERE id = 1"
i=0; R=""
while [ $i -lt 30 ]; do
  R=$(./hart search lexicalxyzzy --owner memo)
  case "$R" in *'"engine":"fts5"'*memo/bodyfind*) break;; esac
  i=$((i+1))
done
has "search: incremental backfill rebuilds legacy rows" "$R" 'memo/bodyfind'
./hart data memo/bodyfind '{"livexyzzy":1}' >/dev/null
has "search: data update reindexed" "$(./hart search livexyzzy --owner memo)" 'memo/bodyfind'
./hart meta memo/bodyfind '{"searchmeta":"metaxyz"}' >/dev/null
has "search: meta update reindexed" "$(./hart search metaxyz --owner memo)" 'memo/bodyfind'
printf '<h1>oldroll token</h1>' > "$TMP/roll1.html"; printf '<h1>newroll token</h1>' > "$TMP/roll2.html"
./hart publish "$TMP/roll1.html" --owner memo --artifact rollfind >/dev/null
./hart publish "$TMP/roll2.html" --owner memo --artifact rollfind >/dev/null
./hart rollback memo/rollfind 1 >/dev/null
has "search: rollback indexes restored body" "$(./hart search oldroll --owner memo)" 'memo/rollfind'
eq "search: rollback drops superseded body" "$(./hart search newroll --owner memo | jget count)" "0"
printf '<h1>gonexyzzy</h1>' > "$TMP/gone.html"
./hart publish "$TMP/gone.html" --owner memo --artifact gonefind >/dev/null
./hart rm memo/gonefind >/dev/null
eq "search: rm removes indexed body" "$(./hart search gonexyzzy --owner memo | jget count)" "0"
sqlite3 "$HART_DB" "UPDATE artifacts SET meta='', tags='' WHERE id='memo/bodyfind'"
R=$(./hart search bodyfind --owner memo)
eq "search: legacy empty meta/tags emit valid JSON" "$(echo "$R" | python3 -c 'import json,sys; json.load(sys.stdin); print("ok")' 2>/dev/null)" "ok"
# data with provenance
R=$(./hart data memo/child '{"t":"LIVE"}' --agent claude-code --run run-xyz)
has "memory: data push returns ok" "$R" '"ok":true'
R=$(./hart get memo/child)
has "memory: data updates run_id" "$R" '"run_id":"run-xyz"'
# diff
R=$(./hart diff memo/child 1 2)
has "memory: diff changed" "$R" '"changed"'
has "memory: diff size_delta" "$R" '"size_delta"'
# lineage
R=$(./hart lineage memo/child)
has "memory: lineage contains child" "$R" 'memo/child'
has "memory: lineage contains parent" "$R" 'memo/brief'
# checkpoint + labels
R=$(./hart checkpoint memo/child --name baseline)
has "memory: checkpoint ok" "$R" '"label":"baseline"'
R=$(./hart labels memo/child)
has "memory: labels list" "$R" 'baseline'
# links + related
R=$(./hart publish "$P" --owner memo --artifact dash --title "Q3 dashboard" >/dev/null)
R=$(./hart link memo/child memo/dash --rel derived)
has "memory: link ok" "$R" '"rel":"derived"'
R=$(./hart related memo/child)
has "memory: related finds dash" "$R" 'memo/dash'
# invalid parent rejected
R=$(./hart publish "$P" --owner memo --artifact orphan --parent memo/nope >/dev/null 2>&1)
eq "memory: invalid parent rejected" "$?" "80"

echo "== locked instance: operational reads need the publish token =="
LPORT=$((20000 + RANDOM % 20000)); LURL="http://127.0.0.1:$LPORT"
HART_DB="$TMP/locked.db" HART_TOKEN=locktok HART_ADMIN_TOKEN= ./hart serve "$LPORT" >"$TMP/locked.log" 2>&1 &
LSRV=$!
curl -s --retry 20 --retry-delay 1 --retry-connrefused "$LURL/_health" >/dev/null
LAUTH="authorization: Bearer locktok"
echo '<h1>locked</h1>' > "$TMP/locked.html"
curl -s -o /dev/null -X POST "$LURL/v1/publish?owner=lk&artifact=a" -H "$LAUTH" -H 'content-type: text/html' --data-binary @"$TMP/locked.html"
curl -s -o /dev/null -X POST "$LURL/v1/refresh?id=lk/a&every=3600" -H "$LAUTH" -H 'content-type: text/plain' --data-binary 'https://example.invalid/x?key=CANARY'
for path in '/v1/refresh?id=lk/a' '/v1/artifacts/lk/a/stats' '/v1/stale?owner=lk'; do
  eq "no token: 401 $path" "$(curl -s -o "$TMP/lk.out" -w '%{http_code}' "$LURL$path")" "401"
  eq "no token: nothing leaked $path" "$(grep -c CANARY "$TMP/lk.out")" "0"
  eq "token: 200 $path" "$(curl -s -o /dev/null -w '%{http_code}' -H "$LAUTH" "$LURL$path")" "200"
done
lcli() { HOME="$TMP/lkhome" HART_URL="$LURL" HART_TOKEN=locktok HART_ADMIN_TOKEN= ./hart "$@" 2>&1; }
mkdir -p "$TMP/lkhome"
has "CLI stats sends the publish token" "$(lcli stats lk/a)" '"ok":true'
has "CLI stale sends the publish token" "$(lcli stale --owner lk)" '"ok":true'
has "CLI refresh show sends the publish token" "$(lcli refresh lk/a)" '"ok":true'
kill "$LSRV"; wait "$LSRV" 2>/dev/null

echo "== daemon lifecycle (no HTTP shutdown route) =="
# loopback is what a reverse-proxied instance runs on: an anonymous POST must not stop it
eq "POST /_shutdown is not a route" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/_shutdown")" "404"
eq "daemon survives it" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/_health")" "200"
DPORT=$((20000 + RANDOM % 20000)); mkdir -p "$TMP/dhome"
dm() { HOME="$TMP/dhome" HART_DB="$TMP/daemon.db" ./hart daemon "$@" --port "$DPORT" 2>&1; }
has "daemon start" "$(dm start)" '"daemon":"started"'
has "daemon start is idempotent" "$(dm start)" 'already_running'
has "daemon stop" "$(dm stop)" '"daemon":"stopped"'
has "daemon stop is idempotent" "$(dm stop)" 'already_stopped'
# a foreground serve has no pid file; stale content must never get another process signalled
HOME="$TMP/dhome" HART_DB="$TMP/daemon.db" ./hart serve "$DPORT" >"$TMP/fg.log" 2>&1 &
FG=$!
curl -s --retry 20 --retry-delay 1 --retry-connrefused "http://127.0.0.1:$DPORT/_health" >/dev/null
sleep 30 & BYSTANDER=$!
echo "$BYSTANDER" > "$TMP/dhome/.hart/hart-$DPORT.pid" 2>/dev/null || { mkdir -p "$TMP/dhome/.hart"; echo "$BYSTANDER" > "$TMP/dhome/.hart/hart-$DPORT.pid"; }
has "daemon stop refuses a server it did not start" "$(dm stop)" 'was not started by'
eq "stale pid is not signalled" "$(kill -0 "$BYSTANDER" 2>/dev/null && echo alive)" "alive"
eq "foreground server still up" "$(kill -0 "$FG" 2>/dev/null && echo alive)" "alive"
kill "$FG" "$BYSTANDER" 2>/dev/null
wait "$FG" "$BYSTANDER" 2>/dev/null

echo "== daemon verification (cli-daemon-spec 2.0) =="
dmc() { HOME="$TMP/dhome" HART_DB="$TMP/daemon.db" ./hart daemon "$@" --port "$DPORT" >"$TMP/dm.out" 2>&1; echo $?; }
PIDF="$TMP/dhome/.hart/hart-$DPORT.pid"
rm -f "$PIDF"
eq "start exits 0" "$(dmc start)" "0"
eq "pid file dir is private" "$(stat -c %a "$TMP/dhome/.hart")" "700"
HPID=$(cat "$PIDF")
has "record matches health pid" "$(curl -s "http://127.0.0.1:$DPORT/_health")" "\"pid\":$HPID"
kill -STOP "$HPID"
eq "hung daemon: stop exits 110" "$(dmc stop)" "110"
eq "hung daemon: record kept" "$(cat "$PIDF" 2>/dev/null)" "$HPID"
eq "hung daemon: start exits 100" "$(dmc start)" "100"
eq "hung daemon: failed start keeps record" "$(cat "$PIDF" 2>/dev/null)" "$HPID"
kill -CONT "$HPID"
eq "resumed daemon stops" "$(dmc stop)" "0"
eq "record removed after stop" "$([ -e "$PIDF" ] && echo present || echo gone)" "gone"
eq "stop on another machine refused" "$(dmc stop --host 192.0.2.1)" "110"
# something else holds the port
python3 -m http.server "$DPORT" --bind 127.0.0.1 --directory "$TMP/dhome" >/dev/null 2>&1 &
OTHER=$!
curl -s --retry 20 --retry-delay 1 --retry-connrefused "http://127.0.0.1:$DPORT/" >/dev/null
eq "foreign listener: start exits 100" "$(dmc start)" "100"
eq "foreign listener: no record written" "$([ -e "$PIDF" ] && echo present || echo gone)" "gone"
eq "foreign listener: stop exits 110" "$(dmc stop)" "110"
eq "foreign listener left alone" "$(kill -0 "$OTHER" 2>/dev/null && echo alive)" "alive"
kill "$OTHER"; wait "$OTHER" 2>/dev/null
# a live recorded pid with nothing listening is unverifiable, not "stopped"
sleep 30 & BYSTANDER=$!
echo "$BYSTANDER" > "$PIDF"
eq "live unverified record: stop exits 110" "$(dmc stop)" "110"
eq "live unverified record: not signalled" "$(kill -0 "$BYSTANDER" 2>/dev/null && echo alive)" "alive"
kill "$BYSTANDER"; wait "$BYSTANDER" 2>/dev/null
eq "stale record: already_stopped" "$(dmc stop)" "0"
eq "stale record removed" "$([ -e "$PIDF" ] && echo present || echo gone)" "gone"

echo "== skill catalog =="
SKILL="$TMP/skill.html"
printf '<!doctype html><html><head><meta name="title" content="Skill Title"><meta name="description" content="A skill catalog entry."><meta name="keywords" content="skill, agent, catalog"></head><body><h1>skill</h1></body></html>' > "$SKILL"
R=$(./hart publish "$SKILL" --owner acme --artifact skill --title "CLI Title")
has "skill: get has description" "$(./hart get acme/skill)" '"description":"A skill catalog entry."'
has "skill: get has keywords" "$(./hart get acme/skill)" '["skill","agent","catalog"]'
eq "skill: title flag wins over meta title" "$(./hart get acme/skill | jget title)" "CLI Title"

# re-publish with updated description; title should stay because --title is passed
printf '<!doctype html><html><head><meta name="description" content="Updated description."><meta name="keywords" content="updated"></head><body><h1>skill</h1></body></html>' > "$SKILL"
R=$(./hart publish "$SKILL" --owner acme --artifact skill --title "CLI Title")
has "skill: re-publish updates description" "$(./hart get acme/skill)" '"description":"Updated description."'
has "skill: re-publish updates keywords" "$(./hart get acme/skill)" '["updated"]'
eq "skill: title preserved on re-publish" "$(./hart get acme/skill | jget title)" "CLI Title"

# explicit --meta wins over HTML extraction
R=$(./hart publish "$SKILL" --owner acme --artifact skill --title "CLI Title" --meta '{"description":"Explicit meta wins."}')
has "skill: explicit --meta wins over html" "$(./hart get acme/skill)" '"description":"Explicit meta wins."'

# list skills and search by extracted keyword
R=$(./hart list --owner acme --format skills)
has "skill: list --format skills" "$R" '"name":"skill"'
has "skill: skills url" "$R" '/a/acme/skill"'
R=$(./hart search --tag updated --owner acme)
has "skill: search by extracted keyword" "$R" 'acme/skill'
R=$(./hart search updated --owner acme)
eq "search: result carries description+keywords" "$(echo "$R" | python3 -c 'import json,sys; a=json.load(sys.stdin)["artifacts"][0]; print("ok" if a["description"]=="Explicit meta wins." and "updated" in a["keywords"] else "bad")' 2>/dev/null)" "ok"

# MCP tools

MCP_MEM=$(printf '%s\n' '{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"hart_search","arguments":{"q":"q3"}}}' | ./hart mcp 2>/dev/null)
has "mcp hart_search returns result" "$MCP_MEM" 'memo/child'
MCP_MEM=$(printf '%s\n' '{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"hart_lineage","arguments":{"id":"memo/child"}}}' | ./hart mcp 2>/dev/null)
has "mcp hart_lineage returns lineage" "$MCP_MEM" 'memo/brief'
MCP_MEM=$(printf '%s\n' '{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"hart_meta","arguments":{"id":"memo/child"}}}' | ./hart mcp 2>/dev/null)
has "mcp hart_meta returns meta" "$MCP_MEM" 'cost'
MCP_MEM=$(printf '%s\n' '{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"hart_list","arguments":{"owner":"acme","format":"skills"}}}' | ./hart mcp 2>/dev/null)
has "mcp hart_list format=skills" "$MCP_MEM" 'acme/skill'

eq "API admin mv invalid to owner rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -H "$ADMH" -X POST "$HART_URL/v1/admin/mv?from=acme/page&to=!!!/x")" "400"
eq "API admin mv invalid to artifact rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -H "$ADMH" -X POST "$HART_URL/v1/admin/mv?from=acme/page&to=acme/!!!")" "400"
eq "API refresh/run invalid id rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/refresh/run?id=bad\$")" "400"
eq "runtime path traversal rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$HART_URL/_hart/runtime/../react.js")" "400"
eq "runtime backslash rejected (400)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/_hart/runtime/%5C..%5Creact.js")" "400"
# boot a hardened daemon (HART_PUBLIC triggers machweb harden + body cap)
HPORT=$((PORT + 1))
export HART_DB="$TMP/harden.db"
HART_PUBLIC="http://127.0.0.1:$HPORT" HART_HARDEN=1 HART_MAX_BODY_BYTES=100 HART_MAX_SUBMITS_PER_MIN=100000 \
  ./hart serve "$HPORT" >"$TMP/harden.log" 2>&1 &
HSRV=$!
sleep 1
kill -0 "$HSRV" 2>/dev/null || { echo "test: hardened daemon failed to boot"; cat "$TMP/harden.log"; exit 1; }
BIG="$(python3 -c 'print("x"*200)')"
eq "hardened daemon rejects oversized body (413)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$HPORT/v1/publish?owner=t&artifact=big" -H 'content-type: text/html' --data-binary "$BIG")" "413"
R413=$(curl -s -X POST "http://127.0.0.1:$HPORT/v1/publish?owner=t&artifact=big" -H 'content-type: text/html' --data-binary "$BIG")
has "413 is JSON naming the byte limit" "$R413" '"limit_bytes":100'
has "413 JSON has ok:false" "$R413" '"ok":false'
curl -s -o /dev/null "http://127.0.0.1:$HPORT/_health" >/dev/null
has "hardened daemon emits JSON access log" "$(grep -q '"method"' "$TMP/harden.log" && echo yes || echo no)" "yes"
kill "$HSRV" 2>/dev/null
# HART_PUBLIC alone (no explicit HART_HARDEN=1) still enables body cap
HPORT2=$((PORT + 2))
export HART_DB="$TMP/harden2.db"
HART_PUBLIC="http://127.0.0.1:$HPORT2" HART_MAX_BODY_BYTES=100 HART_MAX_SUBMITS_PER_MIN=100000 \
  ./hart serve "$HPORT2" >"$TMP/harden2.log" 2>&1 &
HSRV2=$!
sleep 1
kill -0 "$HSRV2" 2>/dev/null || { echo "test: HART_PUBLIC-only daemon failed to boot"; cat "$TMP/harden2.log"; exit 1; }
eq "HART_PUBLIC alone rejects oversized body (413)" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$HPORT2/v1/publish?owner=t&artifact=big" -H 'content-type: text/html' --data-binary "$BIG")" "413"
kill "$HSRV2" 2>/dev/null
export HART_DB="$TMP/test.db"   # restore primary daemon db
# rate-limit smoke: 2 submits/min → third publish in the same window gets 429
RPORT=$((PORT + 3))
export HART_DB="$TMP/rate.db"
HART_MAX_SUBMITS_PER_MIN=2 ./hart serve "$RPORT" >"$TMP/rate.log" 2>&1 &
RSRV=$!
sleep 1
kill -0 "$RSRV" 2>/dev/null || { echo "test: rate-limit daemon failed to boot"; cat "$TMP/rate.log"; exit 1; }
RB="$TMP/rate.html"; printf '<h1>r</h1>' > "$RB"
curl -s -o /dev/null -X POST "http://127.0.0.1:$RPORT/v1/publish?owner=rl&artifact=a" -H 'content-type: text/html' --data-binary @"$RB" >/dev/null
curl -s -o /dev/null -X POST "http://127.0.0.1:$RPORT/v1/publish?owner=rl&artifact=b" -H 'content-type: text/html' --data-binary @"$RB" >/dev/null
eq "rate limit: third submit in window -> 429" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$RPORT/v1/publish?owner=rl&artifact=c" -H 'content-type: text/html' --data-binary @"$RB")" "429"
kill "$RSRV" 2>/dev/null

# read-attempt rate limit smoke: private artifact brute-force guard
RRPORT=$((PORT + 4))
export HART_DB="$TMP/rateread.db"
HART_MAX_SUBMITS_PER_MIN=100000 HART_MAX_READ_ATTEMPTS_PER_MIN=2 HART_MAX_READ_ATTEMPTS_PER_ID_PER_MIN=2 \
  ./hart serve "$RRPORT" >"$TMP/rateread.log" 2>&1 &
RRSRV=$!
sleep 1
kill -0 "$RRSRV" 2>/dev/null || { echo "test: read-rate daemon failed to boot"; cat "$TMP/rateread.log"; exit 1; }
RRB="$TMP/rateread.html"; printf '<h1>secret</h1>' > "$RRB"
curl -s -o /dev/null -X POST "http://127.0.0.1:$RRPORT/v1/publish?owner=rr&artifact=secret&visibility=private&read_key=abc" -H 'content-type: text/html' --data-binary @"$RRB"
# two failed reads stay under the 2-attempt ceiling
curl -s -o /dev/null "http://127.0.0.1:$RRPORT/a/rr/secret"
curl -s -o /dev/null -H 'x-hart-read-key: wrong' "http://127.0.0.1:$RRPORT/a/rr/secret"
# the third failed read is rate-limited
eq "read rate limit: third failed attempt -> 429" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$RRPORT/a/rr/secret")" "429"
# same ceiling applies to the raw html endpoint
eq "read rate limit: html endpoint also throttled" "$(curl -s -o /dev/null -w '%{http_code}' -H 'x-hart-read-key: wrong' "http://127.0.0.1:$RRPORT/v1/artifacts/rr/secret/html")" "429"
# correct key is still blocked while the window is hot
eq "read rate limit: correct key still blocked during cooldown" "$(curl -s -o /dev/null -w '%{http_code}' -H 'x-hart-read-key: abc' "http://127.0.0.1:$RRPORT/a/rr/secret")" "429"
kill "$RRSRV" 2>/dev/null
export HART_DB="$TMP/test.db"

echo "== served endpoints =="
for ep in _health guide.md skill.md llms.txt install.sh _status byok.md; do
  eq "GET /$ep -> 200" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/$ep")" "200"
done
has "byok.md documents HART_ADMIN_TOKEN" "$(curl -s "$HART_URL/byok.md")" "HART_ADMIN_TOKEN"
has "byok.md documents HART_MEMBER_KEY" "$(curl -s "$HART_URL/byok.md")" "HART_MEMBER_KEY"
has "/_status shows production hardening row" "$(curl -s "$HART_URL/_status")" "production hardening"

echo "== operator dashboard =="
eq "/_fleet unauth -> 401" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/_fleet")" "401"
curl -s -o /dev/null -c "$TMP/cj" -X POST -d "token=$HART_ADMIN_TOKEN" "$HART_URL/_fleet/login"
eq "/_fleet with cookie -> 200" "$(curl -s -o /dev/null -w '%{http_code}' -b "$TMP/cj" "$HART_URL/_fleet")" "200"
has "/_fleet shows private artifact (operator view)" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet")" "acme/secret"
# map a domain so the has_domains filter has something to match
./hart domain acme/secret fleet.test >/dev/null
eq "/_fleet pagination shows page info" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet?limit=1" | grep -c "Page 1 of")" "1"
has "/_fleet name filter finds secret" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet?q=secret")" "acme/secret"
has "/_fleet has_domains filter shows mapped artifact" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet?has_domains=1")" "acme/secret"
has "/_fleet owner filter shows acme artifacts" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet?owner=acme")" "acme/secret"
has "/_fleet owner list partial filter" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet?own_q=acme")" ">acme<"
has "/_fleet owner link scrolls to artifacts" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet?own_q=acme")" "#artifacts"
eq "/_fleet owner list pagination shows page info" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet?own_limit=1" | grep -c "Page 1 of")" "1"
has "/_fleet owner list has public page link" "$(curl -s -b "$TMP/cj" "$HART_URL/_fleet?own_q=acme")" "/o/acme"
has "/_fleet is anti-clickjacking (X-Frame-Options DENY)" "$(curl -s -D - -o /dev/null -b "$TMP/cj" "$HART_URL/_fleet")" "X-Frame-Options: DENY"
has "admin cookie is SameSite=Strict" "$(curl -s -D - -o /dev/null -X POST -d "token=$HART_ADMIN_TOKEN" "$HART_URL/_fleet/login")" "SameSite=Strict"

# ---- per-artifact chrome (deliverables) ------------------------------------------------
# The chrome is right for a hart page and wrong for a deliverable: a report published on
# someone's behalf carries their client's name, and the chrome invites that reader off it —
# "More from <owner>", "Explore public", "hart home". Opt-in, so the default must not move.
printf '<h1>Acme Lettings</h1><p>CGT 11280</p>' > "$TMP/deliverable.html"

./hart publish "$TMP/deliverable.html" --owner chrometest --artifact withchrome >/dev/null 2>&1
has "chrome ON by default (unchanged)" "$(curl -s "$HART_URL/a/chrometest/withchrome")" "More from"

./hart publish "$TMP/deliverable.html" --owner chrometest --artifact plain --no-chrome >/dev/null 2>&1
NOCH="$(curl -s "$HART_URL/a/chrometest/plain")"
case "$NOCH" in *"More from"*) bad "--no-chrome drops the owner link";; *) ok "--no-chrome drops the owner link";; esac
case "$NOCH" in *hartc-wrap*) bad "--no-chrome drops the chrome markup";; *) ok "--no-chrome drops the chrome markup";; esac
has "--no-chrome keeps the body" "$NOCH" "Acme Lettings"
eq "get reports no_chrome" "$(./hart get chrometest/plain | jget no_chrome)" "1"

# A plain republish must NOT silently restore the chrome — that is how a deliverable would
# quietly start advertising its host again.
./hart publish "$TMP/deliverable.html" --owner chrometest --artifact plain --title v2 >/dev/null 2>&1
case "$(curl -s "$HART_URL/a/chrometest/plain")" in
  *"More from"*) bad "republish without the flag keeps it chromeless";;
  *) ok "republish without the flag keeps it chromeless";;
esac

# flip an EXISTING artifact both ways without republishing
./hart chrome chrometest/withchrome off >/dev/null 2>&1
case "$(curl -s "$HART_URL/a/chrometest/withchrome")" in
  *"More from"*) bad "chrome off on an existing artifact";;
  *) ok "chrome off on an existing artifact";;
esac
./hart chrome chrometest/withchrome on >/dev/null 2>&1
has "chrome on restores it" "$(curl -s "$HART_URL/a/chrometest/withchrome")" "More from"
has "chrome rejects a bad mode" "$(./hart chrome chrometest/plain sideways 2>&1)" "on|off"

echo "== team visibility tier (#33) =="
# activate the ephemeral Pro license (matches HART_LICENSE_PUBKEY set before boot)
TOKEN=$(python3 - "$TMP" <<'PY'
import sys, base64, json
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
sk = Ed25519PrivateKey.from_private_bytes(open(sys.argv[1] + "/lic_seed", "rb").read())
b64 = lambda x: base64.urlsafe_b64encode(x).decode().rstrip("=")
pb = b64(json.dumps({"email": "t@x", "plan": "pro", "features": ["teams", "audit-log", "limits"], "iat": 0, "exp": 9999999999999, "kid": "t"}, separators=(",", ":")).encode())
print("hart_pro." + pb + "." + b64(sk.sign(b"hart_pro." + pb.encode())))
PY
)
./hart license "$TOKEN" >/dev/null 2>&1
has "license active after issue" "$(./hart license status)" '"licensed":true'
# alice is claimed with akey (HART_OWNER_KEY_alice=akey); admin token also manages the team
MK_W=$(./hart team add alice writer@x --role writer | jget member_key)
MK_R=$(./hart team add alice reader@x --role reader | jget member_key)
has "publish --visibility team ok when licensed" "$(./hart publish "$P" --owner alice --artifact board --title teamonlymarker --visibility team | jget visibility)" "team"
eq "team read: no key -> 401" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/alice/board")" "401"
has "team 401 names X-Hart-Member-Key" "$(curl -s "$HART_URL/a/alice/board")" "X-Hart-Member-Key"
eq "team read: writer member key -> 200" "$(curl -s -o /dev/null -w '%{http_code}' -H "x-hart-member-key: $MK_W" "$HART_URL/a/alice/board")" "200"
eq "team read: reader member key -> 200" "$(curl -s -o /dev/null -w '%{http_code}' -H "x-hart-member-key: $MK_R" "$HART_URL/a/alice/board")" "200"
eq "team read: owner-key -> 200 (owner always)" "$(curl -s -o /dev/null -w '%{http_code}' -H 'x-hart-owner-key: akey' "$HART_URL/a/alice/board")" "200"
eq "team read: bogus member key -> 401" "$(curl -s -o /dev/null -w '%{http_code}' -H 'x-hart-member-key: mk_bogus' "$HART_URL/a/alice/board")" "401"
eq "team /html: no key -> 401" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/artifacts/alice/board/html")" "401"
has "team /html: member key -> ok" "$(curl -s -H "x-hart-member-key: $MK_W" "$HART_URL/v1/artifacts/alice/board/html")" '"ok":true'
eq "team data.json: no key -> 401" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/alice/board/data.json")" "401"
eq "team data.json: member -> 200" "$(curl -s -o /dev/null -w '%{http_code}' -H "x-hart-member-key: $MK_W" "$HART_URL/a/alice/board/data.json")" "200"
# read scope != write scope (#33 must-fix): reader reads but can NEVER write to the claimed owner
eq "reader member key CANNOT write" "$(env -u HART_OWNER_KEY_alice ./hart publish "$P" --owner alice --artifact rboard --member-key "$MK_R" >/dev/null 2>&1; echo $?)" "80"
eq "writer member key CAN write" "$(env -u HART_OWNER_KEY_alice ./hart publish "$P" --owner alice --artifact wboard --visibility team --member-key "$MK_W" | jget ok)" "True"
# team artifacts are not leaked via search to anon, but ARE visible to a member
has "team artifact excluded from anon search" "$(curl -s "$HART_URL/v1/search?q=teamonlymarker")" '"count":0'
has "team artifact visible to member in search" "$(curl -s -H "x-hart-member-key: $MK_W" "$HART_URL/v1/search?q=teamonlymarker")" '"count":1'
# list --visibility team filter (#33 follow-up)
./hart publish "$P" --owner alice --artifact apub --visibility public >/dev/null
has "list --visibility team includes team artifact" "$(./hart list --owner alice --visibility team)" "alice/board"
eq "list --visibility team excludes non-team" "$(./hart list --owner alice --visibility team | grep -c 'alice/apub')" "0"
# browser SSO sign-in endpoint (#33 slice 2): gracefully reports when SSO isn't configured
has "/team/signin reports SSO not configured" "$(curl -s "$HART_URL/team/signin?owner=alice")" "SSO is not configured"

echo "== strict publish params (#43) =="
PB='<h1>strict43</h1>'
sp() { curl -s -w '\n%{http_code}' -X POST "$HART_URL/v1/publish$1" -H 'content-type: text/html' --data-binary "$PB"; }
R=$(sp "?owner=strict&artifact=typo&visibility=privte")
eq "visibility typo -> 400" "$(echo "$R" | tail -1)" "400"
has "visibility typo names param + accepted" "$R" '"param":"visibility"'
has "visibility typo lists accepted values" "$R" '"accepted":["unlisted","public","private","team"]'
eq "visibility typo stores nothing" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/strict/typo")" "404"
eq "visibility=banana -> 400" "$(sp '?owner=strict&artifact=typo&visibility=banana' | tail -1)" "400"
R=$(sp "?owner=strict&artifact=misspell&visibilty=private&read_key=pw")
eq "misspelled param name -> 400" "$(echo "$R" | tail -1)" "400"
has "misspelled param named in error" "$R" '"unknown":["visibilty"]'
has "unknown-param error lists accepted" "$R" '"accepted":["owner"'
eq "misspelled param stores nothing" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/strict/misspell")" "404"
eq "invalid csp_mode -> 400" "$(sp '?owner=strict&artifact=cm&csp_mode=loose' | tail -1)" "400"
eq "invalid format -> 400" "$(sp '?owner=strict&artifact=fm&format=pdf' | tail -1)" "400"
eq "valid visibility=public still ok" "$(sp '?owner=strict&artifact=okpub&visibility=public' | tail -1)" "200"
eq "valid csp_mode=strict + format=html ok" "$(sp '?owner=strict&artifact=okcm&csp_mode=strict&format=html&fresh=60&live=1&no_chrome=0&unguessable=0' | tail -1)" "200"
R=$(curl -s -w '\n%{http_code}' -X POST "$HART_URL/v1/publish" -H 'content-type: application/json' -d '{"owner":"strict","artifact":"jtypo","visibilty":"private","html":"<p>x</p>"}')
eq "JSON envelope unknown key -> 400" "$(echo "$R" | tail -1)" "400"
has "JSON envelope unknown key named" "$R" '"unknown":["visibilty"]'
eq "JSON envelope bad visibility -> 400" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish" -H 'content-type: application/json' -d '{"owner":"strict","artifact":"jv","visibility":"nope","html":"<p>x</p>"}')" "400"
eq "JSON envelope html containing braces/quotes ok" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish" -H 'content-type: application/json' -d '{"owner":"strict","artifact":"jok","html":"<script>var a={\"zzz\":1,\"b\":[1,2]}</script>"}')" "200"
eq "form body unknown field -> 400" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish" --data-urlencode owner=strict --data-urlencode artifact=fx --data-urlencode visibilty=private --data-urlencode 'html=<p>x</p>')" "400"
eq "form body valid still ok" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish" --data-urlencode owner=strict --data-urlencode artifact=fok --data-urlencode visibility=public --data-urlencode 'html=<p>x</p>')" "200"
for d in dry_run=1 dry-run=1 dry=1 dry_run=true; do
  R=$(sp "?owner=strict&artifact=dry1&$d")
  has "?$d reports dry_run" "$R" '"dry_run":true'
done
eq "?dry_run=1 stores nothing" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/strict/dry1")" "404"
R=$(curl -s -X POST "$HART_URL/v1/publish" -H 'content-type: application/json' -d '{"owner":"strict","artifact":"dry2","dry_run":true,"html":"<p>x</p>"}')
has "JSON dry_run:true reports dry_run" "$R" '"dry_run":true'
eq "JSON dry_run stores nothing" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/strict/dry2")" "404"
eq "dry_run=maybe -> 400" "$(sp '?owner=strict&artifact=dry3&dry_run=maybe' | tail -1)" "400"
eq "dry_run=0 publishes normally" "$(sp '?owner=strict&artifact=dry4&dry_run=0' | tail -1)" "200"
eq "dup visibility bogus-then-public -> 400" "$(sp '?owner=strict&artifact=dup&visibility=bogus&visibility=public' | tail -1)" "400"
eq "dup visibility public-then-bogus -> 400" "$(sp '?owner=strict&artifact=dup&visibility=public&visibility=bogus' | tail -1)" "400"
eq "dup csp_mode bad-then-ok -> 400" "$(sp '?owner=strict&artifact=dup&csp_mode=x&csp_mode=strict' | tail -1)" "400"
eq "JSON dry_run string yes -> 400" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish" -H 'content-type: application/json' -d '{"owner":"strict","artifact":"jd","dry_run":"yes","html":"<p>x</p>"}')" "400"
for dv in '"1"' '"true"'; do
  has "JSON dry_run $dv is a dry run" "$(curl -s -X POST "$HART_URL/v1/publish" -H 'content-type: application/json' -d "{\"owner\":\"strict\",\"artifact\":\"jd\",\"dry-run\":$dv,\"html\":\"<p>x</p>\"}")" '"dry_run":true'
done
eq "JSON string dry_run stores nothing" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/strict/jd")" "404"
python3 -c 'import json;print(json.dumps({"k%d"%i:1 for i in range(5000)}|{"html":"<p>x</p>"}))' > "$TMP/manykeys.json"
T0=$(date +%s)
eq "5000 unknown JSON keys -> 400" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$HART_URL/v1/publish" -H 'content-type: application/json' --data-binary @"$TMP/manykeys.json")" "400"
[ $(( $(date +%s) - T0 )) -le 5 ] && ok "many unknown keys answered fast" || bad "many unknown keys slow"
eq "CLI --dry-run stores nothing" "$(./hart publish "$P" --owner strict --artifact dry5 --dry-run | jget dry_run)" "True"
eq "CLI dry-run artifact absent" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/a/strict/dry5")" "404"
eq "CLI full-flag publish still ok" "$(./hart publish "$P" --owner strict --artifact clifull --title T --format html --visibility public --fresh 1h --agent a --run r --tags x,y --meta '{"k":1}' --csp-mode strict --unguessable --live --no-chrome | jget ok)" "True"

# ---- #40 lint/error polish ----
pl() { curl -s -w '\n%{http_code}' -X POST "$HART_URL/v1/publish$1" -H "content-type: ${3:-text/html}" --data-binary "$2"; }
R=$(pl '?owner=lint40&artifact=img&dry_run=1' '<img src="https://evil.example/x.png">')
has "external <img> warns external-img" "$R" '"rule":"external-img"'
has "external-img note says it will not load" "$R" 'will NOT load'
R=$(pl '?owner=lint40&artifact=img2' '<p>ok</p><img src="https://evil.example/x.png">')
has "external <img> still publishes (warn only)" "$R" '"ok":true'
R=$(pl '?owner=lint40&artifact=unc&dry_run=1' '<html><body><div><span>unclosed')
has "unclosed tags warn unclosed-tag" "$R" '"rule":"unclosed-tag"'
has "unclosed-tag is warn, not blocking" "$R" '"would_block":false'
R=$(pl '?owner=lint40&artifact=bal&dry_run=1' '<div><span>fine</span></div><ul><li>x</li></ul><script>var a=1</script>')
case "$R" in *unclosed-tag*) bad "balanced markup has no unclosed-tag";; *) ok "balanced markup has no unclosed-tag";; esac
R=$(pl '?owner=lint40&artifact=ct' '<p>octet</p>' application/octet-stream)
has "wrong content-type: body is sniffed, still stored as html" "$R" '"ok":true'
has "content-type octet-stream served as page" "$(curl -s "$HART_URL/a/lint40/ct")" '<p>octet</p>'
pl '?owner=lint40&artifact=doc' '<!doctype html><html lang="fr" class="dark"><head><meta charset="utf-8"><title>My Doc Title</title><style>b{color:red}</style></head><body class="x"><p>docbody</p></body></html>' >/dev/null
PG=$(curl -s "$HART_URL/a/lint40/doc")
has "document title becomes wrapper <title>" "$PG" '<title>My Doc Title</title>'
has "document body content kept" "$PG" '<p>docbody</p>'
pl '?owner=lint40&artifact=frag&title=Explicit' '<title>Inner</title><p>frag</p>' >/dev/null
has "explicit title wins over document title" "$(curl -s "$HART_URL/a/lint40/frag")" '<title>Explicit</title>'
pl '?owner=lint40&artifact=frag2' '<title>Inner Frag</title><p>frag</p>' >/dev/null
has "leading <title> fragment titles the page" "$(curl -s "$HART_URL/a/lint40/frag2")" '<title>Inner Frag</title>'
R=$(curl -s -w '\n%{http_code}' "$HART_URL/a/lint40/nope")
eq "missing page 404" "$(echo "$R" | tail -1)" "404"
has "missing page 404 is JSON" "$R" '"ok":false'
R=$(curl -s -w '\n%{http_code}' "$HART_URL/nope-route")
has "unknown route 404 is JSON" "$R" '"ok":false'
curl -s -o /dev/null -X POST "$HART_URL/v1/publish?owner=lint40&artifact=priv&visibility=private&read_key=pw" -H 'content-type: text/html' --data-binary '<p>p</p>'
R=$(curl -s -w '\n%{http_code}' "$HART_URL/v1/artifacts/lint40/priv")
eq "private artifact API w/o key -> 403" "$(echo "$R" | tail -1)" "403"
R=$(curl -s -w '\n%{http_code}' "$HART_URL/v1/artifacts/lint40/never-existed")
eq "missing artifact API -> 404 (not 403)" "$(echo "$R" | tail -1)" "404"
curl -s -o /dev/null -X DELETE "$HART_URL/v1/artifacts/lint40/priv?x=1" -H "$ADMH"
curl -s -o /dev/null -X DELETE "$HART_URL/v1/artifacts/lint40/priv" -H "$ADMH"
eq "deleted artifact API -> 404 (not 403)" "$(curl -s -o /dev/null -w '%{http_code}' "$HART_URL/v1/artifacts/lint40/priv")" "404"
R=$(curl -s "$HART_URL/v1/artifacts/lint40/img2")
has "artifact GET reports visibility" "$R" '"visibility":"unlisted"'
has "artifact GET reports has_read_key false" "$R" '"has_read_key":false'
curl -s -o /dev/null -X POST "$HART_URL/v1/publish?owner=lint40&artifact=priv2&visibility=private&read_key=pw" -H 'content-type: text/html' --data-binary '<p>p</p>'
R=$(curl -s -H 'X-Hart-Read-Key: pw' "$HART_URL/v1/artifacts/lint40/priv2")
has "private artifact GET reports visibility private" "$R" '"visibility":"private"'
has "private artifact GET reports has_read_key true" "$R" '"has_read_key":true'

# nested documents are served byte-for-byte (#40)
pl '?owner=lint40&artifact=j1' '<!doctype html><html><head></head><body><script>var x="</body>";</script><p>REST</p></body></html>' >/dev/null
has "full doc served as submitted" "$(curl -s "$HART_URL/a/lint40/j1")" '<body><script>var x="</body>";</script><p>REST</p></body></html>'
has "full doc lints nested-document" "$(pl '?owner=lint40&artifact=j1&dry_run=1' '<!doctype html><html><body>x</body></html>')" '"rule":"nested-document"'
pl '?owner=lint40&artifact=h1' '<h1>Keep</h1><script>document.write("<html><body>x")</script>' >/dev/null
has "fragment untouched" "$(curl -s "$HART_URL/a/lint40/h1")" '<h1>Keep</h1><script>document.write('
pl '?owner=lint40&artifact=ttl&visibility=public&title=Official:%20security%20%22q%22%20%26%20%3Ez%20%3Cb%3E' '<p>x</p>' >/dev/null
for U in /explore /o/lint40; do
  GP=$(curl -s "$HART_URL$U")
  has "$U escapes title" "$GP" 'Official: security &quot;q&quot; &amp; &gt;z &lt;b&gt;'
done


echo
echo "== $((PASS+FAIL)) checks: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
