#!/bin/bash
# enable-hsts.sh — asocia la política administrada "Managed-SecurityHeadersPolicy"
# (HSTS 1 año + nosniff + X-Frame-Options SAMEORIGIN + Referrer-Policy) al default
# behavior de CloudFront.
# Uso:
#   ./scripts/enable-hsts.sh            # muestra el cambio, NO aplica
#   ./scripts/enable-hsts.sh --apply    # aplica (respaldo en docs/cloudfront-backup-<fecha>.json)
#   ./scripts/enable-hsts.sh --rollback docs/cloudfront-backup-<fecha>.json
set -euo pipefail
[ -f "$HOME/aws-monou-migration/monou-vars.sh" ] && source "$HOME/aws-monou-migration/monou-vars.sh" 2>/dev/null || true
export AWS_PROFILE="${AWS_PROFILE:-monou-prod}" AWS_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""
cd "$(dirname "${BASH_SOURCE[0]}")/.."
DIST=${DIST_ID:-E1XWJ852NOX2OQ}
TMP=$(mktemp -d)
aws cloudfront get-distribution-config --id "$DIST" > "$TMP/full.json"
ETAG=$(python3 -c "import json,sys;print(json.load(open('$TMP/full.json'))['ETag'])")

if [ "${1:-}" = "--rollback" ]; then
  [ -f "${2:-}" ] || { echo "Falta el archivo de respaldo"; exit 1; }
  python3 -c "import json;json.dump(json.load(open('$2'))['DistributionConfig'],open('$TMP/new.json','w'))"
  aws cloudfront update-distribution --id "$DIST" --if-match "$ETAG" --distribution-config "file://$TMP/new.json" --query 'Distribution.Status' --output text
  echo "Rollback enviado. Propaga en 5–10 min."; exit 0
fi

POLICY=$(aws cloudfront list-response-headers-policies --type managed \
  --query "ResponseHeadersPolicyList.Items[?ResponseHeadersPolicy.ResponseHeadersPolicyConfig.Name=='Managed-SecurityHeadersPolicy'].ResponseHeadersPolicy.Id" --output text)
[ -n "$POLICY" ] && [ "$POLICY" != "None" ] || { echo "No encontré Managed-SecurityHeadersPolicy"; exit 1; }

python3 - "$TMP/full.json" "$TMP/new.json" "$POLICY" <<'PY'
import json,sys
full=json.load(open(sys.argv[1])); cfg=full['DistributionConfig']
print("Política actual :", cfg['DefaultCacheBehavior'].get('ResponseHeadersPolicyId') or "(ninguna)")
print("Política nueva  :", sys.argv[3], "(Managed-SecurityHeadersPolicy)")
cfg['DefaultCacheBehavior']['ResponseHeadersPolicyId']=sys.argv[3]
json.dump(cfg,open(sys.argv[2],'w'))
PY

if [ "${1:-}" != "--apply" ]; then echo "Modo revisión: no se aplicó nada. Usa --apply para aplicar."; exit 0; fi
BACKUP="docs/cloudfront-backup-$(date +%Y%m%d-%H%M%S).json"
cp "$TMP/full.json" "$BACKUP"; echo "Respaldo: $BACKUP"
aws cloudfront update-distribution --id "$DIST" --if-match "$ETAG" --distribution-config "file://$TMP/new.json" --query 'Distribution.Status' --output text
echo "Aplicado. Propaga en 5–10 min. Verifica con:"
echo "  curl -sI https://monoulabs.ai/ | grep -i strict-transport"
