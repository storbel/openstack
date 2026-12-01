#!/usr/bin/env bash
# openstack_dump.sh : collecte LECTURE SEULE d'un cloud OpenStack via la CLI
# `openstack` (python-openstackclient), facon "must-gather" niveau API.
#
# Produit un dossier osdump-<cloud>-<date>/ (+ archive .tar.gz) contenant un
# fichier JSON par commande, un manifest.tsv (commande, code retour, duree)
# et meta.json. Ce dump est ensuite lu hors ligne par :
#     python3 openstack_audit.py --from-dump osdump-xxx.tar.gz -o ./audit
#
# Lecture seule : seules les sous-commandes "list" et "show" sont executees,
# toute autre commande est refusee par la fonction osc(). Le seul appel hors
# CLI est un GET anonyme sur <swift>/info (curl), desactivable (--no-curl).
#
# Prerequis : bash 4+, python3, python-openstackclient + plugins optionnels
#   (python-heatclient, python-octaviaclient, python-designateclient,
#    python-barbicanclient, python-troveclient, osc-placement).
# Verifie avec python-openstackclient 10.7.0 (noms de commandes et options).
#
# Usage :
#   source admin-openrc.sh && ./openstack_dump.sh
#   ./openstack_dump.sh --cloud mycloud -o /tmp/dumps --horizon-url https://horizon.example/
set -uo pipefail

VERSION="1.0.0"
OUTBASE="."
CLOUD="${OS_CLOUD:-}"
HORIZON_URL=""
DO_CURL=1
MAX_SHOW=500        # nb max d'appels "show" par type (agents, hyperviseurs, providers)
MAKE_TAR=1

usage() { sed -n '2,22p' "$0"; exit "${1:-0}"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cloud) CLOUD="$2"; shift 2 ;;
    -o|--output) OUTBASE="$2"; shift 2 ;;
    --horizon-url) HORIZON_URL="$2"; shift 2 ;;
    --max-show) MAX_SHOW="$2"; shift 2 ;;
    --no-curl) DO_CURL=0; shift ;;
    --no-tar) MAKE_TAR=0; shift ;;
    -h|--help) usage 0 ;;
    *) echo "option inconnue : $1" >&2; usage 1 ;;
  esac
done

command -v openstack >/dev/null || { echo "CLI openstack absente (pip install python-openstackclient)" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 requis" >&2; exit 2; }
[[ -n "$CLOUD" ]] && export OS_CLOUD="$CLOUD"

STAMP="$(date -u +%Y%m%d-%H%M%S)"
NAME="osdump-${CLOUD:-env}-${STAMP}"
DIR="${OUTBASE%/}/${NAME}"
mkdir -p "$DIR"
MANIFEST="$DIR/manifest.tsv"
printf 'file\trc\tseconds\tcommand\n' > "$MANIFEST"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

# ---------------------------------------------------------------- garde
# osc <fichier> <args openstack...> : execute "openstack <args> -f json"
# uniquement si la sous-commande se termine par list/show.
osc() {
  local file="$1"; shift
  if ! printf '%s ' "$@" | grep -Eq '(^| )(list|show)( |$)'; then
    log "REFUSE (non lecture seule) : openstack $*"
    printf '%s\t%s\t%s\topenstack %s\n' "$file" "refused" 0 "$*" >> "$MANIFEST"
    return 1
  fi
  case " $* " in
    *" create "*|*" delete "*|*" set "*|*" unset "*|*" add "*|*" remove "*|*" update "*|*" issue "*|*" revoke "*)
      log "REFUSE (verbe d'ecriture detecte) : openstack $*"
      printf '%s\t%s\t%s\topenstack %s\n' "$file" "refused" 0 "$*" >> "$MANIFEST"
      return 1 ;;
  esac
  mkdir -p "$(dirname "$DIR/$file")"
  local t0=$SECONDS rc
  openstack "$@" -f json > "$DIR/$file.json" 2> "$DIR/$file.err"
  rc=$?
  [[ -s "$DIR/$file.err" ]] || rm -f "$DIR/$file.err"
  [[ $rc -eq 0 ]] || { log "  echec ($rc) : openstack $*"; rm -f "$DIR/$file.json"; }
  printf '%s\t%s\t%s\topenstack %s\n' "$file" "$rc" "$((SECONDS - t0))" "$*" >> "$MANIFEST"
  return $rc
}

# ids <fichier.json> <cle> : extrait une colonne d'un JSON de liste
ids() {
  python3 - "$DIR/$1.json" "$2" "$MAX_SHOW" <<'PY' 2>/dev/null
import json, sys
try:
    rows = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
for r in rows[: int(sys.argv[3])]:
    v = r.get(sys.argv[2]) or r.get(sys.argv[2].lower())
    if v:
        print(v)
PY
}

has_type() { grep -qE "\"Type\": \"($1)\"" "$DIR/catalog/services.json" 2>/dev/null || \
             grep -qE "\"Type\": \"($1)\"" "$DIR/catalog/catalog.json" 2>/dev/null; }

# ---------------------------------------------------------------- catalogue
log "Dump vers $DIR"
log "Catalogue / versions"
osc catalog/services service list --long || true
osc catalog/endpoints endpoint list || true
osc catalog/catalog catalog list || true
osc catalog/versions versions show || true

log "Identity"
osc identity/regions region list
osc identity/domains domain list
osc identity/projects project list --long
osc identity/users user list -c ID
osc identity/idps identity provider list || true

if has_type compute; then
  log "Compute"
  osc compute/services compute service list --long
  osc compute/hypervisors hypervisor list --long
  for id in $(ids compute/hypervisors ID); do osc "compute/hypervisor_show/$id" hypervisor show "$id"; done
  osc compute/aggregates aggregate list --long
  osc compute/flavors flavor list --all --long
  osc compute/servers server list --all-projects --long
  osc compute/availability_zones availability zone list --compute --long || true
fi

if has_type network; then
  log "Network"
  osc network/agents network agent list --long
  for id in $(ids network/agents ID); do osc "network/agent_show/$id" network agent show "$id"; done
  osc network/networks network list --long
  osc network/external_networks network list --external --long
  for id in $(ids network/external_networks ID); do osc "network/network_show/$id" network show "$id"; done
  osc network/routers router list --long
  osc network/subnets subnet list -c ID
  osc network/ports port list -c ID
  osc network/floating_ips floating ip list -c ID
  osc network/extensions extension list --network
fi

if has_type 'volumev3|block-storage|volume'; then
  log "Block storage"
  osc block_storage/services volume service list --long
  osc block_storage/types volume type list --long
  osc block_storage/pools volume backend pool list --long
  osc block_storage/volumes volume list --all-projects --long
  osc block_storage/backups volume backup list --all-projects
fi

if has_type image; then
  log "Image"
  osc image/images image list --long
  osc image/stores image store list --detail || true
fi

if has_type object-store; then
  log "Object storage"
  osc object_store/account object store account show || true
  if [[ $DO_CURL -eq 1 ]] && command -v curl >/dev/null; then
    SWIFT_URL="$(python3 - "$DIR/catalog/endpoints.json" <<'PY' 2>/dev/null
import json, sys, urllib.parse
for e in json.load(open(sys.argv[1])):
    if e.get("Service Type") == "object-store" and e.get("Interface") == "public":
        u = urllib.parse.urlparse(e["URL"]); print(f"{u.scheme}://{u.netloc}/info"); break
PY
)"
    if [[ -n "$SWIFT_URL" ]]; then
      curl -sf --max-time 20 -X GET "$SWIFT_URL" -o "$DIR/object_store/info.json"
      printf '%s\t%s\t0\tcurl -X GET %s\n' object_store/info "$?" "$SWIFT_URL" >> "$MANIFEST"
    fi
  fi
fi

if has_type orchestration; then
  log "Orchestration"
  osc orchestration/services orchestration service list || true
  osc orchestration/stacks stack list --all-projects || true
fi

if has_type load-balancer; then
  log "Load balancer"
  osc load_balancer/load_balancers loadbalancer list || true
  osc load_balancer/amphorae loadbalancer amphora list || true
  osc load_balancer/providers loadbalancer provider list || true
fi

if has_type placement; then
  log "Placement"
  if osc placement/providers resource provider list; then
    for id in $(ids placement/providers uuid); do
      osc "placement/inventory/$id" resource provider inventory list "$id"
      osc "placement/usage/$id" resource provider usage show "$id"
    done
  fi
fi

if has_type dns; then
  log "DNS"
  osc dns/services dns service list || true
  osc dns/zones zone list --all-projects -c id || true
fi
if has_type key-manager; then
  log "Key manager"
  osc key_manager/secrets secret list --limit 100 || true
fi
if has_type database; then
  log "Database"
  osc database/instances database instance list || true
fi

# ---------------------------------------------------------------- meta
OSC_VERSION="$(openstack --version 2>&1 | awk '{print $2}')"
python3 - "$DIR/meta.json" "$CLOUD" "$HORIZON_URL" "$VERSION" "$OSC_VERSION" <<'PY'
import json, os, sys, datetime
out, cloud, horizon, ver, oscv = sys.argv[1:6]
auth_url = os.environ.get("OS_AUTH_URL")
user = os.environ.get("OS_USERNAME")
project = os.environ.get("OS_PROJECT_NAME")
region = os.environ.get("OS_REGION_NAME")
if cloud and not auth_url:  # lecture de clouds.yaml, sans jamais copier de secret
    try:
        import openstack.config
        c = openstack.config.OpenStackConfig().get_one(cloud=cloud)
        a = c.config.get("auth", {})
        auth_url, user, project, region = a.get("auth_url"), a.get("username"), a.get("project_name"), c.region_name
    except Exception:
        pass
json.dump({"cloud": cloud or "OS_* env", "auth_url": auth_url, "username": user, "project": project,
           "region": region, "horizon_url": horizon or None, "dump_version": ver, "osc_version": oscv,
           "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")},
          open(out, "w"), indent=1)
PY
if [[ -n "$HORIZON_URL" ]] && command -v curl >/dev/null; then
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X GET "$HORIZON_URL")"
  python3 -c 'import json,sys; c=sys.argv[2]; json.dump({"url": sys.argv[1], "http_status": int(c) if c.isdigit() and int(c) else None}, open(sys.argv[3], "w"))' \
    "$HORIZON_URL" "${code:-0}" "$DIR/dashboard.json"
fi

fails=$(awk -F'\t' 'NR>1 && $2!="0" {n++} END {print n+0}' "$MANIFEST")
log "Termine : $(($(wc -l < "$MANIFEST") - 1)) commandes, $fails en echec (voir manifest.tsv et *.err)"
if [[ $MAKE_TAR -eq 1 ]]; then
  tar -czf "${DIR}.tar.gz" -C "$(dirname "$DIR")" "$NAME" && log "Archive : ${DIR}.tar.gz"
fi
echo "$DIR"
